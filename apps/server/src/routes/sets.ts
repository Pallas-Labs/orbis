import {
  PasteTracklistPayload,
  SaveSetPayload,
  OrbisApi,
  SetCaller,
  TagsPayload,
  UpdateTitlePayload,
} from "@orbis/contracts/http-api";
import { Effect, Option, Schema } from "effect";
import { Headers, HttpServerRequest, HttpServerResponse } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { appleMusicDownloadRefused } from "../apple-music.js";
import { Database } from "../db/service.js";
import { LibraryError } from "../errors.js";
import { Library } from "../library.js";
import type { LoggedRecord } from "../logging.js";
import { annotateWideEvent } from "../logging.js";
import { Queue } from "../queue.js";
import { readSetAnalysis } from "../set-analysis.js";
import { expandShortLink } from "../short-link.js";
import { issueStreamGrant } from "../stream-grant-core.js";
import { parsePastedTracklist } from "../tracklist-paste.js";
import { readTracklist, savePastedTracklist } from "../tracklists.js";
import type { RouteDeps } from "./deps.js";
import {
  ownDevices,
  logLibraryFailure,
  failureResponse,
  requireHost,
  withFailureResponse,
} from "./support.js";

interface RawFilters {
  creatorId?: string | null;
  playlistId: string;
  q: string;
  tags: string[];
  source?: string | null;
}

const annotateAudio = (fields: LoggedRecord) =>
  annotateWideEvent({ audio: fields });

/** How the audio route answered, for the request's wide event. */
const audioDelivery = (response: HttpServerResponse.HttpServerResponse) => {
  if (response.status !== 302) {
    return { result: "served" };
  }

  const location = response.headers.location ?? "";

  // The origin alone: the redirect's query string carries the grant.
  return { node: URL.parse(location)?.origin ?? null, result: "redirected" };
};

const Tags = TagsPayload.fields.tags;

const Filters = Schema.Struct({
  creatorId: Schema.optionalKey(Schema.String.check(Schema.isMaxLength(100))),
  playlistId: Schema.String.check(Schema.isMaxLength(100)),
  q: Schema.String.check(Schema.isMaxLength(200)),
  source: Schema.optionalKey(
    Schema.Literals(["youtube", "soundcloud", "apple-music"])
  ),
  tags: Tags,
});

const decodeFiltersEffect = Schema.decodeUnknownEffect(Filters);

/**
 * The Cues of a Tracklist the Host pasted for a visible Set. Only the Host pastes (ADR 0017), so
 * the check runs before the body is read. A start time past the Set's known length is refused.
 */
const pastedCues = Effect.fn("Sets.pastedCues")(function* readPastedCues(
  id: string
) {
  yield* requireHost;
  const input = yield* HttpServerRequest.schemaBodyJson(PasteTracklistPayload);
  const set = yield* (yield* Library).find(id);
  const parsed = parsePastedTracklist(input.text, set.durationSeconds);

  if (parsed.kind === "refused") {
    return yield* new LibraryError({
      message: parsed.message,
      statusCode: 400,
    });
  }

  return parsed.cues;
});

