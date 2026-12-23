import { playbackLosses } from "@orbis/contracts/http-api";
import type { PlaybackDiagnosticsPayload } from "@orbis/contracts/http-api";
import { Data, Schema } from "effect";

import { epochMillisOf, wallClockMillis } from "./wall-clock.js";

export interface PlaybackDiagnosticsOptions {
  readonly url: string;
  readonly accessClientId: string;
  readonly accessClientSecret: string;
  readonly environment: string;
  /** How long one export may take before it fails as a deadline; 5 seconds by default. */
  readonly timeoutMs?: number;
}

type AttributeValue =
  | { stringValue: string }
  | { intValue: string }
  | { doubleValue: number }
  | { boolValue: boolean };

export interface Attribute {
  key: string;
  value: AttributeValue;
}

export const text = (key: string, value: string): Attribute => ({
  key,
  value: { stringValue: value },
});

export const integer = (key: string, value: number): Attribute => ({
  key,
  value: { intValue: String(value) },
});

export const double = (key: string, value: number): Attribute => ({
  key,
  value: { doubleValue: value },
});

export const bool = (key: string, value: boolean): Attribute => ({
  key,
  value: { boolValue: value },
});

const maybeDouble = (
  key: string,
  value: number | null | undefined
): Attribute[] =>
  value === null || value === undefined ? [] : [double(key, value)];

const maybeInteger = (key: string, value: number | undefined): Attribute[] =>
  value === undefined ? [] : [integer(key, value)];

export const nanoTime = (milliseconds: number) =>
  String(
    BigInt(Math.trunc(milliseconds)) * 1_000_000n +
      BigInt(Math.round((milliseconds % 1) * 1_000_000))
  );

type Event = PlaybackDiagnosticsPayload["entries"][number]["event"];

type KeysOf<E> = E extends unknown ? keyof E : never;

type EventKind = KeysOf<Event>;

type ValueOf<E, K extends EventKind> = E extends { [P in K]: infer V }
  ? V
  : never;

type EventValue<K extends EventKind> = ValueOf<Event, K>;

interface ErrorValue {
  code: number;
  domain: string;
}

const errorType = (error: ErrorValue) =>
  text("error.type", `${error.domain}:${error.code}`);

const none = (): Attribute[] => [];

const isSuccess = (status: number | undefined) =>
  status !== undefined && status >= 200 && status < 300;

type EventAttributes = {
  [K in EventKind]: (value: EventValue<K>) => Attribute[];
};

