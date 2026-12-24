import { sql } from "drizzle-orm";
import {
  index,
  integer,
  primaryKey,
  real,
  sqliteTable,
  text,
  uniqueIndex,
} from "drizzle-orm/sqlite-core";

export const sets = sqliteTable("sets", {
  /** The performers, read from the source's own title and channel. Null until a run finds them. */
  artistLine: text("artist_line"),
  // Null on a Set enriched before this column existed; a client falls back to artwork_url.
  artworkLargeUrl: text("artwork_large_url"),
  artworkUrl: text("artwork_url"),
  /** `title` without its search padding. `title` keeps the source's own words. */
  cleanTitle: text("clean_title"),
  createdAt: text("created_at").notNull(),
  creator: text("creator"),
  /** The provider's stable id for the creator; a name can change or collide, an id does not. */
  creatorId: text("creator_id"),
  creatorUrl: text("creator_url"),
  /** The source's own description. Server-side only: it feeds grouping and tag suggestions. */
  description: text("description"),
  /** Whether the background yt-dlp read has filled the source details. Server-side only. */
  detailsState: text("details_state", {
    enum: ["pending", "filled", "failed"],
  })
    .notNull()
    .default("pending"),
  downloadState: text("download_state", {
    enum: ["none", "queued", "downloading", "ready", "failed", "canceled"],
  })
    .notNull()
    .default("none"),
  durationSeconds: integer("duration_seconds"),
  genre: text("genre"),
  hostRemoved: integer("host_removed", { mode: "boolean" })
    .notNull()
    .default(false),
  id: text("id").primaryKey(),
  metadataState: text("metadata_state", {
    enum: ["pending", "enriched", "failed"],
  })
    .notNull()
    .default("pending"),
  /** When the source published the Set. Filled by metadata enrichment when the provider names it. */
  releasedAt: text("released_at"),
  retainedAudioBytes: integer("retained_audio_bytes"),
  retainedAudioFormat: text("retained_audio_format"),
  source: text("source", {
    enum: ["youtube", "soundcloud", "apple-music"],
  }).notNull(),
  /** JSON array of `{ startSeconds, title }`; a DJ set's chapters are often its tracklist. */
  sourceChapters: text("source_chapters"),
  /** JSON array of the tags the source's own uploader chose. Not the person's Tags. */
  sourceTags: text("source_tags"),
  tags: text("tags").notNull(),
  title: text("title").notNull(),
  titleEditedByUser: integer("title_edited_by_user", {
    mode: "boolean",
  })
    .notNull()
    .default(true),
  /** What the title and channel name, as JSON (`title-lines.ts`). `cleanTitle` is written from it. */
  titleFacts: text("title_facts"),
  tracklistRunId: text("tracklist_run_id"),
  tracklistRunStartedAt: text("tracklist_run_started_at"),
  /** Where the Cues came from. A Host's `pasted` Tracklist is never replaced by a Versos answer. */
  tracklistSource: text("tracklist_source", { enum: ["versos", "pasted"] })
    .notNull()
    .default("versos"),
  tracklistState: text("tracklist_state", {
    enum: ["pending", "ready", "none", "failed"],
  })
    .notNull()
    .default("pending"),
  url: text("url").notNull().unique(),
});

export const setCues = sqliteTable(
  "set_cues",
  {
    appleMusicId: text("apple_music_id"),
    artist: text("artist").notNull(),
    artworkUrl: text("artwork_url"),
    position: integer("position").notNull(),
    setId: text("set_id")
      .notNull()
      .references(() => sets.id, { onDelete: "cascade" }),
    startSeconds: integer("start_seconds"),
    title: text("title").notNull(),
  },
  (table) => [primaryKey({ columns: [table.setId, table.position] })]
);

/**
 * A Set's tempo and loudness, measured by the audio node from its Retained Audio. Shared Set data,
 * like the Tracklist: one row per Set, the `SetAnalysis` contract as JSON.
 */
