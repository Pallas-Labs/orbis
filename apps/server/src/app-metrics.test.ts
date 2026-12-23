import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";

import {
  APP_METRICS_MAX_BYTES,
  decodeAppMetricsBatch,
} from "@orbis/contracts/http-api";
import type { WideEvent } from "evlog";

import { createTestApp } from "./test-app.js";

/** The body `AppMetricsTests` in OrbisKit proves the Swift encoder writes. */
const swiftBody = readFileSync(
  new URL("fixtures/metrics-upload.json", import.meta.url),
  "utf-8"
);

const fixture = decodeAppMetricsBatch(JSON.parse(swiftBody));

interface OtlpAttribute {
  key: string;
  value: Record<string, string | number | boolean>;
}

interface OtlpBody {
  resourceLogs: {
    resource: { attributes: OtlpAttribute[] };
    scopeLogs: {
      logRecords: {
        attributes: OtlpAttribute[];
        severityText: string;
        timeUnixNano: string;
      }[];
    }[];
  }[];
}

const isOtlpBody = (body: unknown): body is OtlpBody =>
  typeof body === "object" &&
  body !== null &&
  "resourceLogs" in body &&
  Array.isArray(body.resourceLogs);

const attributeMap = (attributes: OtlpAttribute[]) =>
  Object.fromEntries(attributes.map(({ key, value }) => [key, value]));

const testKey = { "x-orbis-test-auth": "fixture" };

const setup = (respond: () => Response = () => Response.json({})) => {
  const events: WideEvent[] = [];
  const requests: { body: unknown; userAgent: string | null }[] = [];

  const collector = Bun.serve({
    fetch: async (request) => {
      // A local tool's port scan can GET any new port; the relay only POSTs.
      if (request.method !== "POST") {
        return new Response(null, { status: 404 });
      }

      requests.push({
        body: await request.json(),
        userAgent: request.headers.get("user-agent"),
      });

      return respond();
    },
    hostname: "127.0.0.1",
    port: 0,
  });

  const app = createTestApp({
    logging: {
      onEvent: (event) => {
        events.push(event);
      },
      silent: true,
    },
    playbackDiagnostics: {
      accessClientId: "test-id",
      accessClientSecret: "test-secret",
      environment: "test",
      url: collector.url.toString(),
    },
  });

  return {
    close: async () => {
      await app.dispose();
      await collector.stop(true);
    },
    events,
    requests,
    send: (
      body: string,
      headers: Record<string, string> = testKey,
      route = "/diagnostics/metrics"
    ) =>
      app.handler(
        new Request(`http://localhost${route}`, {
          body,
          headers: { "content-type": "application/json", ...headers },
          method: "POST",
        }),
        "device"
      ),
  };
};