const eventAttributes: EventAttributes = {
  access: ({ _0: { metrics } }) => [
    integer("playback.access.stalls", metrics.stalls),
    ...maybeDouble("playback.access.observed_bitrate", metrics.observedBitrate),
    integer("playback.access.bytes_transferred", metrics.bytesTransferred),
  ],
  activation: ({ _0 }) => [
    text("playback.phase", _0.phase),
    ...maybeDouble("playback.activation.duration", _0.requestDuration),
  ],
  api: ({ _0 }) => [
    text("playback.api.route", _0.route),
    text("playback.api.outcome", _0.outcome),
    ...maybeDouble("playback.api.ms", _0.ms),
    ...maybeInteger("playback.api.status", _0.status),
    ...maybeInteger("playback.api.bytes", _0.bytes),
    ...(_0.notModified === undefined
      ? []
      : [bool("playback.api.not_modified", _0.notModified)]),
  ],
  appOpened: ({ _0 }) => [
    text("playback.app_opened.start", _0.start),
    text("playback.app_opened.key", _0.key),
    text("playback.app_opened.library_source", _0.librarySource),
    ...maybeDouble("playback.app_opened.ms_to_library", _0.msToLibrary),
  ],
  audioCache: ({ _0 }) => [
    text("playback.audio_cache.result", _0.result),
    integer("playback.audio_cache.bytes", _0.bytes),
    ...maybeDouble("playback.audio_cache.seconds_ahead", _0.secondsAhead),
  ],
  buffer: ({ _0 }) => [text("playback.reason", _0.reason)],
  command: ({ _0 }) => [
    text("playback.command.kind", _0.kind),
    text("playback.command.origin", _0.origin),
    ...maybeDouble("playback.command.target", _0.target),
  ],
  discontinuity: ({ _0 }) => maybeDouble("playback.discontinuity.gap", _0.gap),
  download: ({ _0 }) => [
    text("playback.phase", _0.phase),
    ...(_0.phase === "answered"
      ? [
          ...maybeDouble("playback.download.ms", _0.ms),
          ...maybeInteger("playback.download.status", _0.status),
        ]
      : []),
    ...(_0.phase === "shown"
      ? [text("playback.download.capsule", _0.capsule)]
      : []),
  ],
  ended: ({ _0 }) => [
    bool("playback.ended.premature", _0.premature),
    ...(_0.reason === undefined
      ? []
      : [text("playback.ended.reason", _0.reason)]),
  ],
  error: ({ _0 }) => [errorType(_0)],
  filter: ({ _0 }) => [
    integer("playback.filter.results", _0.results),
    integer("playback.filter.tags.artist", _0.tags.artist),
    integer("playback.filter.tags.series", _0.tags.series),
    integer("playback.filter.tags.sound", _0.tags.sound),
    integer("playback.filter.tags.vibe", _0.tags.vibe),
    integer("playback.filter.tags.scene", _0.tags.scene),
    integer("playback.filter.tags.tempo", _0.tags.tempo),
    integer("playback.filter.tags.kind", _0.tags.kind),
  ],
  interruption: ({ _0 }) => [text("playback.phase", _0.phase)],
  item: ({ _0 }) => [
    text("playback.phase", _0.phase),
    ...(_0.error ? [errorType(_0.error)] : []),
  ],
  network: ({ _0 }) => [
    text("playback.network.path", _0.path),
    bool("playback.network.expensive", _0.expensive),
    bool("playback.network.constrained", _0.constrained),
  ],
  opened: ({ _0 }) => [text("playback.opened.from", _0.from)],
  playHeld: ({ _0 }) => [text("playback.reason", _0.reason)],
  reset: none,
  route: ({ _0 }) => [text("playback.reason", _0.reason)],
  sample: none,
  scrub: ({ _0 }) =>
    _0.phase === "ended"
      ? [
          text("playback.phase", _0.phase),
          ...maybeDouble("playback.scrub.drag_ms", _0.dragMs),
          integer("playback.scrub.value_changes", _0.valueChanges),
        ]
      : [text("playback.phase", _0.phase)],
  seekResult: ({ _0 }) => [
    ...maybeDouble("playback.seek.duration", _0.duration),
    bool("playback.seek.finished", _0.finished),
    ...maybeDouble("playback.seek.target", _0.target),
    ...maybeDouble("playback.seek.actual", _0.actual),
  ],
  session: ({ _0 }) => [text("playback.phase", _0.phase)],
  setLeft: ({ _0 }) => [
    text("playback.set_left.reason", _0.reason),
    ...maybeDouble("playback.set_left.seconds_heard", _0.secondsHeard),
  ],
  soundStarted: ({ _0 }) =>
    maybeDouble("playback.sound_started.ms", _0.msSinceCommand),
  stallUnrecovered: none,
  stalled: none,
  state: ({ _0 }) => [text("playback.state.from", _0.from)],
  surface: ({ _0 }) => [
    text("playback.surface", _0.surface),
    text("playback.phase", _0.phase),
  ],
  timeJumped: none,
  waiting: ({ _0 }) => [text("playback.reason", _0.reason)],
};

type TimingEvent = Extract<
  Event,
  | { api: unknown }
  | { download: unknown }
  | { playHeld: unknown }
  | { scrub: unknown }
  | { soundStarted: unknown }
>;

type DiagnosticEvent = Extract<
  Event,
  | { appOpened: unknown }
  | { audioCache: unknown }
  | { filter: unknown }
  | { network: unknown }
  | { opened: unknown }
  | { setLeft: unknown }
  | { surface: unknown }
>;

type PlayerEvent = Exclude<Event, TimingEvent | DiagnosticEvent>;

