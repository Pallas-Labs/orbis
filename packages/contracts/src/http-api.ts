import { Schema } from "effect";
import {
  HttpApi,
  HttpApiEndpoint,
  HttpApiGroup,
  HttpApiMiddleware,
  HttpApiSchema,
  HttpApiSecurity,
} from "effect/http-api";

import { AppMetricsBatch } from "./app-metrics.js";
import {
  AutoTagDetailSchema,
  AutoTagListSchema,
  AutoTagRunSchema,
  AutoTagSchema,
  DecideAutoTagsPayload,
  DefineAutoTagPayload,
  FactCheckPayload,
  FactKnown,
  FactListSchema,
  PlaylistSuggestionsSchema,
  RunAutoTagsPayload,
} from "./auto-tags.js";
import {
  PlaybackDiagnosticsBatch,
  PlaybackDiagnosticsReceipt,
} from "./playback-diagnostics.js";
import { SetAnalysisSchema } from "./set-analysis.js";
import type { SetCaller } from "./set-caller.js";

export type { AppMetricsPayload } from "./app-metrics.js";

export {
  APP_METRICS_MAX_BYTES,
  AppMetricsBatch,
  decodeAppMetricsBatch,
} from "./app-metrics.js";

export {
  AUTO_TAG_FACETS,
  AutoTagSchema,
  DecideAutoTagsPayload,
  DefineAutoTagPayload,
  DescriptiveFacet,
  MAX_AUTO_TAG_LENGTH,
  NamedFacet,
  PlaylistSuggestionsSchema,
  RunAutoTagsPayload,
  SET_KINDS,
} from "./auto-tags.js";

export type { SetAnalysis } from "./set-analysis.js";

export { SetAnalysisSchema, SetSectionSchema } from "./set-analysis.js";

export type {
  PlaybackDiagnosticsPayload,
  PlaybackLoss,
} from "./playback-diagnostics.js";

export {
  decodePlaybackDiagnosticsBatch,
  PlaybackDiagnosticsBatch,
  PlaybackDiagnosticsReceipt,
  playbackLosses,
} from "./playback-diagnostics.js";

export { SetCaller } from "./set-caller.js";

const ErrorBody = Schema.Struct({ message: Schema.String });
const Unauthorized = ErrorBody.pipe(HttpApiSchema.status(401));
const Forbidden = ErrorBody.pipe(HttpApiSchema.status(403));

export class SetAccess extends HttpApiMiddleware.Service<
  SetAccess,
  { provides: SetCaller }
>()("Orbis/SetAccess", {
  error: [Unauthorized, Forbidden],
  security: { bearer: HttpApiSecurity.bearer },
}) {}

/**
 * A Set's id. The brand is compile-time only: on the wire it stays a plain string, so the Apple
 * and web clients decode it unchanged, but server code cannot pass a Playlist's or a Person's id
 * where a Set's belongs.
 */
export const SetIdSchema = Schema.String.pipe(Schema.brand("SetId"));

export type SetId = typeof SetIdSchema.Type;

/** A Set's id in a request body, where the service caps its length. */
const RequestSetId = Schema.String.check(Schema.isMaxLength(100)).pipe(
  Schema.brand("SetId")
);

export const SavedSetSchema = Schema.Struct({
  /** The performers, joined as the source joins them. Present when `cleanTitle` is. */
  artistLine: Schema.optionalKey(Schema.NullOr(Schema.String)),
  artworkLargeUrl: Schema.NullOr(Schema.String),
  artworkUrl: Schema.NullOr(Schema.String),
  /** The applied and accepted Automatic Tags (ADR 0025). Absent from a service that predates them. */
  autoTags: Schema.optionalKey(Schema.Array(AutoTagSchema)),
  /** The measured median tempo. Absent until the node has measured one. */
  bpm: Schema.optionalKey(Schema.Number),
  /**
   * The series, event, mix, number and year, to show in place of `title`. Absent until a run finds
   * them, when they do not tell the Set from another one, and when this Person gave the Set their
   * own title, which always wins.
   */
  cleanTitle: Schema.optionalKey(Schema.String),
  createdAt: Schema.String,
  creator: Schema.NullOr(Schema.String),
  creatorId: Schema.NullOr(Schema.String),
  downloadState: Schema.Literals([
    "none",
    "queued",
    "downloading",
    "ready",
    "failed",
    "canceled",
  ]),
  durationSeconds: Schema.NullOr(Schema.Number),
  finishCount: Schema.Number,
  id: SetIdSchema,
  lastListenedAt: Schema.NullOr(Schema.String),
  /**
   * The few suggested Automatic Tags a Set's page asks this reader about, the strongest first: all
   * for the Host, and only those their own Playlists gave for anyone else. Empty when there are
   * none, and absent from a service that predates them.
   */
  leadSuggestions: Schema.optionalKey(Schema.Array(AutoTagSchema)),
  listenCount: Schema.Number,
  metadataState: Schema.Literals(["pending", "enriched", "failed"]),
  /**
   * When `playbackPositionSeconds` was heard, by the service's clock, in Unix milliseconds. Absent
   * with no place saved, on a place saved before the service kept the time, and from a service that
   * predates it.
   */
  playbackPositionSavedAt: Schema.optionalKey(Schema.Int),
  playbackPositionSeconds: Schema.Number,
  playlistIds: Schema.Array(Schema.String).pipe(Schema.mutable),
  releasedAt: Schema.NullOr(Schema.String),
  retainedAudioBytes: Schema.NullOr(Schema.Number),
  retainedAudioFormat: Schema.NullOr(Schema.String),
  source: Schema.Literals(["youtube", "soundcloud", "apple-music"]),
  tags: Schema.Array(Schema.String).pipe(Schema.mutable),
  title: Schema.String,
  titleEditedByUser: Schema.Boolean,
  tracklistState: Schema.Literals(["pending", "ready", "none", "failed"]),
  url: Schema.String,
});

export const CueSchema = Schema.Struct({
  appleMusicId: Schema.NullOr(Schema.String),
  artist: Schema.String,
  artworkUrl: Schema.NullOr(Schema.String),
  position: Schema.Number,
  startSeconds: Schema.NullOr(Schema.Number),
  title: Schema.String,
});

export const TracklistSchema = Schema.Struct({
  cues: Schema.Array(CueSchema),
  state: SavedSetSchema.fields.tracklistState,
});

/** One Set as the caller sees it, with its tempo and loudness: `analysis` is null until the node has measured it. */
export const SetPageSchema = Schema.Struct({
  ...SavedSetSchema.fields,
  analysis: Schema.NullOr(SetAnalysisSchema),
  rejectedAutoTags: Schema.optionalKey(Schema.Array(AutoTagSchema)),
  /** Tags without enough evidence to apply, for the Host to accept or reject. */
  suggestedAutoTags: Schema.optionalKey(Schema.Array(AutoTagSchema)),
});

