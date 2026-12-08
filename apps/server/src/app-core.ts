import type { SetAnalysis } from "@orbis/contracts";
import {
  SaveSetPayload,
  OrbisApi,
  SetAccess,
  SetCaller,
  TagsPayload,
  UpdateTitlePayload,
} from "@orbis/contracts/http-api";
import { Context, Effect, Layer, Option, Schema } from "effect";
import {
  Headers,
  HttpRouter,
  HttpServer,
  HttpServerRequest,
  HttpServerResponse,
} from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { appleMusicDownloadRefused } from "./apple-music.js";
import { makeApprovalRequests } from "./approval-requests.js";
import { makeAttemptLimiter } from "./attempt-limiter.js";
import { buildInfo } from "./build-info.js";
import { readCapped } from "./capped-read.js";
import { ClientAddress } from "./client-address.js";
import { Database } from "./db/service.js";
import { DownloadMoveObserver } from "./download-state.js";
import type { AccessDecision, AccessMode, TrustStore } from "./identity.js";
import { decideAccess, markKeyUsed, readTrustRegistry } from "./identity.js";
import { Library } from "./library.js";
import type { LoggedRecord } from "./logging.js";
import {
  annotateForwardedRequest,
  annotateWideEvent,
  configureLogging,
  finishRequestLog,
  loggingLayer,
  makeRequestLogMiddleware,
  safeRequestPath,
  startRequestLog,
} from "./logging.js";
import { Metadata } from "./metadata.js";
import { makePlaybackDiagnosticsRelay } from "./playback-diagnostics.js";
import type { PlaylistImporter } from "./playlist-importer.js";
import { PresenceJournal } from "./presence-journal.js";
import { Presence } from "./presence.js";
import { QueueSignals } from "./queue-signals.js";
import { Queue } from "./queue.js";
import { adminGroup } from "./routes/admin.js";
import { appleMusicGroup } from "./routes/apple-music.js";
import { makeRouteDeps } from "./routes/deps.js";
import type { PortableAppOptions } from "./routes/deps.js";
import { devicesGroup } from "./routes/devices.js";
import { diagnosticsGroup } from "./routes/diagnostics.js";
import { eventsGroup } from "./routes/events.js";
import { libraryGroup } from "./routes/library.js";
import { peopleGroup } from "./routes/people.js";
import { playlistGroup } from "./routes/playlists.js";
import { presenceGroup } from "./routes/presence.js";
import { queueGroup } from "./routes/queue.js";
import { shareGroup } from "./routes/share.js";
import { signInGroup } from "./routes/sign-in.js";
import {
  ownDevices,
  TOO_MANY_ATTEMPTS,
  logLibraryFailure,
  failureResponse,
  withFailureResponse,
} from "./routes/support.js";
import { systemGroup } from "./routes/system.js";
import { readSetAnalysis } from "./set-analysis.js";
import type { SetAnalysisOutcome } from "./set-analysis.js";
import { expandShortLink } from "./short-link.js";
import { checkStreamGrant, issueStreamGrant } from "./stream-grant-core.js";
import type { StreamGrantVerdict } from "./stream-grant-core.js";
import { TitleReviser } from "./title-reviser.js";
import { readTracklist } from "./tracklists.js";
import { trustOperation } from "./trust-storage.js";
import { Versos } from "./versos.js";
import { wallClockMillis } from "./wall-clock.js";

interface RawFilters {
  creatorId?: string | null;
  playlistId: string;
  q: string;
  tags: string[];
  source?: string | null;
}

class AcceptedAccess extends Context.Service<
  AcceptedAccess,
  Exclude<AccessDecision, { readonly kind: "rejected" }>
>()("Orbis/AcceptedAccess") {}

/** A request that presents a stream grant, and what checking it decided. */
interface StreamAccess {
  readonly set: string;
  readonly grant: StreamGrantVerdict["kind"] | "unknown-person";
  readonly decision: AccessDecision;
}