/** The entries that time a tap to a visible change, as opposed to the player's own record. */
const isTimingEvent = (event: Event): event is TimingEvent =>
  "api" in event ||
  "download" in event ||
  "playHeld" in event ||
  "scrub" in event ||
  "soundStarted" in event;

const isDiagnosticEvent = (event: Event): event is DiagnosticEvent =>
  "appOpened" in event ||
  "audioCache" in event ||
  "filter" in event ||
  "network" in event ||
  "opened" in event ||
  "setLeft" in event ||
  "surface" in event;

const timingFacts = (event: TimingEvent) => {
  if ("api" in event) {
    return { attributes: eventAttributes.api(event.api), kind: "api" };
  }

  if ("download" in event) {
    return {
      attributes: eventAttributes.download(event.download),
      kind: "download",
    };
  }

  if ("playHeld" in event) {
    return {
      attributes: eventAttributes.playHeld(event.playHeld),
      kind: "play_held",
    };
  }

  if ("scrub" in event) {
    return { attributes: eventAttributes.scrub(event.scrub), kind: "scrub" };
  }

  return {
    attributes: eventAttributes.soundStarted(event.soundStarted),
    kind: "sound_started",
  };
};

const timingWarning = (event: TimingEvent) => {
  if ("api" in event) {
    return event.api._0.outcome !== "ok";
  }

  if (!("download" in event)) {
    return false;
  }

  const download = event.download._0;

  return download.phase === "answered"
    ? !isSuccess(download.status)
    : download.phase === "shown" && download.capsule === "failed";
};

const playerWarning = (event: PlayerEvent) =>
  "stalled" in event ||
  "stallUnrecovered" in event ||
  "error" in event ||
  ("item" in event && event.item._0.phase === "failed") ||
  ("session" in event && event.session._0.phase === "failed") ||
  ("activation" in event && event.activation._0.phase === "failed") ||
  ("seekResult" in event && !event.seekResult._0.finished) ||
  ("ended" in event && event.ended._0.premature) ||
  ("state" in event && event.state._0.to === "failed");

/**
 * The attributes and event name a log entry carries. The schema accepts only
 * single-key events, so the first key each member matches names its kind; the
 * unreachable tail keeps a new event kind a compile error until it is handled.
 */
const playerFacts = (event: PlayerEvent) => {
  if ("access" in event) {
    return { attributes: eventAttributes.access(event.access), kind: "access" };
  }

  if ("activation" in event) {
    return {
      attributes: eventAttributes.activation(event.activation),
      kind: "activation",
    };
  }

  if ("buffer" in event) {
    return { attributes: eventAttributes.buffer(event.buffer), kind: "buffer" };
  }

  if ("command" in event) {
    return {
      attributes: eventAttributes.command(event.command),
      kind: "command",
    };
  }

  if ("discontinuity" in event) {
    return {
      attributes: eventAttributes.discontinuity(event.discontinuity),
      kind: "discontinuity",
    };
  }

  if ("ended" in event) {
    return { attributes: eventAttributes.ended(event.ended), kind: "ended" };
  }

  if ("error" in event) {
    return { attributes: eventAttributes.error(event.error), kind: "error" };
  }

  if ("interruption" in event) {
    return {
      attributes: eventAttributes.interruption(event.interruption),
      kind: "interruption",
    };
  }

  if ("item" in event) {
    return { attributes: eventAttributes.item(event.item), kind: "item" };
  }

  if ("reset" in event) {
    return { attributes: eventAttributes.reset(event.reset), kind: "reset" };
  }

  if ("route" in event) {
    return { attributes: eventAttributes.route(event.route), kind: "route" };
  }

  if ("sample" in event) {
    return { attributes: eventAttributes.sample(event.sample), kind: "sample" };
  }

  if ("seekResult" in event) {
    return {
      attributes: eventAttributes.seekResult(event.seekResult),
      kind: "seekResult",
    };
  }

  if ("session" in event) {
    return {
      attributes: eventAttributes.session(event.session),
      kind: "session",
    };
  }

  if ("stalled" in event) {
    return {
      attributes: eventAttributes.stalled(event.stalled),
      kind: "stalled",
    };
  }

  if ("stallUnrecovered" in event) {
    return {
      attributes: eventAttributes.stallUnrecovered(event.stallUnrecovered),
      kind: "stall_unrecovered",
    };
  }

  if ("state" in event) {
    return { attributes: eventAttributes.state(event.state), kind: "state" };
  }

  if ("timeJumped" in event) {
    return {
      attributes: eventAttributes.timeJumped(event.timeJumped),
      kind: "timeJumped",
    };
  }

  if ("waiting" in event) {
    return {
      attributes: eventAttributes.waiting(event.waiting),
      kind: "waiting",
    };
  }

  const exhaustive: never = event;

  return exhaustive;
};

