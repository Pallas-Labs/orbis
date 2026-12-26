import {
  Cause,
  Context,
  Effect,
  Exit,
  Formatter,
  Layer,
  Logger,
  Option,
  References,
  Schema,
  Tracer,
} from "effect";
import type { LogLevel } from "effect";
import {
  FetchHttpClient,
  HttpMiddleware,
  HttpServerRequest,
  HttpServerResponse,
  UrlParams,
} from "effect/http";
import {
  OtlpExporter,
  OtlpSerialization,
  OtlpTracer,
} from "effect/observability";
import { createLogger, createRequestLogger, initLogger } from "evlog";
import type {
  AuditableLogger,
  DrainContext,
  RequestLogger,
  WideEvent,
} from "evlog";
import { EvlogLogger, set as setWideEventFields } from "evlog/effect";
import { createOTLPDrain } from "evlog/otlp";
import { createDrainPipeline } from "evlog/pipeline";
import type { PipelineDrainFn } from "evlog/pipeline";

/**
 * Server logging is one wide event per request, emitted once when the request
 * settles. The event carries a field set chosen here — request id, method, path
 * with the query string removed, status, outcome, and elapsed time — so an
 * authorization header, cookie, or request body is never recorded.
 *
 * Effect code may also log, and those messages and annotations are bounded and
 * redacted by key name before they are folded in. Redaction follows key names,
 * not value shapes, so a credential written as free text, or under a key that
 * does not name one, can still reach a log line: logging code must treat free
 * text as public.
 */

/** A log field the server never records, so redaction only guards accidents. */
const REDACTED_PATHS = [
  "**.authorization",
  "**.cookie",
  "**.password",
  "**.secret",
  "**.token",
];

/** The leaf names above, so `token` also covers `apiToken` and `access_token`. */
const REDACTED_KEYS = REDACTED_PATHS.map((path) =>
  path.slice(path.lastIndexOf(".") + 1).toLowerCase()
);

/**
 * True for keys that name a credential at any position: `token`, `apiToken`, and
 * `access_token` all match. Over-redacting a harmless key costs a field; missing a
 * credential costs a secret, so this check is deliberately loose.
 */
const isCredentialKey = (key: string): boolean => {
  const normalized = key.toLowerCase();

  return REDACTED_KEYS.some((word) => normalized.includes(word));
};

/** Bounds for logs an Effect program attaches to one request. */
const MAX_LOGGED_LINES = 50;
const MAX_MESSAGE_CHARACTERS = 500;
const MAX_LOGGED_VALUE_CHARACTERS = 200;
const MAX_LOGGED_VALUE_DEPTH = 4;
const MAX_LOGGED_VALUE_ENTRIES = 20;
const MAX_LOGGED_VALUE_NODES = 200;

const REDACTED_VALUE = "[redacted]";
const DROPPED_VALUE = "[unlogged]";

/**
 * Where events and spans go: SigNoz's OTLP/HTTP endpoints. Events go to this logs
 * URL; spans go to `/v1/traces` beside it, with the same headers.
 */
export interface OtlpOptions {
  /** The full logs URL, such as `http://127.0.0.1:4318/v1/logs`. */
  readonly url: string;
  /** The `orbis.component` resource attribute that tells processes apart. */
  readonly component: "canary" | "group" | "node";
  /** The commit the process runs, sent as `service.version`. */
  readonly commit: string;
  readonly headers?: Readonly<Record<string, string>>;
  /** Keeps the runtime alive until queued events are sent, as a Durable Object's `ctx.waitUntil` does. */
  readonly waitUntil?: (promise: Promise<unknown>) => void;
}