const grantAccess = (
  request: Request,
  mode: AccessMode,
  store: TrustStore,
  secret: Buffer
): StreamAccess | null => {
  if (mode !== "device" || request.method !== "GET") {
    return null;
  }
  const url = new URL(request.url);
  const match = /^\/sets\/(?<id>[^/]+)\/audio$/u.exec(url.pathname);
  if (match?.groups?.id === undefined || !url.searchParams.has("grant")) {
    return null;
  }
  const set = decodeURIComponent(match.groups.id);
  const verdict = checkStreamGrant(secret, set, url.searchParams.get("grant"));
  const person =
    verdict.kind === "valid"
      ? store.people.find(
          (candidate) => candidate.id === verdict.personId && !candidate.removed
        )
      : undefined;
  if (person) {
    return {
      decision: { keyId: null, kind: "accepted", person },
      grant: verdict.kind,
      set,
    };
  }
  return {
    decision: {
      kind: "rejected",
      message: "Invalid stream grant.",
      statusCode: 401,
    },
    grant: verdict.kind === "valid" ? "unknown-person" : verdict.kind,
    set,
  };
};

const rejectedStreamGrant = (request: Request, access: StreamAccess | null) =>
  new URL(request.url).searchParams.has("grant") &&
  access?.decision.kind !== "accepted";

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

const forwardedResponse = (
  request: Request,
  response: Response,
  store: TrustStore,
  keyId: string | null
) => {
  if (request.headers.get("x-orbis-ingress") === "funnel-forward") {
    const key = store.keys.find((record) => record.id === keyId);
    if (key) {
      response.headers.set("x-orbis-key-label", encodeURIComponent(key.label));
    }
  }
  return response;
};

const PRESENCE_WINDOW_MS = 30_000;
const tooManyAttempts = () =>
  Response.json({ message: TOO_MANY_ATTEMPTS }, { status: 429 });
/** Sign-in payloads are a few short strings, so 16 KiB leaves ample room. */
const OPEN_ROUTE_BODY_LIMIT = 16 * 1024;
const bodyTooLarge = () =>
  Response.json({ message: "The request body is too large." }, { status: 413 });
/**
 * The request with its body read into memory, or null once the body passes
 * `OPEN_ROUTE_BODY_LIMIT`. A route open to anyone stops reading there, so one
 * request cannot fill the Group's memory.
 */
const boundedBody = async (request: Request): Promise<Request | null> => {
  if (Number(request.headers.get("content-length")) > OPEN_ROUTE_BODY_LIMIT) {
    return null;
  }
  if (request.body === null) {
    return request;
  }
  const body = await readCapped(request.body, OPEN_ROUTE_BODY_LIMIT);
  if (body === null) {
    return null;
  }
  return new Request(request.url, {
    body,
    headers: request.headers,
    method: request.method,
  });
};
/**
 * Routes a new device calls before it has a key (ADR 0020). They run whatever
 * the Authorization header says, so a key cannot skip the failed-key limit.
 * Most count as a sign-in attempt before they run. A wait counts only when its
 * secret is unknown, so a device waiting on its own Approval Request never
 * locks itself out.
 */
const OPEN_ROUTES: ReadonlyMap<string, "counted" | "counts-failures"> = new Map(
  [
    ["/sign-in/code", "counted"],
    ["/sign-in/join", "counted"],
    ["/sign-in/requests", "counted"],
    ["/sign-in/requests/wait", "counts-failures"],
  ]
);
const APPROVER_ROUTES: ReadonlySet<string> = new Set([
  "/me/sign-in-requests/approve",
  "/me/sign-in-requests/find",
]);
/**
 * The router also matches a path with repeated or trailing slashes, other
 * casing, or percent-encoding, so the route lookups see the same
 * spelling the router does. Otherwise a guess on `/sign-in/code/` would run
 * without being counted.
 */
const routePath = (url: string): string => {
  const raw = new URL(url).pathname;
  let decoded: string;
  try {
    decoded = decodeURIComponent(raw);
  } catch {
    decoded = raw;
  }
  return decoded
    .toLowerCase()
    .replaceAll(/\/+/gu, "/")
    .replace(/(?<=.)\/$/u, "");
};
/** A signed-out approver gets 401, so the app knows to sign in first. */
const refusalFor = (
  request: Request,
  decision: { readonly message: string; readonly statusCode: number }
) =>
  request.headers.get("authorization") === null &&
  request.method === "POST" &&
  APPROVER_ROUTES.has(routePath(request.url))
    ? { message: "Sign in to approve a device.", statusCode: 401 }
    : decision;
