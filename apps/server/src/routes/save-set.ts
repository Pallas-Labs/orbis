import { normalizeSourceUrl } from "@orbis/contracts";
import type { SavedSet } from "@orbis/contracts";
import type { SaveSetResultSchema } from "@orbis/contracts/http-api";
import { eq } from "drizzle-orm";
import { Clock, Effect, Option, Result, Scope } from "effect";

import type { AlarmSlot } from "../alarm-scheduler.js";
import { Audio } from "../audio-service.js";
import { sets as setRows } from "../db/schema.js";
import { Database } from "../db/service.js";
import {
  claimDetailsRead,
  nextDetailsRead,
  returnDetailsRead,
} from "../details-reads.js";
import { LibraryError } from "../errors.js";
import type { PersonRecord } from "../identity.js";
import { Library } from "../library.js";
import type { LoggingOptions } from "../logging.js";
import { withWideEvent } from "../logging.js";
import type { MetadataError } from "../metadata-error.js";
import { Metadata } from "../metadata.js";
import type { EnrichedMetadata } from "../metadata.js";
import type { SetRuns } from "../set-runs.js";
import {
  claimTracklist,
  dueTracklists,
  nextTracklistLook,
  runClaimedTracklist,
} from "../tracklists.js";
import type { TracklistClaim, TracklistStarter } from "../tracklists.js";
import { Versos } from "../versos.js";

/** What a details read needs of a Set. */
interface SourceSet {
  readonly id: string;
  readonly source: SavedSet["source"];
  readonly url: string;
}

/** When a Set's first ask starts: once its details are read, or when its turn comes. */
type FirstAsk = "now" | "in-turn";

const logDetailsFailure = (set: SourceSet, reason: string) =>
  Effect.logWarning("set details fill failed").pipe(
    Effect.annotateLogs({ reason, set: set.id })
  );