export interface LoggingOptions {
  /** Recorded as the event `environment`. Defaults to `development`. */
  readonly environment?: string;
  /**
   * Called with every emitted event. The production entrypoint leaves this unset
   * so evlog writes the event to standard output; tests use it to observe events
   * without parsing console output.
   */
  readonly onEvent?: (event: WideEvent) => void;
  /**
   * Pretty output for a person at a terminal, or one JSON object per line for the
   * journal and the agents that read it. Defaults to whether stdout is a terminal.
   */
  readonly pretty?: boolean;
  /**
   * Suppress evlog's own console output. Defaults to on when `otlp` is set, so a
   * systemd service does not write each event to both the journal and the
   * collector, and on in tests. The Group sets it off to keep Workers Logs.
   */
  readonly silent?: boolean;
  /** Send every event, and every span, to this collector. Unset, events stay on the console. */
  readonly otlp?: OtlpOptions | undefined;
}

/** The collector a Bun process sends to: `ORBIS_OTLP_LOGS_URL`, or none when it is unset. */
export const otlpFromEnvironment = (
  component: OtlpOptions["component"],
  commit: string
): OtlpOptions | undefined => {
  const url = process.env.ORBIS_OTLP_LOGS_URL;

  return url === undefined || url === ""
    ? undefined
    : { commit, component, url };
};

export type RequestOutcome = "success" | "rejected" | "failure" | "cancelled";

export interface RequestCompletion {
  readonly outcome: RequestOutcome;
  readonly status?: number;
}

/** Absorbs events in silent mode: evlog warns when silent output has no drain. */
const discardEvent = (_context: DrainContext): void => undefined;

/** Events queued for the collector, sent in batches of up to 50 or every 5 seconds. */
// oxlint-disable-next-line orbis/no-module-level-mutable-state -- the process's one drain pipeline, set by configureLogging at startup so flushTelemetry can empty it before exit.
let otlpBatches: PipelineDrainFn<DrainContext> | undefined;

/**
 * The resource attributes events and spans share. Only a deployed process has a
 * collector, so the environment is always production. The older key
 * `deployment.environment` is no use here: Vanta's collector overwrites it.
 */
const resourceAttributes = (otlp: OtlpOptions) => ({
  "deployment.environment.name": "production",
  "orbis.component": otlp.component,
  "service.version": otlp.commit,
});

/** The collector's base URL: evlog and Effect each append their signal's path. */
const otlpBase = (otlp: OtlpOptions): string =>
  otlp.url.replace(/(?:\/v1\/logs)?\/?$/u, "");

const otlpDrain = (otlp: OtlpOptions) => {
  const batches = createDrainPipeline<DrainContext>({
    onDropped: (events, error) => {
      console.warn(
        `[orbis/logging] Dropped ${events.length} event(s) for the collector: ${error?.message ?? "queue full"}`
      );
    },
  })(
    createOTLPDrain({
      endpoint: otlpBase(otlp),
      headers: { ...otlp.headers },
      // Flat dotted attributes, such as `audio.set`, are what SigNoz filters on.
      // oxlint-disable-next-line anti-slop/no-shape-in-symbol-names -- evlog names this option.
      recordShape: "compact",
      resourceAttributes: resourceAttributes(otlp),
      serviceName: "orbis",
    })
  );

  otlpBatches = batches;

  return (context: DrainContext): void => {
    batches(context);
    otlp.waitUntil?.(batches.settled());
  };
};

/** Sends the spans `tracingLayer` holds; set when that layer is built. */
// oxlint-disable-next-line orbis/no-module-level-mutable-state -- the process's one span exporter, set by tracingLayer so flushTelemetry can empty it before exit or from a Durable Object's waitUntil.
let flushSpans: Effect.Effect<void> | undefined;

/**
 * Sends every queued event and ended span, and waits for the collector to accept
 * or refuse them. A process calls it before it exits; the Group passes it to
 * `ctx.waitUntil` after each request.
 */
export const flushTelemetry = async (): Promise<void> => {
  await Promise.all([
    otlpBatches?.flush(),
    flushSpans === undefined ? undefined : Effect.runPromise(flushSpans),
  ]);
};

/**
 * Configures evlog once for the process. evlog keeps a single process-wide
 * logger, so a second app in the same process would share this configuration;
 * the server runs one app per process, which is the only shape it supports.
 */