/** An Orbis Link's routes, which anyone may read without a key (ADR 0023). */
const SHARE_ROUTE = /^\/share\/sets\/[^/]+(?:\/page|\/image\.png)?$/u;
const isShareRoute = (request: Request): boolean =>
  (request.method === "GET" || request.method === "HEAD") &&
  SHARE_ROUTE.test(routePath(request.url));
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

/** Keeps a proxy from buffering the frames of an event stream. */
const withOrigin = (response: Response): Response => {
  if (
    response.headers.get("content-type")?.startsWith("text/event-stream") ===
    true
  ) {
    response.headers.set("cache-control", "no-cache, no-transform");
    response.headers.set("x-accel-buffering", "no");
  }
  return response;
};
export const createPortableApp = (options: PortableAppOptions) => {
  configureLogging(options.logging);
  const build = options.build ?? buildInfo();
  const { trustPath } = options;
  const { streamSecret } = options;
  const attempts = makeAttemptLimiter();
  const relayPlayback = makePlaybackDiagnosticsRelay(
    options.playbackDiagnostics
  );
  const signInCodeNow = options.signInCodeNow ?? wallClockMillis;
  const approvals = makeApprovalRequests(
    signInCodeNow,
    options.approvalLifetimeMs
  );
  const approvalWaitMs = options.approvalWaitMs ?? 25_000;
  const { database } = options;
  const libraryOptions = {
    people: () => readTrustRegistry(trustPath).store.people,
    releaseAudio: options.releaseAudio,
  };
  const libraryLayer = Library.forPersonLayer("host", libraryOptions).pipe(
    Layer.provide(database)
  );
  const queueSignalsLayer = QueueSignals.layer;
  const presenceNow = options.presence?.now ?? wallClockMillis;
  const presenceLayer = Presence.layer({
    ...options.presence,
    legacyReportWindowMs: options.presenceWindowMs ?? PRESENCE_WINDOW_MS,
  }).pipe(
    Layer.provide(database),
    Layer.provide(options.presence?.journal ?? PresenceJournal.unrecorded)
  );
  let presenceService: typeof Presence.Service | null = null;
  let importerService: typeof PlaylistImporter.Service | null = null;
  let recordAnalysis:
    | ((
        setId: string,
        analysis: SetAnalysis
      ) => Effect.Effect<SetAnalysisOutcome>)
    | null = null;
  const routes = Layer.effectDiscard(
    Effect.gen(function* registerRoutes() {
      const deps = yield* makeRouteDeps({
        approvalWaitMs,
        approvals,
        attempts,
        build,
        libraryOptions,
        options,
        presenceNow,
        relayPlayback,
        signInCodeNow,
        streamSecret,
        trustPath,
      });
      ({
        importer: importerService,
        presence: presenceService,
        recordAnalysis,
      } = deps);
      const {
        announce,
        announceForCaller,
        audio,
        autoDownloadSaved,
        db,
        detailsState,
        enrichSavedSet,
        fillDetails,
        libraryOf,
        presence,
        readAlbumBeforeSave,
        readsSet,
        resumeTracklist,
        scope,
        signals,
        startTracklist,
      } = deps;
      const setGroup = HttpApiBuilder.group(OrbisApi, "sets", (handlers) =>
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
                      Option.getOrUndefined(
                        Headers.get(request.headers, "range")
                      ),
                      params.id,
                      caller.person.id,
                      new URL(request.url, "http://localhost").searchParams.get(
                        "grant"
                      )
                    )
                  ),
                  Effect.tap((response) =>
                    annotateAudio(audioDelivery(response))
                  ),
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
                if (
                  saved.titleEditedByUser ||
                  saved.metadataState === "enriched"
                ) {
                  yield* fillDetails(saved);
                  return yield* autoDownloadSaved(saved, caller.person);
                }
                return yield* autoDownloadSaved(
                  yield* enrichSavedSet(saved, personal),
                  caller.person
                );
              }).pipe(
                Effect.tap(() => announceForCaller("library", ownDevices))
              )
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
          .handleRaw("updateTitle", ({ params }) =>
            withFailureResponse(
              Effect.gen(function* updateSetTitle() {
                const input =
                  yield* HttpServerRequest.schemaBodyJson(UpdateTitlePayload);
                const personal = yield* Library;
                return yield* personal.updateTitle(params.id, input.title);
              }).pipe(
                Effect.tap(() => announceForCaller("library", ownDevices))
              )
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
              }).pipe(
                Effect.tap(() => announceForCaller("library", ownDevices))
              )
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
      yield* Layer.buildWithScope(
        HttpApiBuilder.layer(OrbisApi, { openapiPath: "/openapi.json" }).pipe(
          Layer.provide(setGroup),
          Layer.provide(appleMusicGroup(deps)),
          Layer.provide(playlistGroup(deps)),
          Layer.provide(queueGroup(deps)),
          Layer.provide(libraryGroup(deps)),
          Layer.provide(systemGroup(deps)),
          Layer.provide(shareGroup(deps)),
          Layer.provide(diagnosticsGroup(deps)),
          Layer.provide(signInGroup(deps)),
          Layer.provide(eventsGroup(deps)),
          Layer.provide(presenceGroup(deps)),
          Layer.provide(peopleGroup(deps)),
          Layer.provide(adminGroup(deps)),
          Layer.provide(devicesGroup(deps)),
          Layer.provide(
            Layer.succeed(SetAccess, {
              bearer: (effect) =>
                Effect.flatMap(
                  Effect.withFiberSucceed((fiber) =>
                    Context.getOption(fiber.context, AcceptedAccess)
                  ),
                  Option.match({
                    onNone: () => Effect.die("Accepted access context missing"),
                    onSome: (access) =>
                      Effect.gen(function* provideCallerServices() {
                        const personalLibrary = yield* libraryOf(
                          access.person.id,
                          libraryOptions
                        );
                        const personalQueue = yield* Queue.forPerson(
                          access.person.id
                        ).pipe(
                          Effect.provideService(Database, db),
                          Effect.provideService(QueueSignals, signals),
                          Effect.provideService(Presence, presence),
                          Effect.provideService(Library, personalLibrary)
                        );
                        return yield* Effect.provideService(
                          Effect.gen(function* callerRequest() {
                            const request =
                              yield* HttpServerRequest.HttpServerRequest;
                            if (
                              request.headers["x-orbis-ingress"] ===
                              "funnel-forward"
                            ) {
                              const key = readTrustRegistry(
                                trustPath
                              ).store.keys.find(
                                (record) => record.id === access.keyId
                              );
                              yield* annotateForwardedRequest(
                                key?.label ?? null
                              );
                            }
                            return yield* effect;
                          }),
                          SetCaller,
                          access
                        ).pipe(
                          Effect.provideService(Library, personalLibrary),
                          Effect.provideService(Queue, personalQueue)
                        );
                      }),
                  })
                ),
            })
          ),
          Layer.provide(HttpServer.layerServices)
        ),
        scope
      );
    })
  );
  const app = HttpRouter.toWebHandler(
    routes.pipe(
      Layer.provide(options.audio),
      Layer.provide(libraryLayer),
      Layer.provide(presenceLayer),
      Layer.provide(queueSignalsLayer),
      Layer.provide(options.metadata ?? Metadata.unconfigured()),
      Layer.provide(options.titleReviser ?? TitleReviser.unconfigured()),
      Layer.provide(options.versos ?? Versos.unconfigured()),
      Layer.provide(database),
      Layer.provide(loggingLayer),
      Layer.provide(
        Layer.succeed(
          DownloadMoveObserver,
          options.observeDownloadMoves ?? DownloadMoveObserver.defaultValue()
        )
      )
    ),
    {
      disableLogger: true,
      middleware: makeRequestLogMiddleware(options.logging),
    }
  );
  /**
   * A sign-in attempt counts toward the failed-key limit before it runs. A
   * client over the limit is refused before any lookup, so it cannot spend a
   * code.
   */
  const openRoute = async (
    request: Request,
    client: string,
    counting: "counted" | "counts-failures"
  ): Promise<Response> => {
    if (counting === "counted" && attempts.signInAttempt(client)) {
      return tooManyAttempts();
    }
    const bounded = await boundedBody(request);
    if (bounded === null) {
      return bodyTooLarge();
    }
    return await app.handler(
      bounded,
      // SAFETY: the sign-in handlers read no caller-bound service.
      // oxlint-disable-next-line typescript/no-unsafe-type-assertion -- see the SAFETY comment above.
      Context.make(ClientAddress, client) as Context.Context<
        Library | Queue | ClientAddress
      >
    );
  };
  const shareRoute = async (request: Request): Promise<Response> =>
    await app.handler(
      request,
      // SAFETY: the share handlers read no caller-bound service.
      // oxlint-disable-next-line typescript/no-unsafe-type-assertion -- see the SAFETY comment above.
      Context.empty() as Context.Context<Library | Queue | ClientAddress>
    );
  const initialize = async () =>
    await app.handler(
      new Request("http://orbis.internal/health"),
      // SAFETY: the health route reads no caller-bound service.
      // oxlint-disable-next-line typescript/no-unsafe-type-assertion -- see the SAFETY comment above.
      Context.empty() as Context.Context<Library | Queue | ClientAddress>
    );
  return {
    dispose: app.dispose,
    expirePresence: async (): Promise<void> => {
      await initialize();
      if (presenceService) {
        await Effect.runPromise(presenceService.expire(presenceNow()));
      }
    },
    handler: async (
      request: Request,
      mode: AccessMode,
      clientAddress = "unknown"
    ): Promise<Response> => {
      const host = request.headers.get("host") ?? new URL(request.url).host;
      const authorization = request.headers.get("authorization");
      const open =
        request.method === "POST"
          ? OPEN_ROUTES.get(routePath(request.url))
          : undefined;
      if (open !== undefined) {
        return await openRoute(request, clientAddress, open);
      }
      if (isShareRoute(request)) {
        return await shareRoute(request);
      }
      const registry = readTrustRegistry(trustPath);
      const logRefusal = (status: number, fields: LoggedRecord) => {
        const logger = startRequestLog({
          method: request.method,
          path: safeRequestPath(request.url),
          requestId: crypto.randomUUID(),
        });
        logger.set(fields);
        finishRequestLog(
          logger,
          { outcome: "rejected", status },
          options.logging
        );
      };
      const streamAccess = grantAccess(
        request,
        mode,
        registry.store,
        streamSecret
      );
      if (rejectedStreamGrant(request, streamAccess)) {
        logRefusal(401, {
          audio: {
            grant: streamAccess?.grant ?? "unchecked",
            reason: "grant-refused",
            result: "refused",
            set: streamAccess?.set ?? null,
          },
        });
        return withOrigin(
          Response.json({ message: "Invalid stream grant." }, { status: 401 })
        );
      }
      const decision =
        streamAccess?.decision ??
        decideAccess({
          authorization,
          hasOrigin: false,
          host,
          mode,
          store: registry.store,
        });
      if (
        mode === "device" &&
        authorization !== null &&
        decision.kind === "rejected" &&
        decision.statusCode === 401 &&
        attempts.badKey(clientAddress)
      ) {
        return withOrigin(tooManyAttempts());
      }
      if (decision.kind === "rejected") {
        const refusal = refusalFor(request, decision);
        // A damaged trust store refuses every device. Without `trustStore` the
        // only visible symptom is a sudden run of 401 responses.
        logRefusal(refusal.statusCode, {
          reason: refusal.message,
          trustStore: registry.storeError,
        });
        return withOrigin(
          Response.json(
            { message: refusal.message },
            { status: refusal.statusCode }
          )
        );
      }
      if (options.recordKeyUse !== false) {
        await Effect.runPromise(
          trustOperation(() => {
            markKeyUsed(trustPath, decision.keyId);
          }).pipe(Effect.ignore)
        );
      }
      const response = await app.handler(
        request,
        // SAFETY: SetAccess provides the caller-bound Library and Queue before handlers read them.
        // oxlint-disable-next-line typescript/no-unsafe-type-assertion -- see the SAFETY comment above.
        Context.make(SetCaller, decision).pipe(
          Context.add(AcceptedAccess, decision),
          Context.add(ClientAddress, clientAddress)
        ) as Context.Context<Library | Queue | SetCaller | ClientAddress>
      );
      return withOrigin(
        forwardedResponse(request, response, registry.store, decision.keyId)
      );
    },
    initialize,
    /**
     * Store an analysis the audio node reported and, when it changed, tell every viewer of the Set.
     */
    recordAnalysis: async (
      setId: string,
      analysis: SetAnalysis
    ): Promise<SetAnalysisOutcome> => {
      await initialize();
      return recordAnalysis
        ? await Effect.runPromise(recordAnalysis(setId, analysis))
        : "unknown-set";
    },
    resumeImports: async (): Promise<void> => {
      await initialize();
      if (importerService) {
        await Effect.runPromise(importerService.resume);
      }
    },
  };
};
