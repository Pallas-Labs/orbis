import { afterEach, expect, spyOn, test } from "bun:test";

import { Effect } from "effect";

import {
  configureLogging,
  flushTelemetry,
  logEvent,
  loggingLayer,
} from "./logging.js";
import { createTestApp as createApp } from "./test-app.js";
import { request } from "./test-http.js";

interface OtlpAttribute {
  readonly key: string;
  readonly value: { readonly stringValue?: string; readonly intValue?: string };
}
interface OtlpRecord {
  readonly attributes: readonly OtlpAttribute[];
  readonly severityText: string;
  readonly spanId?: string;
  readonly traceId?: string;
}
interface OtlpBody {
  readonly resourceLogs: readonly {
    readonly resource: { readonly attributes: readonly OtlpAttribute[] };
    readonly scopeLogs: readonly {
      readonly logRecords: readonly OtlpRecord[];
    }[];
  }[];
}

interface OtlpSpan {
  readonly attributes: readonly OtlpAttribute[];
  readonly name: string;
  readonly spanId: string;
  readonly traceId: string;
}
interface OtlpTraceBody {
  readonly resourceSpans: readonly {
    readonly resource: { readonly attributes: readonly OtlpAttribute[] };
    readonly scopeSpans: readonly { readonly spans: readonly OtlpSpan[] }[];
  }[];
}

const startCollector = () => {
  // The collector stores what it was sent; each test reads the shape it expects.
  const received: {
    body: OtlpBody & OtlpTraceBody;
    headers: Headers;
    path: string;
  }[] = [];
  const server = Bun.serve({
    fetch: async (incoming) => {
      received.push({
        body: await incoming.json(),
        headers: incoming.headers,
        path: new URL(incoming.url).pathname,
      });
      return Response.json({});
    },
    hostname: "127.0.0.1",
    port: 0,
  });
  return { received, server };
};

const attribute = (attributes: readonly OtlpAttribute[], key: string) => {
  const found = attributes.find((entry) => entry.key === key)?.value;
  return found?.stringValue ?? found?.intValue;
};

const records = (bodies: readonly OtlpBody[]) =>
  bodies.flatMap((body) =>
    body.resourceLogs.flatMap((resource) =>
      resource.scopeLogs.flatMap((scope) =>
        scope.logRecords.map((record) => ({
          ...record,
          resource: resource.resource.attributes,
        }))
      )
    )
  );

afterEach(() => {
  configureLogging({ silent: true });
});

test("drains events, request events, and plain Effect logs to the OTLP collector", async () => {
  const { received, server } = startCollector();
  const otlp = {
    component: "node",
    headers: { "x-probe": "fixture" },
    url: `http://127.0.0.1:${server.port}/v1/logs`,
  } as const;
  const app = createApp({ logging: { otlp, silent: true } });
  try {
    logEvent("error", { event: "probe", token: "do-not-send" });
    await Effect.runPromise(
      Effect.logWarning("plain line").pipe(
        Effect.annotateLogs({ set: "set-1" }),
        Effect.provide(loggingLayer)
      )
    );
    await request(app, { method: "GET", url: "/sets?token=hidden" });
    await flushTelemetry();
  } finally {
    await app.dispose();
    await server.stop(true);
  }
  expect(received.map((entry) => entry.path)).toContain("/v1/logs");
  expect(
    received.every((entry) => entry.headers.get("x-probe") === "fixture")
  ).toBe(true);
  const all = records(
    received
      .filter((entry) => entry.path === "/v1/logs")
      .map((entry) => entry.body)
  );
  for (const record of all) {
    expect(attribute(record.resource, "service.name")).toBe("orbis");
    expect(attribute(record.resource, "orbis.component")).toBe("node");
  }
  const probe = all.find(
    (record) => attribute(record.attributes, "event") === "probe"
  );
  expect(probe?.severityText).toBe("ERROR");
  const plain = all.find(
    (record) => attribute(record.attributes, "message") === "plain line"
  );
  expect(plain?.severityText).toBe("WARN");
  expect(attribute(plain?.attributes ?? [], "set")).toBe("set-1");
  const sets = all.find(
    (record) => attribute(record.attributes, "path") === "/sets"
  );
  expect(sets?.severityText).toBe("INFO");
  const serialized = JSON.stringify(received.map((entry) => entry.body));
  expect(serialized).not.toContain("do-not-send");
  expect(serialized).not.toContain("hidden");
});

const collectorOptions = (port: number | undefined) =>
  ({
    component: "node",
    url: `http://127.0.0.1:${port}/v1/logs`,
  }) as const;

const sequences = (bodies: readonly OtlpBody[]) =>
  records(bodies).map((record) =>
    Number(attribute(record.attributes, "sequence"))
  );