/** A song on a found album, starting where the lengths before it add up to, as its Cue will. */
export const AppleMusicSongSchema = Schema.Struct({
  artist: Schema.String,
  startSeconds: CueSchema.fields.startSeconds,
  title: Schema.String,
});

/** An album an Apple Music search found, ready to save by its Source Link (ADR 0021). */
export const AppleMusicAlbumSchema = Schema.Struct({
  artworkUrl: Schema.NullOr(Schema.String),
  creator: Schema.NullOr(Schema.String),
  djMix: Schema.Boolean,
  durationSeconds: Schema.NullOr(Schema.Number),
  /** Apple's catalog id for the album. */
  id: Schema.String,
  inLibrary: Schema.Boolean,
  recordLabel: Schema.NullOr(Schema.String),
  releasedAt: Schema.NullOr(Schema.String),
  /** The known mix series a DJ mix belongs to; null for other albums. */
  series: Schema.NullOr(Schema.String),
  songCount: Schema.Number,
  songs: Schema.Array(AppleMusicSongSchema),
  title: Schema.String,
  url: Schema.String,
});

/** A mix series, DJ, or label among the found DJ mixes. */
export const AppleMusicGroupSchema = Schema.Struct({
  albumCount: Schema.Number,
  /** The Artwork of the group's first mix in Apple's order. */
  artworkUrl: Schema.NullOr(Schema.String),
  name: Schema.String,
});

export const AppleMusicGroupKind = Schema.Literals(["series", "dj", "label"]);

/**
 * DJ mixes first, then other albums, each in Apple's order. A search narrowed to one group answers
 * only that group's DJ mixes, newest first. `groups` and `top` always describe the whole search:
 * each group list is built from the DJ mixes, largest first, and `top` names the group whose name
 * is the words, if any.
 */
export const AppleMusicSearchSchema = Schema.Struct({
  albums: Schema.Array(AppleMusicAlbumSchema),
  groups: Schema.Struct({
    djs: Schema.Array(AppleMusicGroupSchema),
    labels: Schema.Array(AppleMusicGroupSchema),
    series: Schema.Array(AppleMusicGroupSchema),
  }),
  top: Schema.NullOr(
    Schema.Struct({ kind: AppleMusicGroupKind, name: Schema.String })
  ),
});

/**
 * What anyone holding an Orbis Link sees: the Set's shared facts only (ADR 0023).
 * `title` is the provider title, `artworkUrl` the largest Artwork, `url` the Source Link.
 */
export const SharedSetSchema = Schema.Struct({
  artworkUrl: Schema.NullOr(Schema.String),
  creator: Schema.NullOr(Schema.String),
  id: SetIdSchema,
  source: SavedSetSchema.fields.source,
  title: Schema.String,
  url: Schema.String,
});

export const LibraryResponseSchema = Schema.Struct({
  sets: Schema.Array(SavedSetSchema).pipe(Schema.mutable),
});

export const HealthResponseSchema = Schema.Struct({
  /** The git commit the server was built from, or `unknown`. */
  commit: Schema.NonEmptyString,
  status: Schema.Literal("ok"),
  /** The server package's version. */
  version: Schema.NonEmptyString,
});

export const LibraryFiltersSchema = Schema.Struct({
  autoTags: Schema.optionalKey(Schema.Array(Schema.String)),
  creatorId: Schema.optionalKey(Schema.String),
  maxBpm: Schema.optionalKey(Schema.Number),
  minBpm: Schema.optionalKey(Schema.Number),
  playlistId: Schema.optionalKey(Schema.String),
  q: Schema.optionalKey(Schema.String),
  source: Schema.optionalKey(
    Schema.Literals(["youtube", "soundcloud", "apple-music"])
  ),
  tags: Schema.optionalKey(Schema.Array(Schema.String).pipe(Schema.mutable)),
});

const SetIdParams = { id: SetIdSchema };

/** The id of a Playlist, Collection, Person, key or device in a path. */
const IdParams = { id: Schema.String };
const BadRequest = ErrorBody.pipe(HttpApiSchema.status(400));
const NotFound = ErrorBody.pipe(HttpApiSchema.status(404));
const Conflict = ErrorBody.pipe(HttpApiSchema.status(409));
const RangeNotSatisfiable = Schema.Void.pipe(HttpApiSchema.status(416));
const PayloadTooLarge = ErrorBody.pipe(HttpApiSchema.status(413));
const InternalError = ErrorBody.pipe(HttpApiSchema.status(500));
const TooManyRequests = ErrorBody.pipe(HttpApiSchema.status(429));
const ServiceUnavailable = ErrorBody.pipe(HttpApiSchema.status(503));
const SearchValue = Schema.Union([Schema.String, Schema.Array(Schema.String)]);

const Bpm = Schema.NumberFromString.check(
  Schema.isBetween({ maximum: 1000, minimum: 0 })
);

/**
 * The filters of a list of Sets. A Set matches the Automatic Tags when each facet named has one of its chosen tags, so two
 * sounds widen the answer and a sound with a series narrows it. An alias finds its tag. The tempo
 * bounds include their ends, and a Set with no measured tempo is outside every range.
 */
const SetListQuery = {
  autoTag: Schema.optionalKey(
    Schema.Array(Schema.String.check(Schema.isMaxLength(200))).check(
      Schema.isMaxLength(50)
    )
  ),
  creatorId: Schema.optionalKey(SearchValue),
  maxBpm: Schema.optionalKey(Bpm),
  minBpm: Schema.optionalKey(Bpm),
  playlistId: Schema.optionalKey(SearchValue),
  q: Schema.optionalKey(SearchValue),
  source: Schema.optionalKey(SearchValue),
  tag: Schema.optionalKey(Schema.Array(Schema.String)),
};

const Tags = Schema.Array(Schema.String.check(Schema.isMaxLength(40))).check(
  Schema.isMaxLength(20)
);

const Title = Schema.String.check(Schema.isMaxLength(200));

export const SaveSetPayload = Schema.Struct({
  tags: Schema.optionalKey(Tags),
  title: Schema.optionalKey(Title),
  url: Schema.String.check(Schema.isMaxLength(2048)),
});

export const UpdateTitlePayload = Schema.Struct({ title: Title });

/**
 * A Tracklist the Host pastes for a Set, one Cue per line: an optional `m:ss` or `h:mm:ss` start,
 * then `Artist - Title`. The service parses it, so every client reads the text the same way.
 */
export const PasteTracklistPayload = Schema.Struct({
  text: Schema.String.check(Schema.isMaxLength(100_000)),
});

