// Property tests for the branded Set id (PAL-3073). The brand is compile-time only, so each
// property holds the wire format the Apple and web clients decode, and the request bounds the
// unbranded schemas had.
//
// Ways it could fail:
// - The brand changes the wire: a decoded id is not the same string, or encoding a Set writes
//   something other than the plain string its id came from.
// - A branded request id drops the 100-character cap that the plain one had.
// - The audio node's Set id drops its pattern check when it takes the brand.
// - A Playlist's, Collection's or Person's id is typed as a Set's, or a plain string passes as one.
import { expect, test } from "bun:test";

import { Schema } from "effect";
import * as fc from "fast-check";

import {
  PlaylistMembersPayload,
  QueueEntryPayload,
  SavedSetSchema,
  SetIdSchema,
} from "../src/http-api.js";
import type { SetId } from "../src/http-api.js";
import { NodeCommandSchema } from "../src/node.js";

const runs = { numRuns: 300, seed: 3073 } as const;

const decodeSetId = Schema.decodeUnknownSync(SetIdSchema);
const encodeSetId = Schema.encodeSync(SetIdSchema);
const decodeSavedSet = Schema.decodeUnknownSync(SavedSetSchema);
const encodeSavedSet = Schema.encodeSync(SavedSetSchema);
const decodeQueueEntry = Schema.decodeUnknownOption(QueueEntryPayload);
const decodeMembers = Schema.decodeUnknownOption(PlaylistMembersPayload);
const decodeNodeCommand = Schema.decodeUnknownOption(NodeCommandSchema);

const savedSet = (id: string) => ({
  artworkLargeUrl: null,
  artworkUrl: null,
  createdAt: "2026-12-04T00:00:00.000Z",
  creator: null,
  creatorId: null,
  downloadState: "none",
  durationSeconds: null,
  finishCount: 0,
  id,
  lastListenedAt: null,
  listenCount: 0,
  metadataState: "pending",
  playbackPositionSeconds: 0,
  playlistIds: [],
  releasedAt: null,
  retainedAudioBytes: null,
  retainedAudioFormat: null,
  source: "youtube",
  tags: [],
  title: "A Set",
  titleEditedByUser: false,
  tracklistState: "none",
  url: "https://example.test/watch",
});

test("a Set id decodes to the same string and encodes back unchanged", () => {
  fc.assert(
    fc.property(fc.string(), (raw) => {
      const id = decodeSetId(raw);
      expect<string>(id).toBe(raw);
      expect(encodeSetId(id)).toBe(raw);
    }),
    runs
  );
});

test("an encoded Set keeps its id as the plain string it came from", () => {
  fc.assert(
    fc.property(fc.string({ minLength: 1 }), (raw) => {
      const set = decodeSavedSet(savedSet(raw));
      const wire = structuredClone(encodeSavedSet(set));
      expect<unknown>(wire).toEqual(savedSet(raw));
    }),
    runs
  );
});

test("a request Set id keeps its 100-character cap", () => {
  fc.assert(
    fc.property(fc.string({ maxLength: 140 }), (raw) => {
      const fits = raw.length <= 100;
      expect(decodeQueueEntry({ placement: "end", setId: raw })._tag).toBe(
        fits ? "Some" : "None"
      );
      expect(decodeMembers({ setIds: [raw] })._tag).toBe(
        fits ? "Some" : "None"
      );
    }),
    runs
  );
});

test("the audio node's Set id keeps its pattern", () => {
  fc.assert(
    fc.property(fc.string({ maxLength: 40 }), (raw) => {
      const decoded = decodeNodeCommand({
        kind: "cancel",
        requestId: "r1",
        setId: raw,
      });

      expect(decoded._tag).toBe(
        /^[a-zA-Z0-9_-]+$/u.test(raw) ? "Some" : "None"
      );
    }),
    runs
  );
});

test("only a decoded or made Set id passes as one", () => {
  const made: SetId = SetIdSchema.make("set-1");
  // @ts-expect-error A plain string is not a Set id.
  const plain: SetId = "set-1";
  // A Set id still reads as a string wherever one is wanted.
  const text: string = made;
  expect([made, plain, text]).toEqual(["set-1", "set-1", "set-1"]);
});
