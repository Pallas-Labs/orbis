import { Effect, Layer, ManagedRuntime, Redacted } from "effect";
import { HttpServerResponse } from "effect/http";

import { makeAlarmScheduler } from "../../server/src/alarm-scheduler.js";
import { createPortableApp } from "../../server/src/app-core.js";
import { releaseAudio } from "../../server/src/audio-release.js";
import {
  buildInfo,
  commitFromEnvironment,
} from "../../server/src/build-info.js";
import { Library } from "../../server/src/library.js";
import {
  finishRequestLog,
  flushTelemetry,
  outcomeForStatus,
  startRequestLog,
} from "../../server/src/logging.js";
import type { LoggingOptions } from "../../server/src/logging.js";
import { Metadata } from "../../server/src/metadata.js";
import { issueStreamGrant } from "../../server/src/stream-grant-core.js";
import { TagProposer } from "../../server/src/tag-proposer.js";
import { TitleReviser } from "../../server/src/title-reviser.js";
import { Versos } from "../../server/src/versos.js";
import { wallClockMillis } from "../../server/src/wall-clock.js";
import { makeAudioLayer } from "./audio.js";
import { transferRequest } from "./data-transfer.js";
import { databaseLayer } from "./database.js";
import type { Environment } from "./index.js";
import { GroupAudioNode } from "./node.js";
import { recoverHost } from "./recovery.js";
import { registerTrustStorage } from "./trust-storage.js";

/** An environment variable that holds a value. */
const present = (value: string | undefined): value is string =>
  value !== undefined && value !== "";

/**
 * The Group's events go to Workers Logs and, with Access credentials, to SigNoz
 * through the endpoint the playback relay already uses.
 */
const groupLogging = (
  ctx: DurableObjectState,
  env: Environment
): LoggingOptions => {
  const id = env.SIGNOZ_OTLP_ACCESS_CLIENT_ID;
  const secret = env.SIGNOZ_OTLP_ACCESS_CLIENT_SECRET;

  const otlp =
    present(id) && present(secret)
      ? {
          commit: commitFromEnvironment({ ORBIS_COMMIT: env.ORBIS_COMMIT }),
          component: "group" as const,
          headers: {
            "CF-Access-Client-Id": id,
            "CF-Access-Client-Secret": secret,
          },
          url: env.SIGNOZ_OTLP_URL ?? "https://otlp.parthm.me/v1/logs",
          waitUntil: (promise: Promise<unknown>) => {
            ctx.waitUntil(promise);
          },
        }
      : undefined;

  return { environment: "production", otlp, pretty: false, silent: false };
};

/**
 * Everything the Group runs. `Group` in `group.ts` loads this module when the
 * object starts and passes each event here.
 */
export class GroupCore {
  private readonly alarms;
  private readonly app;
  private readonly ctx: DurableObjectState;
  private readonly env: Environment;
  private readonly logging: LoggingOptions;
  private readonly node: GroupAudioNode;
  constructor(ctx: DurableObjectState, env: Environment) {
    this.ctx = ctx;
    this.env = env;
    const trustPath = ctx.id.toString();
    registerTrustStorage(trustPath, ctx.storage);

    if (!/^[a-fA-F0-9]{64}$/u.test(env.STREAM_GRANT_SECRET)) {
      throw new Error("STREAM_GRANT_SECRET must encode 32 bytes as hex.");
    }

    // oxlint-disable-next-line typescript/no-unsafe-assignment, typescript/no-unsafe-call, typescript/no-unsafe-member-access -- this Worker's type setup reads the Buffer value as any (tsc too); the annotation gives the secret its type.
    const streamSecret: Buffer = Buffer.from(env.STREAM_GRANT_SECRET, "hex");
    const audioNode = URL.parse(env.AUDIO_NODE_URL);

    if (audioNode?.protocol !== "https:" && audioNode?.protocol !== "http:") {
      throw new Error("AUDIO_NODE_URL must be an absolute http(s) URL.");
    }

    const database = databaseLayer(ctx.storage);

    const release = (id: string) =>
      releaseAudio(id, undefined, (releasedId) =>
        Effect.sync(() => {
          this.node.release(releasedId);
        })
      );

    const runtime = ManagedRuntime.make(
      Library.forPersonLayer("host", { releaseAudio: release }).pipe(
        Layer.provideMerge(database)
      )
    );

    this.logging = groupLogging(ctx, env);
    this.node = new GroupAudioNode(
      ctx,
      runtime,
      trustPath,
      // `this.app` is assigned below; a node message arrives only after the constructor returns.
      async (setId, analysis) => await this.app.recordAnalysis(setId, analysis),
      this.logging
    );
    this.alarms = makeAlarmScheduler({
      deleteAlarm: async () => {
        await ctx.storage.deleteAlarm();
      },
      setAlarm: async (at) => {
        await ctx.storage.setAlarm(at);
      },
    });
    this.app = createPortableApp({
      audio: makeAudioLayer(this.node),
      audioResponse: (_file, _range, setId, personId, query) => {
        const url = new URL(
          `/api/sets/${encodeURIComponent(setId)}/audio`,
          audioNode
        );

        url.searchParams.set(
          "grant",
          query.get("grant") ?? issueStreamGrant(streamSecret, setId, personId)
        );

        // The node answers these as HLS (PAL-4710); without it the address is the audio file's.
        const hls = query.get("hls");

        if (hls !== null) {
          url.searchParams.set("hls", hls);
        }

        return HttpServerResponse.redirect(url.toString(), { status: 302 });
      },
      build: buildInfo(
        commitFromEnvironment({ ORBIS_COMMIT: env.ORBIS_COMMIT })
      ),
      database,
      logging: this.logging,
      metadata: Metadata.layer({
        appleMusic:
          present(env.APPLE_MUSIC_TEAM_ID) &&
          present(env.APPLE_MUSIC_KEY_ID) &&
          present(env.APPLE_MUSIC_PRIVATE_KEY)
            ? {
                keyId: env.APPLE_MUSIC_KEY_ID,
                privateKey: env.APPLE_MUSIC_PRIVATE_KEY,
                teamId: env.APPLE_MUSIC_TEAM_ID,
              }
            : undefined,
        youTubeApiKey: env.YOUTUBE_API_KEY,
        ytDlp: { read: this.node.readDetails },
      }),
      playbackDiagnostics: {
        accessClientId: env.SIGNOZ_OTLP_ACCESS_CLIENT_ID ?? "",
        accessClientSecret: env.SIGNOZ_OTLP_ACCESS_CLIENT_SECRET ?? "",
        environment: "production",
        url: env.SIGNOZ_OTLP_URL ?? "https://otlp.parthm.me/v1/logs",
      },
      playlistImports: { heartbeat: this.alarms.slot("playlist-imports") },
      presence: { alarm: this.alarms.slot("presence") },
      publicApiPath: "/api",
      releaseAudio: release,
      streamSecret,
      tagProposer: TagProposer.layer({
        apiKey: env.ANTHROPIC_API_KEY,
        model: env.ORBIS_TAG_MODEL,
      }),
      titleReviser: TitleReviser.layer({
        apiKey: env.ANTHROPIC_API_KEY,
        model: env.ORBIS_TITLE_MODEL,
      }),
      detailsAlarm: this.alarms.slot("details"),
      tracklistAlarm: this.alarms.slot("tracklists"),
      trustPath,
      versos:
        present(env.VERSOS_URL) && present(env.VERSOS_API_KEY)
          ? Versos.layer({
              key: Redacted.make(env.VERSOS_API_KEY),
              url: env.VERSOS_URL,
            })
          : Versos.unconfigured(),
    });
  }