/** The save pipeline: metadata, details and Tracklist runs that follow a saved Set. */
export const makeSaveSet = Effect.fn("App.saveSet")(
  function* buildSaveSet(options: {
    readonly logging?: LoggingOptions | undefined;
    /** Starts the runs that read a Set's facts, each once it has what it needs. */
    readonly startRuns: SetRuns["startRuns"];
    /** Where the service says when it next reads details that failed. Without it, it never does. */
    readonly detailsAlarm?: AlarmSlot | undefined;
    /**
     * Where the service says when it next has a Tracklist to look for. Without it, only a person
     * who reads a pending Tracklist finds a late answer.
     */
    readonly tracklistAlarm?: AlarmSlot | undefined;
  }) {
    const library = yield* Library;
    const db = yield* Database;
    const audio = yield* Audio;
    const metadata = yield* Metadata;
    const versos = yield* Versos;
    const scope = yield* Scope.Scope;

    // A refresh reads the source again, since its description may have gained a tracklist
    // after the save. A failed read keeps the stored description for Versos to scan again.
    const rereadDescription = (claim: TracklistClaim) => {
      const keepDescription = (reason: string) =>
        Effect.logWarning("set details refresh failed").pipe(
          Effect.annotateLogs({ reason, set: claim.id }),
          Effect.as(claim.description)
        );

      return metadata.details({ source: claim.source, url: claim.url }).pipe(
        Effect.tap((details) => library.recordDetails(claim.id, details)),
        Effect.map((details) => details.description),
        Effect.catchTags({
          LibraryError: (error) => keepDescription(error.message),
          MetadataError: (error) => keepDescription(error.reason),
        })
      );
    };

    const runningTracklists = new Set<string>();

    /** Sets an alarm for the next wake, clears it for null, or leaves the one that is set. A missed write is made good by the next run or start. */
    const planWake = <E>(
      name: "Tracklist" | "details",
      alarm: AlarmSlot | undefined,
      next: Effect.Effect<number | null | "keep", E, Database>
    ) =>
      alarm === undefined
        ? Effect.void
        : next.pipe(
            Effect.provideService(Database, db),
            Effect.flatMap((at) =>
              at === "keep"
                ? Effect.void
                : Effect.tryPromise({
                    catch: () =>
                      new LibraryError({
                        message: `The ${name} alarm could not be set.`,
                        statusCode: 500,
                      }),
                    try: async () => {
                      await (at === null ? alarm.cancel() : alarm.set(at));
                    },
                  })
            ),
            Effect.ignore({ log: "Warn", message: `${name} alarm not set` })
          );

    const planNextLook = planWake(
      "Tracklist",
      versos.configured ? options.tracklistAlarm : undefined,
      nextTracklistLook()
    );

    const planNextRead = planWake(
      "details",
      options.detailsAlarm,
      nextDetailsRead()
    );

    const startTracklist = Effect.fn("SaveSet.startTracklist")(
      (id: string, starter: TracklistStarter = "reader") =>
        Effect.gen(function* startSavedSetTracklist() {
          if (runningTracklists.has(id)) {
            return;
          }

          runningTracklists.add(id);
          let handedOff = false;
          yield* Effect.gen(function* launchTracklist() {
            const claim = yield* claimTracklist(id, starter).pipe(
              Effect.provideService(Database, db)
            );

            if (!claim) {
              return;
            }

            yield* planNextLook;
            yield* runClaimedTracklist(claim, {
              // Versos repeats a stored `none` unless it is told to scan again.
              force: starter !== "reader",
              reread:
                // For SoundCloud, Versos has only the description Orbis sends.
                starter === "person" ||
                (starter === "service" && claim.source === "soundcloud")
                  ? rereadDescription(claim)
                  : undefined,
            }).pipe(
              Effect.interruptible,
              Effect.provideService(Database, db),
              Effect.provideService(Versos, versos),
              withWideEvent({ job: "tracklist", set: id }, options.logging),
              Effect.andThen(options.startRuns(id)),
              Effect.ensuring(
                Effect.sync(() => {
                  runningTracklists.delete(id);
                })
              ),
              Effect.andThen(planNextLook),
              Effect.forkIn(scope, { startImmediately: true })
            );
            handedOff = true;
          }).pipe(
            Effect.uninterruptible,
            Effect.ensuring(
              Effect.sync(() => {
                if (!handedOff) {
                  runningTracklists.delete(id);
                }
              })
            )
          );
        })
    );

    // Every owner of the Group's alarm states its time when the Group starts.
    yield* planNextLook;
    // The alarm may be what wakes the Group now, and a later time or none would cancel its run. So a
    // due Set is planned for now, and with nothing to read this says nothing.
    yield* planWake(
      "details",
      options.detailsAlarm,
      nextDetailsRead(0).pipe(Effect.map((at) => at ?? ("keep" as const)))
    );

    /** The Set's details state. A first Tracklist run waits for the details: they may hold it. */
    const detailsState = Effect.fn("SaveSet.detailsState")(
      function* readDetailsState(id: string) {
        const [set] = yield* db
          .select({ detailsState: setRows.detailsState })
          .from(setRows)
          .where(eq(setRows.id, id))
          .limit(1);

        return set?.detailsState;
      }
    );

    const readDetails = (
      set: SourceSet,
      firstAsk: FirstAsk,
      whenOffline: Effect.Effect<void>
    ) =>
      metadata.details({ source: set.source, url: set.url }).pipe(
        Effect.flatMap((details) => library.recordDetails(set.id, details)),
        Effect.catchTags({
          LibraryError: (error) => logDetailsFailure(set, error.message),
          MetadataError: (error) =>
            error.reason === "not-configured"
              ? Effect.void
              : logDetailsFailure(set, error.reason).pipe(
                  Effect.andThen(
                    library.recordDetailsFailure(set.id).pipe(
                      Effect.ignore({
                        log: "Warn",
                        message: "set details failure not recorded",
                      })
                    )
                  ),
                  Effect.andThen(
                    error.reason === "reader-offline"
                      ? whenOffline
                      : Effect.void
                  )
                ),
        }),
        // Versos reads the source itself, so it is asked with or without the details.
        Effect.andThen(
          firstAsk === "now" ? startTracklist(set.id) : planNextLook
        ),
        Effect.andThen(planNextRead),
        withWideEvent({ job: "set-details", set: set.id }, options.logging),
        Effect.andThen(options.startRuns(set.id))
      );

    const runningDetails = new Set<string>();

    // The slow yt-dlp read runs after the response, tied to the app so `dispose` stops it. A
    // failure is logged and marks the Set's details failed; the save itself is unaffected.
    // One read per Set at a time: a read while one runs starts nothing.
    const fillDetails = Effect.fn("SaveSet.fillDetails")(
      (
        set: SourceSet,
        firstAsk: FirstAsk = "now",
        whenOffline: Effect.Effect<void> = Effect.void
      ) =>
        Effect.suspend(() => {
          if (runningDetails.has(set.id)) {
            return Effect.void;
          }

          runningDetails.add(set.id);

          return readDetails(set, firstAsk, whenOffline).pipe(
            Effect.interruptible,
            Effect.ensuring(
              Effect.sync(() => {
                runningDetails.delete(set.id);
              })
            ),
            Effect.forkIn(scope),
            Effect.asVoid
          );
        }).pipe(Effect.uninterruptible)
    );

    /** Looks for late answers, and asks about the Set whose turn it is. The Group's alarm calls it. */
    const readDueTracklists = Effect.fn("SaveSet.readDueTracklists")(
      function* readDueTracklists() {
        if (!versos.configured) {
          return;
        }

        const due = yield* dueTracklists(yield* Clock.currentTimeMillis).pipe(
          Effect.provideService(Database, db)
        );

        yield* Effect.forEach(
          due,
          (set) =>
            // A details read that never ended goes first, and it starts the Set's run.
            set.tracklistState === "pending" && set.detailsState === "pending"
              ? fillDetails(set)
              : startTracklist(set.id, "service"),
          { concurrency: 1, discard: true }
        );
        yield* planNextLook;
      }
    );

    /**
     * Reads the details of the Set whose turn it is, after an earlier read failed. The Group's alarm
     * calls it. A read for a save goes first: while one is out, this looks again later. The Set's
     * Tracklist keeps its own plan, so this read asks Versos nothing.
     */
    const readDueDetails = Effect.fn("SaveSet.readDueDetails")(
      function* readDueDetails() {
        const set =
          runningDetails.size > 0
            ? null
            : yield* claimDetailsRead().pipe(
                Effect.provideService(Database, db)
              );

        if (set) {
          yield* fillDetails(
            set,
            "in-turn",
            returnDetailsRead(set.id).pipe(
              Effect.provideService(Database, db),
              Effect.ignore({
                log: "Warn",
                message: "details try not returned",
              })
            )
          );
        }

        yield* planNextRead;
      }
    );

    // A pending Tracklist with no run finding it is stalled: a restart stopped its run or its
    // details read, or the worker that claimed it died. Every client shows a pending Tracklist
    // as being found and offers no retry, so a read starts the stalled step again: the details
    // read when it never ended, which then starts the run, else the run. The claim and the
    // in-memory guards keep each to one, and a failed run leaves the Tracklist failed, which a
    // read does not restart.
    const resumeTracklist = Effect.fn("SaveSet.resumeTracklist")(
      function* resumeStalledTracklist(set: SavedSet) {
        if (
          set.tracklistState !== "pending" ||
          // An Apple Music Tracklist is the album's songs, never a Versos answer.
          set.source === "apple-music" ||
          !versos.configured ||
          runningTracklists.has(set.id)
        ) {
          return;
        }

        yield* (yield* detailsState(set.id)) === "pending"
          ? fillDetails(set)
          : startTracklist(set.id);
      }
    );

    // Stores provider metadata, then reads details unless the yt-dlp fallback already did.
    const recordMetadata = (
      set: SavedSet,
      personal: typeof Library.Service,
      enriched: EnrichedMetadata,
      firstAsk: FirstAsk = "now"
    ) =>
      library.recordEnrichment(set.id, enriched).pipe(
        Effect.tap(() => {
          if (enriched.songs) {
            return Effect.void;
          }

          // Only yt-dlp brings extras. An import reads the YouTube Data API, so it never has them.
          return enriched.extras
            ? startTracklist(set.id)
            : fillDetails(set, firstAsk);
        }),
        Effect.tap(() => options.startRuns(set.id)),
        Effect.flatMap(() => personal.find(set.id))
      );

    // Enrichment failure is swallowed so the save still succeeds, so it is the
    // one outcome a client cannot see. The log records which set and which reason.
    const enrichSavedSet = Effect.fn("SaveSet.enrich")((
      set: SavedSet,
      personal: typeof Library.Service,
      read: Effect.Effect<EnrichedMetadata, MetadataError> = metadata.enrich({
        source: set.source,
        url: set.url,
      })
    ) => {
      const onMetadataFailure = (error: MetadataError) =>
        Effect.logWarning("set metadata enrichment failed").pipe(
          Effect.annotateLogs({ reason: error.reason, set: set.id }),
          Effect.andThen(library.recordEnrichmentFailure(set.id)),
          // yt-dlp and Versos cannot read Apple Music; a retry reads the album again.
          Effect.tap(() =>
            set.source === "apple-music" ? Effect.void : fillDetails(set)
          ),
          Effect.flatMap(() => personal.find(set.id))
        );

      return read.pipe(
        Effect.flatMap((enriched) => recordMetadata(set, personal, enriched)),
        Effect.catchTag("MetadataError", onMetadataFailure)
      );
    });

    // The one read that can refuse a save (ADR 0021): an album missing from the US catalog
    // makes no Set, so a link no Set holds yet is read before the Set exists.
    const readAlbumBeforeSave = Effect.fn("SaveSet.readAlbum")(
      function* readAlbumBeforeSave(input: string) {
        const link = Option.getOrUndefined(
          Option.liftThrowable(normalizeSourceUrl)(input)
        );

        if (link?.source !== "apple-music") {
          return null;
        }

        const [existing] = yield* db
          .select({ id: setRows.id })
          .from(setRows)
          .where(eq(setRows.url, link.url))
          .limit(1);

        if (existing) {
          return null;
        }

        const read = yield* Effect.result(metadata.enrich(link));

        if (Result.isFailure(read) && read.failure.reason === "not-found") {
          return yield* Effect.fail(
            new LibraryError({
              message: read.failure.message,
              statusCode: 400,
            })
          );
        }

        // The read's own failure waits until the Set exists, so the caller
        // turns this Result into an Effect that enrichSavedSet replays.
        return read;
      }
    );

    const autoDownloadSaved = Effect.fn("AutoDownload.onSave")(
      function* autoDownloadSaved(saved: SavedSet, person: PersonRecord) {
        const result = (
          autoDownloadResult: (typeof SaveSetResultSchema.Type)["autoDownloadResult"],
          set?: SavedSet
        ) => ({ ...(set ?? saved), autoDownloadResult });

        if (saved.source === "apple-music") {
          return result("unavailable");
        }

        if (person.autoDownload === false) {
          return result("disabled");
        }

        if (saved.downloadState === "ready") {
          return result("ready");
        }

        if (
          saved.downloadState === "queued" ||
          saved.downloadState === "downloading"
        ) {
          return result("inProgress");
        }

        if (!audio.isConfigured) {
          return result("unavailable");
        }

        return yield* audio.requestDownload(saved.id).pipe(
          Effect.map(({ set, accepted }) =>
            result(accepted ? "queued" : "inProgress", set)
          ),
          Effect.catchTag("LibraryError", (error) =>
            error.statusCode === 429
              ? Effect.succeed(result("queueFull"))
              : Effect.fail(error)
          )
        );
      }
    );

    return {
      autoDownloadSaved,
      detailsState,
      enrichSavedSet,
      fillDetails,
      readAlbumBeforeSave,
      readDueDetails,
      readDueTracklists,
      recordMetadata,
      resumeTracklist,
      startTracklist,
    };
  }
);