export const setAnalysis = sqliteTable("set_analysis", {
  analysis: text("analysis").notNull(),
  /** `medianBpm` from the JSON, so a list of Sets never parses the curves. */
  medianBpm: real("median_bpm"),
  setId: text("set_id")
    .primaryKey()
    .references(() => sets.id, { onDelete: "cascade" }),
  updatedAt: text("updated_at").notNull(),
});

const FACETS = ["artist", "series", "sound", "vibe", "scene", "kind"] as const;

/** Where the service itself found a tag's name, or that it came from research (ADR 0025). */
const ORIGINS = [
  "title",
  "channel",
  "tracklist",
  "artist",
  "proposed",
] as const;

/**
 * Every name an Automatic Tag goes by (ADR 0025). A tag is the row whose `canonicalId` is its own
 * id; an alias points at its tag. `id` is the name's key, so two spellings of it are one row.
 */
export const autoTagNames = sqliteTable(
  "auto_tag_names",
  {
    /** The usual tempo of a sound, from research. Weak evidence: it can only speak against a tag. */
    bpmFrom: integer("bpm_from"),
    bpmTo: integer("bpm_to"),
    canonicalId: text("canonical_id").notNull(),
    facet: text("facet", { enum: FACETS }).notNull(),
    id: text("id").primaryKey(),
    name: text("name").notNull(),
    /** A city or a country, or a scene that a run added, which could be one. */
    place: integer("place", { mode: "boolean" }).notNull().default(false),
    /** The links its meaning was read from, as a JSON array. */
    sources: text("sources").notNull().default("[]"),
  },
  (table) => [index("auto_tag_names_by_canonical").on(table.canonicalId)]
);

/** What the last run proposed for a Set, and whether the evidence was enough to apply it. */
export const setAutoTags = sqliteTable(
  "set_auto_tags",
  {
    nameId: text("name_id")
      .notNull()
      .references(() => autoTagNames.id),
    origin: text("origin", { enum: ORIGINS }).notNull(),
    /** False for a tag that only what Orbis knows about an artist or a series brought in. */
    proposed: integer("proposed", { mode: "boolean" }).notNull(),
    rank: integer("rank").notNull(),
    setId: text("set_id")
      .notNull()
      .references(() => sets.id, { onDelete: "cascade" }),
    state: text("state", { enum: ["applied", "suggested"] }).notNull(),
  },
  (table) => [primaryKey({ columns: [table.setId, table.nameId] })]
);

/** The Host's word on one tag of one Set. No run writes it. */
export const setAutoTagDecisions = sqliteTable(
  "set_auto_tag_decisions",
  {
    nameId: text("name_id")
      .notNull()
      .references(() => autoTagNames.id),
    origin: text("origin", { enum: [...ORIGINS, "correction"] }).notNull(),
    setId: text("set_id")
      .notNull()
      .references(() => sets.id, { onDelete: "cascade" }),
    state: text("state", { enum: ["accepted", "rejected"] }).notNull(),
  },
  (table) => [primaryKey({ columns: [table.setId, table.nameId] })]
);

/**
 * What Orbis knows about its artists and series, one fact a row (ADR 0025). `value` is a tag's id for
 * `plays`, a name's id for `spelled`, and the other act in words for `is-not`.
 */