  /** Migrates the database and builds the routes; `Group` runs it before any event. */
  async start(): Promise<void> {
    const response = await this.app.initialize();

    if (!response.ok) {
      throw new Error("Group database initialization failed.");
    }
  }

  async webSocketMessage(
    socket: WebSocket,
    message: string | ArrayBuffer
  ): Promise<void> {
    try {
      await this.node.message(socket, message);
    } catch {
      this.node.disconnected(socket, 1011);
    }
  }

  webSocketClose(socket: WebSocket, code: number, reason: string): void {
    this.node.disconnected(socket, code, reason);
  }

  webSocketError(socket: WebSocket): void {
    this.node.disconnected(socket, 1011);
  }

  /** Keeps the object awake until this event's spans and events reach SigNoz. */
  private flushTelemetry(): void {
    if (this.logging.otlp !== undefined) {
      this.ctx.waitUntil(flushTelemetry());
    }
  }

  async alarm(): Promise<void> {
    try {
      await this.runAlarm();
    } finally {
      this.flushTelemetry();
    }
  }

  private async runAlarm(): Promise<void> {
    this.alarms.fired(wallClockMillis());

    const outcomes = await Promise.allSettled([
      this.app.expirePresence(),
      this.app.resumeImports(),
      this.app.readDueTracklists(),
      this.app.readDueDetails(),
    ]);

    await this.alarms.sync();

    // A failure makes Cloudflare run the alarm again.
    for (const outcome of outcomes) {
      if (outcome.status === "rejected") {
        throw outcome.reason;
      }
    }
  }

  async fetch(request: Request): Promise<Response> {
    try {
      return await this.route(request);
    } finally {
      this.flushTelemetry();
    }
  }

  private async route(request: Request): Promise<Response> {
    if (new URL(request.url).pathname === "/recovery") {
      const logger = startRequestLog({
        method: request.method,
        path: "/api/recovery",
        requestId: crypto.randomUUID(),
      });

      const response = recoverHost(request, this.ctx.id.toString());
      finishRequestLog(
        logger,
        { outcome: outcomeForStatus(response.status), status: response.status },
        this.logging
      );

      return response;
    }

    if (new URL(request.url).pathname === "/node") {
      return this.node.accept(request);
    }

    if (
      request.method === "GET" &&
      new URL(request.url).pathname === "/health"
    ) {
      return await this.app.initialize();
    }

    const path = new URL(request.url).pathname;

    if (path === "/import" || path === "/export") {
      return await transferRequest({
        bootstrapDigest: this.env.IMPORT_NODE_KEY_DIGEST,
        request,
        storage: this.ctx.storage,
        trustPath: this.ctx.id.toString(),
      });
    }

    return await this.app.handler(
      request,
      "device",
      request.headers.get("CF-Connecting-IP") ?? "unknown"
    );
  }
}
