import type {
  Collection,
  CollectionInput,
  LibraryFilters,
  Playlist,
  SavedSet,
  SaveSetInput,
  SetSource,
} from "@orbis/contracts";
import { SetIdSchema } from "@orbis/contracts";
import { and, asc, count, desc, eq, gte, inArray, ne, sql } from "drizzle-orm";
import { Clock, Context, DateTime, Effect, Layer, Schema } from "effect";

import { albumCues, appleMusicDownloadRefused } from "./apple-music.js";
import { releaseAudio } from "./audio-release.js";
import {
  answersSearch,
  filterByAutoTags,
  leadSuggestions,
} from "./auto-tag-rules.js";
import { currentTags, readSetTags } from "./auto-tags.js";
import type { SetTags } from "./auto-tags.js";
import { boundBatches, insertBatches } from "./db/batches.js";
import {
  detailsReads,
  downloadJobs,
  downloadRequesters,
  libraryEntries,
  listeningTime,
  listens,
  personTimeZones,
  playbackPositions,
  playlistSets,
  playlists,
  setCues,
  sets,
} from "./db/schema.js";
import { Database } from "./db/service.js";
import { DownloadMoves, moveDownload } from "./download-state.js";
import { asLibraryError, LibraryError } from "./errors.js";
import {
  dayIn,
  heavyRotation,
  isTimeZone,
  LISTENING_RANGES,
  listenedBetween,
  windowStart,
} from "./heavy-rotation.js";
import type { ListeningRange, RankingOptions } from "./heavy-rotation.js";
import { HOST_PERSON_ID } from "./identity.js";
import type { PersonRecord } from "./identity.js";
import { makeCollections } from "./library-collections.js";
import {
  MAX_PLAYLISTS_PER_SET,
  MAX_SETS_PER_PLAYLIST,
} from "./library-limits.js";
import { LibraryPerson } from "./library-person.js";
import type { EnrichedMetadata, SourceExtras } from "./metadata.js";
import { forgetTagJobs, forgetTitleJob } from "./set-jobs.js";
import { normalizeSourceUrl } from "./source-url.js";
import { resolveVisibleSet, visibleSetIds } from "./visibility.js";
import type { SourceDetails } from "./ytdlp-metadata.js";

interface LibraryOptions {
  readonly releaseAudio?: (
    id: string
  ) => Effect.Effect<void, LibraryError, Database>;
  readonly people?: () => readonly PersonRecord[];
  /**
   * The Person who reads this Library, whose own Automatic Tags join the shared ones. A friend reads
   * through the owner's Library, so it is set apart from the owner, and unset shows no one's.
   */
  readonly viewerId?: string;
}

const LibrarySettings = Context.Reference<LibraryOptions>(
  "@orbis/LibrarySettings",
  { defaultValue: () => ({}) }
);

type SetRow = typeof sets.$inferSelect;

const extrasColumns = (extras: SourceExtras) => ({
  creatorId: extras.creatorId,
  creatorUrl: extras.creatorUrl,
  description: extras.description,
  detailsState: "filled" as const,
  genre: extras.genre,
  sourceChapters: JSON.stringify(extras.chapters),
  sourceTags: JSON.stringify(extras.tags),
});

const JsonStringArray = Schema.fromJsonString(
  Schema.mutable(Schema.Array(Schema.String))
);

const decodeJsonStringArrayEffect = Schema.decodeUnknownEffect(JsonStringArray);

const TEMPORARY_TITLES: Record<SetSource, string> = {
  "apple-music": "Apple Music mix",
  soundcloud: "SoundCloud track",
  youtube: "YouTube video",
};

/** What follows when a Set whose details could not be read has them after all. */
const detailsArrived = Effect.fn("Library.detailsArrived")(
  function* detailsArrived(tx: typeof Database.Service, id: string) {
    // The row stays: it says when the service last read. A later failure starts afresh.
    yield* tx
      .update(detailsReads)
      .set({ dueAt: sql`${detailsReads.readAt}`, tries: 0 })
      .where(eq(detailsReads.setId, id));
    // The Set's tags were worked out without the details.
    yield* forgetTagJobs(tx, id);
  }
);

const setNotFound = () =>
  new LibraryError({
    message: "Set not found.",
    statusCode: 404,
  });

/**
 * The Sets that answer the words searched for: those named so first, then those that only a tag
 * finds, each in the order given. It is asked of the Sets as their reader gets them, so a Person's
 * own title hides the clean one, and a tag from one Person's Playlists finds a Set for them alone.
 * The Apple app searches its kept library by the same rules, in `LibrarySearch.swift`.
 */
const searchSets = (found: readonly SavedSet[], search: string): SavedSet[] => {
  const wanted = search.trim().toLowerCase();

  const isNamed = ({
    artistLine,
    cleanTitle,
    creator,
    title,
    url,
  }: SavedSet): boolean =>
    [title, cleanTitle, artistLine, creator, url].some(
      (text) => text?.toLowerCase().includes(wanted) ?? false
    );

  const isTagged = ({ autoTags = [] }: SavedSet): boolean =>
    autoTags.some(({ name }) => answersSearch(name, search));

  return [
    ...found.filter(isNamed),
    ...found.filter((set) => !isNamed(set) && isTagged(set)),
  ];
};

const playlistNotFound = () =>
  new LibraryError({
    message: "Playlist not found.",
    statusCode: 404,
  });

const databaseError = () =>
  new LibraryError({
    message: "Could not complete the library request.",
    statusCode: 500,
  });

const playlistCapacityError = () =>
  new LibraryError({
    message: `A playlist can hold at most ${MAX_SETS_PER_PLAYLIST} sets.`,
    statusCode: 400,
  });

const setCapacityError = () =>
  new LibraryError({
    message: `A set can belong to at most ${MAX_PLAYLISTS_PER_SET} playlists.`,
    statusCode: 400,
  });

const toLibraryError = <E>(error: E) =>
  error instanceof LibraryError ? error : databaseError();

const execute = asLibraryError("Could not complete the library request.");

const decodeJsonArray = (value: string) => decodeJsonStringArrayEffect(value);

const normalizeUrl = (value: string) =>
  Effect.try({
    catch: toLibraryError,
    try: () => normalizeSourceUrl(value),
  });

const normalizeTags = (tags: readonly string[]) => [
  ...new Set(
    tags.flatMap((tag) => {
      const normalized = tag.trim().toLowerCase();

      return normalized === "" ? [] : [normalized];
    })
  ),
];