export const autoTagFacts = sqliteTable(
  "auto_tag_facts",
  {
    checkedAt: text("checked_at"),
    /** `host` is the Host's word, which nothing else changes; `researched` has two sources or more. */
    known: text("known", {
      enum: ["host", "researched", "unverified"],
    }).notNull(),
    /**
     * The Set a run read it from, or `seed`. A `host` fact has `host` when it reaches all the
     * subject's Sets, and `host-heard` when it applies only where a run named the tag.
     */
    learnedFrom: text("learned_from").notNull(),
    rank: integer("rank").notNull(),
    relation: text("relation", {
      enum: ["plays", "spelled", "is-not"],
    }).notNull(),
    /** The links behind it, as a JSON array. */
    sources: text("sources").notNull(),
    subjectId: text("subject_id")
      .notNull()
      .references(() => autoTagNames.id),
    value: text("value").notNull(),
    /** The Host said it is wrong. The row stays, so research does not bring the fact back. */
    wrong: integer("wrong", { mode: "boolean" }).notNull(),
  },
  (table) => [
    primaryKey({ columns: [table.subjectId, table.relation, table.value] }),
  ]
);

/**
 * What one Person's own Playlists say about a Set. Only that Person reads these rows, and their
 * names never enter `autoTagNames`, which the Group shares. `applied` is what a run answered: each
 * read decides whether it applies or is only suggested. The other states are the Person's own word.
 */
export const personAutoTags = sqliteTable(
  "person_auto_tags",
  {
    facet: text("facet", { enum: FACETS }).notNull(),
    key: text("key").notNull(),
    name: text("name").notNull(),
    personId: text("person_id").notNull(),
    rank: integer("rank").notNull(),
    setId: text("set_id")
      .notNull()
      .references(() => sets.id, { onDelete: "cascade" }),
    state: text("state", {
      enum: ["applied", "accepted", "rejected"],
    }).notNull(),
  },
  (table) => [primaryKey({ columns: [table.personId, table.setId, table.key] })]
);

/** Where each background job of a Set stands (`set-jobs.ts`). */
export const setJobs = sqliteTable(
  "set_jobs",
  {
    attempts: integer("attempts").notNull().default(0),
    /** `tags`, `title`, or `tags:<person id>` for what one Person's Playlists say. */
    job: text("job").notNull(),
    runId: text("run_id"),
    runStartedAt: text("run_started_at"),
    setId: text("set_id")
      .notNull()
      .references(() => sets.id, { onDelete: "cascade" }),
    settledAt: text("settled_at"),
  },
  (table) => [primaryKey({ columns: [table.setId, table.job] })]
);

/**
 * What Orbis last asked Versos about a Set (`tracklists.ts`). A Set with no row was never asked, so
 * it waits for its first turn.
 */
export const tracklistAsks = sqliteTable("tracklist_asks", {
  askedAt: text("asked_at").notNull(),
  /** When the service looks at this Set again by itself. Null when nothing is left to do. */
  dueAt: text("due_at"),
  /** How often Versos answered `none`. */
  nones: integer("nones").notNull().default(0),
  /** The Versos request that has no answer yet. */
  requestId: text("request_id"),
  setId: text("set_id")
    .primaryKey()
    .references(() => sets.id, { onDelete: "cascade" }),
  /** Failures since the last answer. */
  tries: integer("tries").notNull().default(0),
});

/**
 * What the service did about a Set whose details could not be read (`details-reads.ts`). A failed Set
 * with no row waits for its first turn.
 */
export const detailsReads = sqliteTable("details_reads", {
  /** When the service reads this Set again by itself. Null when it has stopped trying. */
  dueAt: text("due_at"),
  readAt: text("read_at").notNull(),
  setId: text("set_id")
    .primaryKey()
    .references(() => sets.id, { onDelete: "cascade" }),
  tries: integer("tries").notNull(),
});

export const libraryEntries = sqliteTable(
  "library_entries",
  {
    personId: text("person_id").notNull(),
    savedAt: text("saved_at").notNull(),
    setId: text("set_id")
      .notNull()
      .references(() => sets.id),
    tags: text("tags").notNull(),
    titleOverride: text("title_override"),
  },
  (table) => [
    primaryKey({ columns: [table.personId, table.setId] }),
    index("library_entries_by_set").on(table.setId),
  ]
);

