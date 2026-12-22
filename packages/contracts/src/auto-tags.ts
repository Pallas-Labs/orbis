import { Schema } from "effect";

/** The facets a run or the Host fills. `tempo` is the one more facet, measured from the audio. */
export const NAMED_FACETS = [
  "artist",
  "series",
  "sound",
  "vibe",
  "scene",
  "kind",
] as const;

/** Every facet of an Automatic Tag, in the order a Set lists them (ADR 0025). */
export const AUTO_TAG_FACETS = [...NAMED_FACETS, "tempo"] as const;

/** The only values of the `kind` facet. Every other named facet is open. */
export const SET_KINDS = [
  "DJ set",
  "live act",
  "mix",
  "radio show",
  "album",
] as const;

/** What an artist or a series can say about each of its Sets. */
export const DESCRIPTIVE_FACETS = ["sound", "vibe", "scene"] as const;

export const AutoTagFacet = Schema.Literals(AUTO_TAG_FACETS);
export const NamedFacet = Schema.Literals(NAMED_FACETS);
export const DescriptiveFacet = Schema.Literals(DESCRIPTIVE_FACETS);

/**
 * Where a tag came from, as the service checked it: `title`, `channel` and `tracklist` hold its name,
 * `artist` is what Orbis keeps about a performer or a series, and `proposed` rests on
 * a run alone.
 * `playlists` is what the caller's own Playlists say, and only the caller sees it. `audio` is the
 * measured tempo, and `correction` the Host's word.
 */
export const AutoTagOrigin = Schema.Literals([
  "title",
  "channel",
  "tracklist",
  "artist",
  "proposed",
  "audio",
  "playlists",
  "correction",
]);

/**
 * `applied` had enough evidence, and `suggested` waits for a decision. `accepted` and `rejected` are
 * decisions, which no later run changes.
 */
export const AutoTagState = Schema.Literals([
  "applied",
  "suggested",
  "accepted",
  "rejected",
]);

/** The longest name of an Automatic Tag. */
export const MAX_AUTO_TAG_LENGTH = 60;

const MAX_ALIASES = 100;

const TagName = Schema.String.check(Schema.isMaxLength(MAX_AUTO_TAG_LENGTH));

/** A Set lists its tags by facet, the best fit first in each. */
export const AutoTagSchema = Schema.Struct({
  facet: AutoTagFacet,
  id: Schema.String,
  name: Schema.String,
  origin: AutoTagOrigin,
  state: AutoTagState,
});

/**
 * One tag of the caller's Library, with three counts. `setCount` counts the whole Library, so a
 * client can hide a tag with one Set. `currentCount` counts the Sets the request's filters leave: a
 * tag stands out there when `currentCount / currentSetCount` is far above
 * `setCount / librarySetCount`. `matchCount` counts the Sets the choices in the other facets leave,
 * which is how many this tag shows by itself.
 */
export const AutoTagCountSchema = Schema.Struct({
  aliases: Schema.Array(Schema.String),
  currentCount: Schema.Number,
  facet: AutoTagFacet,
  id: Schema.String,
  matchCount: Schema.Number,
  name: Schema.String,
  setCount: Schema.Number,
});

export const AutoTagListSchema = Schema.Struct({
  autoTags: Schema.Array(AutoTagCountSchema),
  /** The Sets the request's filters leave, which `currentCount` is out of. */
  currentSetCount: Schema.Number,
  /** The Sets in the caller's Library, which `setCount` is out of. */
  librarySetCount: Schema.Number,
});

/**
 * How a fact is known. `host` is the Host's word, which nothing changes; `researched` has two or
 * more independent sources; `unverified` has one, or only a model's word, and supports a suggestion.
 */
export const FactKnown = Schema.Literals(["host", "researched", "unverified"]);

/** `plays` ties an artist or a series to a tag, `spelled` to another name, `is-not` to a namesake. */
const FactRelation = Schema.Literals(["plays", "spelled", "is-not"]);

/** One thing Orbis knows about an artist or a series. `wrong` is one the Host refused, and kept. */
export const FactSchema = Schema.Struct({
  checkedAt: Schema.NullOr(Schema.String),
  known: FactKnown,
  name: Schema.String,
  relation: FactRelation,
  sources: Schema.Array(Schema.String),
  subject: Schema.Struct({
    facet: NamedFacet,
    id: Schema.String,
    name: Schema.String,
  }),
  value: Schema.String,
  wrong: Schema.Boolean,
});