export const configureLogging = (options: LoggingOptions = {}): void => {
  const env = {
    environment: options.environment ?? "development",
    service: "orbis",
  };

  const redact = { paths: REDACTED_PATHS };
  // isTTY is typed boolean but is undefined when stdout is not a terminal, and
  // a non-terminal must say so: evlog reads a missing `pretty` as pretty.
  const pretty = options.pretty ?? process.stdout.isTTY ?? false;

  // A collector replaces the console. Bun runs tests with NODE_ENV=test, so an
  // unconfigured suite stays quiet too.
  const silent =
    options.silent ??
    (options.otlp !== undefined || process.env.NODE_ENV === "test");

  if (options.otlp !== undefined) {
    initLogger({ drain: otlpDrain(options.otlp), env, pretty, redact, silent });

    return;
  }

  if (silent) {
    initLogger({ drain: discardEvent, env, pretty, redact, silent });

    return;
  }

  initLogger({ env, pretty, redact });
};

/** The path only: a query string can carry a token or a source link. */
export const safeRequestPath = (url: string): string => {
  try {
    return new URL(url, "http://orbis.local").pathname;
  } catch {
    return "/";
  }
};

export const startRequestLog = (request: {
  readonly method: string;
  readonly path: string;
  readonly requestId: string;
}): AuditableLogger =>
  createRequestLogger({
    method: request.method,
    path: request.path,
    requestId: request.requestId,
  });

export type EventLevel = "info" | "warn" | "error";

const LEVEL_RANK: Readonly<Record<EventLevel, number>> = {
  error: 2,
  info: 0,
  warn: 1,
};

/** A level work raised on its own event, which its outcome cannot lower. */
// oxlint-disable-next-line orbis/no-shared-pending-cache -- a side table keyed by one request's logger; each entry ends with that request and holds a completed value.
const raisedLevels = new WeakMap<RequestLogger, EventLevel>();

const levelFor = (completion: RequestCompletion): EventLevel => {
  if (completion.outcome === "failure") {
    return "error";
  }

  // A client that left, or a person who canceled, is expected.
  if (completion.outcome === "cancelled") {
    return "info";
  }

  if (completion.status !== undefined && completion.status >= 500) {
    return "error";
  }

  if (completion.status !== undefined && completion.status >= 400) {
    return "warn";
  }

  return "info";
};

/** Seals the request logger and emits its one completion event. */
export const finishRequestLog = (
  logger: RequestLogger,
  completion: RequestCompletion,
  options: LoggingOptions = {}
): void => {
  const outcomeLevel = levelFor(completion);
  const raised = raisedLevels.get(logger) ?? "info";
  logger.setLevel(
    LEVEL_RANK[raised] > LEVEL_RANK[outcomeLevel] ? raised : outcomeLevel
  );

  const event =
    completion.status === undefined
      ? logger.emit({ outcome: completion.outcome })
      : logger.emit({ outcome: completion.outcome, status: completion.status });

  if (event !== null) {
    options.onEvent?.(event);
  }
};

/** The status the router would send: the response defect it turned the failure into. */
const responseStatus = (cause: Cause.Cause<unknown>): number | undefined => {
  for (const reason of cause.reasons) {
    if (
      Cause.isDieReason(reason) &&
      HttpServerResponse.isHttpServerResponse(reason.defect)
    ) {
      return reason.defect.status;
    }
  }

  return undefined;
};

export const outcomeForStatus = (status: number): RequestOutcome => {
  if (status >= 500) {
    return "failure";
  }

  return status >= 400 ? "rejected" : "success";
};

const describeExit = (
  exit: Exit.Exit<HttpServerResponse.HttpServerResponse, unknown>
): RequestCompletion => {
  if (Exit.isSuccess(exit)) {
    const { status } = exit.value;

    return { outcome: outcomeForStatus(status), status };
  }

  const status = responseStatus(exit.cause);

  if (!Exit.hasFails(exit) && Exit.hasInterrupts(exit)) {
    // A bare interruption carries no response of its own: report it as
    // cancelled rather than inventing a status it never produced.
    return status === undefined
      ? { outcome: "cancelled" }
      : { outcome: "cancelled", status };
  }

  // A real defect with no response is the 500 the router will send.
  const failureStatus = status ?? 500;

  return { outcome: outcomeForStatus(failureStatus), status: failureStatus };
};

