/**
 * PAL-3276 experiment: the shapes a page read takes and returns. Nothing under
 * `createApp` or `node.ts` imports this folder.
 */
import { CueSchema } from "@orbis/contracts/http-api";
import { Schema } from "effect";

/** Which machine's browser reads the page. Both share one public address. */
export const ReaderHostSchema = Schema.Literals(["vanta", "anvil"]);

export type ReaderHost = typeof ReaderHostSchema.Type;

export const PageKindSchema = Schema.Literals(["tracklist", "soundcloud"]);

export type PageKind = typeof PageKindSchema.Type;

export const PageJobSchema = Schema.Struct({
  kind: PageKindSchema,
  url: Schema.String,
});

export type PageJob = typeof PageJobSchema.Type;

/** The same cue shape Versos returns to Orbis for a tracklist. */
export const TracklistReadSchema = Schema.Struct({
  cues: Schema.Array(CueSchema),
  kind: Schema.Literal("tracklist"),
  title: Schema.NullOr(Schema.String),
});

/** Orbis has no SoundCloud page shape yet; this one is new for the experiment. */
export const SoundCloudReadSchema = Schema.Struct({
  comments: Schema.Array(
    Schema.Struct({
      atSeconds: Schema.NullOr(Schema.Finite),
      author: Schema.String,
      body: Schema.String,
    })
  ),
  description: Schema.NullOr(Schema.String),
  kind: Schema.Literal("soundcloud"),
  title: Schema.NullOr(Schema.String),
});

export const PageReadSchema = Schema.Union([
  TracklistReadSchema,
  SoundCloudReadSchema,
]);

export type PageRead = typeof PageReadSchema.Type;

/** What a job ends as. A challenge is never solved: it moves on, then stops. */
export const PageOutcomeSchema = Schema.Union([
  Schema.Struct({
    host: ReaderHostSchema,
    read: PageReadSchema,
    state: Schema.Literal("read"),
  }),
  Schema.Struct({
    host: ReaderHostSchema,
    state: Schema.Literal("handed-off"),
    to: ReaderHostSchema,
  }),
  Schema.Struct({
    host: ReaderHostSchema,
    state: Schema.Literal("needs-human"),
  }),
]);

export type PageOutcome = typeof PageOutcomeSchema.Type;