export const AudioStateSchema = Schema.Struct({
  bytesReceived: Schema.Number,
  bytesTotal: Schema.NullOr(Schema.Number),
  format: Schema.NullOr(Schema.String),
  state: Schema.Literals([
    "none",
    "queued",
    "downloading",
    "ready",
    "failed",
    "canceled",
  ]),
});

export const MAX_SETS_PER_PLAYLIST = 500;
export const MAX_PLAYLISTS_PER_SET = 100;

export const PlaylistSchema = Schema.Struct({
  createdAt: Schema.String,
  id: Schema.String,
  name: Schema.String,
  setCount: Schema.Number,
});

export const FriendPlaylistSchema = Schema.Struct({
  ...PlaylistSchema.fields,
  sets: Schema.Array(SavedSetSchema),
});

export const ListenSchema = Schema.Struct({
  finishedAt: Schema.NullOr(Schema.String),
  set: SavedSetSchema,
  startedAt: Schema.String,
});

/** The most Listens one answer of `GET /people/:id/listens` holds, and its default. */
export const MAX_FRIEND_LISTENS = 200;

/** A page of a friend's Listen History; `nextCursor` reads the older page, and is `null` at the end. */
export const FriendListensSchema = Schema.Struct({
  listens: Schema.Array(ListenSchema),
  nextCursor: Schema.NullOr(Schema.String),
});

const ListensCursor = Schema.String.check(Schema.isMaxLength(200));

const ListensLimit = Schema.NumberFromString.check(
  Schema.isInt(),
  Schema.isBetween({ maximum: MAX_FRIEND_LISTENS, minimum: 1 })
);

const PlaylistName = Schema.String.check(Schema.isMaxLength(100));
const MembershipId = Schema.String.check(Schema.isMaxLength(100));
export const PlaylistNamePayload = Schema.Struct({ name: PlaylistName });

export const PlaylistMembersPayload = Schema.Struct({
  setIds: Schema.Array(RequestSetId).check(
    Schema.isMaxLength(MAX_SETS_PER_PLAYLIST)
  ),
});

export const CollaborationPayload = Schema.Struct({
  collaborative: Schema.Boolean,
});

export const PlaylistEditorsPayload = Schema.Struct({
  editorIds: Schema.Array(MembershipId),
});

export const CollaborationSchema = Schema.Struct({
  collaborative: Schema.Boolean,
  editorIds: Schema.Array(Schema.String),
});

export const SetPlaylistsPayload = Schema.Struct({
  playlistIds: Schema.Array(MembershipId).check(
    Schema.isMaxLength(MAX_PLAYLISTS_PER_SET)
  ),
});

export const ListeningQueueSchema = Schema.Struct({
  activeSetId: Schema.NullOr(SetIdSchema),
  entries: Schema.Array(SavedSetSchema).pipe(Schema.mutable),
});

const QueueResponse = Schema.Struct({ queue: ListeningQueueSchema });
const RequestId = Schema.String.check(Schema.isMaxLength(100));
export const QueueSetPayload = Schema.Struct({ setId: RequestSetId });

/**
 * Which of one device's plays this is. `run` is an id the app makes at each launch, and `number`
 * counts the plays of that launch. The service leaves the queue as it is for a play with a lower
 * number than the newest it took from the same key and run: a newer play replaced it, and it only
 * arrived late. A new run starts again at any number. A play without it is always taken.
 */
export const PlayTurnSchema = Schema.Struct({
  number: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)),
  run: Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(64)),
});

const playTurn = { play: Schema.optionalKey(PlayTurnSchema) };

export const PlaySetPayload = Schema.Struct({
  ...playTurn,
  setId: RequestSetId,
});

export const QueueEntryPayload = Schema.Struct({
  placement: Schema.Literals(["next", "end"]),
  setId: RequestSetId,
});

/**
 * `shuffled` puts the playable members in a random order; without it they keep Playlist order.
 */
export const QueuePlaylistPayload = Schema.Struct({
  ...playTurn,
  order: Schema.optionalKey(Schema.Literals(["playlist", "shuffled"])),
  playlistId: RequestId,
});

/** The ranges Heavy Rotation covers: the last 30 days, 3 months, or year, today included. */
export const ListeningRangeSchema = Schema.Literals([
  "month",
  "quarter",
  "year",
]);

export const QueueHeavyRotationPayload = Schema.Struct({
  ...playTurn,
  order: Schema.optionalKey(Schema.Literals(["ranked", "shuffled"])),
  range: ListeningRangeSchema,
});

/**
 * A Collection: a saved filter over one Person's Listening Time, ranked as Heavy Rotation is.
 * A null filter admits every Set. `creator` is the name the creator filter was saved with.
 */
export const CollectionSchema = Schema.Struct({
  createdAt: Schema.String,
  creator: Schema.NullOr(Schema.String),
  creatorId: Schema.NullOr(Schema.String),
  id: Schema.String,
  minimumMinutes: Schema.Int,
  name: Schema.String,
  range: ListeningRangeSchema,
  source: Schema.NullOr(SavedSetSchema.fields.source),
  tag: Schema.NullOr(Schema.String),
  updatedAt: Schema.String,
});

export const CollectionPayload = Schema.Struct({
  creatorId: Schema.NullOr(Schema.String.check(Schema.isMaxLength(200))),
  minimumMinutes: Schema.Int.check(
    Schema.isGreaterThanOrEqualTo(0),
    Schema.isLessThanOrEqualTo(6000)
  ),
  name: Schema.String.check(Schema.isMaxLength(60)),
  range: ListeningRangeSchema,
  source: Schema.NullOr(SavedSetSchema.fields.source),
  tag: Schema.NullOr(Schema.String.check(Schema.isMaxLength(100))),
});

export const QueueCollectionPayload = Schema.Struct({
  ...playTurn,
  collectionId: RequestId,
  order: Schema.optionalKey(Schema.Literals(["ranked", "shuffled"])),
});

/** The Sets a list shows, in its order, for a client to play them all. */
export const QueueSetsPayload = Schema.Struct({
  ...playTurn,
  order: Schema.optionalKey(Schema.Literals(["listed", "shuffled"])),
  setIds: Schema.Array(RequestSetId).check(
    Schema.isMinLength(1),
    Schema.isMaxLength(MAX_SETS_PER_PLAYLIST)
  ),
});