/** Facts to check, those that affect the most Sets of the Library first. `total` counts them all. */
export const FactListSchema = Schema.Struct({
  facts: Schema.Array(
    Schema.Struct({ ...FactSchema.fields, setCount: Schema.Number })
  ),
  total: Schema.Number,
});

/**
 * The Host's word on one fact, known already or new. `wrong` keeps the fact as wrong, and `instead`
 * names the right one. `facet` is for a tag the Group does not have yet.
 *
 * `reach` says which of the subject's Sets get the right tag. `heard` applies it where a run named it
 * and suggests it on the rest; `all` applies it to every one. Left out, a fact that Orbis already had
 * is `heard`, and one the Host adds or names in `instead` is `all`. Only `plays` has a reach.
 */
export const FactCheckPayload = Schema.Struct({
  facet: Schema.optionalKey(DescriptiveFacet),
  instead: Schema.optionalKey(TagName),
  name: TagName,
  reach: Schema.optionalKey(Schema.Literals(["heard", "all"])),
  relation: FactRelation,
  verdict: Schema.Literals(["right", "wrong"]),
});

/** One tag as the Host edits it, with what Orbis knows when it is an artist or a series. */
export const AutoTagDetailSchema = Schema.Struct({
  aliases: Schema.Array(Schema.String),
  facet: NamedFacet,
  facts: Schema.Array(FactSchema),
  id: Schema.String,
  name: Schema.String,
  sources: Schema.Array(Schema.String),
});

/**
 * The whole definition of one tag. Each alias joins it, and brings its own aliases if it was a tag
 * already; an alias left out becomes its own tag again. The current name stays as an alias when
 * `name` changes.
 */
export const DefineAutoTagPayload = Schema.Struct({
  aliases: Schema.Array(TagName).check(Schema.isMaxLength(MAX_ALIASES)),
  facet: NamedFacet,
  name: TagName,
});

const Decision = Schema.Literals(["accepted", "rejected", "undecided"]);

/**
 * Decisions on a Set's tags. `id` names a tag the Set lists; `facet` and `name` add one it does not,
 * and an existing tag keeps its own facet. `undecided` takes a decision back.
 */
export const DecideAutoTagsPayload = Schema.Struct({
  decisions: Schema.Array(
    Schema.Union([
      Schema.Struct({
        id: Schema.String.check(Schema.isMaxLength(200)),
        state: Decision,
      }),
      Schema.Struct({ facet: NamedFacet, name: TagName, state: Decision }),
    ])
  ).check(Schema.isMinLength(1), Schema.isMaxLength(50)),
});

export const RunAutoTagsPayload = Schema.Struct({
  /** Asks again for a Set that already has its tags. Corrections stay. */
  again: Schema.optionalKey(Schema.Boolean),
  /** Answers with what a run would store, and stores nothing. */
  dryRun: Schema.optionalKey(Schema.Boolean),
});

const JobOutcome = Schema.Literals([
  "stored",
  "planned",
  "already-stored",
  "running",
  "not-ready",
  "not-configured",
  "failed",
]);

/** A run of one Set's tags and clean title, with the Set as it leaves them or, dry, would. */
export const AutoTagRunSchema = Schema.Struct({
  artistLine: Schema.NullOr(Schema.String),
  autoTags: Schema.Array(AutoTagSchema),
  cleanTitle: Schema.NullOr(Schema.String),
  /** The names the run added to the Group's tags. */
  newTags: Schema.Array(Schema.String),
  suggestedAutoTags: Schema.Array(AutoTagSchema),
  tags: JobOutcome,
  title: JobOutcome,
});

/**
 * One of the caller's own Playlists the Set would fit, the best first. A suggestion only: nothing
 * is added. `score` runs from 0 to 1, and `similarSetIds` are the members that earned it.
 */
export const PlaylistSuggestionsSchema = Schema.Struct({
  suggestions: Schema.Array(
    Schema.Struct({
      playlistId: Schema.String,
      playlistName: Schema.String,
      score: Schema.Number,
      similarSetIds: Schema.Array(Schema.String),
    })
  ),
});

export type AutoTag = typeof AutoTagSchema.Type;

export type AutoTagCount = typeof AutoTagCountSchema.Type;

export type AutoTagDetail = typeof AutoTagDetailSchema.Type;

export type Fact = typeof FactSchema.Type;

export type FactCheck = typeof FactCheckPayload.Type;

export type FactList = typeof FactListSchema.Type;

export type AutoTagList = typeof AutoTagListSchema.Type;

export type AutoTagRun = typeof AutoTagRunSchema.Type;
