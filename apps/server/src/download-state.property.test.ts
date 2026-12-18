// Property test for the one writer of a Set's Download, against a real SQLite database. Each run
// puts a Set at a random stored state, applies a random sequence of moves to it, and checks each
// write against the move table. A fixed seed makes a failure print the same shrunk sequence on
// every machine.
//
// Ways it could fail:
// - A move writes over a state it does not leave, so a cancel that won a race is turned back
//   into failed or ready by the download that lost it (PAL-1636).
// - A move that changed nothing reports a changed row, or one that changed a row reports none.
// - A row leaves ready and keeps its retained-audio columns, or reaches ready without them.
// - A move aimed at one Set changes another.
import { expect, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { eq } from "drizzle-orm";
import { Effect, ManagedRuntime } from "effect";
import * as fc from "fast-check";

import { Database, layer as databaseLayer } from "./db/database.js";
import { sets } from "./db/schema.js";
import { DownloadMoves, moveDownload } from "./download-state.js";
import { seedSets } from "./test-library.js";

const runs = { numRuns: 200, seed: 3325 } as const;

type StoredState = (typeof sets.$inferSelect)["downloadState"];

const STORED: readonly StoredState[] = [
  "none",
  "queued",
  "downloading",
  "ready",
  "failed",
  "canceled",
];

const audio = fc.record({
  bytes: fc.integer({ max: 1e9, min: 1 }),
  format: fc.constantFrom("m4a", "mp3", "opus"),
});

const move = fc.oneof(
  audio.map((file) => DownloadMoves.adopt(file)),
  audio.map((file) => DownloadMoves.finish(file)),
  fc.constantFrom(
    DownloadMoves.cancel,
    DownloadMoves.claim,
    DownloadMoves.drop,
    DownloadMoves.fail,
    DownloadMoves.lose,
    DownloadMoves.queue,
    DownloadMoves.release,
    DownloadMoves.requeue
  )
);

/** A move as the one writer takes it. */
type Move = Parameters<typeof moveDownload>[1];

const STORED_AS = {
  Downloading: "downloading",
  Failed: "failed",
  None: "none",
  Queued: "queued",
  Ready: "ready",
} as const satisfies Record<Move["to"]["_tag"], StoredState>;

/** The columns a move's target state writes. */
const written = (target: Move["to"]) => ({
  downloadState: STORED_AS[target._tag],
  retainedAudioBytes: target._tag === "Ready" ? target.bytes : null,
  retainedAudioFormat: target._tag === "Ready" ? target.format : null,
});

const readRow = (id: string) =>
  Effect.gen(function* readDownloadColumns() {
    const db = yield* Database;

    const [row] = yield* db
      .select({
        downloadState: sets.downloadState,
        retainedAudioBytes: sets.retainedAudioBytes,
        retainedAudioFormat: sets.retainedAudioFormat,
      })
      .from(sets)
      .where(eq(sets.id, id))
      .limit(1);

    return row;
  });

const putAt = (id: string, state: StoredState) =>
  Effect.gen(function* putDownloadAt() {
    const db = yield* Database;
    const ready = state === "ready";
    yield* db
      .update(sets)
      .set({
        downloadState: state,
        retainedAudioBytes: ready ? 1 : null,
        retainedAudioFormat: ready ? "m4a" : null,
      })
      .where(eq(sets.id, id));
  });

const applyAndRead = (step: Move) =>
  Effect.gen(function* applyMove() {
    const db = yield* Database;
    const before = yield* readRow("s");
    const changed = yield* moveDownload(db, step, eq(sets.id, "s"));

    return { after: yield* readRow("s"), before, changed, step };
  });

test("PAL-1636: a download move writes only over a state it leaves, and only its own Set", async () => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-moves-"));
  const databasePath = path.join(directory, "library.sqlite");

  try {
    await seedSets(databasePath, [
      { downloadState: "none", id: "s" },
      { downloadState: "ready", id: "other" },
    ]);

    const runtime = ManagedRuntime.make(
      databaseLayer({
        databasePath,
        migrationsFolder: path.resolve(import.meta.dir, "../drizzle"),
      })
    );

    try {
      const bystander = await runtime.runPromise(readRow("other"));
      await fc.assert(
        fc.asyncProperty(
          fc.constantFrom(...STORED),
          fc.array(move, { maxLength: 12, minLength: 1 }),
          async (start, steps) => {
            await runtime.runPromise(putAt("s", start));

            const results = await runtime.runPromise(
              Effect.forEach((step: Move) => applyAndRead(step))(steps)
            );

            for (const { after, before, changed, step } of results) {
              const leaves = step.from.some(
                (state) => state === before?.downloadState
              );

              expect(changed).toHaveLength(leaves ? 1 : 0);
              expect(after).toEqual(leaves ? written(step.to) : before);
            }

            expect(await runtime.runPromise(readRow("other"))).toEqual(
              bystander
            );
          }
        ),
        runs
      );
    } finally {
      await runtime.dispose();
    }
  } finally {
    await rm(directory, { force: true, recursive: true });
  }
});