test("a body the Swift code wrote is accepted and exported under the build it measured", async () => {
  const s = setup();

  try {
    const response = await s.send(swiftBody);
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ accepted: 7, rejected: 0 });
    expect(s.requests).toHaveLength(1);
    expect(s.requests[0]?.userAgent).toBe("Orbis-Metrics-Relay/1");
    const sent = s.requests[0]?.body;

    if (!isOtlpBody(sent)) {
      throw new Error("the relay did not post an OTLP body");
    }

    expect(sent.resourceLogs).toHaveLength(3);

    for (const { resource } of sent.resourceLogs) {
      expect(attributeMap(resource.attributes)).toEqual({
        "app.build_id": { stringValue: "412" },
        "deployment.environment.name": { stringValue: "test" },
        "device.model.identifier": { stringValue: "iPhone18,1" },
        "os.name": { stringValue: "iOS" },
        "os.version": { stringValue: "Version 27.0 (Build 24A434)" },
        "service.name": { stringValue: "orbis-apple" },
        "service.namespace": { stringValue: "orbis" },
        "service.version": { stringValue: "0.1.0" },
      });
    }

    const logs = sent.resourceLogs.flatMap(
      ({ scopeLogs }) => scopeLogs[0]?.logRecords ?? []
    );

    const records = logs.map(({ attributes }) => attributeMap(attributes));
    expect(
      records.map((record, index) => [
        record["event.name"]?.stringValue,
        record["app.state"]?.stringValue,
        logs[index]?.severityText,
      ])
    ).toEqual([
      ["app.daily_usage", undefined, "INFO"],
      ["app.daily_speed", undefined, "INFO"],
      ["app.daily_state", "playingInBackground", "INFO"],
      ["app.daily_state", "playingOnScreen", "INFO"],
      ["app.daily_state", "browsing", "INFO"],
      ["app.crash", "playingInBackground", "ERROR"],
      ["app.hang", "browsing", "WARN"],
    ]);

    for (const { attributes } of logs) {
      expect(attributes.length).toBeLessThanOrEqual(24);
    }

    const [day] = fixture.reports;
    const [usage, speed, state] = records;
    const [crash, hang] = records.slice(-2);
    expect(usage).toMatchObject({
      "app.cpu_s": { doubleValue: day?.usage?.cpuSeconds },
      "app.multiple_versions": { boolValue: false },
      "app.period_begin": { intValue: "1798000000" },
      "app.period_end": { intValue: "1798086400" },
      "orbis.report_id": { stringValue: day?.id },
    });
    expect(speed).toMatchObject({
      "app.launch_ms": { doubleValue: day?.speed?.launchMs },
    });
    expect(state).toMatchObject({
      "app.state_limit_exceeded": { boolValue: false },
      "app.state_s": { doubleValue: 3600.5 },
    });
    expect(state).not.toHaveProperty(["app.cpu_s"]);
    expect(crash).toMatchObject({
      "app.crash.category": { stringValue: "badAccess" },
      "app.crash.exception_type": { intValue: "1" },
      "app.crash.signal": { intValue: "11" },
    });
    expect(hang).toMatchObject({ "app.hang_ms": { doubleValue: 2250 } });
    expect(logs[0]?.timeUnixNano).toBe("1798086400000000000");
  } finally {
    await s.close();
  }
});

test("a metric the report lacks gets no attribute, and a measured 0 does", async () => {
  const s = setup();

  try {
    const [day] = fixture.reports;
    const { speed: _speed, states: _states, ...rest } = day ?? {};

    const response = await s.send(
      JSON.stringify({
        reports: [{ ...rest, usage: { backgroundMemoryExits: 0 } }],
        schemaVersion: 1,
      })
    );

    expect(await response.json()).toEqual({ accepted: 1, rejected: 0 });
    const sent = s.requests[0]?.body;

    if (!isOtlpBody(sent)) {
      throw new Error("the relay did not post an OTLP body");
    }

    const [record] = sent.resourceLogs[0]?.scopeLogs[0]?.logRecords ?? [];
    expect(
      record?.attributes.filter(({ value }) => "doubleValue" in value)
    ).toEqual([
      { key: "app.exit.background_memory", value: { doubleValue: 0 } },
    ]);
  } finally {
    await s.close();
  }
});

const [day, crash] = fixture.reports;
const wrap = (...reports: unknown[]) => ({ reports, schemaVersion: 1 });