export const PositionPayload = Schema.Struct({
  /**
   * When the place was heard, by the service's clock, in Unix milliseconds: a client that holds a
   * place works it out from the service's answers, never from a clock a person can set. The
   * service saves nothing when it holds a place heard later, and its answer carries that one. A
   * time ahead of the service's clock, or none, means now.
   */
  savedAt: Schema.optionalKey(
    Schema.Int.check(Schema.isGreaterThanOrEqualTo(0))
  ),
  seconds: Schema.Number.check(
    Schema.isGreaterThanOrEqualTo(0),
    Schema.isLessThanOrEqualTo(604_800)
  ),
  /**
   * The client's IANA time zone, such as `America/Los_Angeles`. The service keeps the last one
   * a Person's client sent and draws the day of their Listening Time in it; with none, the UTC day.
   */
  timeZone: Schema.optionalKey(Schema.String.check(Schema.isMaxLength(64))),
});

export const TagsPayload = Schema.Struct({ tags: Tags });

export const PresenceSchema = Schema.Struct({
  personId: Schema.String,
  set: SavedSetSchema,
  username: Schema.String,
});

export const ChangeTopicSchema = Schema.Literals([
  "library",
  "playlist",
  "listen-history",
  "set",
]);

export type ChangeTopic = typeof ChangeTopicSchema.Type;

const Count = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));

/**
 * Where a playlist import stands. `processed` counts the playlist's entries read so far, out of
 * `total` when YouTube reported it. When it is done, `unavailable` counts tracks YouTube no longer
 * serves and `overLimit` tracks past the Playlist maximum; neither was saved. `downloading` and
 * `waiting` count the added Sets Auto Download queued and the ones a full download queue left.
 */
export const PlaylistImportStateSchema = Schema.Union([
  Schema.Struct({
    kind: Schema.Literal("running"),
    processed: Count,
    total: Schema.NullOr(Count),
  }),
  Schema.Struct({
    added: Count,
    downloading: Count,
    kind: Schema.Literal("done"),
    overLimit: Count,
    unavailable: Count,
    waiting: Count,
  }),
  Schema.Struct({ kind: Schema.Literal("failed"), message: Schema.String }),
]);

/** A YouTube or YouTube Music playlist being read into a new Playlist in the background. */
export const PlaylistImportSchema = Schema.Struct({
  id: Schema.String,
  playlist: PlaylistSchema,
  state: PlaylistImportStateSchema,
});

export const QueueEventSchema = Schema.Union([
  Schema.Struct({ kind: Schema.Literal("queue"), queue: ListeningQueueSchema }),
  Schema.Struct({
    kind: Schema.Literal("presence"),
    presence: Schema.Array(PresenceSchema),
  }),
  Schema.Struct({ kind: Schema.Literal("heartbeat") }),
  // Sent only to `/events?changes=1`: older decoders reject an unknown kind (ADR 0019).
  Schema.Struct({ kind: Schema.Literal("changed"), topic: ChangeTopicSchema }),
  // Sent only to `/events?changes=1`, and only to the importing Person's own streams.
  Schema.Struct({
    kind: Schema.Literal("playlistImport"),
    playlistImport: PlaylistImportSchema,
  }),
]);

const PresenceId = Schema.String.check(
  Schema.isMinLength(1),
  Schema.isMaxLength(100),
  Schema.isPattern(/^[A-Za-z0-9._:-]+$/u)
);

const Counter = Schema.Int.check(
  Schema.isGreaterThanOrEqualTo(0),
  Schema.isLessThanOrEqualTo(Number.MAX_SAFE_INTEGER)
);

const ActionFields = {
  actionId: PresenceId,
  actionNumber: Counter,
  sessionId: PresenceId,
};

const OwnedActionFields = { ...ActionFields, ownerGeneration: Counter };

export const PresenceActionPayload = Schema.Union([
  Schema.Struct({
    ...ActionFields,
    kind: Schema.Literal("play"),
    setId: RequestSetId,
  }),
  Schema.Struct({ ...OwnedActionFields, kind: Schema.Literal("pause") }),
  Schema.Struct({ ...OwnedActionFields, kind: Schema.Literal("stop") }),
  Schema.Struct({ ...OwnedActionFields, kind: Schema.Literal("renew") }),
]);

const SessionFields = {
  actionNumber: Counter,
  ownerGeneration: Counter,
  sessionId: Schema.String,
  setId: SetIdSchema,
};

export const PresenceSessionSchema = Schema.Union([
  Schema.Struct({
    ...SessionFields,
    leaseExpiresAt: Schema.String,
    state: Schema.Literal("playing"),
  }),
  Schema.Struct({
    ...SessionFields,
    state: Schema.Literals(["paused", "stopped", "superseded"]),
  }),
]);

export const PresenceActionResultSchema = Schema.Struct({
  outcome: Schema.Literals(["accepted", "duplicate"]),
  session: PresenceSessionSchema,
});

/** A refused action that changed nothing. `stale` covers a wrong generation or an old action number. */
export const PresenceConflictSchema = Schema.Struct({
  message: Schema.String,
  reason: Schema.Literals([
    "stale",
    "queue-changed",
    "action-reused",
    "session-set",
    "session-limit",
  ]),
}).pipe(HttpApiSchema.status(409));

export const MeSchema = Schema.Struct({
  autoDownload: Schema.Boolean,
  host: Schema.Boolean,
  id: Schema.String,
  social: Schema.Boolean,
  username: Schema.String,
});

export const UpdateMePayload = Schema.Struct({
  autoDownload: Schema.optionalKey(Schema.Boolean),
  social: Schema.optionalKey(Schema.Boolean),
  username: Schema.optionalKey(Schema.String.check(Schema.isMaxLength(40))),
});

export const SocialFiltersPayload = Schema.Struct({
  appear: Schema.optionalKey(Schema.Boolean),
  see: Schema.optionalKey(Schema.Boolean),
});

const SocialFilters = Schema.Struct({
  appear: Schema.Boolean,
  see: Schema.Boolean,
});

const VisiblePerson = Schema.Struct({
  id: Schema.String,
  username: Schema.String,
});

/** A Collaborative Playlist the caller may edit, with the Person who created it. */
export const SharedPlaylistSchema = Schema.Struct({
  ...PlaylistSchema.fields,
  creator: VisiblePerson,
});

/**
 * One Playlist as its creator or an editor sees it (ADR 0010). `role` says which
 * controls apply: only the creator renames, deletes, or manages editors.
 */
export const PlaylistDetailSchema = Schema.Struct({
  ...SharedPlaylistSchema.fields,
  role: Schema.Literals(["creator", "editor"]),
  sets: Schema.Array(SavedSetSchema),
});

/**
 * A Person the caller would see if their own See filter allowed it, with the
 * caller's See and Appear filters for them (ADR 0009).
 */
export const PersonFiltersSchema = Schema.Struct({
  ...VisiblePerson.fields,
  ...SocialFilters.fields,
});

export const SaveSetResultSchema = Schema.Struct({
  ...SavedSetSchema.fields,
  autoDownloadResult: Schema.Literals([
    "queued",
    "disabled",
    "ready",
    "inProgress",
    "queueFull",
    "unavailable",
  ]),
});