export const setGroup = ({
  announce,
  announceForCaller,
  audio,
  autoDownloadSaved,
  db,
  detailsState,
  enrichSavedSet,
  fillDetails,
  options,
  readAlbumBeforeSave,
  readsSet,
  resumeTracklist,
  startTracklist,
  streamSecret,
}: RouteDeps) =>
  HttpApiBuilder.group(OrbisApi, "sets", (handlers) =>
    handlers
      .handleRaw("requestDownload", ({ params }) =>
        Effect.match(
          Effect.gen(function* requestPersonalDownload() {
            const personal = yield* Library;
            const current = yield* personal.find(params.id);

            if (current.source === "apple-music") {
              return yield* Effect.fail(appleMusicDownloadRefused());
            }

            const result = yield* audio.requestDownload(params.id);

            return { ...result, set: yield* personal.find(params.id) };
          }).pipe(
            Effect.tap(() => announce("set", readsSet(params.id))),
            Effect.tapError(logLibraryFailure)
          ),
          {
            onFailure: failureResponse,
            onSuccess: ({ accepted, set }) =>
              HttpServerResponse.jsonUnsafe(set, {
                status: accepted ? 202 : 200,
              }),
          }
        )
      )
      .handle("audioState", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* personalAudioState() {
            const personal = yield* Library;
            yield* personal.find(params.id);

            return yield* audio.audioState(params.id);
          })
        )
      )
      .handleRaw("audioGrant", ({ params }) =>
        Effect.gen(function* grantAudio() {
          const caller = yield* SetCaller;

          const result = yield* Effect.match(audio.audioFile(params.id), {
            onFailure: failureResponse,
            onSuccess: () =>
              HttpServerResponse.jsonUnsafe({
                url: `/sets/${encodeURIComponent(params.id)}/audio?grant=${issueStreamGrant(streamSecret, params.id, caller.person.id)}`,
              }),
          });

          return result;
        })
      )
      .handleRaw("audio", ({ params, request }) =>
        Effect.gen(function* serveAudio() {
          const caller = yield* SetCaller;
          yield* annotateAudio({
            person: caller.person.id,
            set: params.id,
          });

          return yield* Effect.match(
            Effect.gen(function* personalAudioFile() {
              const personal = yield* Library;

              const set = yield* personal.find(params.id).pipe(
                Effect.tapError(() =>
                  annotateAudio({
                    reason: "set-not-found",
                    result: "refused",
                  })
                )
              );

              yield* annotateAudio({ downloadState: set.downloadState });

              return yield* audio
                .audioFile(params.id)
                .pipe(
                  Effect.tapError(() =>
                    annotateAudio({ reason: "no-audio", result: "refused" })
                  )
                );
            }).pipe(
              Effect.map((file) =>
                options.audioResponse(
                  file,
                  Option.getOrUndefined(Headers.get(request.headers, "range")),
                  params.id,
                  caller.person.id,
                  new URL(request.url, "http://localhost").searchParams.get(
                    "grant"
                  )
                )
              ),
              Effect.tap((response) => annotateAudio(audioDelivery(response))),
              Effect.tapError(logLibraryFailure)
            ),
            {
              onFailure: failureResponse,
              onSuccess: (response) => response,
            }
          );
        })
      )
      .handle("cancelDownload", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* cancelPersonalDownload() {
            const personal = yield* Library;
            yield* personal.find(params.id);
            yield* audio.cancelDownload(params.id);

            return yield* personal.find(params.id);
          }).pipe(Effect.tap(() => announce("set", readsSet(params.id))))
        )
      )
      .handleRaw("save", () =>
        withFailureResponse(
          Effect.gen(function* saveSet() {
            const input =
              yield* HttpServerRequest.schemaBodyJson(SaveSetPayload);

            const url = yield* expandShortLink(
              input.url,
              options.shortLinkFetch
            );

            const caller = yield* SetCaller;
            const personal = yield* Library;
            const albumRead = yield* readAlbumBeforeSave(url);

            const saved = yield* personal.save({
              tags: [...(input.tags ?? [])],
              title: input.title ?? "",
              url,
            });

            yield* Effect.logInfo("set saved").pipe(
              Effect.annotateLogs({ set: saved.id, source: saved.source })
            );

            if (albumRead !== null) {
              return yield* autoDownloadSaved(
                yield* enrichSavedSet(
                  saved,
                  personal,
                  Effect.fromResult(albumRead)
                ),
                caller.person
              );
            }

            // An Apple Music read brings the Tracklist with it, so a Set that has one needs
            // no read, and one that lost it (its last saver removed it) reads the album again.
            if (saved.source === "apple-music") {
              return yield* autoDownloadSaved(
                saved.tracklistState === "ready"
                  ? saved
                  : yield* enrichSavedSet(saved, personal),
                caller.person
              );
            }

            if (saved.titleEditedByUser || saved.metadataState === "enriched") {
              yield* fillDetails(saved);

              return yield* autoDownloadSaved(saved, caller.person);
            }

            return yield* autoDownloadSaved(
              yield* enrichSavedSet(saved, personal),
              caller.person
            );
          }).pipe(Effect.tap(() => announceForCaller("library", ownDevices)))
        )
      )
      .handle("read", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* readSetPage() {
            const set = yield* (yield* Library).find(params.id);

            const analysis = yield* readSetAnalysis(params.id).pipe(
              Effect.provideService(Database, db)
            );

            return { ...set, analysis };
          })
        )
      )
      .handle("retryMetadata", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* retrySetMetadata() {
            const personal = yield* Library;
            const set = yield* personal.find(params.id);

            return yield* enrichSavedSet(set, personal);
          }).pipe(Effect.tap(() => announce("set", readsSet(params.id))))
        )
      )
      .handle("tracklist", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* getSetTracklist() {
            const personal = yield* Library;
            yield* resumeTracklist(yield* personal.find(params.id));

            return yield* readTracklist(params.id).pipe(
              Effect.provideService(Database, db)
            );
          })
        )
      )
      .handle("retryTracklist", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* retrySetTracklist() {
            const personal = yield* Library;
            const saved = yield* personal.find(params.id);

            // An Apple Music Tracklist is the album's songs, so the retry reads the album.
            if (saved.source === "apple-music") {
              yield* enrichSavedSet(saved, personal);

              return yield* readTracklist(params.id).pipe(
                Effect.provideService(Database, db)
              );
            }

            // A pending Tracklist resumes its stalled run or details read; a running one starts
            // nothing new. Any other state is a refresh: the source is read again and Versos
            // scans it.
            if (saved.tracklistState === "pending") {
              yield* (yield* detailsState(params.id)) === "filled"
                ? startTracklist(params.id, "retry")
                : fillDetails(saved);
            } else {
              yield* startTracklist(params.id, "refresh");
            }

            return yield* readTracklist(params.id).pipe(
              Effect.provideService(Database, db)
            );
          })
        )
      )
      .handleRaw("pasteTracklist", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* pasteSetTracklist() {
            const cues = yield* pastedCues(params.id);
            yield* savePastedTracklist(params.id, cues).pipe(
              Effect.provideService(Database, db)
            );

            return yield* readTracklist(params.id).pipe(
              Effect.provideService(Database, db)
            );
          }).pipe(Effect.tap(() => announce("set", readsSet(params.id))))
        )
      )
      .handleRaw("previewTracklist", ({ params }) =>
        withFailureResponse(
          Effect.map(pastedCues(params.id), (cues) => ({
            cues,
            state: "ready" as const,
          }))
        )
      )
      .handleRaw("updateTitle", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* updateSetTitle() {
            const input =
              yield* HttpServerRequest.schemaBodyJson(UpdateTitlePayload);

            const personal = yield* Library;

            return yield* personal.updateTitle(params.id, input.title);
          }).pipe(Effect.tap(() => announceForCaller("library", ownDevices)))
        )
      )
      .handle("remove", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* removePersonalSet() {
            const personal = yield* Library;
            const queue = yield* Queue;

            return yield* personal
              .remove(params.id)
              .pipe(Effect.tap(queue.notify));
          }).pipe(Effect.tap(() => announceForCaller("library", ownDevices)))
        )
      )
      .handleRaw("list", ({ request }) =>
        withFailureResponse(
          Effect.gen(function* listSets() {
            const params = new URL(request.url, "http://localhost")
              .searchParams;

            const rawFilters: RawFilters = {
              playlistId: params.get("playlistId") ?? "",
              q: params.get("q") ?? "",
              tags: params.getAll("tag"),
            };

            if (params.has("creatorId")) {
              rawFilters.creatorId = params.get("creatorId");
            }

            if (params.has("source")) {
              rawFilters.source = params.get("source");
            }

            const filters = yield* decodeFiltersEffect(rawFilters);
            const personal = yield* Library;

            const sets = yield* personal.list({
              ...filters,
              tags: [...filters.tags],
            });

            return { sets };
          })
        )
      )
  );