/**
 * The wide event of the current request or job: evlog/effect's `EvlogLogger`, so
 * evlog's own Effect helpers, such as `set`, reach the same event. Absent outside one.
 */
const currentWideEvent = (
  context: Context.Context<never>
): RequestLogger | null =>
  Option.getOrNull(Context.getOption(context, EvlogLogger));

/** Adds fields to the active request's wide event; outside one it does nothing. */
export const annotateWideEvent = (fields: LoggedRecord): Effect.Effect<void> =>
  setWideEventFields(fields);

/** Raises the active wide event to at least `level`, whatever its outcome. */
export const raiseWideEventLevel = (level: EventLevel): Effect.Effect<void> =>
  Effect.withFiber((fiber) => {
    const logger = currentWideEvent(fiber.context);

    if (logger !== null) {
      const current = raisedLevels.get(logger) ?? "info";

      if (LEVEL_RANK[level] > LEVEL_RANK[current]) {
        raisedLevels.set(logger, level);
      }
    }

    return Effect.void;
  });

/**
 * Ties a wide event to the current span, so SigNoz can open an event's trace. The
 * IDs come from the span `Effect.withSpan` or the router's tracer opened.
 */
const recordTrace: Effect.Effect<void> = Effect.withFiber((fiber) => {
  const logger = currentWideEvent(fiber.context);
  const span = Context.getOption(fiber.context, Tracer.ParentSpan);

  if (logger !== null && Option.isSome(span)) {
    const { spanId, traceId } = span.value;
    logger.set({ spanId, traceId });
  }

  return Effect.void;
});

/**
 * Emits one standalone event, such as a node link change, at a chosen level. Fields
 * pass evlog's key-name redaction like every other event.
 */
export const logEvent = (
  level: EventLevel,
  fields: LoggedRecord,
  options: LoggingOptions = {}
): void => {
  const logger = createLogger({ ...fields });
  logger.setLevel(level);
  const event = logger.emit();

  if (event !== null) {
    options.onEvent?.(event);
  }
};

export const annotateForwardedRequest = (keyLabel: string | null) =>
  annotateWideEvent({ ingress: "funnel-forward", keyLabel });

// oxlint-disable-next-line orbis/no-shared-pending-cache -- a side table keyed by one request's logger; each entry ends with that request and holds a completed value.
const lineCounts = new WeakMap<RequestLogger, number>();

const levelOf = (logLevel: LogLevel.LogLevel): "info" | "warn" | "error" => {
  if (logLevel === "Error" || logLevel === "Fatal") {
    return "error";
  }

  return logLevel === "Warn" ? "warn" : "info";
};

/** Remaining nodes one logged value may spend, so huge or branching input stays cheap. */
interface SanitizeBudget {
  remaining: number;
}

/**
 * A logged message part, as Effect hands it over: a value with no declared type. It is
 * parsed here, once, into `LoggedValue`, and never reaches evlog unparsed.
 */
type UnparsedMessagePart = Logger.Options<unknown>["message"];

/** A record this module is willing to record, keyed by the name the logger used. */
export interface LoggedRecord {
  readonly [key: string]: LoggedValue;
}

/**
 * What survives sanitizing: strings, numbers, booleans, null, undefined, and arrays and
 * plain records of those. Class instances, functions, symbols, and cycles become a
 * placeholder, so the logged structure always formats and never grows past its bounds.
 */
type LoggedValue =
  | string
  | number
  | boolean
  | null
  | undefined
  | readonly LoggedValue[]
  | LoggedRecord;

const isText = Schema.is(Schema.String);
const isNumber = Schema.is(Schema.Number);
const isBoolean = Schema.is(Schema.Boolean);
const isObject = Schema.is(Schema.ObjectKeyword);

