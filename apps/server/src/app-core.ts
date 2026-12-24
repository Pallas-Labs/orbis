import type { SetAnalysis } from "@orbis/contracts";
import { OrbisApi, SetAccess, SetCaller } from "@orbis/contracts/http-api";
import { Context, Effect, Layer, Option } from "effect";
import { HttpRouter, HttpServer, HttpServerRequest } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { makeAppMetricsRelay } from "./app-metrics.js";
import { makeApprovalRequests } from "./approval-requests.js";
import { makeAttemptLimiter } from "./attempt-limiter.js";
import { buildInfo } from "./build-info.js";
import { readCapped } from "./capped-read.js";
import { ClientAddress } from "./client-address.js";
import { routePath, withConditionalLibraryRead } from "./conditional-read.js";
import { Database } from "./db/service.js";
import { DownloadMoveObserver } from "./download-state.js";
import type { AccessDecision, AccessMode, TrustStore } from "./identity.js";
import {
  decideAccess,
  holdsReadOnlyKey,
  markKeyUsed,
  readTrustRegistry,
} from "./identity.js";
import { Library } from "./library.js";
import type { LoggedRecord } from "./logging.js";
import {
  annotateForwardedRequest,
  configureLogging,
  finishRequestLog,
  loggingLayer,
  makeRequestLogMiddleware,
  tracingLayer,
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
import { autoTagsGroup } from "./routes/auto-tags.js";
import { makeRouteDeps } from "./routes/deps.js";
import type { PortableAppOptions, RouteDeps } from "./routes/deps.js";
import { devicesGroup } from "./routes/devices.js";
import { diagnosticsGroup } from "./routes/diagnostics.js";
import { eventsGroup } from "./routes/events.js";
import { libraryGroup } from "./routes/library.js";
import { peopleGroup } from "./routes/people.js";
import { playlistGroup } from "./routes/playlists.js";
import { presenceGroup } from "./routes/presence.js";
import { queueGroup } from "./routes/queue.js";
import { setGroup } from "./routes/sets.js";
import { shareGroup } from "./routes/share.js";
import { signInGroup } from "./routes/sign-in.js";
import { TOO_MANY_ATTEMPTS } from "./routes/support.js";
import { systemGroup } from "./routes/system.js";
import type { SetAnalysisOutcome } from "./set-analysis.js";
import { checkStreamGrant } from "./stream-grant-core.js";
import type { StreamGrantVerdict } from "./stream-grant-core.js";
import { TagProposer } from "./tag-proposer.js";
import { TitleReviser } from "./title-reviser.js";
import { trustOperation } from "./trust-storage.js";
import { Versos } from "./versos.js";
import { wallClockMillis } from "./wall-clock.js";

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
 * the Authorization header says, so a key cannot skip the failed-key limit. Only
 * a read-only key is refused first, as it is on every route that changes something.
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

const openRouteFor = (request: Request, trustPath: string | undefined) => {
  const open =
    request.method === "POST"
      ? OPEN_ROUTES.get(routePath(request.url))
      : undefined;

  const authorization = request.headers.get("authorization");

  return open !== undefined &&
    authorization !== null &&
    holdsReadOnlyKey(readTrustRegistry(trustPath).store, authorization)
    ? undefined
    : open;
};

const APPROVER_ROUTES: ReadonlySet<string> = new Set([
  "/me/sign-in-requests/approve",
  "/me/sign-in-requests/find",
]);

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

  const relayMetrics = makeAppMetricsRelay(options.playbackDiagnostics);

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
  let readDueDetails: RouteDeps["readDueDetails"] | null = null;
  let readDueTracklists: RouteDeps["readDueTracklists"] | null = null;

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
        relayMetrics,
        relayPlayback,
        signInCodeNow,
        streamSecret,
        trustPath,
      });

      ({
        importer: importerService,
        presence: presenceService,
        readDueDetails,
        readDueTracklists,
        recordAnalysis,
      } = deps);
      const { db, libraryOf, presence, scope, signals } = deps;

      yield* Layer.buildWithScope(
        HttpApiBuilder.layer(OrbisApi, { openapiPath: "/openapi.json" }).pipe(
          Layer.provide(setGroup(deps)),
          Layer.provide(appleMusicGroup(deps)),
          Layer.provide(playlistGroup(deps)),
          Layer.provide(autoTagsGroup(deps)),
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
                          { ...libraryOptions, viewerId: access.person.id }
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
      Layer.provide(options.tagProposer ?? TagProposer.unconfigured()),
      Layer.provide(options.titleReviser ?? TitleReviser.unconfigured()),
      Layer.provide(options.versos ?? Versos.unconfigured()),
      Layer.provide(database),
      Layer.provide(loggingLayer),
      // Merged, not provided: the router reads the tracer from the context it serves with.
      Layer.provideMerge(tracingLayer(options.logging?.otlp)),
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

      const open = openRouteFor(request, trustPath);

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
          method: request.method,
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

      const response = await withConditionalLibraryRead(
        request,
        await app.handler(
          request,
          // SAFETY: SetAccess provides the caller-bound Library and Queue before handlers read them.
          // oxlint-disable-next-line typescript/no-unsafe-type-assertion -- see the SAFETY comment above.
          Context.make(SetCaller, decision).pipe(
            Context.add(AcceptedAccess, decision),
            Context.add(ClientAddress, clientAddress)
          ) as Context.Context<Library | Queue | SetCaller | ClientAddress>
        )
      );

      return withOrigin(
        forwardedResponse(request, response, registry.store, decision.keyId)
      );
    },
    initialize,
    /** Reads the details of one Set whose earlier read failed, when its turn has come. */
    readDueDetails: async (): Promise<void> => {
      await initialize();

      if (readDueDetails) {
        await Effect.runPromise(readDueDetails());
      }
    },
    /** Looks for the Tracklists Versos was still working on. */
    readDueTracklists: async (): Promise<void> => {
      await initialize();

      if (readDueTracklists) {
        await Effect.runPromise(readDueTracklists());
      }
    },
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
