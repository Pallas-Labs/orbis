import { expect, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { Effect, Layer, Redacted } from "effect";
import { FetchHttpClient } from "effect/http";

import { backfillAutoTags } from "./backfill-auto-tags.js";
import { Metadata } from "./metadata.js";
import { TagProposerError } from "./tag-proposer-error.js";
import { TagProposer } from "./tag-proposer.js";
import { createTestApp } from "./test-app.js";
import { request, runInOrder, transcript } from "./test-http.js";

const TITLES = ["Ada at Old Pier", "Ben at Old Pier", "Cleo at Old Pier"];

const linkOf = (index: number) =>
  `https://www.youtube.com/watch?v=backfill--${index}`;

test("a dry run stores nothing, a run tags every Set, and a second run asks only for what is left", async () => {
  const steps = transcript();
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-backfill-"));
  const databasePath = path.join(directory, "library.sqlite");
  const asked: string[] = [];
  let down = "Ben at Old Pier";

  const metadata = Metadata.layerOf({
    enrich: ({ url }) =>
      Effect.succeed({
        artworkLargeUrl: null,
        artworkUrl: null,
        creator: "Dock Radio",
        durationSeconds: 60,
        releasedAt: null,
        title: TITLES[Number(url.slice(-1))] ?? "Unknown",
      }),
  });

  // The library as it is before a proposer is set up.
  const before = createTestApp({ databasePath, metadata });

  await runInOrder([...TITLES.keys()], async (index) => {
    await request(before, {
      method: "POST",
      payload: { url: linkOf(index) },
      url: "/sets",
    });
  });
  await before.dispose();

  const app = createTestApp({
    databasePath,
    metadata,
    tagProposer: TagProposer.layerOf({
      propose: ({ set }) => {
        asked.push(set.title ?? "untitled");

        return set.title === down
          ? Effect.fail(new TagProposerError({ reason: "unexpected-response" }))
          : Effect.succeed({
              about: [],
              set: { id: set.id, title: set.title },
              tags: [{ facet: "series", name: "Old Pier" }],
            });
      },
    }),
  });

  const http = FetchHttpClient.layer.pipe(
    Layer.provide(
      Layer.succeed(
        FetchHttpClient.Fetch,
        Object.assign(
          async (input: string | URL | Request, init?: RequestInit) =>
            await app.handler(new Request(input, init), "device"),
          { preconnect: () => {} }
        )
      )
    )
  );

  const run = async (name: string, dryRun: boolean) => {
    asked.length = 0;

    const counts = await Effect.runPromise(
      backfillAutoTags({
        baseUrl: "http://127.0.0.1:4310",
        dryRun,
        report: () => {},
        token: Redacted.make("orbis-disposable-test-key"),
      }).pipe(Effect.provide(http))
    );

    const listed = await request(app, { method: "GET", url: "/sets" });
    const { sets } = listed.json();

    const tagged = sets.filter(
      ({ autoTags = [] }: { autoTags?: unknown[] }) => autoTags.length > 0
    ).length;

    steps.step(
      name,
      `${[...counts].map(([outcome, count]) => `${count} ${outcome}`).join(", ")}; asked for ${asked.length === 0 ? "none" : asked.join(", ")}; ${tagged} Sets tagged`
    );
  };

  try {
    await run("dry run", true);
    await run("run, one Set refused", false);
    down = "";
    await run("second run", false);
    await run("third run", false);
  } finally {
    await app.dispose();
    await rm(directory, { force: true, recursive: true });
  }

  expect(steps.text()).toMatchInlineSnapshot(`
    "
    dry run  -> 2 planned, 1 failed; asked for Cleo at Old Pier, Ben at Old Pier, Ada at Old Pier; 0 Sets tagged
    run, one Set refused  -> 2 stored, 1 failed; asked for Cleo at Old Pier, Ben at Old Pier, Ada at Old Pier; 2 Sets tagged
    second run  -> 2 already-stored, 1 stored; asked for Ben at Old Pier; 3 Sets tagged
    third run  -> 3 already-stored; asked for none; 3 Sets tagged
    "
  `);
});