export const ImportPlaylistPayload = Schema.Struct({
  url: Schema.String.check(Schema.isMaxLength(2048)),
});

export const AdminPersonPayload = Schema.Struct({
  username: Schema.String.check(Schema.isMaxLength(40)),
});

export const AdminKeyPayload = Schema.Struct({
  label: Schema.String.check(Schema.isMaxLength(100)),
  /** Makes a key the service refuses for every request but a read. */
  readOnly: Schema.optionalKey(Schema.Boolean),
});

const AdminPerson = Schema.Struct({
  id: Schema.String,
  username: Schema.String,
});

const AdminKey = Schema.Struct({
  addedAt: Schema.String,
  id: Schema.String,
  label: Schema.String,
  lastUsedAt: Schema.NullOr(Schema.String),
  personId: Schema.String,
  readOnly: Schema.optionalKey(Schema.Boolean),
  scope: Schema.Literals(["daily", "node"]),
});

export const DeviceSchema = Schema.Struct({
  addedAt: Schema.String,
  current: Schema.Boolean,
  id: Schema.String,
  label: Schema.String,
  lastUsedAt: Schema.NullOr(Schema.String),
});

/** A Sign-in Code (ADR 0020): shown on a signed-in device, typed on a new one. */
export const SignInCodeSchema = Schema.Struct({
  code: Schema.String,
  expiresAt: Schema.String,
});

export const RedeemSignInCodePayload = Schema.Struct({
  code: Schema.String.check(Schema.isMaxLength(20)),
  label: Schema.String.check(Schema.isMaxLength(100)),
});

/** Joining the Group with the Group Passcode (ADR 0020). */
export const JoinPayload = Schema.Struct({
  label: Schema.String.check(Schema.isMaxLength(100)),
  passcode: Schema.String.check(Schema.isMaxLength(100)),
  username: Schema.String.check(Schema.isMaxLength(40)),
});

/** The new device's key, returned once, and the Person it signs in as. */
export const SignedInSchema = Schema.Struct({
  key: Schema.String,
  person: VisiblePerson,
});

const ApprovalPlatform = Schema.Literals(["tvOS", "iOS", "macOS", "web"]);

/** A signed-out device asks a signed-in Person to approve it. */
export const StartApprovalRequestPayload = Schema.Struct({
  label: Schema.String.check(Schema.isMaxLength(100)),
  platform: ApprovalPlatform,
});

/**
 * The Approval Code the device shows, and the secret only the device holds.
 * The secret collects the key once the request is approved.
 */
export const StartedApprovalRequestSchema = Schema.Struct({
  code: Schema.String,
  expiresAt: Schema.String,
  secret: Schema.String,
});

export const WaitApprovalRequestPayload = Schema.Struct({
  secret: Schema.String.check(Schema.isMaxLength(100)),
});

/** `approved` comes once: the request is gone after it answers. */
export const ApprovalWaitSchema = Schema.Union([
  Schema.Struct({ status: Schema.Literal("pending") }),
  Schema.Struct({
    status: Schema.Literal("approved"),
    ...SignedInSchema.fields,
  }),
]);

/** The server ignores every character but the digits, so `482 719` finds `482719`. */
export const ApprovalCodePayload = Schema.Struct({
  code: Schema.String.check(Schema.isMaxLength(20)),
});

/** A pending Approval Request as the approving Person sees it. */
export const ApprovalRequestSchema = Schema.Struct({
  code: Schema.String,
  label: Schema.String,
  platform: ApprovalPlatform,
  requestedAt: Schema.String,
});

/** `null` while joining is closed. */
export const GroupPasscodeSchema = Schema.Struct({
  passcode: Schema.NullOr(Schema.String),
});

export const SetsApi = HttpApi.make("orbis").add(
  HttpApiGroup.make("sets")
    .add(
      HttpApiEndpoint.post("save", "/sets", {
        error: [BadRequest, Conflict, InternalError],
        payload: SaveSetPayload,
        success: SaveSetResultSchema.pipe(HttpApiSchema.status(201)),
      }),
      HttpApiEndpoint.get("list", "/sets", {
        error: [BadRequest, InternalError],
        query: SetListQuery,
        success: LibraryResponseSchema,
      }),
      HttpApiEndpoint.get("read", "/sets/:id", {
        error: [NotFound, InternalError],
        params: SetIdParams,
        success: SetPageSchema,
      }),
      HttpApiEndpoint.post("retryMetadata", "/sets/:id/metadata", {
        error: [NotFound, InternalError],
        params: SetIdParams,
        success: SavedSetSchema,
      }),
      HttpApiEndpoint.get("tracklist", "/sets/:id/tracklist", {
        error: [NotFound, InternalError],
        params: SetIdParams,
        success: TracklistSchema,
      }),
      HttpApiEndpoint.post("retryTracklist", "/sets/:id/tracklist/retry", {
        error: [NotFound, InternalError],
        params: SetIdParams,
        success: TracklistSchema,
      }),
      // The Host's own Tracklist for a Set: Versos never replaces it (ADR 0017).
      HttpApiEndpoint.put("pasteTracklist", "/sets/:id/tracklist", {
        error: [BadRequest, Forbidden, NotFound, InternalError],
        params: SetIdParams,
        payload: PasteTracklistPayload,
        success: TracklistSchema,
      }),
      // The Cues a paste would save, parsed the same way, without saving them.
      HttpApiEndpoint.post("previewTracklist", "/sets/:id/tracklist/preview", {
        error: [BadRequest, Forbidden, NotFound, InternalError],
        params: SetIdParams,
        payload: PasteTracklistPayload,
        success: TracklistSchema,
      }),
      HttpApiEndpoint.patch("updateTitle", "/sets/:id/title", {
        error: [BadRequest, NotFound, InternalError],
        params: SetIdParams,
        payload: UpdateTitlePayload,
        success: SavedSetSchema,
      }),
      HttpApiEndpoint.delete("remove", "/sets/:id", {
        error: [NotFound, InternalError],
        params: SetIdParams,
        success: SavedSetSchema,
      }),
      HttpApiEndpoint.post("requestDownload", "/sets/:id/audio/download", {
        error: [
          BadRequest,
          NotFound,
          Conflict,
          TooManyRequests,
          InternalError,
          ServiceUnavailable,
        ],
        params: SetIdParams,
        success: [
          SavedSetSchema,
          SavedSetSchema.pipe(HttpApiSchema.status(202)),
        ],
      }),
      HttpApiEndpoint.delete("cancelDownload", "/sets/:id/audio/download", {
        error: [BadRequest, NotFound, Conflict, InternalError],
        params: SetIdParams,
        success: SavedSetSchema,
      }),
      HttpApiEndpoint.get("audioState", "/sets/:id/audio/state", {
        error: [NotFound, InternalError],
        params: SetIdParams,
        success: AudioStateSchema,
      }),
      HttpApiEndpoint.post("audioGrant", "/sets/:id/audio/grant", {
        error: [NotFound, InternalError],
        params: SetIdParams,
        success: Schema.Struct({ url: Schema.String }),
      }),
      HttpApiEndpoint.get("audio", "/sets/:id/audio", {
        error: [NotFound, RangeNotSatisfiable, InternalError],
        params: SetIdParams,
        success: [
          HttpApiSchema.status(200)(HttpApiSchema.StreamUint8Array()),
          Schema.Uint8Array.pipe(
            HttpApiSchema.asUint8Array(),
            HttpApiSchema.status(206)
          ),
        ],
      })
    )
    .middleware(SetAccess)
);