test.each([
  ["an unknown top field", { ...fixture, userId: "a" }],
  ["an unknown report field", wrap({ ...day, title: "x" })],
  ["an unknown metric", wrap({ ...day, usage: { volume: 1 } })],
  [
    "a source with a name",
    wrap({ ...day, source: { ...day?.source, name: "x" } }),
  ],
  [
    "a call stack",
    wrap({ ...crash, crash: { ...crash?.crash, callStack: [] } }),
  ],
  [
    "a state that is not fixed",
    wrap({ ...day, states: [{ seconds: 1, state: "set-42", values: {} }] }),
  ],
  [
    "a metric MetricKit does not split",
    wrap({
      ...day,
      states: [{ seconds: 1, state: "browsing", values: { cpuSeconds: 1 } }],
    }),
  ],
  ["a negative metric", wrap({ ...day, usage: { cpuSeconds: -1 } })],
  ["a report with no metrics", wrap({ ...crash, crash: undefined })],
  ["no reports", wrap()],
  ["nine reports", wrap(...Array.from({ length: 9 }, () => crash))],
])("%s is refused and never exported", async (_name, body) => {
  const s = setup();

  try {
    const response = await s.send(JSON.stringify(body));
    expect(response.status).toBe(400);
    expect(s.requests).toHaveLength(0);
  } finally {
    await s.close();
  }
});

test("too large a body, a wrong key and no key are refused", async () => {
  const s = setup();

  try {
    const padded = swiftBody + " ".repeat(APP_METRICS_MAX_BYTES);
    const large = await s.send(padded);
    expect(large.status).toBe(413);

    const wrongKey = await s.send(swiftBody, {
      authorization: "Bearer invalid",
    });

    expect(wrongKey.status).toBe(401);

    const noKey = await s.send(swiftBody, {});
    expect(noKey.status).toBe(403);
    expect(s.requests).toHaveLength(0);
  } finally {
    await s.close();
  }
});

test("a collector fault is retryable and logged under metrics", async () => {
  const s = setup(() => new Response(null, { status: 503 }));

  try {
    const response = await s.send(swiftBody);
    expect(response.status).toBe(503);
    expect(
      s.events
        .filter(({ path }) => path === "/diagnostics/metrics")
        .map(({ metrics, playback }) => ({ metrics, playback }))
    ).toEqual([
      {
        metrics: { collectorStatus: 503, reason: "collector-status" },
        playback: undefined,
      },
    ]);
  } finally {
    await s.close();
  }
});

test("two metrics exports in flight take none of the playback relay's slots", async () => {
  const { promise: released, resolve: release } = Promise.withResolvers<true>();
  const { promise: full, resolve: fill } = Promise.withResolvers<true>();
  let held = 0;

  const collector = Bun.serve({
    fetch: async (request) => {
      if (request.headers.get("user-agent") === "Orbis-Metrics-Relay/1") {
        held += 1;

        if (held === 2) {
          fill(true);
        }

        await released;
      }

      return Response.json({});
    },
    hostname: "127.0.0.1",
    port: 0,
  });

  const app = createTestApp({
    logging: { silent: true },
    playbackDiagnostics: {
      accessClientId: "test-id",
      accessClientSecret: "test-secret",
      environment: "test",
      url: collector.url.toString(),
    },
  });

  const send = (route: string, body: string) =>
    app.handler(
      new Request(`http://localhost/diagnostics/${route}`, {
        body,
        headers: {
          "content-type": "application/json",
          "x-orbis-test-auth": "fixture",
        },
        method: "POST",
      }),
      "device"
    );

  try {
    const metrics = [send("metrics", swiftBody), send("metrics", swiftBody)];
    await full;
    const excess = await send("metrics", swiftBody);
    expect(excess.status).toBe(503);

    const playback = await send(
      "playback",
      readFileSync(
        new URL("fixtures/playback-upload.json", import.meta.url),
        "utf-8"
      )
    );

    expect(playback.status).toBe(200);
    release(true);
    const answers = await Promise.all(metrics);
    expect(answers.map(({ status }) => status)).toEqual([200, 200]);
  } finally {
    release(true);
    await app.dispose();
    await collector.stop(true);
  }
});

test("a service without a route answers 404, which the app takes as final", async () => {
  const s = setup();

  try {
    const response = await s.send(
      swiftBody,
      { "x-orbis-test-auth": "fixture" },
      "/diagnostics/not-yet"
    );

    expect(response.status).toBe(404);
  } finally {
    await s.close();
  }
});
