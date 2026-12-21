import { expect, test } from "bun:test";

import type { AutoTag } from "@orbis/contracts";
import {
  array,
  assert,
  constantFrom,
  integer,
  option,
  property,
  record,
  string,
  uniqueArray,
} from "fast-check";

import { APPLY_SCORE, makeWeigher, originOf } from "./auto-tag-evidence.js";
import type { Candidate } from "./auto-tag-evidence.js";
import {
  acceptTags,
  countAutoTags,
  filterByAutoTags,
  holdsName,
  nameId,
  nameKey,
} from "./auto-tag-rules.js";

const facet = constantFrom(
  "artist",
  "series",
  "sound",
  "vibe",
  "scene",
  "kind"
);

const tagOf = (kind: AutoTag["facet"], index: number): AutoTag => ({
  facet: kind,
  id: `${kind}${index}`,
  name: `${kind}${index}`,
  origin: "proposed",
  state: "applied",
});

const tag = record({
  index: integer({ max: 2, min: 0 }),
  kind: constantFrom("sound", "scene", "artist"),
}).map(({ index, kind }) => tagOf(kind, index));

const taggedSet = record(
  {
    autoTags: uniqueArray(tag, { maxLength: 5, selector: ({ id }) => id }),
    bpm: integer({ max: 180, min: 60 }),
  },
  { requiredKeys: ["autoTags"] }
);

const selection = record({
  minBpm: option(integer({ max: 180, min: 60 }), { nil: undefined }),
  tags: array(tag, { maxLength: 4 }),
});

test("a filter keeps a Set exactly when each chosen facet has one of its choices", () => {
  assert(
    property(array(taggedSet, { maxLength: 8 }), selection, (sets, chosen) => {
      const kept = filterByAutoTags(sets, chosen);

      const expected = sets.filter(({ autoTags, bpm }) => {
        const facets = new Set(chosen.tags.map((item) => item.facet));

        return (
          (chosen.minBpm === undefined ||
            (bpm !== undefined && bpm >= chosen.minBpm)) &&
          [...facets].every((name) =>
            autoTags.some(
              ({ facet: of, id }) =>
                of === name && chosen.tags.some((item) => item.id === id)
            )
          )
        );
      });

      expect(kept).toEqual(expected);
    })
  );
});

test("a tag's counts are the lists a client would get", () => {
  assert(
    property(array(taggedSet, { maxLength: 8 }), selection, (sets, chosen) => {
      const { autoTags, currentSetCount } = countAutoTags(sets, sets, chosen);
      const current = filterByAutoTags(sets, chosen);
      expect(currentSetCount).toBe(current.length);

      for (const counted of autoTags) {
        const { currentCount, id, matchCount, setCount } = counted;

        const others = chosen.tags.filter(
          (other) => other.facet !== counted.facet
        );

        const carrying = (list: typeof sets) =>
          list.filter((set) => set.autoTags.some((item) => item.id === id))
            .length;

        expect(setCount).toBe(carrying(sets));
        expect(currentCount).toBe(carrying(current));
        expect(matchCount).toBe(
          filterByAutoTags(sets, { ...chosen, tags: [...others, counted] })
            .length
        );
      }
    })
  );
});

test("an accepted answer has clean names, one of each, and at most twelve in a facet", () => {
  assert(
    property(
      array(record({ facet, name: string({ unit: "grapheme" }) }), {
        maxLength: 60,
      }),
      (tags) => {
        const accepted = acceptTags(tags);
        const ids = accepted.map((item) => nameId(item.facet, item.name));
        expect(new Set(ids).size).toBe(ids.length);

        for (const item of accepted) {
          expect(item.name).toMatch(/^\S(?:.{0,58}\S)?$/u);
          expect(nameKey(item.name)).not.toBe("");
          expect(
            accepted.filter((other) => other.facet === item.facet).length
          ).toBeLessThanOrEqual(12);
        }

        expect(acceptTags(accepted)).toEqual(accepted);
      }
    )
  );
});

test("a name counts as found only as whole words, in any spelling", () => {
  expect(holdsName("Hard-Groove night", ["hardgroove"])).toBe(true);
  expect(holdsName("HARDGROOVE", ["Hard Groove"])).toBe(true);
  expect(holdsName("Drum & Bass", ["drum and bass"])).toBe(true);
  expect(holdsName("𝗜𝗠𝗠𝗜𝗡𝗘𝗡𝗧 mix", ["Imminent"])).toBe(true);
  expect(holdsName("Warehouse set", ["House"])).toBe(false);
  expect(holdsName("Trance", ["Trap"])).toBe(false);
  expect(holdsName(null, ["House"])).toBe(false);
});

test("a played artist in the Tracklist is not the Set's own", () => {
  const text = { channel: "Uploads", title: "Friday", tracklist: "Ada - Dub" };
  expect(originOf("artist", ["Ada"], text, false)).toBe("proposed");
  expect(originOf("sound", ["Dub"], text, false)).toBe("tracklist");
});

const candidate = (values: Partial<Candidate>): Candidate => ({
  anchored: false,
  confident: false,
  facet: "sound",
  id: "house",
  origin: "proposed",
  place: false,
  proposed: true,
  tempo: null,
  uploader: false,
  ...values,
});

const applies = (
  values: Partial<Candidate>,
  bpm: number | null = null,
  carriers = 0,
  anchored = true
) => {
  const set = { bpm, id: "set", tags: [candidate(values)] };

  const others = Array.from({ length: carriers }, (_, index) => ({
    bpm: null,
    id: String(index),
    tags: [candidate({ anchored })],
  }));

  return makeWeigher([set, ...others])(set, candidate(values)) >= APPLY_SCORE;
};

test("what applies a tag, and what only suggests it", () => {
  // The Set's own text is enough, and a model's word alone is not.
  expect(applies({ origin: "title" })).toBe(true);
  expect(applies({ origin: "proposed" })).toBe(false);
  expect(applies({ origin: "tracklist" })).toBe(false);
  expect(applies({ origin: "tracklist" }, null, 2)).toBe(true);
  // Sets that a model alone gave the tag are no evidence, however many they are.
  expect(applies({ origin: "tracklist" }, null, 50, false)).toBe(false);
  // A place is about an artist or an event, so other Sets say nothing for it.
  expect(applies({ origin: "tracklist", place: true }, null, 50)).toBe(false);
  expect(applies({ origin: "title", place: true })).toBe(true);
  // Whoever uploaded a Set is not a series until somebody says so.
  expect(applies({ origin: "channel", uploader: true })).toBe(false);
  // A confident artist fact needs the run, or other Sets, to agree.
  expect(applies({ confident: true })).toBe(true);
  expect(applies({ confident: true, proposed: false })).toBe(false);
  expect(applies({ confident: true, proposed: false }, null, 2)).toBe(true);
  // Tempo speaks against a sound, never for it, and half and double time are the same.
  expect(applies({ confident: true, tempo: [115, 130] }, 150)).toBe(false);
  expect(applies({ confident: true, tempo: [160, 180] }, 85)).toBe(true);
  expect(applies({ tempo: [115, 130] }, 124)).toBe(false);
});