const AppleMusicWords = Schema.String.check(Schema.isMaxLength(200));

const AppleMusicApi = SetsApi.add(
  HttpApiGroup.make("appleMusic")
    .add(
      HttpApiEndpoint.get("search", "/apple-music/search", {
        error: [BadRequest, ServiceUnavailable, InternalError],
        query: {
          creator: Schema.optionalKey(AppleMusicWords),
          label: Schema.optionalKey(AppleMusicWords),
          q: AppleMusicWords,
          series: Schema.optionalKey(AppleMusicWords),
        },
        success: AppleMusicSearchSchema,
      })
    )
    .middleware(SetAccess)
);

const PlaylistApi = AppleMusicApi.add(
  HttpApiGroup.make("playlists")
    .add(
      HttpApiEndpoint.get("list", "/playlists", {
        error: InternalError,
        success: Schema.Struct({ playlists: Schema.Array(PlaylistSchema) }),
      }),
      HttpApiEndpoint.get("shared", "/playlists/shared", {
        error: InternalError,
        success: Schema.Struct({
          playlists: Schema.Array(SharedPlaylistSchema),
        }),
      }),
      HttpApiEndpoint.get("read", "/playlists/:id", {
        error: [NotFound, InternalError],
        params: IdParams,
        success: PlaylistDetailSchema,
      }),
      HttpApiEndpoint.post("create", "/playlists", {
        error: [BadRequest, Conflict, InternalError],
        payload: PlaylistNamePayload,
        success: PlaylistSchema.pipe(HttpApiSchema.status(201)),
      }),
      // A running import of the same playlist is answered again instead of starting another.
      HttpApiEndpoint.post("import", "/playlists/import", {
        error: [BadRequest, NotFound, ServiceUnavailable, InternalError],
        payload: ImportPlaylistPayload,
        success: PlaylistImportSchema.pipe(HttpApiSchema.status(202)),
      }),
      HttpApiEndpoint.get("importStatus", "/playlists/imports/:id", {
        error: [NotFound, InternalError],
        params: IdParams,
        success: PlaylistImportSchema,
      }),
      HttpApiEndpoint.patch("rename", "/playlists/:id", {
        error: [BadRequest, NotFound, Conflict, InternalError],
        params: IdParams,
        payload: PlaylistNamePayload,
        success: PlaylistSchema,
      }),
      HttpApiEndpoint.delete("remove", "/playlists/:id", {
        error: [NotFound, InternalError],
        params: IdParams,
        success: PlaylistSchema,
      }),
      HttpApiEndpoint.put("replaceMembers", "/playlists/:id/sets", {
        error: [BadRequest, NotFound, InternalError],
        params: IdParams,
        payload: PlaylistMembersPayload,
        success: LibraryResponseSchema,
      }),
      HttpApiEndpoint.get("collaboration", "/playlists/:id/collaboration", {
        error: [NotFound, InternalError],
        params: IdParams,
        success: CollaborationSchema,
      }),
      HttpApiEndpoint.put("setCollaboration", "/playlists/:id/collaboration", {
        error: [BadRequest, NotFound, InternalError],
        params: IdParams,
        payload: CollaborationPayload,
        success: CollaborationSchema,
      }),
      HttpApiEndpoint.put("setEditors", "/playlists/:id/editors", {
        error: [BadRequest, NotFound, InternalError],
        params: IdParams,
        payload: PlaylistEditorsPayload,
        success: CollaborationSchema,
      }),
      HttpApiEndpoint.put("replaceSetPlaylists", "/sets/:id/playlists", {
        error: [BadRequest, NotFound, InternalError],
        params: SetIdParams,
        payload: SetPlaylistsPayload,
        success: SavedSetSchema,
      })
    )
    .middleware(SetAccess)
);

const AutoTagsApi = PlaylistApi.add(
  HttpApiGroup.make("autoTags")
    .add(
      HttpApiEndpoint.get("list", "/auto-tags", {
        error: [BadRequest, InternalError],
        query: {
          ...SetListQuery,
          /** Leaves out a tag that fewer Sets in the caller's Library carry. */
          minSets: Schema.optionalKey(
            Schema.NumberFromString.check(
              Schema.isInt(),
              Schema.isGreaterThanOrEqualTo(1)
            )
          ),
        },
        success: AutoTagListSchema,
      }),
      HttpApiEndpoint.get(
        "suggestPlaylists",
        "/sets/:id/playlist-suggestions",
        {
          error: [NotFound, InternalError],
          params: SetIdParams,
          success: PlaylistSuggestionsSchema,
        }
      ),
      // Automatic Tags are shared by the Group, so the Host alone reads and changes a tag itself.
      HttpApiEndpoint.get("read", "/auto-tags/:id", {
        error: [Forbidden, NotFound, InternalError],
        params: IdParams,
        success: AutoTagDetailSchema,
      }),
      HttpApiEndpoint.put("define", "/auto-tags/:id", {
        error: [BadRequest, Forbidden, NotFound, InternalError],
        params: IdParams,
        payload: DefineAutoTagPayload,
        success: AutoTagDetailSchema,
      }),
      // What Orbis knows about its artists and series, for the Host to check.
      HttpApiEndpoint.get("facts", "/auto-tag-facts", {
        error: [BadRequest, Forbidden, InternalError],
        query: {
          known: Schema.optionalKey(FactKnown),
          limit: Schema.optionalKey(
            Schema.NumberFromString.check(
              Schema.isInt(),
              Schema.isBetween({ maximum: 500, minimum: 1 })
            )
          ),
        },
        success: FactListSchema,
      }),
      HttpApiEndpoint.put("checkFact", "/auto-tags/:id/facts", {
        error: [BadRequest, Forbidden, NotFound, InternalError],
        params: IdParams,
        payload: FactCheckPayload,
        success: AutoTagDetailSchema,
      }),
      // Each Person decides on the tags their own Playlists gave; the Host decides on the rest.
      HttpApiEndpoint.put("decide", "/sets/:id/auto-tags", {
        error: [BadRequest, Forbidden, NotFound, InternalError],
        params: SetIdParams,
        payload: DecideAutoTagsPayload,
        success: SetPageSchema,
      }),
      HttpApiEndpoint.post("run", "/sets/:id/auto-tags/run", {
        error: [BadRequest, Forbidden, NotFound, InternalError],
        params: SetIdParams,
        payload: RunAutoTagsPayload,
        success: AutoTagRunSchema,
      })
    )
    .middleware(SetAccess)
);