export class Library extends Context.Service<
  Library,
  {
    readonly save: (
      input: SaveSetInput
    ) => Effect.Effect<SavedSet, LibraryError>;
    readonly find: (id: string) => Effect.Effect<SavedSet, LibraryError>;
    readonly findByUrl: (url: string) => Effect.Effect<SavedSet, LibraryError>;
    /** Which of these Source Links are in this Person's Library. */
    readonly savedUrls: (
      urls: readonly string[]
    ) => Effect.Effect<ReadonlySet<string>, LibraryError>;
    /**
     * The Sets with these identifiers, in the order asked for. One that is gone, or that this
     * Person cannot see, is left out: a caller that needs it checks for it.
     */
    readonly byIds: (
      ids: readonly string[]
    ) => Effect.Effect<SavedSet[], LibraryError>;
    /**
     * Saves where this Person is in a Set and credits the Listening Time since the last save.
     * A known `timeZone` from the client becomes this Person's, and draws the day it credits.
     * `savedAt` says when the place was heard, or now without it. A place heard before the one
     * held changes nothing: the Set it answers with then has a later `playbackPositionSavedAt`.
     */
    readonly setPlaybackPosition: (
      id: string,
      seconds: number,
      options?: { readonly savedAt?: number; readonly timeZone?: string }
    ) => Effect.Effect<SavedSet, LibraryError>;
    readonly recordEnrichment: (
      id: string,
      metadata: EnrichedMetadata
    ) => Effect.Effect<SavedSet, LibraryError>;
    readonly recordDetails: (
      id: string,
      details: SourceDetails
    ) => Effect.Effect<void, LibraryError>;
    readonly recordDetailsFailure: (
      id: string
    ) => Effect.Effect<void, LibraryError>;
    readonly recordEnrichmentFailure: (
      id: string
    ) => Effect.Effect<SavedSet, LibraryError>;
    readonly list: (
      filters: LibraryFilters
    ) => Effect.Effect<SavedSet[], LibraryError>;
    readonly updateTags: (
      id: string,
      tags: readonly string[]
    ) => Effect.Effect<SavedSet, LibraryError>;
    readonly updateTitle: (
      id: string,
      title: string
    ) => Effect.Effect<SavedSet, LibraryError>;
    readonly release: (id: string) => Effect.Effect<void, LibraryError>;
    readonly remove: (id: string) => Effect.Effect<SavedSet, LibraryError>;
    readonly tags: Effect.Effect<string[], LibraryError>;
    /** The Sets on Home's Heavy Rotation shelf, most heard first; empty when it is hidden. */
    readonly heavyRotation: (
      range: ListeningRange
    ) => Effect.Effect<SavedSet[], LibraryError>;
    /** This Person's Collections, by name. */
    readonly collections: Effect.Effect<Collection[], LibraryError>;
    readonly createCollection: (
      input: CollectionInput
    ) => Effect.Effect<Collection, LibraryError>;
    readonly updateCollection: (
      id: string,
      input: CollectionInput
    ) => Effect.Effect<Collection, LibraryError>;
    readonly removeCollection: (
      id: string
    ) => Effect.Effect<Collection, LibraryError>;
    /** A Collection's Sets, most heard first. */
    readonly collectionSets: (
      id: string
    ) => Effect.Effect<SavedSet[], LibraryError>;
    readonly playlists: Effect.Effect<Playlist[], LibraryError>;
    readonly createPlaylist: (
      name: string
    ) => Effect.Effect<Playlist, LibraryError>;
    readonly renamePlaylist: (
      id: string,
      name: string
    ) => Effect.Effect<Playlist, LibraryError>;
    readonly deletePlaylist: (
      id: string
    ) => Effect.Effect<Playlist, LibraryError>;
    readonly setPlaylistMembers: (
      id: string,
      setIds: readonly string[]
    ) => Effect.Effect<SavedSet[], LibraryError>;
    readonly setPlaylistMemberships: (
      id: string,
      playlistIds: readonly string[]
    ) => Effect.Effect<SavedSet, LibraryError>;
    readonly queueDownload: (
      id: string
    ) => Effect.Effect<SavedSet, LibraryError>;
    readonly claimDownload: Effect.Effect<SavedSet | null, LibraryError>;
    /** Null when the Download was no longer running: the caller removes its file. */
    readonly finishDownload: (
      id: string,
      audio: { bytes: number; format: string; durationSeconds: number }
    ) => Effect.Effect<SavedSet | null, LibraryError>;
    /** Marks ready a waiting or running Download whose file a node already holds. */
    readonly adoptDownload: (
      id: string,
      audio: { bytes: number; format: string; durationSeconds: number }
    ) => Effect.Effect<SavedSet | null, LibraryError>;
    readonly failDownload: (
      id: string
    ) => Effect.Effect<SavedSet, LibraryError>;
    readonly cancelDownload: (
      id: string
    ) => Effect.Effect<SavedSet, LibraryError>;
    readonly resetStuckDownloads: Effect.Effect<number, LibraryError>;
    /**
     * Releases each ready Set that nobody keeps. A finish and the release after
     * it run in two transactions, so a crash between them leaves such a row.
     */
    readonly releaseUnkeptReady: Effect.Effect<number, LibraryError>;
  }
