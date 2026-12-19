// Property test for the pasted Tracklist parser (PAL-4130): formatting Cues as lines, then
// parsing them, gives the same Cues back.
//
// Ways it could fail:
// - The parser rewrites an artist or a title, such as dropping a `feat.` credit or a dash.
// - The first ` - ` does not split the artist from the title, so a title with a dash moves.
// - A start time reads wrong at an hour boundary, or `m:ss` and `h:mm:ss` disagree.
// - Positions skip or reorder.
//
// The generator keeps to what the parser can tell apart: an artist and a title that are not
// empty, with no line break and no leading or trailing whitespace; an artist with no `-` and no
// `:`, so it neither holds the separator nor reads as a start time; and a start time under 100
// hours, the most the time pattern takes.
import { expect, test } from "bun:test";

import type { Cue } from "@orbis/contracts";
import * as fc from "fast-check";

import { parsePastedTracklist } from "./tracklist-paste.js";

const runs = { numRuns: 300, seed: 4130 } as const;

const two = (value: number) => String(value).padStart(2, "0");

const formatTime = (total: number) => {
  const hours = Math.floor(total / 3600);
  const minutes = Math.floor((total % 3600) / 60);

  return hours > 0
    ? `${hours}:${two(minutes)}:${two(total % 60)}`
    : `${minutes}:${two(total % 60)}`;
};

const formatTracklist = (cues: readonly Cue[]) =>
  cues
    .map(({ artist, startSeconds, title }) => {
      const track = `${artist} - ${title}`;

      return startSeconds === null
        ? track
        : `${formatTime(startSeconds)} ${track}`;
    })
    .join("\n");

/** Text with no line break and no whitespace at either end. */
const field = (characters: fc.Arbitrary<string>) =>
  fc
    .string({ maxLength: 24, minLength: 1, unit: characters })
    .map((value) => value.trim())
    .filter((value) => value !== "");

const letters = fc.constantFrom(
  ..."abcXYZ019 &.*'()éñ".split(""),
  "feat.",
  "x",
  "ID"
);

const cues = fc
  .array(
    fc.record({
      artist: field(letters),
      startSeconds: fc.option(fc.integer({ max: 359_999, min: 0 })),
      title: field(fc.oneof(letters, fc.constantFrom("-", " - ", ":"))),
    }),
    { maxLength: 30, minLength: 1 }
  )
  .map((rows) =>
    rows.map((row, position): Cue => ({
      ...row,
      appleMusicId: null,
      artworkUrl: null,
      position,
    }))
  );

test("PAL-4130: formatting Cues as pasted lines, then parsing them, gives the same Cues", () => {
  fc.assert(
    fc.property(cues, (generated) => {
      expect(parsePastedTracklist(formatTracklist(generated), null)).toEqual({
        cues: generated,
        kind: "parsed",
      });
    }),
    runs
  );
});