const diagnosticFacts = (event: DiagnosticEvent) => {
  if ("appOpened" in event) {
    return {
      attributes: eventAttributes.appOpened(event.appOpened),
      kind: "app_opened",
    };
  }

  if ("audioCache" in event) {
    return {
      attributes: eventAttributes.audioCache(event.audioCache),
      kind: "audio_cache",
    };
  }

  if ("filter" in event) {
    return { attributes: eventAttributes.filter(event.filter), kind: "filter" };
  }

  if ("network" in event) {
    return {
      attributes: eventAttributes.network(event.network),
      kind: "network",
    };
  }

  if ("opened" in event) {
    return { attributes: eventAttributes.opened(event.opened), kind: "opened" };
  }

  if ("setLeft" in event) {
    return {
      attributes: eventAttributes.setLeft(event.setLeft),
      kind: "set_left",
    };
  }

  if ("surface" in event) {
    return {
      attributes: eventAttributes.surface(event.surface),
      kind: "surface",
    };
  }

  const exhaustive: never = event;

  return exhaustive;
};

const factsFor = (event: Event) => {
  if (isTimingEvent(event)) {
    return timingFacts(event);
  }

  return isDiagnosticEvent(event) ? diagnosticFacts(event) : playerFacts(event);
};

const isWarning = (event: Event) => {
  if (isTimingEvent(event)) {
    return timingWarning(event);
  }

  return isDiagnosticEvent(event) ? false : playerWarning(event);
};

const logsFor = (batch: PlaybackDiagnosticsPayload, environment: string) => {
  const shared = [text("session.id", batch.runId)];

  const logs = batch.entries.map((entry) => {
    const { event } = entry;
    const { attributes, kind } = factsFor(event);
    const warning = isWarning(event);
    const { carPlay, network } = entry.snapshot;

    const baseFacts: Attribute[] = [
      ...shared,
      ...(network === undefined
        ? []
        : [
            text("playback.network.path", network.path),
            bool("playback.network.expensive", network.expensive),
            bool("playback.network.constrained", network.constrained),
          ]),
      ...(carPlay === undefined ? [] : [bool("playback.carplay", carPlay)]),
      integer("orbis.sequence", entry.sequence),
      text("event.name", `playback.${kind}`),
      integer("playback.generation", entry.snapshot.playbackGeneration),
      integer("playback.seek_id", entry.snapshot.seekID),
      text("playback.state", entry.snapshot.state),
      text("playback.item_state", entry.snapshot.itemState),
      text("playback.waiting_reason", entry.snapshot.waitingReason),
      bool("playback.session_ready", entry.snapshot.sessionReady),
      ...maybeDouble("playback.actual_time", entry.snapshot.actualTime),
      ...(entry.snapshot.setId !== undefined && entry.snapshot.setId !== ""
        ? [text("orbis.set_id", entry.snapshot.setId)]
        : []),
    ];

    const baseKeys = new Set(baseFacts.map((attribute) => attribute.key));

    const facts = [
      ...baseFacts,
      ...attributes.filter((attribute) => !baseKeys.has(attribute.key)),
    ];

    return {
      attributes: facts,
      body: {
        stringValue: JSON.stringify({
          event: entry.event,
          snapshot: entry.snapshot,
          uptime: entry.uptime,
        }),
      },
      severityNumber: warning ? 13 : 9,
      severityText: warning ? "WARN" : "INFO",
      timeUnixNano: nanoTime(entry.wallTime),
    };
  });

  for (const loss of playbackLosses(batch)) {
    logs.push({
      attributes: [
        ...shared,
        text("event.name", "playback.loss"),
        integer(
          "playback.lost_count",
          loss.throughSequence - loss.afterSequence
        ),
        integer("playback.after_sequence", loss.afterSequence),
        integer("playback.through_sequence", loss.throughSequence),
      ],
      body: { stringValue: "Playback history the app could not deliver" },
      severityNumber: 13,
      severityText: "WARN",
      timeUnixNano: nanoTime(
        batch.entries.at(-1)?.wallTime ?? wallClockMillis()
      ),
    });
  }

  return {
    resourceLogs: [
      {
        resource: {
          attributes: [
            text("service.namespace", "orbis"),
            text(
              "service.name",
              batch.metadata.client === "rune" ? "orbis-rune" : "orbis-apple"
            ),
            text("service.version", batch.metadata.appVersion),
            text("app.build_id", batch.metadata.appBuild),
            text("os.name", batch.metadata.osName),
            text("os.version", batch.metadata.osVersion),
            text("deployment.environment.name", environment),
          ],
        },
        scopeLogs: [
          { logRecords: logs, scope: { name: "orbis.playback", version: "1" } },
        ],
      },
    ],
  };
};