/**
 * Copies an arbitrary logged value into a plain, bounded structure whose
 * credential-named fields are replaced. The copy holds no reference to the
 * original objects, so cycles and oversized spans never reach evlog's redaction
 * walk or the formatter, and only primitives, records, and arrays survive. An
 * object with no readable entries, such as an `Error`, becomes an empty record
 * rather than leaking its non-enumerable fields.
 */
const sanitizeLoggedValue = (
  value: UnparsedMessagePart,
  depth: number,
  budget: SanitizeBudget
): LoggedValue => {
  budget.remaining -= 1;

  if (budget.remaining <= 0) {
    return DROPPED_VALUE;
  }

  if (value === undefined) {
    return undefined;
  }

  if (isText(value)) {
    return value.length > MAX_LOGGED_VALUE_CHARACTERS
      ? `${value.slice(0, MAX_LOGGED_VALUE_CHARACTERS)}…`
      : value;
  }

  if (isNumber(value) || isBoolean(value)) {
    return value;
  }

  if (value === null) {
    return null;
  }

  if (depth >= MAX_LOGGED_VALUE_DEPTH) {
    return DROPPED_VALUE;
  }

  if (Array.isArray(value)) {
    const items: LoggedValue[] = [];
    const limit = Math.min(value.length, MAX_LOGGED_VALUE_ENTRIES);

    for (let index = 0; index < limit; index += 1) {
      items.push(sanitizeLoggedValue(value[index], depth + 1, budget));
    }

    if (value.length > limit) {
      items.push(`…+${value.length - limit}`);
    }

    return items;
  }

  if (!isObject(value)) {
    return DROPPED_VALUE;
  }

  const record: { [key: string]: LoggedValue } = {};
  let count = 0;

  for (const [key, entry] of Object.entries(value)) {
    if (count >= MAX_LOGGED_VALUE_ENTRIES) {
      record["…"] = "more";
      break;
    }

    count += 1;
    record[key] = isCredentialKey(key)
      ? REDACTED_VALUE
      : sanitizeLoggedValue(entry, depth + 1, budget);
  }

  return record;
};

const sanitizedMessage = (
  value: UnparsedMessagePart,
  budget: SanitizeBudget
): string =>
  isText(value)
    ? value
    : Formatter.format(sanitizeLoggedValue(value, 0, budget));

/** One Effect log entry as a bounded, redacted record: its message, annotations, and level. */
const sanitizedEntry = (options: Logger.Options<unknown>): LoggedRecord => {
  const budget: SanitizeBudget = { remaining: MAX_LOGGED_VALUE_NODES };
  const { message } = options;

  const text = (
    Array.isArray(message)
      ? message.map((part) => sanitizedMessage(part, budget))
      : [sanitizedMessage(message, budget)]
  ).join(" ");

  const annotations = options.fiber.getRef(References.CurrentLogAnnotations);
  const safeAnnotations: { [key: string]: LoggedValue } = {};
  let annotationCount = 0;

  for (const [key, value] of Object.entries(annotations)) {
    if (annotationCount >= MAX_LOGGED_VALUE_ENTRIES) {
      break;
    }

    annotationCount += 1;
    safeAnnotations[key] = isCredentialKey(key)
      ? REDACTED_VALUE
      : sanitizeLoggedValue(value, 0, budget);
  }

  return {
    ...safeAnnotations,
    level: levelOf(options.logLevel),
    message:
      text.length > MAX_MESSAGE_CHARACTERS
        ? `${text.slice(0, MAX_MESSAGE_CHARACTERS)}…`
        : text,
  };
};

/**
 * Folds Effect application logs into the active request's wide event instead of
 * writing a second line. Outside a wide event, as at startup, each log becomes its
 * own event, so it reaches the same outputs. Effect log annotations, including the
 * request ones added by the middleware, ride along on each entry, and both the
 * message and the annotations are sanitized before they reach evlog.
 */
export const effectLogBridge: Logger.Logger<unknown, void> = Logger.make(
  (options: Logger.Options<unknown>) => {
    const requestLog = currentWideEvent(options.fiber.context);

    if (requestLog === null) {
      logEvent(levelOf(options.logLevel), sanitizedEntry(options));

      return;
    }

    const seen = lineCounts.get(requestLog) ?? 0;

    if (seen >= MAX_LOGGED_LINES) {
      return;
    }

    lineCounts.set(requestLog, seen + 1);
    requestLog.set({ logs: [sanitizedEntry(options)] });
  }
);