export const downloadRequesters = sqliteTable("download_requesters", {
  lastServed: integer("last_served").notNull().default(0),
  personId: text("person_id").primaryKey(),
});

export const downloadJobs = sqliteTable("download_jobs", {
  personId: text("person_id")
    .notNull()
    .references(() => downloadRequesters.personId),
  /** When the Download was queued; null for rows queued before the column existed. */
  queuedAt: text("queued_at"),
  sequence: integer("sequence").primaryKey({ autoIncrement: true }),
  setId: text("set_id")
    .notNull()
    .unique()
    .references(() => sets.id, { onDelete: "cascade" }),
});

export const playlists = sqliteTable(
  "playlists",
  {
    collaborative: integer("collaborative", { mode: "boolean" })
      .notNull()
      .default(false),
    createdAt: text("created_at").notNull(),
    creatorId: text("creator_id").notNull().default("host"),
    id: text("id").primaryKey(),
    name: text("name").notNull(),
  },
  (table) => [
    uniqueIndex("playlists_creator_name_unique").on(
      table.creatorId,
      sql`${table.name} COLLATE NOCASE`
    ),
  ]
);

export const playlistEditors = sqliteTable(
  "playlist_editors",
  {
    creatorId: text("creator_id").notNull(),
    editorId: text("editor_id").notNull(),
    playlistId: text("playlist_id")
      .notNull()
      .references(() => playlists.id, { onDelete: "cascade" }),
  },
  (table) => [
    primaryKey({ columns: [table.playlistId, table.editorId] }),
    index("playlist_editors_by_editor").on(table.editorId, table.playlistId),
  ]
);

export const playlistSets = sqliteTable(
  "playlist_sets",
  {
    playlistId: text("playlist_id")
      .notNull()
      .references(() => playlists.id),
    position: integer("position").notNull(),
    setId: text("set_id")
      .notNull()
      .references(() => sets.id),
  },
  (table) => [
    primaryKey({ columns: [table.playlistId, table.setId] }),
    uniqueIndex("playlist_sets_position_unique").on(
      table.playlistId,
      table.position
    ),
    index("playlist_sets_by_set").on(table.setId, table.playlistId),
  ]
);

export const queueEntries = sqliteTable(
  "queue_entries",
  {
    isActive: integer("is_active", { mode: "boolean" })
      .notNull()
      .default(false),
    personId: text("person_id").notNull(),
    position: integer("position").notNull(),
    setId: text("set_id")
      .notNull()
      .references(() => sets.id),
  },
  (table) => [
    primaryKey({ columns: [table.personId, table.setId] }),
    uniqueIndex("queue_entries_position_unique").on(
      table.personId,
      table.position
    ),
    index("queue_entries_by_set").on(table.setId),
    // Each Person's Listening Queue has at most one active Set.
    uniqueIndex("queue_entries_active_unique")
      .on(table.personId)
      .where(sql`${table.isActive} = 1`),
  ]
);

/** The newest play taken from each key, so one that lands after a newer one changes nothing. */
export const playOrders = sqliteTable("play_orders", {
  keyId: text("key_id").primaryKey(),
  number: integer("number").notNull(),
  personId: text("person_id").notNull(),
  run: text("run").notNull(),
});

export const playbackPositions = sqliteTable(
  "playback_positions",
  {
    personId: text("person_id").notNull(),
    /** When the position was last saved, in Unix milliseconds; null on rows saved before it. */
    savedAt: integer("saved_at"),
    seconds: integer("seconds").notNull().default(0),
    setId: text("set_id")
      .notNull()
      .references(() => sets.id),
  },
  (table) => [
    primaryKey({ columns: [table.personId, table.setId] }),
    index("playback_positions_by_set").on(table.setId),
  ]
);

