import { normalizeSourceUrl } from "@orbis/contracts";
import type { SavedSet } from "@orbis/contracts";
import type { SaveSetResultSchema } from "@orbis/contracts/http-api";
import { eq } from "drizzle-orm";
import { Effect, Option, Result, Scope } from "effect";

import { Audio } from "../audio-service.js";
import { sets as setRows } from "../db/schema.js";
import { Database } from "../db/service.js";
import { LibraryError } from "../errors.js";
import type { PersonRecord } from "../identity.js";
import { Library } from "../library.js";
import type { LoggingOptions } from "../logging.js";
import { withWideEvent } from "../logging.js";
import type { MetadataError } from "../metadata-error.js";
import { Metadata } from "../metadata.js";
import type { EnrichedMetadata } from "../metadata.js";
import type { SetRuns } from "../set-runs.js";
import type { TitleReviserError } from "../title-reviser-error.js";
import { TitleReviser } from "../title-reviser.js";
import { claimTracklist, runClaimedTracklist } from "../tracklists.js";
import type { TracklistClaim } from "../tracklists.js";
import { Versos } from "../versos.js";

const logDetailsFailure = (set: SavedSet, reason: string) =>
  Effect.logWarning("set details fill failed").pipe(
    Effect.annotateLogs({ reason, set: set.id })
  );

/** The save pipeline: metadata, details and Tracklist runs that follow a saved Set. */
export const makeSaveSet = Effect.fn("App.saveSet")(
  function* buildSaveSet(options: {
    readonly logging?: LoggingOptions | undefined;
    /** Starts the runs that read a Set's facts, once its Tracklist is found or cannot be. */
    readonly startRuns: SetRuns["startRuns"];
  }) {
    const library = yield* Library;
    const db = yield* Database;
    const audio = yield* Audio;
    const metadata = yield* Metadata;
    const titleReviser = yield* TitleReviser;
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

    const startTracklist = Effect.fn("SaveSet.startTracklist")(
      (id: string, start: "first" | "retry" | "refresh" = "first") =>
        Effect.gen(function* startSavedSetTracklist() {
          if (runningTracklists.has(id)) {
            return;
          }

          runningTracklists.add(id);
          let handedOff = false;
          yield* Effect.gen(function* launchTracklist() {
            const claim = yield* claimTracklist(id, start !== "first").pipe(
              Effect.provideService(Database, db)
            );

            if (!claim) {
              return;
            }

            yield* runClaimedTracklist(
              claim,
              start === "refresh" ? rereadDescription(claim) : undefined
            ).pipe(
              Effect.interruptible,
              Effect.provideService(Database, db),
              Effect.provideService(Versos, versos),
              withWideEvent({ job: "tracklist", set: id }, options.logging),
              Effect.andThen(options.startRuns(id, "facts-read")),
              Effect.ensuring(
                Effect.sync(() => {
                  runningTracklists.delete(id);
                })
              ),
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

    /** The Set's details state. A Tracklist run needs the details: Versos scans the description. */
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

    const reviseTitle = Effect.fn("SaveSet.reviseTitle")((
      set: SavedSet,
      enriched: EnrichedMetadata
    ) => {
      const keepProviderTitle = (error: TitleReviserError) =>
        Effect.logWarning("set title revision failed").pipe(
          Effect.annotateLogs({ reason: error.reason, set: set.id }),
          Effect.as(enriched)
        );

      return titleReviser
        .revise({
          creator: enriched.creator,
          source: set.source,
          title: enriched.title,
        })
        .pipe(
          Effect.map((title) => ({ ...enriched, title })),
          // A revision failure keeps the provider title: a bad rename must
          // never fail enrichment, which already has a retry path.
          Effect.catchTag("TitleReviserError", keepProviderTitle)
        );
    });

    const readDetails = (set: SavedSet) =>
      metadata.details({ source: set.source, url: set.url }).pipe(
        Effect.flatMap((details) => library.recordDetails(set.id, details)),
        Effect.andThen(startTracklist(set.id)),
        Effect.as(undefined),
        Effect.catchTags({
          LibraryError: (error) => logDetailsFailure(set, error.message),
          MetadataError: (error) =>
            (error.reason === "not-configured"
              ? Effect.void
              : logDetailsFailure(set, error.reason).pipe(
                  Effect.andThen(
                    library.recordDetailsFailure(set.id).pipe(
                      Effect.ignore({
                        log: "Warn",
                        message: "set details failure not recorded",
                      })
                    )
                  )
                )
            ).pipe(Effect.as("facts-read" as const)),
        }),
        withWideEvent({ job: "set-details", set: set.id }, options.logging),
        Effect.flatMap((facts) => options.startRuns(set.id, facts ?? undefined))
      );

    const runningDetails = new Set<string>();

    // The slow yt-dlp read runs after the response, tied to the app so `dispose` stops it. A
    // failure is logged and marks the Set's details failed; the save itself is unaffected.
    // One read per Set at a time: a read while one runs starts nothing.
    const fillDetails = Effect.fn("SaveSet.fillDetails")((set: SavedSet) =>
      Effect.suspend(() => {
        if (runningDetails.has(set.id)) {
          return Effect.void;
        }

        runningDetails.add(set.id);

        return readDetails(set).pipe(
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

    // A pending Tracklist with no run finding it is stalled: a restart stopped its run or its
    // details read, or the worker that claimed it died. Every client shows a pending Tracklist
    // as being found and offers no retry, so a read starts the stalled step again: the run when
    // the details are read, else the details read, which starts the run or fails the Tracklist.
    // The claim and the in-memory guards keep each to one, and failed details or a failed run
    // leave the Tracklist failed, which a read does not restart.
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

        const details = yield* detailsState(set.id);

        if (details === "filled") {
          yield* startTracklist(set.id);
        } else if (details === "pending") {
          yield* fillDetails(set);
        }
      }
    );

    // Stores provider metadata, then reads details unless the yt-dlp fallback already did.
    const recordMetadata = (
      set: SavedSet,
      personal: typeof Library.Service,
      enriched: EnrichedMetadata
    ) =>
      library.recordEnrichment(set.id, enriched).pipe(
        Effect.tap(() => {
          if (enriched.songs) {
            return options.startRuns(set.id, "facts-read");
          }

          return enriched.extras ? startTracklist(set.id) : fillDetails(set);
        }),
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
        // Apple names its albums cleanly; there is no upload title to tidy.
        Effect.flatMap((enriched) =>
          set.source === "apple-music"
            ? Effect.succeed(enriched)
            : reviseTitle(set, enriched)
        ),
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
      recordMetadata,
      resumeTracklist,
      startTracklist,
    };
  }
);
