import { expect, test } from "bun:test";

import type { AutoTag } from "@orbis/contracts";
import { Effect } from "effect";

import { Metadata } from "./metadata.js";
import { TagProposer } from "./tag-proposer.js";
import { createTestApp } from "./test-app.js";
import { idIn, request, runInOrder, transcript } from "./test-http.js";

const TITLES = [
  "Deep house on a boat",
  "Deep house in a barn",
  "Chris Stussy | Harbour",
  "Warehouse night",
  "Harbour: Old Pier",
] as const;

const ANSWERS = new Map<
  string | null,
  readonly { facet: string; name: string }[]
>([
  ["Deep house on a boat", [{ facet: "sound", name: "Deep house" }]],
  ["Deep house in a barn", [{ facet: "sound", name: "Deep house" }]],
  [
    // The run leaves out Deep house, which the seed says the artist plays and two Sets carry.
    "Chris Stussy | Harbour",
    [
      { facet: "artist", name: "Chris Stussy" },
      { facet: "sound", name: "Tech house" },
      { facet: "sound", name: "Trance" },
    ],
  ],
  [
    "Harbour: Old Pier",
    [
      { facet: "artist", name: "Old Pier" },
      { facet: "series", name: "Harbour" },
    ],
  ],
  [
    "Warehouse night",
    [
      { facet: "scene", name: "dnb" },
      { facet: "vibe", name: "Night drive" },
      { facet: "sound", name: "Eurobass" },
      { facet: "sound", name: "Wave" },
    ],
  ],
]);

const line = (tags: readonly AutoTag[] = []) =>
  tags.length === 0
    ? "none"
    : tags
        .map(({ facet, name, origin }) => `${facet}: ${name} (${origin})`)
        .join("; ");

test("the seeded names are reused under any alias, and what an artist or a series is known for needs the run to hear it", async () => {
  const steps = transcript();

  const app = createTestApp({
    logging: { silent: true },
    metadata: Metadata.layerOf({
      enrich: ({ url }) =>
        Effect.succeed({
          artworkLargeUrl: null,
          artworkUrl: null,
          creator: "Uploads",
          durationSeconds: 60,
          releasedAt: null,
          title: TITLES[Number(url.slice(-1))] ?? "Unknown",
        }),
    }),
    tagProposer: TagProposer.layerOf({
      propose: ({ set }) =>
        Effect.succeed({
          about: [
            {
              facet: "series",
              name: "Harbour",
              tags: [
                { facet: "sound", name: "Techno" },
                { facet: "scene", name: "London" },
              ],
            },
          ],
          set: { id: set.id, title: set.title },
          tags: ANSWERS.get(set.title) ?? [],
        }),
    }),
  });

  try {
    await runInOrder([...TITLES.keys()], async (index) => {
      const id = idIn(
        await request(app, {
          method: "POST",
          payload: {
            url: `https://www.youtube.com/watch?v=seedseed--${index}`,
          },
          url: "/sets",
        })
      );

      const run = await request(app, {
        method: "POST",
        payload: { again: true },
        url: `/sets/${id}/auto-tags/run`,
      });

      const { autoTags, newTags, suggestedAutoTags } = run.json();
      steps.step(
        TITLES[index] ?? "",
        `${line(autoTags)} | suggested ${line(suggestedAutoTags)} | new ${newTags.join(", ")}`
      );
    });
  } finally {
    await app.dispose();
  }

  expect(steps.text()).toMatchInlineSnapshot(`
    "
    Deep house on a boat  -> sound: Deep house (title) | suggested none | new 
    Deep house in a barn  -> sound: Deep house (title) | suggested none | new 
    Chris Stussy | Harbour  -> artist: Chris Stassy (title); sound: Tech house (artist) | suggested sound: Trance (proposed); sound: Deep house (artist); sound: Deep tech (artist); sound: Minimal house (artist) | new 
    Warehouse night  -> none | suggested sound: Drum and bass (proposed); sound: Eurobass (proposed); sound: Wave (proposed); vibe: Night drive (proposed) | new 
    Harbour: Old Pier  -> artist: Old Pier (title); series: Harbour (title) | suggested scene: London (proposed) | new Old Pier, Harbour
    "
  `);
});