const CollectorReceipt = Schema.Struct({
  partialSuccess: Schema.optionalKey(
    Schema.Struct({
      errorMessage: Schema.optionalKey(Schema.String),
      rejectedLogRecords: Schema.optionalKey(
        Schema.Union([Schema.NumberFromString, Schema.Int]).check(
          Schema.isInt(),
          Schema.isGreaterThanOrEqualTo(0)
        )
      ),
    })
  ),
});

const decodeCollectorReceipt = Schema.decodeUnknownSync(CollectorReceipt);

export class PlaybackBodyLimitError extends Data.TaggedError(
  "PlaybackBodyLimitError"
) {}

const cancelBodyReader = async (
  reader: ReadableStreamDefaultReader<Uint8Array>
) => {
  try {
    await reader.cancel();
  } catch {
    return false;
  }
};

export const readBoundedBody = async (
  body: ReadableStream<Uint8Array> | null,
  limit: number,
  signal: AbortSignal
): Promise<string> => {
  if (!body) {
    return "";
  }

  const reader = body.getReader();

  const cancel = () => {
    void cancelBodyReader(reader);
  };

  signal.addEventListener("abort", cancel, { once: true });
  const bytes = new Uint8Array(limit);
  let length = 0;

  const chunks = {
    [Symbol.asyncIterator]: () => ({
      next: async (): Promise<IteratorResult<Uint8Array>> => {
        signal.throwIfAborted();
        const chunk = await reader.read();
        signal.throwIfAborted();

        return chunk.done
          ? { done: true, value: undefined }
          : { done: false, value: chunk.value };
      },
    }),
  };

  try {
    for await (const chunk of chunks) {
      if (chunk.byteLength > limit - length) {
        throw new PlaybackBodyLimitError();
      }

      bytes.set(chunk, length);
      length += chunk.byteLength;
    }

    return new TextDecoder().decode(bytes.subarray(0, length));
  } finally {
    signal.removeEventListener("abort", cancel);
    cancel();
    reader.releaseLock();
  }
};

const retryHeaders = (value: string | null) => {
  if (value === null || value === "" || value.length > 128) {
    return { "retry-after": "1" };
  }

  if (/^\d+$/u.test(value)) {
    const seconds = Number(value);

    return {
      "retry-after": String(Number.isSafeInteger(seconds) ? seconds : 301),
    };
  }

  const date = epochMillisOf(value);

  return {
    "retry-after": Number.isFinite(date)
      ? String(Math.max(0, Math.ceil((date - wallClockMillis()) / 1000)))
      : "1",
  };
};

const unavailable = (name: string, retryAfter: string | null = null) =>
  Response.json(
    { message: `${name} collector unavailable.` },
    { headers: retryHeaders(retryAfter), status: 503 }
  );

const refused = (name: string) =>
  Response.json(
    { message: `${name} collector refused the batch.` },
    { status: 500 }
  );

/**
 * Why the relay answered 503 or 500. The request log carries it so a failed upload
 * names its stage; clients see only the status, `retry-after` and message.
 */
