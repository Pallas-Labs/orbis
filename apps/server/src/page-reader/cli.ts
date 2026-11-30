import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import path from "node:path";

/**
 * PAL-3276 experiment, dev only: a durable page-read queue on Vanta.
 *
 *   bun src/page-reader/cli.ts offer <tracklist|soundcloud> <url>...
 *   bun src/page-reader/cli.ts work <vanta|anvil> <count>
 *   bun src/page-reader/cli.ts results
 *
 * Settings come from the environment: ORBIS_READER_DIR (queue file and
 * profiles; default ~/.local/share/orbis-reader), ORBIS_READER_MODEL_URL,
 * ORBIS_READER_MODEL_KEY_FILE, ORBIS_READER_MODEL (default gemini-3-flash),
 * ORBIS_READER_ANVIL (SSH target, default anvil) and ORBIS_READER_HEADLESS=1.
 * Nothing in the app imports this folder.
 */
import * as SqliteClient from "@effect/sql-sqlite-bun/SqliteClient";
import { Console, Effect, Layer, Schema } from "effect";
import { PersistedQueue } from "effect/persistence";
import { SqlClient } from "effect/sql";

import { Browser } from "./browser.js";
import type { ReaderHost } from "./contract.js";
import { PageKindSchema, ReaderHostSchema } from "./contract.js";
import { PageModel } from "./model.js";
import { ensureResults, offer, PAGE_SPACING, workOne } from "./queue.js";

const dir =
  process.env.ORBIS_READER_DIR ??
  path.join(homedir(), ".local", "share", "orbis-reader");

// @effect-diagnostics-next-line unstableApiUsage:off -- PAL-3276 experiment: PersistedQueue and its SQL store have no stable form yet
const store = PersistedQueue.layer.pipe(
  Layer.provideMerge(
    // @effect-diagnostics-next-line unstableApiUsage:off -- PAL-3276 experiment: PersistedQueue and its SQL store have no stable form yet
    PersistedQueue.layerStoreSql({ pollInterval: "500 millis" })
  ),
  Layer.provideMerge(
    SqliteClient.layer({
      create: true,
      filename: path.join(dir, "queue.sqlite"),
    })
  )
);

const modelLayer = () => {
  const baseUrl = process.env.ORBIS_READER_MODEL_URL;
  const keyFile = process.env.ORBIS_READER_MODEL_KEY_FILE;
  if (baseUrl === undefined || keyFile === undefined) {
    throw new Error(
      "Set ORBIS_READER_MODEL_URL and ORBIS_READER_MODEL_KEY_FILE."
    );
  }
  return PageModel.layer({
    baseUrl,
    key: readFileSync(keyFile, "utf-8").trim(),
    model: process.env.ORBIS_READER_MODEL ?? "gemini-3-flash",
  });
};

const browserLayer = (host: ReaderHost) =>
  Browser.layer({
    egress:
      host === "vanta"
        ? { kind: "local", profile: path.join(dir, "profiles", "vanta") }
        : {
            host: process.env.ORBIS_READER_ANVIL ?? "anvil",
            kind: "ssh",
            // Anvil's own folder; it resolves on Anvil.
            profile: ".local/share/orbis-reader/profiles/anvil",
          },
    // Headless Chrome draws 1001Tracklists' captcha; headed (Xvfb on Vanta) does not.
    headed: process.env.ORBIS_READER_HEADLESS !== "1",
    session: `orbis-reader-${host}`,
  });

const decodeHost = Schema.decodeUnknownSync(ReaderHostSchema);
const decodeKind = Schema.decodeUnknownSync(PageKindSchema);

const results = Effect.gen(function* printResults() {
  // @effect-diagnostics-next-line unstableApiUsage:off -- PAL-3276 experiment: PersistedQueue and its SQL store have no stable form yet
  const sql = yield* SqlClient.SqlClient;
  // bounded-read: a dev-only report over one experiment's rows.
  const rows =
    yield* sql`SELECT job_id, kind, state, host, attempts, seconds, input_tokens, output_tokens, detail, url FROM page_read_result ORDER BY updated_at LIMIT 500`;
  yield* Console.log(JSON.stringify(rows, null, 1));
});

const failure = (error: { readonly _tag: string }) =>
  `${error._tag} ${"detail" in error ? String(error.detail) : ""}`;

const main = async (command: string | undefined, args: readonly string[]) => {
  if (command === "offer") {
    const kind = decodeKind(args[0]);
    await Effect.runPromise(
      ensureResults.pipe(
        Effect.andThen(
          Effect.forEach(
            args.slice(1),
            (url) =>
              offer({ kind, url }).pipe(
                Effect.tap((id) => Console.log(`offered ${id} ${url}`))
              ),
            { concurrency: 1, discard: true }
          )
        ),
        Effect.provide(store)
      )
    );
    return 0;
  }
  if (command === "work") {
    const host = decodeHost(args[0]);
    const one = workOne(host).pipe(
      Effect.tap((outcome) =>
        Console.log(JSON.stringify(outcome).slice(0, 400))
      ),
      // A failed attempt stays in the queue for a retry; keep working.
      Effect.tapError((failed) =>
        Console.log(`attempt failed: ${failure(failed)}`)
      ),
      Effect.ignore,
      Effect.andThen(Effect.sleep(PAGE_SPACING))
    );
    await Effect.runPromise(
      ensureResults.pipe(
        Effect.andThen(
          Effect.forEach(
            Array.from({ length: Number(args[1] ?? "1") }),
            () => one,
            {
              concurrency: 1,
              discard: true,
            }
          )
        ),
        Effect.scoped,
        Effect.provide(Layer.mergeAll(browserLayer(host), modelLayer(), store))
      )
    );
    return 0;
  }
  if (command === "results") {
    await Effect.runPromise(
      ensureResults.pipe(Effect.andThen(results), Effect.provide(store))
    );
    return 0;
  }
  console.error("usage: cli.ts offer|work|results");
  return 2;
};

if (import.meta.main) {
  process.exitCode = await main(process.argv[2], process.argv.slice(3));
}