/** Why a request or job died, as its event records it: a name, a cleaned message and the code it died in. */
export interface LoggedCause {
  readonly name: string;
  readonly message: string;
  /** The stack's code locations, without its message, which can quote a grant or a request body. */
  readonly stack?: string;
}

const STACK_FRAME = /^\s*at .*:\d+:\d+\)?$/u;

const stackFrames = (error: Error): string =>
  (error.stack ?? "")
    .replace(error.message, "")
    .split("\n")
    .filter((line) => STACK_FRAME.test(line))
    .join("\n");

const QUERY_STRING = /\?[^\s"'<>]*/gu;
const BEARER_CREDENTIAL = /\bbearer\s+\S+/giu;

const CREDENTIAL_PAIR =
  /\b(?<key>[\w-]*(?:authorization|cookie|grant|password|secret|token)[\w-]*)\s*[:=]\s*[^\s,;&]+/giu;

/**
 * Error text is free text, so key-name redaction cannot reach it. This removes the
 * shapes a credential takes inside a message: a URL query string, which carries
 * stream grants, a bearer token, and a credential-named `key=value` pair.
 */
const cleanErrorText = (text: string): string => {
  const cleaned = text
    .replaceAll(QUERY_STRING, "?[redacted]")
    .replaceAll(BEARER_CREDENTIAL, "Bearer [redacted]")
    .replaceAll(CREDENTIAL_PAIR, "$<key>=[redacted]");

  return cleaned.length > MAX_LOGGED_VALUE_CHARACTERS
    ? `${cleaned.slice(0, MAX_LOGGED_VALUE_CHARACTERS)}…`
    : cleaned;
};

/** A thrown or failed value, unparsed until `describeCause` reads it. */
type UnparsedFailure = Cause.Die["defect"];

export const describeCause = (value: UnparsedFailure): LoggedCause => {
  if (isObject(value) && "_tag" in value && isText(value._tag)) {
    return value instanceof Error
      ? {
          message: cleanErrorText(value.message),
          name: value._tag,
          stack: stackFrames(value),
        }
      : { message: "", name: value._tag };
  }

  if (value instanceof Error) {
    return {
      message: cleanErrorText(value.message),
      name: value.name,
      stack: stackFrames(value),
    };
  }

  return { message: "", name: "unknown" };
};

/**
 * The failure behind a dead request, skipping the response the router turned a typed
 * failure into. A typed failure keeps no message: a request-decoding failure's
 * message can quote the request body.
 */
const deathCause = (cause: Cause.Cause<unknown>): LoggedCause | undefined => {
  for (const reason of cause.reasons) {
    if (Cause.isFailReason(reason)) {
      return { ...describeCause(reason.error), message: "" };
    }

    if (
      Cause.isDieReason(reason) &&
      !HttpServerResponse.isHttpServerResponse(reason.defect)
    ) {
      return describeCause(reason.defect);
    }
  }

  return undefined;
};

const requestLoggers: ReadonlySet<Logger.Logger<unknown, void>> = new Set([
  effectLogBridge,
]);

/**
 * Installs the bridge for a whole program, so work outside any wide event, such as
 * startup and the download worker's own lines, logs in the format `configureLogging` chose.
 */
export const loggingLayer = Logger.layer([effectLogBridge]);

/** A health check, which runs untraced: see `isRoutineHealthCheck`. */
const isHealthCheck = (method: string, path: string): boolean =>
  method === "GET" && path === "/health";

/**
 * A health check that passed: monitors and the Group's own alarms send one every
 * few minutes, so its event would be noise. A failed check, or one whose work
 * raised its level, still logs.
 */
const isRoutineHealthCheck = (
  method: string,
  path: string,
  completion: RequestCompletion,
  logger: RequestLogger
): boolean =>
  isHealthCheck(method, path) &&
  completion.status === 200 &&
  (raisedLevels.get(logger) ?? "info") === "info";

/**
 * Wraps the router so every routed request gets exactly one wide event, except a
 * passing `GET /health`. The event carries the request id, method, path, status,
 * trace and span IDs, and evlog's own elapsed time, and settles on success, typed
 * failure, defect, or interruption.
 */
export const makeRequestLogMiddleware =
  (options: LoggingOptions = {}) =>
  <E, R>(
    httpEffect: Effect.Effect<HttpServerResponse.HttpServerResponse, E, R>
  ): Effect.Effect<
    HttpServerResponse.HttpServerResponse,
    E,
    HttpServerRequest.HttpServerRequest | R
  > =>
    Effect.gen(function* logRequest() {
      const request = yield* HttpServerRequest.HttpServerRequest;
      const path = safeRequestPath(request.url);
      const requestId = crypto.randomUUID();

      const logger = startRequestLog({
        method: request.method,
        path,
        requestId,
      });

      const traced = isHealthCheck(request.method, path)
        ? Effect.withTracerEnabled(httpEffect, false)
        : httpEffect;

      return yield* Effect.andThen(recordTrace, traced).pipe(
        Effect.provideService(EvlogLogger, logger),
        Effect.provideService(References.CurrentLoggers, requestLoggers),
        Effect.annotateLogs({ method: request.method, path, requestId }),
        Effect.onExit((exit) =>
          Effect.sync(() => {
            const completion = describeExit(exit);

            if (
              isRoutineHealthCheck(request.method, path, completion, logger)
            ) {
              logger.discard();

              return;
            }

            const cause = Exit.isFailure(exit)
              ? deathCause(exit.cause)
              : undefined;

            if (cause !== undefined) {
              logger.set({ cause });
            }

            finishRequestLog(logger, completion, options);
          })
        )
      );
    });

/**
 * A failed span keeps what a failed request's event keeps: the failure's name,
 * and for a defect its cleaned message. Effect's exporter would otherwise send the
 * raw message and the stack, which can quote a grant or a request body.
 */
const cleanSpanExit = (
  exit: Exit.Exit<unknown, unknown>
): Exit.Exit<unknown, unknown> => {
  if (Exit.isSuccess(exit) || Cause.hasInterruptsOnly(exit.cause)) {
    return exit;
  }

  const { message, name } = deathCause(exit.cause) ?? {
    message: "",
    name: "unknown",
  };

  const failure = new Error(message);
  failure.name = name;
  failure.stack = `${name}: ${message}`;

  return Exit.fail(failure);
};

/** Wraps only `span`: `tracingLayer` gives the OTLP tracer no `context` hook to keep. */
const withCleanFailures = (tracer: Tracer.Tracer): Tracer.Tracer =>
  Tracer.make({
    span(options) {
      const span = tracer.span(options);
      const end = span.end.bind(span);
      span.end = (endTime, exit) => {
        end(endTime, cleanSpanExit(exit));
      };

      return span;
    },
  });

/** Every query parameter: a query string can carry a stream grant or a token. */
const ALL_QUERY_PARAMETERS = [/.*/u];

/**
 * Exports Effect spans, such as the router's server span for each request, to the
 * collector's `/v1/traces`, with the resource attributes events carry. Each
 * span's URL keeps its path, and every query value becomes `REDACTED`. A health
 * check runs untraced. With no collector, spans stay in memory and only their IDs
 * reach the events.
 */
export const tracingLayer = (
  otlp: OtlpOptions | undefined
): Layer.Layer<never> =>
  otlp === undefined
    ? Layer.empty
    : Layer.effect(Tracer.Tracer)(
        Effect.gen(function* otlpTracer() {
          // @effect-diagnostics-next-line unstableApiUsage:off -- PAL-3999: Effect's OTLP exporter has no stable form yet
          const tracer = yield* OtlpTracer.make({
            headers: { ...otlp.headers },
            resource: {
              attributes: resourceAttributes(otlp),
              serviceName: "orbis",
            },
            url: `${otlpBase(otlp)}/v1/traces`,
          });

          // @effect-diagnostics-next-line unstableApiUsage:off -- PAL-3999: Effect's OTLP exporter has no stable form yet
          flushSpans = (yield* OtlpExporter.Flusher).flush;

          return withCleanFailures(tracer);
        })
      ).pipe(
        Layer.provide([
          // @effect-diagnostics-next-line unstableApiUsage:off -- PAL-3999: Effect's OTLP exporter has no stable form yet
          OtlpExporter.layerFlusher,
          FetchHttpClient.layer,
          // @effect-diagnostics-next-line unstableApiUsage:off -- PAL-3999: Effect's OTLP exporter has no stable form yet
          OtlpSerialization.layerJson,
        ]),
        Layer.provideMerge(
          Layer.succeed(UrlParams.CurrentRedactedNames, ALL_QUERY_PARAMETERS)
        ),
        Layer.provideMerge(
          Layer.succeed(HttpMiddleware.TracerDisabledWhen, (request) =>
            isHealthCheck(request.method, safeRequestPath(request.url))
          )
        )
      );

/** One background job's wide event, for code that settles the job itself. */
export interface JobLog {
  readonly annotate: (fields: LoggedRecord) => void;
  /** Runs an effect with its logs folded into this event. */
  readonly within: <A, E, R>(
    effect: Effect.Effect<A, E, R>
  ) => Effect.Effect<A, E, R>;
  /** Emits the event once; a failure records its cleaned message as `reason`. */
  readonly finish: (
    outcome: Exclude<RequestOutcome, "rejected">,
    failure?: UnparsedFailure
  ) => void;
}

export const startJobLog = (
  context: LoggedRecord,
  options: LoggingOptions = {}
): JobLog => {
  const logger = createLogger({ ...context });

  return {
    annotate: (fields) => {
      logger.set(fields);
    },
    finish: (outcome, failure) => {
      if (failure !== undefined) {
        const { message, ...cause } = describeCause(failure);
        logger.set({ cause, reason: message === "" ? "unknown" : message });
      }

      finishRequestLog(logger, { outcome }, options);
    },
    within: (effect) =>
      effect.pipe(
        Effect.provideService(EvlogLogger, logger),
        Effect.provideService(References.CurrentLoggers, requestLoggers)
      ),
  };
};

/**
 * Wraps background work, such as one audio download, in one wide event the way the
 * middleware wraps a request: Effect logs inside fold into it, with the same bounds
 * and redaction, and it emits once when the work settles. The work runs in a span
 * named for its `job`, whose IDs the event carries.
 */
export const withWideEvent =
  (context: Readonly<Record<string, string>>, options: LoggingOptions = {}) =>
  <A, E, R>(effect: Effect.Effect<A, E, R>): Effect.Effect<A, E, R> =>
    Effect.suspend(() => {
      const job = startJobLog(context, options);

      return job.within(Effect.andThen(recordTrace, effect)).pipe(
        Effect.onExit((exit) =>
          Effect.sync(() => {
            if (Exit.isSuccess(exit)) {
              job.finish("success");
            } else if (Cause.hasInterruptsOnly(exit.cause)) {
              job.finish("cancelled");
            } else {
              job.finish("failure", Cause.squash(exit.cause));
            }
          })
        ),
        Effect.withSpan(context.job ?? "job")
      );
    });

/** The start of a tool's error output, where the identifying line usually is, within the value bound. */
export const outputHead = (text: string): string => {
  const trimmed = text.trim();

  return trimmed.length > MAX_LOGGED_VALUE_CHARACTERS
    ? `${trimmed.slice(0, MAX_LOGGED_VALUE_CHARACTERS - 1)}…`
    : trimmed;
};

/** The end of a tool's error output, where the cause usually is, within the value bound. */
export const outputTail = (text: string): string => {
  const trimmed = text.trim();

  return trimmed.length > MAX_LOGGED_VALUE_CHARACTERS
    ? `…${trimmed.slice(-(MAX_LOGGED_VALUE_CHARACTERS - 1))}`
    : trimmed;
};
