import { readFileSync } from "node:fs";

import { Effect, Schema } from "effect";

import { Metadata } from "../src/metadata.js";
import { rankGroups } from "../src/playlist-suggestions.js";
import { TagProposer } from "../src/tag-proposer.js";
import { createTestApp } from "../src/test-app.js";
import { request, runInOrder } from "../src/test-http.js";

// Playlists are a Person's own, so the answers to score live outside the repository:
//
//   ORBIS_TAG_EVAL=<answers.json> bun run eval:auto-tags
//
// Each answer goes through a real save and a real run, with no model. A Set's tags are then compared
// with every Playlist, itself left out, and its own Playlist should come first.
const Names = Schema.Array(Schema.String);

const Answers = Schema.Array(
  Schema.Struct({
    artist: Names,
    creator: Schema.NullOr(Schema.String),
    i: Schema.Int,
    playlists: Names,
    scene: Names,
    series: Names,
    sound: Names,
    title: Schema.String,
    vibe: Names,
  })
);

const decodeAnswers = Schema.decodeUnknownSync(Schema.fromJsonString(Answers));

/** This batch gave one Set's answer to another, so its rows say nothing about their own Sets. */
const isSwapped = ({ i }: { readonly i: number }) => i % 12 === 6;

const FACETS = ["artist", "series", "sound", "vibe", "scene"] as const;

const Page = Schema.Struct({
  autoTags: Schema.Array(Schema.Struct({ id: Schema.String })),
  id: Schema.String,
  suggestedAutoTags: Schema.optional(Schema.Array(Schema.Unknown)),
  title: Schema.String,
});

const decodePage = Schema.decodeUnknownSync(Page);

const linkOf = (index: number) =>
  `https://www.youtube.com/watch?v=eval${String(index).padStart(7, "0")}`;

const readCases = async (file: string) => {
  const answers = decodeAnswers(readFileSync(file, "utf-8")).filter(
    (row) => !isSwapped(row)
  );

  const byLink = new Map(answers.map((row) => [linkOf(row.i), row]));

  const app = createTestApp({
    logging: { silent: true },
    metadata: Metadata.layerOf({
      enrich: ({ url }) =>
        Effect.succeed({
          artworkLargeUrl: null,
          artworkUrl: null,
          creator: byLink.get(url)?.creator ?? null,
          durationSeconds: null,
          releasedAt: null,
          title: byLink.get(url)?.title ?? "Unknown",
        }),
    }),
    tagProposer: TagProposer.layerOf({
      propose: ({ set }) => {
        const row = byLink.get(set.url);

        return Effect.succeed({
          about: [],
          set: { id: set.id, title: set.title },
          tags: FACETS.flatMap((facet) =>
            (row?.[facet] ?? []).map((name) => ({ facet, name }))
          ),
        });
      },
    }),
  });

  try {
    const ids = new Map<number, string>();

    await runInOrder(answers, async ({ i }) => {
      const saved = await request(app, {
        method: "POST",
        payload: { url: linkOf(i) },
        url: "/sets",
      });

      const { id } = saved.json();
      ids.set(i, id);
      await request(app, {
        method: "POST",
        payload: {},
        url: `/sets/${id}/auto-tags/run`,
      });
    });

    const pages = await Promise.all(
      answers.map(async (row) => {
        const response = await request(app, {
          method: "GET",
          url: `/sets/${ids.get(row.i)}`,
        });

        return { page: decodePage(response.json()), row };
      })
    );

    const library = pages.map(({ page, row }) => ({
      id: page.id,
      playlists: row.playlists,
      tags: page.autoTags,
    }));

    const groups = [...new Set(answers.flatMap((row) => row.playlists))];

    const count = (read: (page: typeof Page.Type) => number) =>
      pages.reduce((sum, { page }) => sum + read(page), 0);

    console.log(
      `${pages.length} Sets: ${count(({ autoTags }) => autoTags.length)} tags applied, ${count(({ suggestedAutoTags = [] }) => suggestedAutoTags.length)} suggested`
    );

    return library.flatMap((set) =>
      set.playlists.length === 0
        ? []
        : [
            {
              expected: set.playlists,
              ranked: rankGroups(
                set,
                groups.map((name) => ({
                  id: name,
                  members: library.filter(
                    (other) =>
                      other.id !== set.id && other.playlists.includes(name)
                  ),
                  name,
                })),
                library
              ).map(({ playlistName }) => playlistName),
            },
          ]
    );
  } finally {
    await app.dispose();
  }
};

const answersPath = process.env.ORBIS_TAG_EVAL;

if (answersPath === undefined) {
  throw new Error("Set ORBIS_TAG_EVAL to the file that holds the answers.");
}

const cases = await readCases(answersPath);

for (const places of [1, 2]) {
  const found = cases.filter(({ expected, ranked }) =>
    ranked.slice(0, places).some((name) => expected.includes(name))
  ).length;

  console.log(`Own Playlist in the first ${places}: ${found}/${cases.length}`);
}