export const listens = sqliteTable(
  "listens",
  {
    finishedAt: text("finished_at"),
    id: integer("id").primaryKey({ autoIncrement: true }),
    personId: text("person_id").notNull(),
    setId: text("set_id")
      .notNull()
      .references(() => sets.id),
    startKnown: integer("start_known", { mode: "boolean" })
      .notNull()
      .default(true),
    startedAt: text("started_at").notNull(),
  },
  (table) => [
    index("listens_by_person_set").on(table.personId, table.setId, table.id),
    index("listens_by_person_started").on(
      table.personId,
      table.startedAt,
      table.id
    ),
    index("listens_by_set").on(table.setId),
  ]
);

// A Collection: one Person's saved filter over their Listening Time, ranked as Heavy Rotation is.
// A null filter column admits every Set; `creator` keeps the name the filter was saved with.
export const collections = sqliteTable(
  "collections",
  {
    createdAt: text("created_at").notNull(),
    creator: text("creator"),
    creatorId: text("creator_id"),
    id: text("id").primaryKey(),
    minimumMinutes: integer("minimum_minutes").notNull().default(0),
    name: text("name").notNull(),
    personId: text("person_id").notNull(),
    range: text("range", { enum: ["month", "quarter", "year"] })
      .notNull()
      .default("month"),
    source: text("source", { enum: ["youtube", "soundcloud", "apple-music"] }),
    tag: text("tag"),
    updatedAt: text("updated_at").notNull(),
  },
  (table) => [
    // Names are unique whatever their case, so "Techno" and "techno" are one Collection.
    uniqueIndex("collections_person_name").on(
      table.personId,
      sql`${table.name} COLLATE NOCASE`
    ),
  ]
);

// One Person's Listening Time with one Set on one day in their time zone, credited where the
// Playback Position is saved. A day rather than a Listen, because resuming a Set the next day
// reopens no Listen. A day saved before PAL-2131 is the UTC day, and keeps it.
export const listeningTime = sqliteTable(
  "listening_time",
  {
    day: text("day").notNull(),
    personId: text("person_id").notNull(),
    seconds: integer("seconds").notNull().default(0),
    setId: text("set_id")
      .notNull()
      .references(() => sets.id),
  },
  (table) => [
    primaryKey({ columns: [table.personId, table.day, table.setId] }),
    index("listening_time_by_set").on(table.setId),
  ]
);

// The time zone a Person's client last sent with a Playback Position. It draws the day of their
// Listening Time; a Person with no row keeps the UTC day.
export const personTimeZones = sqliteTable("person_time_zones", {
  personId: text("person_id").primaryKey(),
  timeZone: text("time_zone").notNull(),
});

// `actionNumber` outlives result pruning so a pruned action can never reacquire ownership.
export const presenceSessions = sqliteTable(
  "presence_sessions",
  {
    actionNumber: integer("action_number").notNull(),
    keyId: text("key_id").notNull(),
    leaseExpiresAt: integer("lease_expires_at"),
    ownerGeneration: integer("owner_generation").notNull(),
    personId: text("person_id").notNull(),
    sessionId: text("session_id").notNull(),
    setId: text("set_id").notNull(),
    state: text("state", {
      enum: ["playing", "paused", "stopped", "superseded"],
    }).notNull(),
    updatedAt: integer("updated_at").notNull(),
  },
  (table) => [
    primaryKey({ columns: [table.keyId, table.sessionId] }),
    index("presence_sessions_by_person").on(table.personId, table.state),
    uniqueIndex("presence_sessions_owner_unique")
      .on(table.personId)
      .where(sql`${table.state} IN ('playing', 'paused')`),
  ]
);

export const presenceActionResults = sqliteTable(
  "presence_action_results",
  {
    actionId: text("action_id").notNull(),
    input: text("input").notNull(),
    keyId: text("key_id").notNull(),
    recordedAt: integer("recorded_at").notNull(),
    result: text("result").notNull(),
    sessionId: text("session_id").notNull(),
  },
  (table) => [
    primaryKey({ columns: [table.keyId, table.sessionId, table.actionId] }),
    index("presence_action_results_by_age").on(table.keyId, table.recordedAt),
  ]
);