>()("@orbis/Library") {
  static readonly make = Effect.gen(function* layer() {
    const db = yield* Database;
    const options = yield* LibrarySettings;
    const personId = yield* LibraryPerson;

    const resolve = (id: string) =>
      resolveVisibleSet({
        id,
        people: options.people?.() ?? [],
        personId,
      }).pipe(Effect.provideService(Database, db));

    const release = Effect.fn("Library.release")((id: string) =>
      (options.releaseAudio ?? releaseAudio)(id).pipe(
        Effect.provideService(Database, db)
      )
    );

    const entryFor = (setId: string) =>
      db
        .select()
        .from(libraryEntries)
        .where(
          and(
            eq(libraryEntries.personId, personId),
            eq(libraryEntries.setId, setId)
          )
        )
        .limit(1);

    const listenStats = db
      .select({
        finishCount: sql<number>`COUNT(${listens.finishedAt})`.as(
          "finish_count"
        ),
        lastListenedAt: sql<
          string | null
        >`MAX(CASE WHEN ${listens.startKnown} = 1 THEN ${listens.startedAt} END)`.as(
          "last_listened_at"
        ),
        listenCount: sql<number>`COUNT(*)`.as("listen_count"),
        setId: listens.setId,
      })
      .from(listens)
      .where(eq(listens.personId, personId))
      .groupBy(listens.setId)
      .as("listen_stats");

    // Each Set with this Person's entry, position, listen totals and playlists, in one read.
    // bounded-read: each caller bounds it: one ID, a batch of IDs, a Playlist's members, or the Library list.
    const builtSets = () =>
      db
        .select({
          entrySavedAt: libraryEntries.savedAt,
          entryTags: libraryEntries.tags,
          entryTitleOverride: libraryEntries.titleOverride,
          finishCount: listenStats.finishCount,
          lastListenedAt: listenStats.lastListenedAt,
          listenCount: listenStats.listenCount,
          playlistIds: sql<string>`(
              SELECT COALESCE(
                json_group_array(${playlistSets.playlistId} ORDER BY ${playlistSets.playlistId}),
                '[]'
              )
              FROM ${playlistSets}
              INNER JOIN ${playlists} ON ${playlists.id} = ${playlistSets.playlistId}
              WHERE ${playlistSets.setId} = ${sets.id} AND ${playlists.creatorId} = ${personId}
            )`,
          positionSavedAt: playbackPositions.savedAt,
          positionSeconds: playbackPositions.seconds,
          set: sets,
        })
        .from(sets)
        .leftJoin(
          libraryEntries,
          and(
            eq(libraryEntries.setId, sets.id),
            eq(libraryEntries.personId, personId)
          )
        )
        .leftJoin(
          playbackPositions,
          and(
            eq(playbackPositions.setId, sets.id),
            eq(playbackPositions.personId, personId)
          )
        )
        .leftJoin(listenStats, eq(listenStats.setId, sets.id))
        .$dynamic();

    type BuiltSet = Omit<
      Effect.Success<ReturnType<typeof builtSets>>[number],
      "set"
    >;

    const buildSavedSet = Effect.fn("Library.buildSavedSet")(function* build(
      row: SetRow,
      built: BuiltSet,
      setTags: SetTags | undefined
    ) {
      const tags = yield* decodeJsonArray(
        built.entryTags ?? (personId === "host" ? row.tags : "[]")
      );

      // The source details stay on the server; the client contract does not carry them.
      const {
        artistLine,
        cleanTitle,
        creatorUrl: _creatorUrl,
        description: _description,
        detailsState: _detailsState,
        tracklistRunId: _tracklistRunId,
        tracklistRunStartedAt: _tracklistRunStartedAt,
        tracklistSource: _tracklistSource,
        genre: _genre,
        hostRemoved: _hostRemoved,
        sourceChapters: _sourceChapters,
        sourceTags: _sourceTags,
        ...visible
      } = row;

      const titleEditedByUser =
        built.entrySavedAt === null
          ? personId === "host" && row.titleEditedByUser
          : built.entryTitleOverride !== null;

      return {
        ...visible,
        // The Person's own title always wins, so the clean one is not offered beside it.
        ...(cleanTitle !== null &&
          !titleEditedByUser && { artistLine, cleanTitle }),
        autoTags: setTags?.autoTags ?? [],
        ...(setTags && setTags.bpm !== null && { bpm: setTags.bpm }),
        createdAt: built.entrySavedAt ?? row.createdAt,
        finishCount: built.finishCount ?? 0,
        id: SetIdSchema.make(row.id),
        lastListenedAt: built.lastListenedAt,
        leadSuggestions: leadSuggestions(
          (setTags?.suggestedAutoTags ?? []).filter(
            ({ origin }) =>
              options.viewerId === HOST_PERSON_ID || origin === "playlists"
          )
        ),
        listenCount: built.listenCount ?? 0,
        ...(built.positionSavedAt !== null && {
          playbackPositionSavedAt: built.positionSavedAt,
        }),
        playbackPositionSeconds: built.positionSeconds ?? 0,
        playlistIds: yield* decodeJsonArray(built.playlistIds),
        tags,
        title: built.entryTitleOverride ?? row.title,
        titleEditedByUser,
      };
    });

    const tagsOf = (ids: readonly string[]) =>
      readSetTags(ids, options.viewerId).pipe(
        Effect.provideService(Database, db)
      );

    const buildAll = Effect.fn("Library.buildAll")(function* buildAll(
      rows: readonly (BuiltSet & { set: SetRow })[]
    ) {
      const setTags = yield* tagsOf(rows.map(({ set }) => set.id));

      return yield* Effect.forEach(
        rows,
        (built) => buildSavedSet(built.set, built, setTags.get(built.set.id)),
        { concurrency: 1 }
      );
    });

    const hydrateSet = Effect.fn("Library.hydrateSet")(function* hydrate(
      row: SetRow
    ) {
      const [built] = yield* builtSets().where(eq(sets.id, row.id)).limit(1);

      if (!built) {
        return yield* setNotFound();
      }

      return yield* buildSavedSet(
        row,
        built,
        (yield* tagsOf([row.id])).get(row.id)
      );
    });

    const findRow = (id: string) =>
      db.select().from(sets).where(eq(sets.id, id)).limit(1);

    const ensureEntry = Effect.fn("Library.ensureEntry")(
      function* ensureEntryEffect(id: string) {
        const [existing] = yield* entryFor(id);

        if (existing) {
          return existing;
        }

        if (personId !== "host") {
          return yield* Effect.fail(setNotFound());
        }

        const [row] = yield* findRow(id);

        if (!row || row.hostRemoved) {
          return yield* Effect.fail(setNotFound());
        }

        const [other] = yield* db
          .select({ personId: libraryEntries.personId })
          .from(libraryEntries)
          .where(eq(libraryEntries.setId, id))
          .limit(1);

        if (other) {
          return yield* Effect.fail(setNotFound());
        }

        const [entry] = yield* db
          .insert(libraryEntries)
          .values({
            personId,
            savedAt: row.createdAt,
            setId: id,
            tags: row.tags,
            titleOverride: row.titleEditedByUser ? row.title : null,
          })
          .onConflictDoNothing()
          .returning();

        if (!entry) {
          return yield* Effect.fail(databaseError());
        }

        return entry;
      }
    );

    const findSavedSet = Effect.fn("Library.findSavedSet")(
      function* findSavedSetEffect(id: string) {
        yield* ensureEntry(id);
        const [row] = yield* findRow(id);

        if (!row) {
          return yield* Effect.fail(setNotFound());
        }

        return yield* hydrateSet(row);
      }
    );

    const save = Effect.fn("Library.save")((input: SaveSetInput) =>
      execute(
        Effect.gen(function* saveSetEffect() {
          const { source, url } = yield* normalizeUrl(input.url);
          const title = input.title?.trim() ?? "";
          const tags = normalizeTags(input.tags);

          const savedRow = yield* db.transaction((tx) =>
            Effect.gen(function* saveEntryTransaction() {
              let [row] = yield* tx
                .select()
                .from(sets)
                .where(eq(sets.url, url))
                .limit(1);

              if (!row) {
                const [inserted] = yield* tx
                  .insert(sets)
                  .values({
                    createdAt: DateTime.formatIso(yield* DateTime.now),
                    hostRemoved: personId !== "host",
                    id: crypto.randomUUID(),
                    source,
                    tags: "[]",
                    title: TEMPORARY_TITLES[source],
                    titleEditedByUser: false,
                    url,
                  })
                  .onConflictDoNothing()
                  .returning();

                [row] = inserted
                  ? [inserted]
                  : yield* tx
                      .select()
                      .from(sets)
                      .where(eq(sets.url, url))
                      .limit(1);
              }

              if (!row) {
                return yield* Effect.fail(databaseError());
              }

              if (personId === "host" && row.hostRemoved) {
                yield* tx
                  .update(sets)
                  .set({ hostRemoved: false })
                  .where(eq(sets.id, row.id));
              }

              const [entry] = yield* tx
                .insert(libraryEntries)
                .values({
                  personId,
                  savedAt: DateTime.formatIso(yield* DateTime.now),
                  setId: row.id,
                  tags: JSON.stringify(tags),
                  titleOverride: title === "" ? null : title,
                })
                .onConflictDoNothing()
                .returning();

              if (!entry) {
                return yield* Effect.fail(
                  new LibraryError({
                    message: "This set is already in your library.",
                    statusCode: 409,
                  })
                );
              }

              return row;
            })
          );

          return yield* hydrateSet(savedRow);
        })
      )
    );

    const list = Effect.fn("Library.list")((filters: LibraryFilters) =>
      execute(
        Effect.gen(function* listSetsEffect() {
          const { playlistId } = filters;

          const selection = {
            maxBpm: filters.maxBpm,
            minBpm: filters.minBpm,
            tags: yield* currentTags(
              filters.autoTags ?? [],
              options.viewerId
            ).pipe(Effect.provideService(Database, db)),
          };

          const narrowed = (found: readonly SavedSet[]) =>
            filterByAutoTags(searchSets(found, filters.q ?? ""), selection);

          const conditions =
            playlistId !== undefined && playlistId !== ""
              ? []
              : [
                  sql`(${libraryEntries.personId} IS NOT NULL OR (${personId} = 'host' AND ${sets.hostRemoved} = 0 AND NOT EXISTS (
                SELECT 1 FROM ${libraryEntries} AS held
                WHERE held.set_id = ${sets.id}
              )))`,
                ];

          const entryTags = sql`coalesce(${libraryEntries.tags}, ${sets.tags})`;

          if (filters.creatorId !== undefined && filters.creatorId !== "") {
            conditions.push(eq(sets.creatorId, filters.creatorId));
          }

          if (filters.source !== undefined) {
            conditions.push(eq(sets.source, filters.source));
          }

          for (const tag of filters.tags ?? []) {
            conditions.push(
              sql`EXISTS (
                  SELECT 1 FROM json_each(${entryTags})
                  WHERE value = ${tag.trim().toLowerCase()}
                )`
            );
          }

          if (playlistId !== undefined && playlistId !== "") {
            const playlist = yield* db
              .select({ id: playlists.id })
              .from(playlists)
              .where(
                and(
                  eq(playlists.id, playlistId),
                  eq(playlists.creatorId, personId)
                )
              )
              .limit(1);

            if (!playlist[0]) {
              return yield* Effect.fail(playlistNotFound());
            }

            return narrowed(
              yield* buildAll(
                yield* builtSets()
                  .innerJoin(playlistSets, eq(playlistSets.setId, sets.id))
                  .where(
                    and(...conditions, eq(playlistSets.playlistId, playlistId))
                  )
                  .orderBy(asc(playlistSets.position))
              )
            );
          }

          return narrowed(
            yield* buildAll(
              yield* builtSets()
                .where(and(...conditions))
                .orderBy(
                  desc(
                    sql`coalesce(${libraryEntries.savedAt}, ${sets.createdAt})`
                  ),
                  desc(sql`${sets}.rowid`)
                )
            )
          );
        })
      )
    );

    const updateTags = Effect.fn("Library.updateTags")(
      (id: string, tags: readonly string[]) =>
        execute(
          Effect.gen(function* updateTagsEffect() {
            yield* ensureEntry(id);

            const [entry] = yield* db
              .update(libraryEntries)
              .set({ tags: JSON.stringify(normalizeTags(tags)) })
              .where(
                and(
                  eq(libraryEntries.personId, personId),
                  eq(libraryEntries.setId, id)
                )
              )
              .returning();

            if (!entry) {
              return yield* Effect.fail(setNotFound());
            }

            return yield* findSavedSet(id);
          })
        )
    );

    const updateTitle = Effect.fn("Library.updateTitle")(
      (id: string, title: string) =>
        execute(
          Effect.gen(function* updateTitleEffect() {
            yield* ensureEntry(id);
            const trimmedTitle = title.trim();

            if (trimmedTitle === "") {
              return yield* Effect.fail(
                new LibraryError({
                  message: "Enter a title for this set.",
                  statusCode: 400,
                })
              );
            }

            const [entry] = yield* db
              .update(libraryEntries)
              .set({ titleOverride: trimmedTitle })
              .where(
                and(
                  eq(libraryEntries.personId, personId),
                  eq(libraryEntries.setId, id)
                )
              )
              .returning();

            if (!entry) {
              return yield* Effect.fail(setNotFound());
            }

            return yield* findSavedSet(id);
          })
        )
    );

    const find = Effect.fn("Library.find")((id: string) =>
      execute(resolve(id).pipe(Effect.flatMap((row) => hydrateSet(row))))
    );

    const findByUrl = Effect.fn("Library.findByUrl")((value: string) =>
      execute(
        Effect.gen(function* findByUrlEffect() {
          const { url } = yield* normalizeUrl(value);

          const [row] = yield* db
            .select({ id: sets.id })
            .from(sets)
            .where(eq(sets.url, url))
            .limit(1);

          if (!row) {
            return yield* Effect.fail(setNotFound());
          }

          return yield* find(row.id);
        })
      )
    );

    const savedUrls = Effect.fn("Library.savedUrls")(
      (urls: readonly string[]) =>
        execute(
          Effect.gen(function* savedUrlsEffect() {
            if (urls.length === 0) {
              return new Set<string>();
            }

            // bounded-read: sets.url is unique and a Person has one entry for each Set, so one row at most for each URL.
            const rows = yield* db
              .select({ url: sets.url })
              .from(libraryEntries)
              .innerJoin(sets, eq(sets.id, libraryEntries.setId))
              .where(
                and(
                  eq(libraryEntries.personId, personId),
                  inArray(sets.url, [...urls])
                )
              );

            return new Set(rows.map((row) => row.url));
          })
        )
    );

    const byIds = Effect.fn("Library.byIds")((ids: readonly string[]) =>
      execute(
        Effect.gen(function* byIdsEffect() {
          if (ids.length === 0) {
            return [];
          }

          // `builtSets` binds the Person 4 times, then one value for each ID.
          const batches = yield* Effect.forEach(
            boundBatches([...new Set(ids)], { fixed: 4, perValue: 1 }),
            (batch) => builtSets().where(inArray(sets.id, batch)),
            { concurrency: 1 }
          );

          const rows = batches.flat();

          const visible = yield* visibleSetIds({
            people: options.people?.() ?? [],
            personId,
            rows: rows.map((row) => row.set),
          }).pipe(Effect.provideService(Database, db));

          const found = new Map(
            rows
              .filter((row) => visible.has(row.set.id))
              .map((row) => [row.set.id, row])
          );

          const setTags = yield* tagsOf([...found.keys()]);

          return yield* Effect.forEach(
            ids.flatMap((id) => found.get(id) ?? []),
            (built) =>
              buildSavedSet(built.set, built, setTags.get(built.set.id)),
            { concurrency: 1 }
          );
        })
      )
    );

    // A position past the end of the Set is not a place to resume from, and a fraction of a
    // second is not a value the app can read back, so both are settled here rather than stored
    // and explained later.
    const setPlaybackPosition = Effect.fn("Library.setPlaybackPosition")(
      (
        id: string,
        seconds: number,
        {
          savedAt,
          timeZone,
        }: { readonly savedAt?: number; readonly timeZone?: string } = {}
      ) =>
        execute(
          Effect.gen(function* setPlaybackPositionEffect() {
            const current = yield* resolve(id);
            const wanted = Math.max(seconds, 0);

            const bounded = Math.round(
              current.durationSeconds === null
                ? wanted
                : Math.min(wanted, current.durationSeconds)
            );

            // One transaction, so two saves at once cannot both credit the same step.
            yield* db.transaction((tx) =>
              Effect.gen(function* savePositionTransaction() {
                const now = yield* Clock.currentTimeMillis;
                const at = Math.min(savedAt ?? now, now);

                const [previous] = yield* tx
                  .select({
                    savedAt: playbackPositions.savedAt,
                    seconds: playbackPositions.seconds,
                  })
                  .from(playbackPositions)
                  .where(
                    and(
                      eq(playbackPositions.personId, personId),
                      eq(playbackPositions.setId, id)
                    )
                  )
                  .limit(1);

                // The place held was heard later, here or on another device.
                if (savedAt !== undefined && at < (previous?.savedAt ?? 0)) {
                  return;
                }

                yield* tx
                  .insert(playbackPositions)
                  .values({
                    personId,
                    savedAt: at,
                    seconds: bounded,
                    setId: id,
                  })
                  .onConflictDoUpdate({
                    set: { savedAt: at, seconds: bounded },
                    target: [
                      playbackPositions.personId,
                      playbackPositions.setId,
                    ],
                  });

                const heard = listenedBetween(
                  previous?.seconds ?? 0,
                  bounded,
                  previous === undefined || previous.savedAt === null
                    ? null
                    : (at - previous.savedAt) / 1000
                );

                // A time zone this runtime does not know is dropped rather than refused, so a
                // client's odd zone name never costs it the saved position.
                if (timeZone !== undefined && isTimeZone(timeZone)) {
                  yield* tx
                    .insert(personTimeZones)
                    .values({ personId, timeZone })
                    .onConflictDoUpdate({
                      set: { timeZone },
                      target: personTimeZones.personId,
                    });
                }

                if (heard > 0) {
                  const [stored] = yield* tx
                    .select({ timeZone: personTimeZones.timeZone })
                    .from(personTimeZones)
                    .where(eq(personTimeZones.personId, personId))
                    .limit(1);

                  yield* tx
                    .insert(listeningTime)
                    .values({
                      day: dayIn(at, stored?.timeZone ?? null),
                      personId,
                      seconds: heard,
                      setId: id,
                    })
                    .onConflictDoUpdate({
                      set: {
                        seconds: sql`${listeningTime.seconds} + ${heard}`,
                      },
                      target: [
                        listeningTime.personId,
                        listeningTime.day,
                        listeningTime.setId,
                      ],
                    });
                }
              })
            );

            return yield* hydrateSet(current);
          })
        )
    );

    const recordEnrichment = Effect.fn("Library.recordEnrichment")(
      (id: string, metadata: EnrichedMetadata) =>
        execute(
          Effect.gen(function* recordEnrichmentEffect() {
            const { songs } = metadata;

            const row = yield* db.transaction((tx) =>
              Effect.gen(function* recordEnrichmentRows() {
                const [before] = yield* tx
                  .select({
                    creator: sets.creator,
                    detailsState: sets.detailsState,
                    title: sets.title,
                  })
                  .from(sets)
                  .where(eq(sets.id, id))
                  .limit(1);

                // The clean title was read from the old words, so new words need a new one.
                const renamed =
                  before?.title !== metadata.title ||
                  before.creator !== metadata.creator;

                if (renamed) {
                  yield* forgetTitleJob(tx, id);
                }

                if (metadata.extras && before?.detailsState === "failed") {
                  yield* detailsArrived(tx, id);
                }

                const [updated] = yield* tx
                  .update(sets)
                  .set({
                    artworkLargeUrl: metadata.artworkLargeUrl,
                    artworkUrl: metadata.artworkUrl,
                    creator: metadata.creator,
                    durationSeconds: metadata.durationSeconds,
                    // A retry that yt-dlp could not answer keeps the details an earlier run stored.
                    ...(metadata.extras && extrasColumns(metadata.extras)),
                    // An album's songs are its Tracklist, so the Set needs no later read.
                    ...(songs && {
                      detailsState: "filled" as const,
                      tracklistState: "ready" as const,
                    }),
                    metadataState: "enriched",
                    releasedAt: metadata.releasedAt,
                    title: metadata.title,
                    ...(renamed && {
                      artistLine: null,
                      cleanTitle: null,
                      titleFacts: null,
                    }),
                  })
                  .where(eq(sets.id, id))
                  .returning();

                // The Host's pasted Tracklist outranks the album's songs.
                if (updated && songs && updated.tracklistSource === "versos") {
                  yield* tx.delete(setCues).where(eq(setCues.setId, id));

                  for (const batch of insertBatches(
                    setCues,
                    albumCues(id, songs)
                  )) {
                    yield* tx.insert(setCues).values(batch);
                  }
                }

                return updated;
              })
            );

            if (!row) {
              return yield* Effect.fail(setNotFound());
            }

            return yield* hydrateSet(row);
          })
        )
    );

    // The provider's own values stay: a Set is filled where it has a gap, never overwritten.
    const recordDetails = Effect.fn("Library.recordDetails")(
      (id: string, details: SourceDetails) =>
        execute(
          db.transaction((tx) =>
            Effect.gen(function* recordDetailsEffect() {
              const [before] = yield* tx
                .select({
                  creator: sets.creator,
                  detailsState: sets.detailsState,
                })
                .from(sets)
                .where(eq(sets.id, id))
                .limit(1);

              if (!before) {
                return yield* Effect.fail(setNotFound());
              }

              yield* tx
                .update(sets)
                .set({
                  ...extrasColumns(details),
                  artworkLargeUrl: sql`coalesce(${sets.artworkLargeUrl}, ${details.thumbnailUrl})`,
                  artworkUrl: sql`coalesce(${sets.artworkUrl}, ${details.thumbnailUrl})`,
                  creator: sql`coalesce(${sets.creator}, ${details.creator})`,
                  durationSeconds: sql`coalesce(${sets.durationSeconds}, ${details.durationSeconds})`,
                  releasedAt: sql`coalesce(${sets.releasedAt}, ${details.releasedAt})`,
                })
                .where(eq(sets.id, id));

              if (before.detailsState !== "failed") {
                return;
              }

              yield* detailsArrived(tx, id);

              if (before.creator === null && details.creator !== null) {
                yield* forgetTitleJob(tx, id);
              }
            })
          )
        )
    );

    // Versos scans the description the details read brings, so a Tracklist that waited for it
    // fails with it: the clients then offer Try again, which reads the details again. A
    // Tracklist with a run or an answer keeps its state, and a Set keeps the details it has.
    const recordDetailsFailure = Effect.fn("Library.recordDetailsFailure")(
      (id: string) =>
        execute(
          db
            .update(sets)
            .set({ detailsState: "failed" })
            .where(and(eq(sets.id, id), ne(sets.detailsState, "filled")))
        ).pipe(Effect.asVoid)
    );

    const recordEnrichmentFailure = Effect.fn(
      "Library.recordEnrichmentFailure"
    )((id: string) =>
      execute(
        Effect.gen(function* recordEnrichmentFailureEffect() {
          const rows = yield* db
            .update(sets)
            .set({ metadataState: "failed" })
            .where(eq(sets.id, id))
            .returning();

          const [row] = rows;

          if (!row) {
            return yield* Effect.fail(setNotFound());
          }

          return yield* hydrateSet(row);
        })
      )
    );

    const remove = Effect.fn("Library.remove")((id: string) =>
      execute(
        Effect.gen(function* removeEffect() {
          yield* ensureEntry(id);
          const saved = yield* findSavedSet(id);
          yield* db.transaction((tx) =>
            Effect.gen(function* removeTransaction() {
              yield* tx
                .delete(libraryEntries)
                .where(
                  and(
                    eq(libraryEntries.personId, personId),
                    eq(libraryEntries.setId, id)
                  )
                );

              if (personId === "host") {
                yield* tx
                  .update(sets)
                  .set({ hostRemoved: true })
                  .where(eq(sets.id, id));
              }
            })
          );
          yield* release(id);

          return saved;
        })
      )
    );

    const queueDownload = Effect.fn("Library.queueDownload")((id: string) =>
      execute(
        Effect.gen(function* queueDownloadEffect() {
          const row = yield* db.transaction((tx) =>
            Effect.gen(function* enqueue() {
              const [current] = yield* tx
                .select()
                .from(sets)
                .where(eq(sets.id, id))
                .limit(1);

              if (!current) {
                return yield* Effect.fail(setNotFound());
              }

              if (current.source === "apple-music") {
                return yield* Effect.fail(appleMusicDownloadRefused());
              }

              if (
                !["none", "failed", "canceled"].includes(current.downloadState)
              ) {
                return current;
              }

              const [waiting] = yield* tx
                .select({ value: count() })
                .from(downloadJobs)
                .innerJoin(sets, eq(sets.id, downloadJobs.setId))
                .where(
                  and(
                    eq(downloadJobs.personId, personId),
                    eq(sets.downloadState, "queued")
                  )
                );

              if (waiting && waiting.value >= 20) {
                return yield* Effect.fail(
                  new LibraryError({
                    message:
                      "You can have at most 20 Downloads waiting. Try again after one starts.",
                    statusCode: 429,
                  })
                );
              }

              yield* tx
                .insert(downloadRequesters)
                .values({ personId })
                .onConflictDoNothing();
              yield* tx.delete(downloadJobs).where(eq(downloadJobs.setId, id));
              yield* tx.insert(downloadJobs).values({
                personId,
                queuedAt: DateTime.formatIso(yield* DateTime.now),
                setId: id,
              });

              const [queued] = yield* moveDownload(
                tx,
                DownloadMoves.queue,
                eq(sets.id, id)
              );

              if (!queued) {
                return yield* Effect.fail(setNotFound());
              }

              return queued;
            })
          );

          return yield* hydrateSet(row);
        })
      )
    );

    const claimDownload = execute(
      Effect.gen(function* claimDownloadEffect() {
        const row = yield* db.transaction((tx) =>
          Effect.gen(function* claim() {
            const [next] = yield* tx
              .select({
                personId: downloadJobs.personId,
                setId: downloadJobs.setId,
              })
              .from(downloadJobs)
              .innerJoin(sets, eq(sets.id, downloadJobs.setId))
              .innerJoin(
                downloadRequesters,
                eq(downloadRequesters.personId, downloadJobs.personId)
              )
              .where(eq(sets.downloadState, "queued"))
              .orderBy(
                asc(downloadRequesters.lastServed),
                asc(downloadJobs.sequence)
              )
              .limit(1);

            if (!next) {
              return null;
            }

            yield* tx
              .update(downloadRequesters)
              .set({
                lastServed: sql`(SELECT COALESCE(MAX(last_served), 0) + 1 FROM download_requesters)`,
              })
              .where(eq(downloadRequesters.personId, next.personId));

            const [claimed] = yield* moveDownload(
              tx,
              DownloadMoves.claim,
              eq(sets.id, next.setId)
            );

            return claimed ?? null;
          })
        );

        return row ? yield* hydrateSet(row) : null;
      })
    ).pipe(Effect.withSpan("Library.claimDownload"));

    // Null when the move lost to a cancel or a release: the caller removes the file.
    const settleReady = (
      name: string,
      move: typeof DownloadMoves.finish | typeof DownloadMoves.adopt
    ) =>
      Effect.fn(name)(
        (
          id: string,
          audio: { bytes: number; format: string; durationSeconds: number }
        ) =>
          execute(
            Effect.gen(function* finishDownloadEffect() {
              // Whole seconds: SQLite keeps the fraction under INTEGER affinity, and
              // the app decodes an integer, so a fraction would unreadable the library.
              const [row] = yield* moveDownload(
                db,
                move(audio),
                eq(sets.id, id),
                { durationSeconds: Math.round(audio.durationSeconds) }
              );

              return row ? yield* hydrateSet(row) : null;
            })
          )
      );

    const finishDownload = settleReady(
      "Library.finishDownload",
      DownloadMoves.finish
    );

    const adoptDownload = settleReady(
      "Library.adoptDownload",
      DownloadMoves.adopt
    );

    const failDownload = Effect.fn("Library.failDownload")((id: string) =>
      execute(
        Effect.gen(function* failDownloadEffect() {
          const [failed] = yield* moveDownload(
            db,
            DownloadMoves.fail,
            eq(sets.id, id)
          );

          if (failed) {
            return yield* hydrateSet(failed);
          }

          return yield* findSavedSet(id);
        })
      )
    );

    // Finished downloads are kept: canceling a ready set is a conflict, not a delete.
    // The app reports a 409 as a duplicate library entry, so a finished download
    // that cannot be canceled answers 400 with its own sentence.
    const cancelDownload = Effect.fn("Library.cancelDownload")((id: string) =>
      execute(
        Effect.gen(function* cancelDownloadEffect() {
          const canceled = yield* db.transaction((tx) =>
            Effect.gen(function* cancel() {
              // Any Person who sees a Set may ask for its Download (ADR 0010);
              // only the one who asked, or the Host, may take it away from the
              // others while it is still in flight. A finished one answers the
              // 400 below.
              const [job] = yield* tx
                .select({
                  personId: downloadJobs.personId,
                  state: sets.downloadState,
                })
                .from(downloadJobs)
                .innerJoin(sets, eq(sets.id, downloadJobs.setId))
                .where(eq(downloadJobs.setId, id))
                .limit(1);

              if (
                job &&
                job.state !== "ready" &&
                job.personId !== personId &&
                personId !== "host"
              ) {
                return yield* Effect.fail(
                  new LibraryError({
                    message:
                      "Only the Person who asked for this Download, or the Host, can cancel it.",
                    statusCode: 403,
                  })
                );
              }

              const [row] = yield* moveDownload(
                tx,
                DownloadMoves.cancel,
                eq(sets.id, id)
              );

              return row ?? null;
            })
          );

          if (canceled) {
            return yield* hydrateSet(canceled);
          }

          yield* resolve(id);

          return yield* Effect.fail(
            new LibraryError({
              message: "This set is already downloaded.",
              statusCode: 400,
            })
          );
        })
      )
    );

    // A restart must not leave a download stuck mid-flight: whatever was running
    // when the process died goes back to queued and the worker picks it up again.
    const resetStuckDownloads = execute(
      Effect.gen(function* resetStuckDownloadsEffect() {
        yield* moveDownload(db, DownloadMoves.requeue);
        yield* db.run(
          sql`INSERT OR IGNORE INTO download_requesters (person_id) VALUES ('host')`
        );
        yield* db.run(sql`INSERT INTO download_jobs (set_id, person_id)
              SELECT id, 'host' FROM sets
              WHERE download_state = 'queued' AND id NOT IN (SELECT set_id FROM download_jobs)
              ORDER BY created_at, id`);

        const [queued] = yield* db
          .select({ total: count() })
          .from(sets)
          .where(eq(sets.downloadState, "queued"));

        return queued?.total ?? 0;
      })
    ).pipe(Effect.withSpan("Library.resetStuckDownloads"));

    const releaseUnkeptReady = execute(
      Effect.gen(function* releaseUnkeptReadyEffect() {
        // bounded-read: the worker finishes one Download at a time, so each crash leaves one row at most.
        const unkept = yield* db.all<{ readonly id: string }>(sql`
          SELECT id FROM sets
          WHERE download_state = 'ready'
            AND id NOT IN (SELECT set_id FROM library_entries)
            AND id NOT IN (SELECT set_id FROM playlist_sets)
            AND id NOT IN (SELECT set_id FROM queue_entries)
        `);

        yield* Effect.forEach(
          unkept,
          (set: { readonly id: string }) => release(set.id),
          { concurrency: 1 }
        );

        return unkept.length;
      })
    ).pipe(Effect.withSpan("Library.releaseUnkeptReady"));

    const tags = Effect.suspend(() =>
      execute(
        db
          // bounded-read: the tag filter lists every tag the Person uses; each entry holds 20 at most.
          .all<{ readonly tag: string }>(sql`
          SELECT DISTINCT value AS tag
          FROM ${libraryEntries}, json_each(${libraryEntries.tags})
          WHERE ${libraryEntries.personId} = ${personId}
          ORDER BY tag
        `)
          .pipe(Effect.map((rows) => rows.map((row) => row.tag)))
      )
    ).pipe(Effect.withSpan("Library.tags"));

    /**
     * The Sets heard most over a range, ranked by `heavyRotation`. A Collection narrows the days
     * it ranks to the Sets its filter admits and asks the ranking for its own minimums; Heavy
     * Rotation passes no filter.
     */
    const rankedSets = (
      range: ListeningRange,
      filter?: Pick<Collection, "creatorId" | "source" | "tag">,
      ranking?: RankingOptions
    ) =>
      execute(
        Effect.gen(function* rankedSetsEffect() {
          const [stored] = yield* db
            .select({ timeZone: personTimeZones.timeZone })
            .from(personTimeZones)
            .where(eq(personTimeZones.personId, personId))
            .limit(1);

          const today = dayIn(
            yield* Clock.currentTimeMillis,
            stored?.timeZone ?? null
          );

          const entryTags = sql`coalesce(${libraryEntries.tags}, ${sets.tags})`;

          const conditions = [
            eq(listeningTime.personId, personId),
            gte(listeningTime.day, windowStart(today, range)),
          ];

          const source = filter?.source ?? null;
          const creatorId = filter?.creatorId ?? null;
          const tag = filter?.tag ?? null;

          if (source !== null) {
            conditions.push(eq(sets.source, source));
          }

          if (creatorId !== null) {
            conditions.push(eq(sets.creatorId, creatorId));
          }

          if (tag !== null) {
            conditions.push(
              sql`EXISTS (SELECT 1 FROM json_each(${entryTags}) WHERE value = ${tag})`
            );
          }

          // One row for each Set heard on each day of the range, kept to the Sets still in
          // this Person's Library, so a removed Set leaves no gap. The limit only guards a
          // pathological day count; a person hears a few Sets a day.
          const days = yield* db
            .select({
              day: listeningTime.day,
              seconds: listeningTime.seconds,
              setId: listeningTime.setId,
            })
            .from(listeningTime)
            .innerJoin(
              libraryEntries,
              and(
                eq(libraryEntries.personId, listeningTime.personId),
                eq(libraryEntries.setId, listeningTime.setId)
              )
            )
            .innerJoin(sets, eq(sets.id, listeningTime.setId))
            .where(and(...conditions))
            .orderBy(desc(listeningTime.day))
            .limit(LISTENING_RANGES[range].days * 200);

          return yield* byIds(heavyRotation(days, today, range, ranking));
        })
      );

    const heavyRotationSets = Effect.fn("Library.heavyRotation")(
      (range: ListeningRange) => rankedSets(range)
    );

    const collectionsApi = makeCollections({ db, personId, rankedSets });

    const playlistsList = Effect.suspend(() =>
      // bounded-read: the Playlists screen lists every Playlist the Person made.
      execute(
        db
          .select({
            createdAt: playlists.createdAt,
            id: playlists.id,
            name: playlists.name,
            setCount: sql<number>`(
                SELECT COUNT(*)
                FROM ${playlistSets}
                WHERE ${playlistSets.playlistId} = ${playlists.id}
              )`,
          })
          .from(playlists)
          .where(eq(playlists.creatorId, personId))
          .orderBy(asc(sql`${playlists.name} COLLATE NOCASE`))
      )
    ).pipe(Effect.withSpan("Library.playlists"));

    const createPlaylist = Effect.fn("Library.createPlaylist")((name: string) =>
      execute(
        Effect.gen(function* createPlaylistEffect() {
          const trimmedName = name.trim();

          if (trimmedName === "") {
            return yield* Effect.fail(
              new LibraryError({
                message: "Enter a playlist name.",
                statusCode: 400,
              })
            );
          }

          const playlist = {
            createdAt: DateTime.formatIso(yield* DateTime.now),
            id: crypto.randomUUID(),
            name: trimmedName,
            setCount: 0,
          } satisfies Playlist;

          const inserted = yield* db
            .insert(playlists)
            .values({
              createdAt: playlist.createdAt,
              creatorId: personId,
              id: playlist.id,
              name: playlist.name,
            })
            .onConflictDoNothing()
            .returning();

          if (!inserted[0]) {
            return yield* Effect.fail(
              new LibraryError({
                message: "A playlist with this name already exists.",
                statusCode: 409,
              })
            );
          }

          return playlist;
        })
      )
    );

    const renamePlaylist = Effect.fn("Library.renamePlaylist")(
      (id: string, name: string) =>
        execute(
          Effect.gen(function* renamePlaylistEffect() {
            const trimmedName = name.trim();

            if (trimmedName === "") {
              return yield* Effect.fail(
                new LibraryError({
                  message: "Enter a playlist name.",
                  statusCode: 400,
                })
              );
            }

            const playlist = yield* db
              .select({ id: playlists.id })
              .from(playlists)
              .where(
                and(eq(playlists.id, id), eq(playlists.creatorId, personId))
              )
              .limit(1);

            if (!playlist[0]) {
              return yield* Effect.fail(playlistNotFound());
            }

            const taken = yield* db
              .select({ id: playlists.id })
              .from(playlists)
              .where(
                and(
                  sql`lower(${playlists.name}) = ${trimmedName.toLowerCase()}`,
                  eq(playlists.creatorId, personId),
                  ne(playlists.id, id)
                )
              )
              .limit(1);

            if (taken[0]) {
              return yield* Effect.fail(
                new LibraryError({
                  message: "A playlist with this name already exists.",
                  statusCode: 409,
                })
              );
            }

            const [row] = yield* db
              .update(playlists)
              .set({ name: trimmedName })
              .where(
                and(eq(playlists.id, id), eq(playlists.creatorId, personId))
              )
              .returning({
                createdAt: playlists.createdAt,
                id: playlists.id,
                name: playlists.name,
              });

            if (!row) {
              return yield* Effect.fail(playlistNotFound());
            }

            const countRows = yield* db
              .select({ count: sql<number>`COUNT(*)` })
              .from(playlistSets)
              .where(eq(playlistSets.playlistId, id));

            return {
              createdAt: row.createdAt,
              id: row.id,
              name: row.name,
              setCount: countRows[0]?.count ?? 0,
            } satisfies Playlist;
          })
        )
    );

    const deletePlaylist = Effect.fn("Library.deletePlaylist")((id: string) =>
      execute(
        Effect.gen(function* deletePlaylistEffect() {
          const playlist = yield* db
            .select({
              createdAt: playlists.createdAt,
              id: playlists.id,
              name: playlists.name,
              setCount: sql<number>`(
                  SELECT COUNT(*)
                  FROM ${playlistSets}
                  WHERE ${playlistSets.playlistId} = ${playlists.id}
                )`,
            })
            .from(playlists)
            .where(and(eq(playlists.id, id), eq(playlists.creatorId, personId)))
            .limit(1);

          const [row] = playlist;

          if (!row) {
            return yield* Effect.fail(playlistNotFound());
          }

          const removed = yield* db.transaction((tx) =>
            Effect.gen(function* deletePlaylistTransaction() {
              const deleted = yield* tx
                .delete(playlistSets)
                .where(eq(playlistSets.playlistId, id))
                .returning({ setId: playlistSets.setId });

              yield* tx
                .delete(playlists)
                .where(
                  and(eq(playlists.id, id), eq(playlists.creatorId, personId))
                );

              return deleted;
            })
          );

          yield* Effect.forEach(
            removed,
            (set: { readonly setId: string }) => release(set.setId),
            { concurrency: 1 }
          );

          return row;
        })
      )
    );

    const setPlaylistMembers = Effect.fn("Library.setPlaylistMembers")(
      (id: string, setIds: readonly string[]) =>
        execute(
          Effect.gen(function* setPlaylistMembersEffect() {
            const [owned] = yield* db
              .select({ id: playlists.id })
              .from(playlists)
              .where(
                and(eq(playlists.id, id), eq(playlists.creatorId, personId))
              )
              .limit(1);

            if (!owned) {
              return yield* Effect.fail(playlistNotFound());
            }

            yield* Effect.forEach(setIds, resolve, { concurrency: 1 });

            const removed = yield* db.transaction((tx) =>
              Effect.gen(function* setPlaylistMembersTransaction() {
                const playlist = yield* tx
                  .select({ id: playlists.id })
                  .from(playlists)
                  .where(
                    and(eq(playlists.id, id), eq(playlists.creatorId, personId))
                  )
                  .limit(1);

                if (!playlist[0]) {
                  return yield* Effect.fail(playlistNotFound());
                }

                if (new Set(setIds).size !== setIds.length) {
                  return yield* Effect.fail(
                    new LibraryError({
                      message: "A set can only appear once in a playlist.",
                      statusCode: 400,
                    })
                  );
                }

                if (setIds.length > MAX_SETS_PER_PLAYLIST) {
                  return yield* Effect.fail(playlistCapacityError());
                }

                for (const setId of setIds) {
                  const set = yield* tx
                    .select({ id: sets.id })
                    .from(sets)
                    .where(eq(sets.id, setId))
                    .limit(1);

                  if (!set[0]) {
                    return yield* Effect.fail(setNotFound());
                  }
                }

                const currentRows = yield* tx
                  .select({ setId: playlistSets.setId })
                  .from(playlistSets)
                  .where(eq(playlistSets.playlistId, id))
                  .limit(MAX_SETS_PER_PLAYLIST);

                const currentSetIds = new Set(
                  currentRows.map((row) => row.setId)
                );

                for (const setId of setIds) {
                  if (currentSetIds.has(setId)) {
                    continue;
                  }

                  const countRows = yield* tx
                    .select({ count: sql<number>`COUNT(*)` })
                    .from(playlistSets)
                    .innerJoin(
                      playlists,
                      eq(playlistSets.playlistId, playlists.id)
                    )
                    .where(
                      and(
                        eq(playlistSets.setId, setId),
                        eq(playlists.creatorId, personId)
                      )
                    );

                  if ((countRows[0]?.count ?? 0) + 1 > MAX_PLAYLISTS_PER_SET) {
                    return yield* Effect.fail(setCapacityError());
                  }
                }

                yield* tx
                  .delete(playlistSets)
                  .where(eq(playlistSets.playlistId, id));

                const rows = setIds.map((setId, position) => ({
                  playlistId: id,
                  position,
                  setId,
                }));

                for (const batch of insertBatches(playlistSets, rows)) {
                  yield* tx.insert(playlistSets).values(batch);
                }

                return currentRows.filter((row) => !setIds.includes(row.setId));
              })
            );

            yield* Effect.forEach(
              removed,
              (set: { readonly setId: string }) => release(set.setId),
              { concurrency: 1 }
            );

            return yield* list({ playlistId: id });
          })
        )
    );

    const setPlaylistMemberships = Effect.fn("Library.setPlaylistMemberships")(
      (setId: string, playlistIds: readonly string[]) =>
        execute(
          Effect.gen(function* setPlaylistMembershipsEffect() {
            for (const playlistId of playlistIds) {
              const [owned] = yield* db
                .select({ id: playlists.id })
                .from(playlists)
                .where(
                  and(
                    eq(playlists.id, playlistId),
                    eq(playlists.creatorId, personId)
                  )
                )
                .limit(1);

              if (!owned) {
                return yield* Effect.fail(playlistNotFound());
              }
            }

            yield* ensureEntry(setId);
            yield* db.transaction((tx) =>
              Effect.gen(function* setPlaylistMembershipsTransaction() {
                const set = yield* tx
                  .select({ id: sets.id })
                  .from(sets)
                  .where(eq(sets.id, setId))
                  .limit(1);

                if (!set[0]) {
                  return yield* Effect.fail(setNotFound());
                }

                if (new Set(playlistIds).size !== playlistIds.length) {
                  return yield* Effect.fail(
                    new LibraryError({
                      message: "A set can only appear once in a playlist.",
                      statusCode: 400,
                    })
                  );
                }

                if (playlistIds.length > MAX_PLAYLISTS_PER_SET) {
                  return yield* Effect.fail(setCapacityError());
                }

                for (const playlistId of playlistIds) {
                  const playlist = yield* tx
                    .select({ id: playlists.id })
                    .from(playlists)
                    .where(
                      and(
                        eq(playlists.id, playlistId),
                        eq(playlists.creatorId, personId)
                      )
                    )
                    .limit(1);

                  if (!playlist[0]) {
                    return yield* Effect.fail(playlistNotFound());
                  }
                }

                const currentRows = yield* tx
                  .select({ playlistId: playlistSets.playlistId })
                  .from(playlistSets)
                  .innerJoin(
                    playlists,
                    eq(playlistSets.playlistId, playlists.id)
                  )
                  .where(
                    and(
                      eq(playlistSets.setId, setId),
                      eq(playlists.creatorId, personId)
                    )
                  )
                  .limit(MAX_PLAYLISTS_PER_SET);

                const currentPlaylistIds = new Set(
                  currentRows.map((row) => row.playlistId)
                );

                for (const playlistId of playlistIds) {
                  if (currentPlaylistIds.has(playlistId)) {
                    continue;
                  }

                  const countRows = yield* tx
                    .select({ count: sql<number>`COUNT(*)` })
                    .from(playlistSets)
                    .where(eq(playlistSets.playlistId, playlistId));

                  if ((countRows[0]?.count ?? 0) + 1 > MAX_SETS_PER_PLAYLIST) {
                    return yield* Effect.fail(playlistCapacityError());
                  }
                }

                const removedIds = [...currentPlaylistIds].filter(
                  (id) => !playlistIds.includes(id)
                );

                if (removedIds.length > 0) {
                  yield* tx
                    .delete(playlistSets)
                    .where(
                      and(
                        eq(playlistSets.setId, setId),
                        inArray(playlistSets.playlistId, removedIds)
                      )
                    );
                }

                for (const playlistId of playlistIds) {
                  if (currentPlaylistIds.has(playlistId)) {
                    continue;
                  }

                  const positionRows = yield* tx
                    .select({
                      position: sql<number>`COALESCE(MAX(${playlistSets.position}) + 1, 0)`,
                    })
                    .from(playlistSets)
                    .where(eq(playlistSets.playlistId, playlistId));

                  yield* tx
                    .insert(playlistSets)
                    .values({
                      playlistId,
                      position: positionRows[0]?.position ?? 0,
                      setId,
                    })
                    .onConflictDoNothing();
                }
              })
            );
            yield* release(setId);

            return yield* findSavedSet(setId);
          })
        )
    );

    return Library.of({
      adoptDownload,
      byIds,
      cancelDownload,
      claimDownload,
      ...collectionsApi,
      createPlaylist,
      deletePlaylist,
      failDownload,
      find,
      findByUrl,
      finishDownload,
      heavyRotation: heavyRotationSets,
      list,
      playlists: playlistsList,
      queueDownload,
      recordDetails,
      recordDetailsFailure,
      recordEnrichment,
      recordEnrichmentFailure,
      release,
      releaseUnkeptReady,
      remove,
      renamePlaylist,
      resetStuckDownloads,
      save,
      savedUrls,
      setPlaybackPosition,
      setPlaylistMembers,
      setPlaylistMemberships,
      tags,
      updateTags,
      updateTitle,
    });
  });

  static readonly scopedLayer = Layer.effect(Library, Library.make);

  static readonly layer = Library.scopedLayer.pipe(
    Layer.provide(Layer.succeed(LibraryPerson, "host"))
  );

  /** Builds one Person's Library for a request, which provides it with `Effect.provideService`. */
  static forPerson(personId: string, options: LibraryOptions = {}) {
    return Library.make.pipe(
      Effect.provideService(LibraryPerson, personId),
      Effect.provideService(LibrarySettings, options)
    );
  }

  static forPersonLayer(personId: string, options: LibraryOptions = {}) {
    return Layer.effect(Library, Library.forPerson(personId, options));
  }
}