test("sends many events in fewer collector requests than events", async () => {
  const { received, server } = startCollector();
  configureLogging({ otlp: collectorOptions(server.port), silent: true });
  const count = 120;
  try {
    for (let sequence = 0; sequence < count; sequence += 1) {
      logEvent("info", { event: "batch-probe", sequence });
    }
    await flushTelemetry();
  } finally {
    await server.stop(true);
  }
  expect(sequences(received.map((entry) => entry.body))).toEqual(
    Array.from({ length: count }, (_, sequence) => sequence)
  );
  expect(received.length).toBeLessThan(count);
});

test("flushTelemetry sends a partial batch at once", async () => {
  const { received, server } = startCollector();
  configureLogging({ otlp: collectorOptions(server.port), silent: true });
  try {
    for (let sequence = 0; sequence < 3; sequence += 1) {
      logEvent("info", { event: "partial-probe", sequence });
    }
    await flushTelemetry();
  } finally {
    await server.stop(true);
  }
  expect(received).toHaveLength(1);
  expect(sequences(received.map((entry) => entry.body))).toEqual([0, 1, 2]);
});

const spans = (bodies: readonly OtlpTraceBody[]) =>
  bodies.flatMap((body) =>
    body.resourceSpans.flatMap((resource) =>
      resource.scopeSpans.flatMap((scope) =>
        scope.spans.map((span) => ({
          ...span,
          resource: resource.resource.attributes,
        }))
      )
    )
  );

test("exports request spans to the collector's traces endpoint, joined to the event", async () => {
  const { received, server } = startCollector();
  const otlp = {
    component: "group",
    headers: { "x-probe": "fixture" },
    url: `http://127.0.0.1:${server.port}/v1/logs`,
  } as const;
  const app = createApp({ logging: { otlp, silent: true } });
  try {
    await request(app, { method: "GET", url: "/sets?next=secret-link" });
    await flushTelemetry();
  } finally {
    await app.dispose();
    await server.stop(true);
  }
  const traces = received.filter((entry) => entry.path === "/v1/traces");
  expect(traces.length).toBeGreaterThan(0);
  expect(
    traces.every((entry) => entry.headers.get("x-probe") === "fixture")
  ).toBe(true);
  const exported = spans(traces.map((entry) => entry.body));
  for (const span of exported) {
    expect(attribute(span.resource, "service.name")).toBe("orbis");
    expect(attribute(span.resource, "orbis.component")).toBe("group");
  }
  const requestSpan = exported.find(
    (span) => attribute(span.attributes, "url.path") === "/sets"
  );
  expect(requestSpan?.name).toBe("GET");
  expect(attribute(requestSpan?.attributes ?? [], "url.query")).toBe(
    "next=REDACTED"
  );
  const event = records(
    received
      .filter((entry) => entry.path === "/v1/logs")
      .map((entry) => entry.body)
  ).find((record) => attribute(record.attributes, "path") === "/sets");
  expect(requestSpan?.traceId).toMatch(/^[\da-f]{32}$/u);
  expect(event?.traceId).toBe(requestSpan?.traceId);
  expect(event?.spanId).toBe(requestSpan?.spanId);
  expect(JSON.stringify(traces.map((entry) => entry.body))).not.toContain(
    "secret-link"
  );
});

test("writes nothing to the console when a collector receives the events", async () => {
  const { server } = startCollector();
  const environment = process.env.NODE_ENV;
  // Outside tests the console is on unless a collector replaces it.
  process.env.NODE_ENV = "production";
  const writes = [
    spyOn(console, "log").mockImplementation(() => {
      // Swallow the line so the test output stays clean.
    }),
    spyOn(console, "info").mockImplementation(() => {
      // Swallow the line so the test output stays clean.
    }),
    spyOn(console, "warn").mockImplementation(() => {
      // Swallow the line so the test output stays clean.
    }),
    spyOn(console, "error").mockImplementation(() => {
      // Swallow the line so the test output stays clean.
    }),
    spyOn(process.stdout, "write").mockImplementation(() => true),
  ];
  try {
    configureLogging({ otlp: collectorOptions(server.port) });
    logEvent("info", { event: "quiet-probe" });
    logEvent("error", { event: "quiet-probe" });
    await flushTelemetry();
    for (const write of writes) {
      expect(write).not.toHaveBeenCalled();
    }
    configureLogging({});
    logEvent("info", { event: "console-probe" });
    expect(writes.some((write) => write.mock.calls.length > 0)).toBe(true);
  } finally {
    for (const write of writes) {
      write.mockRestore();
    }
    if (environment === undefined) {
      delete process.env.NODE_ENV;
    } else {
      process.env.NODE_ENV = environment;
    }
    await server.stop(true);
  }
});