export const presenceKeys = sqliteTable("presence_keys", {
  keyId: text("key_id").primaryKey(),
  optedInAt: integer("opted_in_at").notNull(),
  personId: text("person_id").notNull(),
});

export const presenceLegacyReports = sqliteTable(
  "presence_legacy_reports",
  {
    keyId: text("key_id").primaryKey(),
    personId: text("person_id").notNull(),
    reportedAt: integer("reported_at").notNull(),
    setId: text("set_id").notNull(),
  },
  (table) => [
    index("presence_legacy_reports_by_person").on(
      table.personId,
      table.reportedAt
    ),
  ]
);

export const playlistImports = sqliteTable(
  "playlist_imports",
  {
    added: integer("added").notNull().default(0),
    createdAt: integer("created_at").notNull(),
    downloading: integer("downloading").notNull().default(0),
    failure: text("failure"),
    id: text("id").primaryKey(),
    overLimit: integer("over_limit").notNull().default(0),
    /** The next page to read. Null before the first page is read. */
    pageToken: text("page_token"),
    personId: text("person_id").notNull(),
    playlistId: text("playlist_id").notNull(),
    processed: integer("processed").notNull().default(0),
    sourcePlaylistId: text("source_playlist_id").notNull(),
    sourceUrl: text("source_url").notNull(),
    state: text("state", { enum: ["running", "done", "failed"] }).notNull(),
    total: integer("total"),
    unavailable: integer("unavailable").notNull().default(0),
    updatedAt: integer("updated_at").notNull(),
    waiting: integer("waiting").notNull().default(0),
  },
  (table) => [
    uniqueIndex("playlist_imports_running_unique")
      .on(table.personId, table.sourcePlaylistId)
      .where(sql`${table.state} = 'running'`),
    index("playlist_imports_by_state").on(table.state, table.updatedAt),
  ]
);

export const schema = {
  autoTagFacts,
  autoTagNames,
  collections,
  downloadJobs,
  downloadRequesters,
  libraryEntries,
  listeningTime,
  listens,
  personAutoTags,
  personTimeZones,
  playbackPositions,
  playlistEditors,
  playlistImports,
  playlistSets,
  playlists,
  presenceActionResults,
  presenceKeys,
  presenceLegacyReports,
  presenceSessions,
  queueEntries,
  setAnalysis,
  setAutoTagDecisions,
  setAutoTags,
  setCues,
  setJobs,
  sets,
  detailsReads,
  tracklistAsks,
};

export const people = sqliteTable("people", {
  autoDownload: integer("auto_download", { mode: "boolean" })
    .notNull()
    .default(true),
  filters: text("filters").notNull().default("[]"),
  id: text("id").primaryKey(),
  removed: integer("removed", { mode: "boolean" }).notNull(),
  social: integer("social", { mode: "boolean" }).notNull().default(false),
  username: text("username").notNull(),
});

export const apiKeys = sqliteTable("api_keys", {
  addedAt: text("added_at").notNull(),
  digest: text("digest").notNull().unique(),
  id: text("id").primaryKey(),
  label: text("label").notNull(),
  lastUsedAt: text("last_used_at"),
  personId: text("person_id")
    .notNull()
    .references(() => people.id),
  scope: text("scope", { enum: ["daily", "node"] }).notNull(),
});

export const groupSettings = sqliteTable("group_settings", {
  id: integer("id").primaryKey(),
  passcode: text("passcode"),
});

export const signInCodes = sqliteTable("sign_in_codes", {
  code: text("code").primaryKey(),
  expiresAt: text("expires_at").notNull(),
  personId: text("person_id")
    .notNull()
    .references(() => people.id),
});

export const trustMigrations = sqliteTable("trust_migrations", {
  id: integer("id").primaryKey(),
});