export type PlaybackRelayReason =
  | "deadline-before-headers"
  | "deadline-reading-receipt"
  | "transport"
  | "collector-status"
  | "busy"
  | "not-configured"
  | "bad-receipt"
  | "body-limit";

export interface PlaybackRelayResult {
  readonly response: Response;
  readonly failure?: {
    readonly reason: PlaybackRelayReason;
    readonly collectorStatus?: number;
  };
}

const failed = (
  response: Response,
  reason: PlaybackRelayReason,
  collectorStatus?: number
): PlaybackRelayResult => ({
  failure:
    collectorStatus === undefined ? { reason } : { collectorStatus, reason },
  response,
});

interface CollectorLogs {
  readonly resourceLogs: readonly {
    readonly scopeLogs: readonly { readonly logRecords: readonly object[] }[];
  }[];
}

/**
 * One relay to the collector, with its own two export slots and no queue, so one kind of
 * diagnostics never takes the slots of another.
 */
export const makeCollectorRelay = <Batch>(
  options: PlaybackDiagnosticsOptions | undefined,
  kind: {
    readonly name: string;
    readonly logsFor: (batch: Batch, environment: string) => CollectorLogs;
  }
) => {
  let active = 0;
  const timeoutMs = options?.timeoutMs ?? 5000;

  return async (
    batch: Batch,
    signal: AbortSignal
  ): Promise<PlaybackRelayResult> => {
    if (
      options === undefined ||
      options.url === "" ||
      options.accessClientId === "" ||
      options.accessClientSecret === ""
    ) {
      return failed(unavailable(kind.name), "not-configured");
    }

    if (active >= 2) {
      return failed(unavailable(kind.name), "busy");
    }

    const logs = kind.logsFor(batch, options.environment);
    active += 1;
    const timeout = AbortSignal.timeout(timeoutMs);
    const abort = AbortSignal.any([timeout, signal]);
    let headersArrived = false;

    try {
      const response = await fetch(options.url, {
        body: JSON.stringify(logs),
        headers: {
          "CF-Access-Client-Id": options.accessClientId,
          "CF-Access-Client-Secret": options.accessClientSecret,
          "content-type": "application/json",
          "user-agent": `Orbis-${kind.name}-Relay/1`,
        },
        method: "POST",
        redirect: "manual",
        signal: abort,
      });

      headersArrived = true;

      if (response.status !== 200) {
        await response.body?.cancel();

        return failed(
          [429, 502, 503, 504].includes(response.status)
            ? unavailable(kind.name, response.headers.get("retry-after"))
            : refused(kind.name),
          "collector-status",
          response.status
        );
      }

      const receiptText = await readBoundedBody(response.body, 65_536, abort);
      let rejected: number;

      try {
        const receipt = decodeCollectorReceipt(
          JSON.parse(receiptText === "" ? "{}" : receiptText),
          { onExcessProperty: "error" }
        );

        rejected = receipt.partialSuccess?.rejectedLogRecords ?? 0;
      } catch {
        return failed(refused(kind.name), "bad-receipt");
      }

      const total = logs.resourceLogs
        .flatMap(({ scopeLogs }) => scopeLogs)
        .reduce((sum, { logRecords }) => sum + logRecords.length, 0);

      if (!Number.isSafeInteger(rejected) || rejected < 0 || rejected > total) {
        return failed(refused(kind.name), "bad-receipt");
      }

      return {
        response: Response.json({ accepted: total - rejected, rejected }),
      };
    } catch (error) {
      if (error instanceof PlaybackBodyLimitError) {
        return failed(refused(kind.name), "body-limit");
      }

      if (!timeout.aborted) {
        return failed(unavailable(kind.name), "transport");
      }

      return failed(
        unavailable(kind.name),
        headersArrived ? "deadline-reading-receipt" : "deadline-before-headers"
      );
    } finally {
      active -= 1;
    }
  };
};

export const makePlaybackDiagnosticsRelay = (
  options?: PlaybackDiagnosticsOptions
) => makeCollectorRelay(options, { logsFor, name: "Playback" });