export const OrbisApi = AutoTagsApi.add(
  HttpApiGroup.make("queue")
    .add(
      HttpApiEndpoint.get("read", "/queue", {
        error: InternalError,
        success: QueueResponse,
      }),
      HttpApiEndpoint.put("play", "/queue/active", {
        error: [BadRequest, NotFound, InternalError],
        payload: PlaySetPayload,
        success: QueueResponse,
      }),
      HttpApiEndpoint.post("insert", "/queue/entries", {
        error: [BadRequest, NotFound, InternalError],
        payload: QueueEntryPayload,
        success: QueueResponse.pipe(HttpApiSchema.status(201)),
      }),
      HttpApiEndpoint.put("replaceWithPlaylist", "/queue/playlist", {
        error: [BadRequest, NotFound, InternalError],
        payload: QueuePlaylistPayload,
        success: QueueResponse,
      }),
      HttpApiEndpoint.put("replaceWithHeavyRotation", "/queue/heavy-rotation", {
        error: [BadRequest, InternalError],
        payload: QueueHeavyRotationPayload,
        success: QueueResponse,
      }),
      HttpApiEndpoint.put("replaceWithCollection", "/queue/collection", {
        error: [BadRequest, NotFound, InternalError],
        payload: QueueCollectionPayload,
        success: QueueResponse,
      }),
      HttpApiEndpoint.put("replaceWithSets", "/queue/sets", {
        error: [BadRequest, InternalError],
        payload: QueueSetsPayload,
        success: QueueResponse,
      }),
      HttpApiEndpoint.post("complete", "/queue/completion", {
        error: [BadRequest, NotFound, InternalError],
        payload: QueueSetPayload,
        success: QueueResponse,
      })
    )
    .middleware(SetAccess)
)
  .add(
    HttpApiGroup.make("library")
      .add(
        HttpApiEndpoint.put("setPosition", "/sets/:id/position", {
          error: [BadRequest, NotFound, InternalError],
          params: SetIdParams,
          payload: PositionPayload,
          success: SavedSetSchema,
        }),
        HttpApiEndpoint.get("tags", "/tags", {
          error: InternalError,
          success: Schema.Struct({ tags: Schema.Array(Schema.String) }),
        }),
        HttpApiEndpoint.get("heavyRotation", "/heavy-rotation", {
          error: [BadRequest, InternalError],
          query: { range: Schema.optionalKey(ListeningRangeSchema) },
          success: LibraryResponseSchema,
        }),
        HttpApiEndpoint.get("collections", "/collections", {
          error: InternalError,
          success: Schema.Struct({
            collections: Schema.Array(CollectionSchema),
          }),
        }),
        HttpApiEndpoint.post("createCollection", "/collections", {
          error: [BadRequest, Conflict, InternalError],
          payload: CollectionPayload,
          success: CollectionSchema.pipe(HttpApiSchema.status(201)),
        }),
        HttpApiEndpoint.patch("updateCollection", "/collections/:id", {
          error: [BadRequest, NotFound, Conflict, InternalError],
          params: IdParams,
          payload: CollectionPayload,
          success: CollectionSchema,
        }),
        HttpApiEndpoint.delete("removeCollection", "/collections/:id", {
          error: [NotFound, InternalError],
          params: IdParams,
          success: CollectionSchema,
        }),
        HttpApiEndpoint.get("collectionSets", "/collections/:id/sets", {
          error: [NotFound, InternalError],
          params: IdParams,
          success: LibraryResponseSchema,
        }),
        HttpApiEndpoint.patch("updateTags", "/sets/:id/tags", {
          error: [BadRequest, NotFound, InternalError],
          params: SetIdParams,
          payload: TagsPayload,
          success: SavedSetSchema,
        })
      )
      .middleware(SetAccess)
  )
  .add(
    HttpApiGroup.make("people")
      .add(
        HttpApiEndpoint.get("me", "/me", { success: MeSchema }),
        HttpApiEndpoint.patch("updateMe", "/me", {
          error: [BadRequest, Conflict, InternalError],
          payload: UpdateMePayload,
          success: MeSchema,
        }),
        HttpApiEndpoint.get("list", "/people", {
          success: Schema.Struct({ people: Schema.Array(VisiblePerson) }),
        }),
        HttpApiEndpoint.get("socialFilters", "/people/filters", {
          error: InternalError,
          success: Schema.Struct({ people: Schema.Array(PersonFiltersSchema) }),
        }),
        HttpApiEndpoint.put("filters", "/people/:id/filters", {
          error: [BadRequest, NotFound, InternalError],
          params: IdParams,
          payload: SocialFiltersPayload,
          success: SocialFilters,
        }),
        HttpApiEndpoint.get("sets", "/people/:id/sets", {
          error: [NotFound, InternalError],
          params: IdParams,
          success: LibraryResponseSchema,
        }),
        HttpApiEndpoint.get("friendPlaylists", "/people/:id/playlists", {
          error: [NotFound, InternalError],
          params: IdParams,
          success: Schema.Struct({
            playlists: Schema.Array(FriendPlaylistSchema),
          }),
        }),
        HttpApiEndpoint.get("friendListens", "/people/:id/listens", {
          error: [BadRequest, NotFound, InternalError],
          params: IdParams,
          query: {
            before: Schema.optionalKey(ListensCursor),
            limit: Schema.optionalKey(ListensLimit),
          },
          success: FriendListensSchema,
        })
      )
      .middleware(SetAccess)
  )
  .add(
    HttpApiGroup.make("system").add(
      HttpApiEndpoint.get("health", "/health", {
        success: HealthResponseSchema,
      })
    )
  )
  .add(
    HttpApiGroup.make("admin")
      .add(
        HttpApiEndpoint.get("people", "/admin/people", {
          success: Schema.Struct({ people: Schema.Array(AdminPerson) }),
        }),
        HttpApiEndpoint.post("addPerson", "/admin/people", {
          error: [BadRequest, Conflict, InternalError],
          payload: AdminPersonPayload,
          success: AdminPerson.pipe(HttpApiSchema.status(201)),
        }),
        HttpApiEndpoint.delete("removePerson", "/admin/people/:id", {
          error: [BadRequest, NotFound, InternalError],
          params: IdParams,
          success: AdminPerson,
        }),
        HttpApiEndpoint.get("keys", "/admin/keys", {
          success: Schema.Struct({ keys: Schema.Array(AdminKey) }),
        }),
        HttpApiEndpoint.get("personKeys", "/admin/people/:id/keys", {
          error: NotFound,
          params: IdParams,
          success: Schema.Struct({ keys: Schema.Array(AdminKey) }),
        }),
        HttpApiEndpoint.post("addKey", "/admin/people/:id/keys", {
          error: [BadRequest, NotFound, InternalError],
          params: IdParams,
          payload: AdminKeyPayload,
          success: Schema.Struct({
            ...AdminKey.fields,
            token: Schema.String,
          }).pipe(HttpApiSchema.status(201)),
        }),
        HttpApiEndpoint.delete("revokeKey", "/admin/keys/:id", {
          error: [NotFound, InternalError],
          params: IdParams,
          success: AdminKey,
        }),
        HttpApiEndpoint.post(
          "signInCodeFor",
          "/admin/people/:id/sign-in-codes",
          {
            error: [NotFound, InternalError],
            params: IdParams,
            success: SignInCodeSchema.pipe(HttpApiSchema.status(201)),
          }
        ),
        HttpApiEndpoint.get("passcode", "/admin/passcode", {
          error: InternalError,
          success: GroupPasscodeSchema,
        }),
        HttpApiEndpoint.post("newPasscode", "/admin/passcode", {
          error: InternalError,
          success: GroupPasscodeSchema,
        }),
        HttpApiEndpoint.delete("closeJoining", "/admin/passcode", {
          error: InternalError,
          success: GroupPasscodeSchema,
        })
      )
      .middleware(SetAccess)
  )
  .add(
    HttpApiGroup.make("signIn").add(
      HttpApiEndpoint.post("redeem", "/sign-in/code", {
        error: [BadRequest, NotFound, TooManyRequests, InternalError],
        payload: RedeemSignInCodePayload,
        success: SignedInSchema,
      }),
      HttpApiEndpoint.post("join", "/sign-in/join", {
        error: [
          BadRequest,
          Forbidden,
          Conflict,
          TooManyRequests,
          InternalError,
        ],
        payload: JoinPayload,
        success: SignedInSchema.pipe(HttpApiSchema.status(201)),
      }),
      HttpApiEndpoint.post("startRequest", "/sign-in/requests", {
        error: [BadRequest, TooManyRequests, InternalError],
        payload: StartApprovalRequestPayload,
        success: StartedApprovalRequestSchema.pipe(HttpApiSchema.status(201)),
      }),
      HttpApiEndpoint.post("waitRequest", "/sign-in/requests/wait", {
        error: [BadRequest, NotFound, TooManyRequests, InternalError],
        payload: WaitApprovalRequestPayload,
        success: ApprovalWaitSchema,
      })
    )
  )
  .add(
    HttpApiGroup.make("devices")
      .add(
        HttpApiEndpoint.get("list", "/me/devices", {
          error: InternalError,
          success: Schema.Struct({ devices: Schema.Array(DeviceSchema) }),
        }),
        // `current` names the device that asks. The key is gone once this answers, so the next
        // call with it is a 401.
        HttpApiEndpoint.delete("revoke", "/me/devices/:id", {
          error: [NotFound, InternalError],
          params: IdParams,
          success: DeviceSchema,
        }),
        HttpApiEndpoint.post("signInCode", "/me/sign-in-codes", {
          error: InternalError,
          success: SignInCodeSchema.pipe(HttpApiSchema.status(201)),
        }),
        HttpApiEndpoint.post("findSignInRequest", "/me/sign-in-requests/find", {
          error: [BadRequest, NotFound, TooManyRequests, InternalError],
          payload: ApprovalCodePayload,
          success: ApprovalRequestSchema,
        }),
        HttpApiEndpoint.post(
          "approveSignInRequest",
          "/me/sign-in-requests/approve",
          {
            error: [BadRequest, NotFound, TooManyRequests, InternalError],
            payload: ApprovalCodePayload,
            success: ApprovalRequestSchema,
          }
        )
      )
      .middleware(SetAccess)
  )
  .add(
    HttpApiGroup.make("events")
      .add(
        HttpApiEndpoint.get("subscribe", "/events", {
          query: { changes: Schema.optionalKey(Schema.Literal("1")) },
          success: HttpApiSchema.StreamSse({
            data: QueueEventSchema,
            error: Schema.Never,
          }),
        })
      )
      .middleware(SetAccess)
  )
  .add(
    HttpApiGroup.make("presence")
      .add(
        HttpApiEndpoint.post("act", "/presence/actions", {
          error: [
            BadRequest,
            Forbidden,
            NotFound,
            PresenceConflictSchema,
            InternalError,
          ],
          payload: PresenceActionPayload,
          success: PresenceActionResultSchema,
        })
      )
      .middleware(SetAccess)
  )
  .add(
    HttpApiGroup.make("share").add(
      HttpApiEndpoint.get("set", "/share/sets/:id", {
        error: [NotFound, InternalError],
        params: SetIdParams,
        success: SharedSetSchema,
      }),
      HttpApiEndpoint.get("page", "/share/sets/:id/page", {
        error: [NotFound, InternalError],
        params: SetIdParams,
        success: Schema.String.pipe(
          HttpApiSchema.asText({ contentType: "text/html; charset=utf-8" })
        ),
      }),
      HttpApiEndpoint.get("image", "/share/sets/:id/image.png", {
        error: [NotFound, InternalError],
        params: SetIdParams,
        success: Schema.Uint8Array.pipe(
          HttpApiSchema.asUint8Array({ contentType: "image/png" })
        ),
      })
    )
  )
  .add(
    HttpApiGroup.make("diagnostics")
      .add(
        HttpApiEndpoint.post("playback", "/diagnostics/playback", {
          error: [
            BadRequest,
            PayloadTooLarge,
            InternalError,
            TooManyRequests,
            ServiceUnavailable,
          ],
          payload: PlaybackDiagnosticsBatch,
          success: PlaybackDiagnosticsReceipt,
        }),
        HttpApiEndpoint.post("metrics", "/diagnostics/metrics", {
          error: [
            BadRequest,
            PayloadTooLarge,
            InternalError,
            TooManyRequests,
            ServiceUnavailable,
          ],
          payload: AppMetricsBatch,
          success: PlaybackDiagnosticsReceipt,
        })
      )
      .middleware(SetAccess)
  );
