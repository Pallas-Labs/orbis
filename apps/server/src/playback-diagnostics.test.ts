import { expect, test } from "bun:test";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { mkdir, writeFile } from "node:fs/promises";
import { connect } from "node:net";
import path from "node:path";

import { decodePlaybackDiagnosticsBatch } from "@orbis/contracts/http-api";
import type { WideEvent } from "evlog";

import { createTestApp } from "./test-app.js";

const fixture = decodePlaybackDiagnosticsBatch(
  JSON.parse(
    readFileSync(
      new URL("fixtures/playback-upload.json", import.meta.url),
      "utf-8"
    )
  )
);

const artifact = path.resolve(import.meta.dir, "../../../.cache/signoz");
const batch = () => structuredClone(fixture);

const post = (body = JSON.stringify(batch()), headers: HeadersInit = {}) =>
  new Request("http://localhost/diagnostics/playback", {
    body,
    headers: {
      "content-type": "application/json",
      "x-orbis-test-auth": "fixture",
      ...Object.fromEntries(new Headers(headers)),
    },
    method: "POST",
  });

/** The `/diagnostics/playback` request events, which must never carry the export's secrets. */
const playbackEvents = (events: WideEvent[]) => {
  const found = events.filter(
    (event) => event.path === "/diagnostics/playback"
  );

  const text = JSON.stringify(found);

  for (const secret of [
    "test-id",
    "test-secret",
    "CF-Access",
    "127.0.0.1",
    fixture.runId,
  ]) {
    expect(text).not.toContain(secret);
  }

  return found;
};

const setup = (
  respond: (request: Request) => Response | Promise<Response> = () =>
    Response.json({}),
  timeoutMs = 5000
) => {
  const events: WideEvent[] = [];
  const requests: { headers: Headers; body: unknown }[] = [];
  const arrivals: { count: number; resolve: (value: true) => void }[] = [];
  // A stalled collector answers only when the test closes, after the relay's deadline.
  const { promise: released, resolve: release } = Promise.withResolvers<true>();

  const collector = Bun.serve({
    fetch: async (request) => {
      // The relay only POSTs. On a dev machine, a local tool (T3's port scan) can GET any
      // new port, and that probe must not count as an export.
      if (request.method !== "POST") {
        return new Response(null, { status: 404 });
      }

      requests.push({ body: await request.json(), headers: request.headers });

      for (const arrival of arrivals) {
        if (requests.length >= arrival.count) {
          arrival.resolve(true);
        }
      }

      return await respond(request);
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
      timeoutMs,
      url: collector.url.toString(),
    },
  });

  return {
    app,
    /** Resolves once the collector has received `count` exports. */
    arrived: (count: number) => {
      const { promise, resolve } = Promise.withResolvers<true>();
      arrivals.push({ count, resolve });

      if (requests.length >= count) {
        resolve(true);
      }

      return promise;
    },
    close: async () => {
      release(true);
      await app.dispose();
      await collector.stop(true);
    },
    collector,
    events,
    released,
    requests,
    send: (body = JSON.stringify(batch())) => app.handler(post(body), "device"),
  };
};

test("valid authenticated native fixture reaches playback endpoint and exports OTLP", async () => {
  const s = setup();

  try {
    const initialized = await s.app.initialize();
    expect(initialized.status).toBe(200);
    const response = await s.send();
    expect(response.status).toBe(200);
    const receipt = await response.json();
    expect(receipt).toEqual({ accepted: fixture.entries.length, rejected: 0 });
    expect(s.requests).toHaveLength(1);
    const [request] = s.requests;
    expect(request?.headers.get("user-agent")).toBe("Orbis-Playback-Relay/1");
    expect(request?.headers.get("cf-access-client-id")).toBe("test-id");
    expect(request?.headers.get("cf-access-client-secret")).toBe("test-secret");
    const text = JSON.stringify(request?.body);
    expect(text).toContain("orbis-apple");
    expect(text).not.toContain("orbis.apple.playback");
    expect(text).toContain(fixture.runId);
    expect(text).toContain("timeUnixNano");
    expect(text).not.toContain("test-secret");
    await mkdir(artifact, { recursive: true });
    await writeFile(
      path.join(artifact, "native-replay-otlp.json"),
      JSON.stringify(request?.body, null, 2)
    );
    await writeFile(
      path.join(artifact, "receipt.json"),
      JSON.stringify(receipt)
    );

    const broadReplay = await s.send(
      readFileSync(
        new URL("fixtures/playback-report-upload.json", import.meta.url),
        "utf-8"
      )
    );

    expect(broadReplay.status).toBe(200);
    expect(await broadReplay.json()).toEqual({ accepted: 20, rejected: 0 });
    expect(s.requests).toHaveLength(2);
    await writeFile(
      path.join(artifact, "broad-replay-otlp.json"),
      JSON.stringify(s.requests[1]?.body, null, 2)
    );
  } finally {
    await s.close();
  }
});

interface OtlpAttribute {
  key: string;
  value: Record<string, string | number | boolean>;
}

interface OtlpBody {
  resourceLogs: {
    resource: { attributes: OtlpAttribute[] };
    scopeLogs: {
      logRecords: { attributes: OtlpAttribute[]; severityText: string }[];
    }[];
  }[];
}

const isOtlpBody = (body: unknown): body is OtlpBody =>
  typeof body === "object" &&
  body !== null &&
  "resourceLogs" in body &&
  Array.isArray(body.resourceLogs);

type Entry = (typeof fixture.entries)[number];

const attributeMap = (attributes: OtlpAttribute[]) =>
  Object.fromEntries(attributes.map(({ key, value }) => [key, value]));

const recordsOf = (body: OtlpBody) =>
  (body.resourceLogs[0]?.scopeLogs[0]?.logRecords ?? []).map((record) =>
    attributeMap(record.attributes)
  );

test("OTLP records carry resource attributes, event attributes, and the Set ID", async () => {
  const s = setup();

  try {
    const [first] = fixture.entries;

    if (!first) {
      throw new Error("fixture is empty");
    }

    const entry = (
      sequence: number,
      event: Entry["event"],
      snapshot: Partial<Entry["snapshot"]> = {}
    ): Entry => ({
      ...first,
      event,
      sequence,
      snapshot: { ...first.snapshot, ...snapshot },
    });

    const body = {
      ...batch(),
      afterSequence: 0,
      entries: [
        entry(
          1,
          { command: { _0: { kind: "seek", origin: "app", target: 8.5 } } },
          { setId: "set-42" }
        ),
        entry(2, {
          seekResult: {
            _0: {
              actual: 8.4,
              duration: 0.25,
              finished: true,
              seekID: 1,
              target: 8.5,
            },
          },
        }),
        entry(3, {
          item: {
            _0: { error: { code: -1009, domain: "url" }, phase: "failed" },
          },
        }),
        entry(4, { state: { _0: { from: "playing", to: "paused" } } }),
        entry(5, { stallUnrecovered: {} }, { bufferEmpty: true }),
        entry(6, {
          command: { _0: { kind: "reload", origin: "automatic", target: 12 } },
        }),
      ],
      throughSequence: 6,
    };

    const response = await s.send(JSON.stringify(body));
    expect(response.status).toBe(200);
    // The loopback collector stores the JSON body the relay posted; isOtlpBody
    // narrows it to the OTLP shape the assertions read.
    const sent = s.requests[0]?.body;

    if (!isOtlpBody(sent)) {
      throw new Error("the relay did not post an OTLP body");
    }

    expect(
      attributeMap(sent.resourceLogs[0]?.resource.attributes ?? [])
    ).toEqual({
      "app.build_id": { stringValue: fixture.metadata.appBuild },
      "deployment.environment.name": { stringValue: "test" },
      "os.name": { stringValue: fixture.metadata.osName },
      "os.version": { stringValue: fixture.metadata.osVersion },
      "service.name": { stringValue: "orbis-apple" },
      "service.namespace": { stringValue: "orbis" },
      "service.version": { stringValue: fixture.metadata.appVersion },
    });
    const [command, seek, item, state, unrecovered, reload] = recordsOf(sent);
    expect(command).toMatchObject({
      "orbis.set_id": { stringValue: "set-42" },
      "playback.command.kind": { stringValue: "seek" },
      "playback.command.origin": { stringValue: "app" },
      "playback.command.target": { doubleValue: 8.5 },
      "session.id": { stringValue: fixture.runId },
    });
    expect(command).not.toHaveProperty("orbis.run_id");
    expect(command).not.toHaveProperty("app.version");
    expect(seek).toMatchObject({
      "playback.seek.duration": { doubleValue: 0.25 },
      "playback.seek.finished": { boolValue: true },
    });
    expect(seek).not.toHaveProperty("orbis.set_id");
    expect(item).toMatchObject({
      "error.type": { stringValue: "url:-1009" },
      "playback.phase": { stringValue: "failed" },
    });
    expect(state).toMatchObject({
      "playback.state.from": { stringValue: "playing" },
    });
    expect(unrecovered).toMatchObject({
      "event.name": { stringValue: "playback.stall_unrecovered" },
    });
    expect(reload).toMatchObject({
      "event.name": { stringValue: "playback.command" },
      "playback.command.kind": { stringValue: "reload" },
      "playback.command.origin": { stringValue: "automatic" },
    });
    expect(
      sent.resourceLogs[0]?.scopeLogs[0]?.logRecords.map(
        (record) => record.severityText
      )
    ).toEqual(["INFO", "INFO", "WARN", "INFO", "WARN", "INFO"]);
  } finally {
    await s.close();
  }
});

test("a batch from the Rune desktop app is service orbis-rune, and one that names no client stays orbis-apple", async () => {
  const s = setup();

  try {
    const rune = {
      ...batch(),
      metadata: { ...fixture.metadata, client: "rune" },
    };

    const fromRune = await s.send(JSON.stringify(rune));
    const fromApple = await s.send(JSON.stringify(batch()));
    expect([fromRune.status, fromApple.status]).toEqual([200, 200]);

    const services = s.requests.map(({ body }) => {
      if (!isOtlpBody(body)) {
        throw new Error("the relay did not post an OTLP body");
      }

      return attributeMap(body.resourceLogs[0]?.resource.attributes ?? [])[
        "service.name"
      ];
    });

    expect(services).toEqual([
      { stringValue: "orbis-rune" },
      { stringValue: "orbis-apple" },
    ]);

    const unknown = {
      ...batch(),
      metadata: { ...fixture.metadata, client: "android" },
    };

    const refused = await s.send(JSON.stringify(unknown));
    expect(refused.status).toBe(400);
  } finally {
    await s.close();
  }
});

test("strict nested privacy schema rejects unknown fields and inconsistent sequences", async () => {
  const s = setup();

  try {
    const [first] = fixture.entries;
    expect(first).toBeDefined();

    if (!first) {
      throw new Error("fixture is empty");
    }

    const base = {
      ...batch(),
      afterSequence: 0,
      entries: [first],
      throughSequence: first.sequence,
    };

    const invalid: object[] = [
      { ...base, secret: "private" },
      { ...base, metadata: { ...base.metadata, token: "private" } },
      { ...base, metadata: { ...base.metadata, appBuild: "x".repeat(65) } },
      { ...base, entries: [{ ...first, title: "private" }] },
      {
        ...base,
        entries: [{ ...first, event: { sample: { url: "private" } } }],
      },
      {
        ...base,
        entries: [
          {
            ...first,
            event: {
              command: {
                _0: {
                  kind: "play",
                  origin: "app",
                  target: null,
                  token: "private",
                },
              },
            },
          },
        ],
      },
      {
        ...base,
        entries: [
          {
            ...first,
            snapshot: { ...first.snapshot, errorDescription: "private" },
          },
        ],
      },
      {
        ...base,
        entries: [
          {
            ...first,
            snapshot: {
              ...first.snapshot,
              bufferRanges: [{ duration: 1, start: 0, url: "private" }],
            },
          },
        ],
      },
      {
        ...base,
        entries: [
          {
            ...first,
            snapshot: {
              ...first.snapshot,
              bufferRanges: Array.from({ length: 9 }, () => ({
                duration: 1,
                start: 0,
              })),
            },
          },
        ],
      },
      {
        ...base,
        entries: [
          {
            ...first,
            snapshot: {
              ...first.snapshot,
              access: {
                bytesTransferred: 0,
                downloadedDuration: 0,
                indicatedBitrate: 0,
                observedBitrate: 0,
                stalls: 0,
                transferDuration: 0,
                url: "private",
              },
            },
          },
        ],
      },
      {
        ...base,
        entries: [
          { ...first, snapshot: { ...first.snapshot, setId: "x".repeat(129) } },
        ],
      },
      {
        ...base,
        entries: [
          { ...first, snapshot: { ...first.snapshot, secretKey: "private" } },
        ],
      },
      { ...base, schemaVersion: 2 },
      { ...base, runId: "private-device-name" },
      { ...base, afterSequence: first.sequence },
      { ...base, lost: [{ afterSequence: 3, throughSequence: 3 }] },
      {
        ...base,
        lost: [{ afterSequence: 0, private: "x", throughSequence: 1 }],
      },
      {
        ...base,
        lost: Array.from({ length: 33 }, (_, index) => ({
          afterSequence: index,
          throughSequence: index + 1,
        })),
      },
      { ...base, entries: [], throughSequence: base.afterSequence },
      { ...base, throughSequence: first.sequence - 1 },
      { ...base, entries: [first, first] },
      {
        ...base,
        entries: [{ ...first, wallTime: 18_446_744_073_710 }],
      },
      {
        ...base,
        entries: [{ ...first, sequence: Number.MAX_SAFE_INTEGER + 1 }],
      },
      {
        ...base,
        entries: Array.from({ length: 33 }, (_, index) => ({
          ...first,
          sequence: index + 1,
        })),
        throughSequence: 33,
      },
    ];

    const assertInvalid = async (index: number): Promise<void> => {
      const body = invalid[index];

      if (!body) {
        return;
      }

      const response = await s.send(JSON.stringify(body));
      expect(response.status).toBe(400);
      await assertInvalid(index + 1);
    };

    await assertInvalid(0);

    const nonfinite = JSON.stringify(base).replace(
      /"uptime":[0-9.]+/u,
      '"uptime":1e999'
    );

    const response = await s.app.handler(
      new Request(post(), { body: nonfinite, method: "POST" }),
      "device"
    );

    expect(response.status).toBe(400);
    expect(s.requests).toHaveLength(0);

    const unauthorized = await s.app.handler(
      post(JSON.stringify(batch()), { authorization: "Bearer invalid" }),
      "device"
    );

    expect(unauthorized.status).toBe(401);

    const tokenFree = await s.app.handler(
      new Request("http://localhost/diagnostics/playback", {
        body: JSON.stringify(batch()),
        method: "POST",
      }),
      "device"
    );

    expect(tokenFree.status).toBe(403);
  } finally {
    await s.close();
  }
});

const timingFixture = readFileSync(
  new URL("fixtures/playback-timing-upload.json", import.meta.url),
  "utf-8"
);

test("play-held, sound-started, Download, scrub and API-timing entries are written with their attributes", async () => {
  const s = setup();

  try {
    const response = await s.send(timingFixture);
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ accepted: 10, rejected: 0 });
    const sent = s.requests[0]?.body;

    if (!isOtlpBody(sent)) {
      throw new Error("the relay did not post an OTLP body");
    }

    const records = recordsOf(sent);
    const names = records.map((record) => record["event.name"]?.stringValue);
    expect(names).toEqual([
      "playback.download",
      "playback.api",
      "playback.download",
      "playback.download",
      "playback.api",
      "playback.api",
      "playback.play_held",
      "playback.sound_started",
      "playback.scrub",
      "playback.scrub",
    ]);

    const [
      tapped,
      downloadApi,
      answered,
      shown,
      activeApi,
      resumeApi,
      held,
      sound,
      began,
      ended,
    ] = records;

    expect(tapped).toMatchObject({
      "orbis.set_id": { stringValue: "set-fixture" },
      "playback.phase": { stringValue: "tapped" },
    });
    expect(tapped).not.toHaveProperty("playback.download.status");
    expect(downloadApi).toMatchObject({
      "playback.api.ms": { doubleValue: 412.5 },
      "playback.api.outcome": { stringValue: "ok" },
      "playback.api.route": { stringValue: "POST /sets/:id/audio/download" },
      "playback.api.status": { intValue: "202" },
    });
    expect(answered).toMatchObject({
      "playback.download.ms": { doubleValue: 412.5 },
      "playback.download.status": { intValue: "202" },
      "playback.phase": { stringValue: "answered" },
    });
    expect(shown).toMatchObject({
      "playback.download.capsule": { stringValue: "queued" },
      "playback.phase": { stringValue: "shown" },
    });
    expect(activeApi).toMatchObject({
      "playback.api.outcome": { stringValue: "timeout" },
      "playback.api.route": { stringValue: "PUT /queue/active" },
    });
    expect(activeApi).not.toHaveProperty("playback.api.ms");
    expect(activeApi).not.toHaveProperty("playback.api.status");
    expect(resumeApi).toMatchObject({
      "playback.api.ms": { doubleValue: 2004.1 },
      "playback.api.route": { stringValue: "GET /queue" },
      "playback.api.status": { intValue: "200" },
    });
    expect(held).toMatchObject({
      "playback.reason": { stringValue: "isCheckingResume" },
    });
    expect(sound).toMatchObject({
      "playback.sound_started.ms": { doubleValue: 2310.4 },
    });
    expect(began).toMatchObject({ "playback.phase": { stringValue: "began" } });
    expect(began).not.toHaveProperty("playback.scrub.value_changes");
    expect(ended).toMatchObject({
      "playback.phase": { stringValue: "ended" },
      "playback.scrub.drag_ms": { doubleValue: 1840.2 },
      "playback.scrub.value_changes": { intValue: "37" },
    });
    expect(
      sent.resourceLogs[0]?.scopeLogs[0]?.logRecords.map(
        (record) => record.severityText
      )
    ).toEqual([
      "INFO",
      "INFO",
      "INFO",
      "INFO",
      "WARN",
      "INFO",
      "INFO",
      "INFO",
      "INFO",
      "INFO",
    ]);
  } finally {
    await s.close();
  }
});

const nativeTimingFixture = readFileSync(
  new URL("fixtures/playback-timing-native-upload.json", import.meta.url),
  "utf-8"
);

test("the Apple app's own timing upload is accepted whole, with every timing entry", async () => {
  const s = setup();

  try {
    const { entries } = decodePlaybackDiagnosticsBatch(
      JSON.parse(nativeTimingFixture)
    );

    const response = await s.send(nativeTimingFixture);
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      accepted: entries.length,
      rejected: 0,
    });
    const sent = s.requests[0]?.body;

    if (!isOtlpBody(sent)) {
      throw new Error("the relay did not post an OTLP body");
    }

    const records = recordsOf(sent);

    const names = new Set(
      records.map((record) => record["event.name"]?.stringValue)
    );

    for (const name of [
      "playback.play_held",
      "playback.sound_started",
      "playback.download",
      "playback.scrub",
      "playback.api",
    ]) {
      expect(names).toContain(name);
    }

    const reasons = records
      .filter(
        (record) => record["event.name"]?.stringValue === "playback.play_held"
      )
      .map((record) => record["playback.reason"]?.stringValue);

    expect(reasons).toContain("isCheckingResume");
    expect(reasons).toContain("activationPending");

    const routes = records
      .filter((record) => record["event.name"]?.stringValue === "playback.api")
      .map((record) => record["playback.api.route"]?.stringValue);

    expect(new Set(routes)).toEqual(
      new Set([
        "PUT /queue/active",
        "GET /queue",
        "POST /sets/:id/audio/download",
      ])
    );

    const phases = records
      .filter(
        (record) => record["event.name"]?.stringValue === "playback.download"
      )
      .map((record) => record["playback.phase"]?.stringValue);

    expect(phases).toEqual(["tapped", "shown", "answered"]);
  } finally {
    await s.close();
  }
});

test("the new entries keep the fixed shape: an unknown field, value or mixed phase is refused", async () => {
  const s = setup();

  try {
    const [first] = fixture.entries;

    if (!first) {
      throw new Error("fixture is empty");
    }

    const invalid = [
      { playHeld: { _0: { reason: "isCheckingResume", setTitle: "x" } } },
      { playHeld: { _0: { reason: "somethingElse" } } },
      { soundStarted: { _0: { msSinceCommand: 1, token: "x" } } },
      { download: { _0: { phase: "tapped", status: 200 } } },
      { download: { _0: { capsule: "available", phase: "shown" } } },
      { download: { _0: { ms: 1, phase: "answered", status: 99 } } },
      { download: { _0: { phase: "cancelled" } } },
      { scrub: { _0: { dragMs: 1, phase: "began" } } },
      { scrub: { _0: { dragMs: 1, phase: "ended", valueChanges: -1 } } },
      {
        api: {
          _0: {
            ms: 1,
            outcome: "ok",
            route: "POST /sets/set-42/audio/download",
          },
        },
      },
      {
        api: {
          _0: { ms: 1, outcome: "ok", route: "GET /queue", url: "https://x" },
        },
      },
      { api: { _0: { ms: 1, outcome: "slow", route: "GET /queue" } } },
    ];

    const statuses = await Promise.all(
      invalid.map(async (event) => {
        const response = await s.send(
          JSON.stringify({
            ...batch(),
            afterSequence: 0,
            entries: [{ ...first, event, sequence: 1 }],
            throughSequence: 1,
          })
        );

        return response.status;
      })
    );

    expect(statuses).toEqual(invalid.map(() => 400));
    expect(s.requests).toHaveLength(0);

    const unknownField = await s.send(
      timingFixture.replace(
        '"phase": "tapped"',
        '"phase": "tapped", "private": "x"'
      )
    );

    expect(unknownField.status).toBe(400);
    expect(s.requests).toHaveLength(0);
  } finally {
    await s.close();
  }
});

const facets = {
  artist: 1,
  kind: 7,
  scene: 5,
  series: 2,
  sound: 3,
  tempo: 6,
  vibe: 4,
};

const batchBody = (
  entries: readonly {
    readonly event: object;
    readonly snapshot?: object;
  }[]
) => {
  const [first] = fixture.entries;

  if (!first) {
    throw new Error("fixture is empty");
  }

  return {
    ...batch(),
    afterSequence: 0,
    entries: entries.map(({ event, snapshot }, index) => ({
      ...first,
      event,
      sequence: index + 1,
      snapshot:
        snapshot === undefined
          ? first.snapshot
          : { ...first.snapshot, ...snapshot },
    })),
    throughSequence: entries.length,
  };
};

const batchOf = (events: readonly object[]) =>
  JSON.stringify(batchBody(events.map((event) => ({ event }))));

test("network, surface, app-open, audio-cache, API, set-left, opened and filter entries are written with their attributes", async () => {
  const s = setup();

  try {
    const response = await s.send(
      batchOf([
        {
          network: {
            _0: { constrained: false, expensive: false, path: "wifi" },
          },
        },
        { surface: { _0: { phase: "connected", surface: "carPlay" } } },
        {
          appOpened: {
            _0: {
              key: "none",
              librarySource: "network",
              msToLibrary: 245.5,
              start: "cold",
            },
          },
        },
        {
          audioCache: {
            _0: { bytes: 4_194_304, result: "partial", secondsAhead: 30.5 },
          },
        },
        {
          api: {
            _0: {
              bytes: 2048,
              ms: 120.5,
              notModified: false,
              outcome: "ok",
              route: "GET /sets",
              status: 200,
            },
          },
        },
        {
          api: {
            _0: {
              ms: 80,
              notModified: true,
              outcome: "ok",
              route: "GET /playlists",
              status: 200,
            },
          },
        },
        {
          api: {
            _0: {
              ms: 60,
              outcome: "ok",
              route: "GET /collections",
              status: 200,
            },
          },
        },
        {
          api: {
            _0: {
              bytes: 4096,
              ms: 90,
              outcome: "ok",
              route: "GET /heavy-rotation",
              status: 200,
            },
          },
        },
        {
          setLeft: {
            _0: { reason: "skipped", secondsHeard: 1830.5 },
          },
        },
        { opened: { _0: { from: "carPlay" } } },
        { filter: { _0: { results: 42, tags: facets } } },
      ])
    );

    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ accepted: 11, rejected: 0 });
    expect(s.requests).toHaveLength(1);
    const sent = s.requests[0]?.body;

    if (!isOtlpBody(sent)) {
      throw new Error("the relay did not post an OTLP body");
    }

    const records = recordsOf(sent);
    expect(records.map((record) => record["event.name"]?.stringValue)).toEqual([
      "playback.network",
      "playback.surface",
      "playback.app_opened",
      "playback.audio_cache",
      "playback.api",
      "playback.api",
      "playback.api",
      "playback.api",
      "playback.set_left",
      "playback.opened",
      "playback.filter",
    ]);

    for (const [index, record] of records.entries()) {
      expect(record).toMatchObject({
        "orbis.sequence": { intValue: String(index + 1) },
        "session.id": { stringValue: fixture.runId },
      });
      expect(record).not.toHaveProperty("playback.carplay");
    }

    const [
      network,
      surface,
      appOpened,
      audioCache,
      setsApi,
      playlistsApi,
      collectionsApi,
      heavyRotationApi,
      setLeft,
      opened,
      filter,
    ] = records;

    expect(network).toMatchObject({
      "event.name": { stringValue: "playback.network" },
      "playback.network.constrained": { boolValue: false },
      "playback.network.expensive": { boolValue: false },
      "playback.network.path": { stringValue: "wifi" },
    });
    expect(surface).toMatchObject({
      "event.name": { stringValue: "playback.surface" },
      "playback.phase": { stringValue: "connected" },
      "playback.surface": { stringValue: "carPlay" },
    });
    expect(appOpened).toMatchObject({
      "event.name": { stringValue: "playback.app_opened" },
      "playback.app_opened.key": { stringValue: "none" },
      "playback.app_opened.library_source": { stringValue: "network" },
      "playback.app_opened.ms_to_library": { doubleValue: 245.5 },
      "playback.app_opened.start": { stringValue: "cold" },
    });
    expect(audioCache).toMatchObject({
      "event.name": { stringValue: "playback.audio_cache" },
      "playback.audio_cache.bytes": { intValue: "4194304" },
      "playback.audio_cache.result": { stringValue: "partial" },
      "playback.audio_cache.seconds_ahead": { doubleValue: 30.5 },
    });
    expect(setsApi).toMatchObject({
      "playback.api.bytes": { intValue: "2048" },
      "playback.api.ms": { doubleValue: 120.5 },
      "playback.api.not_modified": { boolValue: false },
      "playback.api.outcome": { stringValue: "ok" },
      "playback.api.route": { stringValue: "GET /sets" },
      "playback.api.status": { intValue: "200" },
    });
    expect(playlistsApi).toMatchObject({
      "playback.api.ms": { doubleValue: 80 },
      "playback.api.not_modified": { boolValue: true },
      "playback.api.route": { stringValue: "GET /playlists" },
    });
    expect(playlistsApi).not.toHaveProperty("playback.api.bytes");
    expect(collectionsApi).toMatchObject({
      "playback.api.ms": { doubleValue: 60 },
      "playback.api.route": { stringValue: "GET /collections" },
    });
    expect(collectionsApi).not.toHaveProperty("playback.api.not_modified");
    expect(heavyRotationApi).toMatchObject({
      "playback.api.bytes": { intValue: "4096" },
      "playback.api.route": { stringValue: "GET /heavy-rotation" },
    });
    expect(heavyRotationApi).not.toHaveProperty("playback.api.not_modified");
    expect(setLeft).toMatchObject({
      "event.name": { stringValue: "playback.set_left" },
      "playback.set_left.reason": { stringValue: "skipped" },
      "playback.set_left.seconds_heard": { doubleValue: 1830.5 },
    });
    expect(opened).toMatchObject({
      "event.name": { stringValue: "playback.opened" },
      "playback.opened.from": { stringValue: "carPlay" },
    });
    expect(filter).toMatchObject({
      "event.name": { stringValue: "playback.filter" },
      "playback.filter.results": { intValue: "42" },
      "playback.filter.tags.artist": { intValue: "1" },
      "playback.filter.tags.kind": { intValue: "7" },
      "playback.filter.tags.scene": { intValue: "5" },
      "playback.filter.tags.series": { intValue: "2" },
      "playback.filter.tags.sound": { intValue: "3" },
      "playback.filter.tags.tempo": { intValue: "6" },
      "playback.filter.tags.vibe": { intValue: "4" },
    });
    expect(
      sent.resourceLogs[0]?.scopeLogs[0]?.logRecords.map(
        (record) => record.severityText
      )
    ).toEqual(records.map(() => "INFO"));
  } finally {
    await s.close();
  }
});

test("each record's snapshot labels its own network and CarPlay state, and playback.loss gets none", async () => {
  const s = setup();
  const wifi = { constrained: false, expensive: false, path: "wifi" };
  const cellular = { constrained: true, expensive: true, path: "cellular" };

  try {
    const response = await s.send(
      JSON.stringify({
        ...batchBody([
          {
            event: { network: { _0: wifi } },
            snapshot: { carPlay: false, network: wifi },
          },
          {
            event: { sample: {} },
            snapshot: { carPlay: false, network: wifi },
          },
          {
            event: { network: { _0: cellular } },
            snapshot: { carPlay: false, network: cellular },
          },
          {
            event: { sample: {} },
            snapshot: { carPlay: false, network: cellular },
          },
          {
            event: {
              surface: { _0: { phase: "connected", surface: "carPlay" } },
            },
            snapshot: { carPlay: true, network: cellular },
          },
          {
            event: { sample: {} },
            snapshot: { carPlay: true, network: cellular },
          },
          {
            event: {
              surface: { _0: { phase: "disconnected", surface: "carPlay" } },
            },
            snapshot: { carPlay: false, network: cellular },
          },
          {
            event: { sample: {} },
            snapshot: { carPlay: false, network: cellular },
          },
          { event: { sample: {} }, snapshot: {} },
        ]),
        lost: [{ afterSequence: 9, throughSequence: 10 }],
        throughSequence: 10,
      })
    );

    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ accepted: 10, rejected: 0 });
    const sent = s.requests[0]?.body;

    if (!isOtlpBody(sent)) {
      throw new Error("the relay did not post an OTLP body");
    }

    const records = recordsOf(sent);

    const [
      wifiNetwork,
      wifiSample,
      cellularNetwork,
      cellularSample,
      carPlayOn,
      carPlayOnSample,
      carPlayOff,
      carPlayOffSample,
      unlabeled,
      loss,
    ] = records;

    const state = (
      record: (typeof records)[number],
      network: typeof wifi | typeof cellular,
      carPlay: boolean
    ) => {
      expect(record).toMatchObject({
        "playback.carplay": { boolValue: carPlay },
        "playback.network.constrained": {
          boolValue: network.constrained,
        },
        "playback.network.expensive": { boolValue: network.expensive },
        "playback.network.path": { stringValue: network.path },
      });
    };

    if (!wifiNetwork || !wifiSample || !cellularNetwork || !cellularSample) {
      throw new Error("missing network records");
    }

    if (!carPlayOn || !carPlayOnSample || !carPlayOff) {
      throw new Error("missing CarPlay records");
    }

    if (!carPlayOffSample || !unlabeled || !loss) {
      throw new Error("missing trailing records");
    }

    expect(wifiNetwork).toMatchObject({
      "event.name": { stringValue: "playback.network" },
    });
    state(wifiNetwork, wifi, false);
    state(wifiSample, wifi, false);
    state(cellularNetwork, cellular, false);
    state(cellularSample, cellular, false);
    expect(carPlayOn).toMatchObject({
      "event.name": { stringValue: "playback.surface" },
      "playback.phase": { stringValue: "connected" },
      "playback.surface": { stringValue: "carPlay" },
    });
    state(carPlayOn, cellular, true);
    state(carPlayOnSample, cellular, true);
    expect(carPlayOff).toMatchObject({
      "event.name": { stringValue: "playback.surface" },
      "playback.phase": { stringValue: "disconnected" },
      "playback.surface": { stringValue: "carPlay" },
    });
    state(carPlayOff, cellular, false);
    state(carPlayOffSample, cellular, false);

    for (const key of [
      "playback.carplay",
      "playback.network.path",
      "playback.network.expensive",
      "playback.network.constrained",
    ]) {
      expect(unlabeled).not.toHaveProperty(key);
      expect(loss).not.toHaveProperty(key);
    }

    expect(loss).toMatchObject({
      "event.name": { stringValue: "playback.loss" },
    });
  } finally {
    await s.close();
  }
});

test("the new entries refuse unknown fields, wrong enums, nonfinite numbers and oversized batches", async () => {
  const s = setup();

  try {
    const invalid = [
      {
        network: {
          _0: { constrained: false, expensive: false, path: "lte" },
        },
      },
      {
        network: {
          _0: {
            constrained: false,
            expensive: false,
            path: "wifi",
            ssid: "private",
          },
        },
      },
      { surface: { _0: { phase: "connected", surface: "watch" } } },
      {
        surface: {
          _0: { name: "private", phase: "connected", surface: "phone" },
        },
      },
      {
        appOpened: {
          _0: {
            key: "found",
            librarySource: "disk",
            start: "cold",
            token: "private",
          },
        },
      },
      {
        appOpened: {
          _0: { key: "maybe", librarySource: "disk", start: "cold" },
        },
      },
      {
        appOpened: {
          _0: { key: "found", librarySource: "cache", start: "cold" },
        },
      },
      {
        appOpened: {
          _0: { key: "found", librarySource: "disk", start: "hot" },
        },
      },
      { audioCache: { _0: { bytes: 1, result: "stale" } } },
      { audioCache: { _0: { bytes: -1, result: "hit" } } },
      {
        audioCache: {
          _0: { bytes: 1, result: "hit", url: "https://private" },
        },
      },
      {
        api: {
          _0: { ms: 1, outcome: "ok", route: "GET /sets/set-42" },
        },
      },
      {
        api: {
          _0: {
            ms: 1,
            outcome: "ok",
            route: "GET /queue",
            token: "private",
          },
        },
      },
      {
        api: {
          _0: { bytes: -1, ms: 1, outcome: "ok", route: "GET /queue" },
        },
      },
      {
        api: {
          _0: {
            ms: 1,
            notModified: "yes",
            outcome: "ok",
            route: "GET /heavy-rotation",
          },
        },
      },
      {
        setLeft: {
          _0: { reason: "skipped", secondsHeard: 1, title: "private" },
        },
      },
      { setLeft: { _0: { reason: "paused", secondsHeard: 1 } } },
      { opened: { _0: { from: "settings" } } },
      { opened: { _0: { from: "home", tag: "private" } } },
      {
        filter: {
          _0: {
            results: 1,
            tags: { ...facets, mood: 1 },
          },
        },
      },
      {
        filter: {
          _0: {
            results: -1,
            tags: facets,
          },
        },
      },
      {
        appOpened: {
          _0: {
            key: "found",
            librarySource: "disk",
            msToLibrary: "fast",
            start: "cold",
          },
        },
      },
    ];

    const statuses = await Promise.all(
      invalid.map(async (event) => {
        const response = await s.send(batchOf([event]));

        return response.status;
      })
    );

    expect(statuses).toEqual(invalid.map(() => 400));
    expect(s.requests).toHaveLength(0);

    const valid = batchOf([
      {
        setLeft: {
          _0: { reason: "finished", secondsHeard: 12.5 },
        },
      },
    ]);

    const nonfinite = valid.replace(
      '"secondsHeard":12.5',
      '"secondsHeard":1e999'
    );

    expect(nonfinite).not.toBe(valid);
    const nonfiniteResponse = await s.send(nonfinite);

    expect(nonfiniteResponse.status).toBe(400);
    const [first] = fixture.entries;

    expect(first).toBeDefined();

    if (!first) {
      throw new Error("fixture is empty");
    }

    expect(() =>
      decodePlaybackDiagnosticsBatch({
        ...fixture,
        afterSequence: 0,
        entries: [
          {
            ...first,
            // SAFETY: the decoder refuses the NaN; the assertion only builds invalid input.
            event: {
              setLeft: {
                _0: { reason: "finished", secondsHeard: Number.NaN },
              },
            } as Entry["event"],
            sequence: 1,
          },
        ],
        throughSequence: 1,
      })
    ).toThrow();

    const oversized = await s.send(
      batchOf(
        Array.from({ length: 33 }, () => ({ opened: { _0: { from: "home" } } }))
      )
    );

    expect(oversized.status).toBe(400);
    expect(s.requests).toHaveLength(0);

    const invalidSnapshots: readonly object[] = [
      {
        network: { constrained: false, expensive: false, path: "lte" },
      },
      {
        network: {
          constrained: false,
          expensive: false,
          path: "wifi",
          ssid: "private",
        },
      },
      { carPlay: "yes" },
      { carPlay: true, private: "x" },
    ];

    const snapshotStatuses = await Promise.all(
      invalidSnapshots.map(async (snapshot) => {
        const response = await s.send(
          JSON.stringify(batchBody([{ event: { sample: {} }, snapshot }]))
        );

        return response.status;
      })
    );

    expect(snapshotStatuses).toEqual(invalidSnapshots.map(() => 400));
    expect(s.requests).toHaveLength(0);
  } finally {
    await s.close();
  }
});

test("an old app's batch without snapshot fields still passes unchanged and gains no labels", async () => {
  const s = setup();

  try {
    const response = await s.send();
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      accepted: fixture.entries.length,
      rejected: 0,
    });
    const sent = s.requests[0]?.body;

    if (!isOtlpBody(sent)) {
      throw new Error("the relay did not post an OTLP body");
    }

    const records = recordsOf(sent);

    expect(records).toHaveLength(fixture.entries.length);

    for (const record of records) {
      expect(record).not.toHaveProperty("playback.network.path");
      expect(record).not.toHaveProperty("playback.network.expensive");
      expect(record).not.toHaveProperty("playback.network.constrained");
      expect(record).not.toHaveProperty("playback.carplay");
      expect(record).not.toHaveProperty("playback.surface");
    }

    expect(records[0]).toMatchObject({
      "event.name": { stringValue: "playback.command" },
      "playback.command.kind": { stringValue: "seek" },
      "playback.command.origin": { stringValue: "systemRemote" },
      "session.id": { stringValue: fixture.runId },
    });
  } finally {
    await s.close();
  }
});

test.each([
  { collectorStatus: 429, relayStatus: 503 },
  { collectorStatus: 502, relayStatus: 503 },
  { collectorStatus: 503, relayStatus: 503 },
  { collectorStatus: 504, relayStatus: 503 },
  { collectorStatus: 400, relayStatus: 500 },
  { collectorStatus: 401, relayStatus: 500 },
  { collectorStatus: 403, relayStatus: 500 },
  { collectorStatus: 500, relayStatus: 500 },
  { collectorStatus: 302, relayStatus: 500 },
])(
  "collector $collectorStatus maps to terminal relay $relayStatus without server retry",
  async ({ collectorStatus, relayStatus }) => {
    const s = setup(
      () =>
        new Response("private collector error", {
          headers: {
            location: "http://127.0.0.1:1/private",
            "retry-after": "301",
          },
          status: collectorStatus,
        })
    );

    try {
      const response = await s.send();
      expect(response.status).toBe(relayStatus);
      expect(await response.text()).not.toContain("private");
      expect(response.headers.get("retry-after")).toBe(
        relayStatus === 503 ? "301" : null
      );
      expect(s.requests).toHaveLength(1);
    } finally {
      await s.close();
    }
  }
);

test("playback.loss is written only for the ranges the client declares, with their exact bounds", async () => {
  const s = setup();

  try {
    const [first] = fixture.entries;

    if (!first) {
      throw new Error("fixture is empty");
    }

    const send = async (body: Partial<typeof fixture>) => {
      const response = await s.send(JSON.stringify({ ...batch(), ...body }));
      expect(response.status).toBe(200);

      return await response.json();
    };

    // A batch that follows an unacknowledged one: sequences 1 to 7 are behind it, but the
    // client declared none of them lost, so they may already be stored.
    expect(
      await send({
        afterSequence: 0,
        entries: [{ ...first, sequence: 8 }],
        throughSequence: 8,
      })
    ).toEqual({ accepted: 1, rejected: 0 });
    expect(
      await send({
        afterSequence: 19,
        entries: [{ ...first, sequence: 20 }],
        lost: [
          { afterSequence: 8, throughSequence: 12 },
          { afterSequence: 14, throughSequence: 19 },
        ],
        throughSequence: 20,
      })
    ).toEqual({ accepted: 3, rejected: 0 });
    // A declaration with no entries, as after a refused batch with nothing newer to send.
    expect(
      await send({
        afterSequence: 25,
        entries: [],
        lost: [{ afterSequence: 20, throughSequence: 25 }],
        throughSequence: 25,
      })
    ).toEqual({ accepted: 1, rejected: 0 });

    const losses = s.requests.map(({ body }) => {
      if (!isOtlpBody(body)) {
        throw new Error("the relay did not post an OTLP body");
      }

      return recordsOf(body)
        .filter(
          (record) => record["event.name"]?.stringValue === "playback.loss"
        )
        .map((record) => ({
          after: record["playback.after_sequence"],
          count: record["playback.lost_count"],
          through: record["playback.through_sequence"],
        }));
    });

    expect(losses).toEqual([
      [],
      [
        {
          after: { intValue: "8" },
          count: { intValue: "4" },
          through: { intValue: "12" },
        },
        {
          after: { intValue: "14" },
          count: { intValue: "5" },
          through: { intValue: "19" },
        },
      ],
      [
        {
          after: { intValue: "20" },
          count: { intValue: "5" },
          through: { intValue: "25" },
        },
      ],
    ]);
  } finally {
    await s.close();
  }
});

test("partial receipt produces bounded searchable records without retry", async () => {
  const s = setup(() =>
    Response.json({
      partialSuccess: { errorMessage: "private", rejectedLogRecords: "1" },
    })
  );

  try {
    const [first] = fixture.entries;

    if (!first) {
      throw new Error("fixture is empty");
    }

    const response = await s.send(
      JSON.stringify({
        ...batch(),
        afterSequence: 4,
        entries: [{ ...first, sequence: 5 }],
        lost: [{ afterSequence: 0, throughSequence: 4 }],
        throughSequence: 5,
      })
    );

    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ accepted: 1, rejected: 1 });
    expect(s.requests).toHaveLength(1);
    const text = JSON.stringify(s.requests[0]?.body);
    expect(text).toContain("playback.loss");
    expect(text).toContain('"intValue":"4"');
    expect(text).not.toContain("private");
  } finally {
    await s.close();
  }
});

test("actual chunked body over 64 KiB is refused before the caller finishes sending", async () => {
  const s = setup();

  const server = Bun.serve({
    fetch: (request) => s.app.handler(request, "device"),
    hostname: "127.0.0.1",
    maxRequestBodySize: 2 ** 20,
    port: 0,
  });

  try {
    const socket = connect(Number(server.url.port), "127.0.0.1");
    let response = "";

    try {
      socket.setTimeout(3000, () => {
        socket.destroy(
          new Error("application waited for EOF instead of limiting chunks")
        );
      });
      await once(socket, "connect");
      const incoming = once(socket, "data");
      socket.write(
        "POST /diagnostics/playback HTTP/1.1\r\nHost: localhost\r\nX-Orbis-Test-Auth: fixture\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
      );

      for (let i = 0; i < 17; i += 1) {
        socket.write(`1000\r\n${" ".repeat(4096)}\r\n`);
      }

      const [chunk] = await incoming;
      response = String(chunk);
    } finally {
      socket.destroy();
    }

    expect(response).toContain("413");
    expect(s.requests).toHaveLength(0);
  } finally {
    await server.stop(true);
    await s.close();
  }
});

/** A collector that sends no headers until the test closes. */
const stalled = (timeoutMs: number) => {
  const s = setup(async () => {
    await s.released;

    return Response.json({});
  }, timeoutMs);

  return s;
};

test("two active exports have no queue and deadline releases both slots", async () => {
  // Long enough for a loaded host to start two exports and send a third.
  const s = stalled(200);

  try {
    const first = s.send();
    const second = s.send();
    await s.arrived(2);
    expect(s.requests).toHaveLength(2);
    const excess = await s.send();
    expect(excess.status).toBe(503);
    expect(s.requests).toHaveLength(2);
    const results = await Promise.all([first, second]);
    expect(results.map((result) => result.status)).toEqual([503, 503]);
    const next = await s.send();
    expect(next.status).toBe(503);
    expect(s.requests).toHaveLength(3);
    expect(playbackEvents(s.events).map((event) => event.playback))
      .toMatchInlineSnapshot(`
      [
        {
          "reason": "busy",
        },
        {
          "reason": "deadline-before-headers",
        },
        {
          "reason": "deadline-before-headers",
        },
        {
          "reason": "deadline-before-headers",
        },
      ]
    `);
  } finally {
    await s.close();
  }
});

test.each([
  ["body-limit", () => new Response("x".repeat(65_537))],
  [
    "bad-receipt",
    () =>
      Response.json({
        partialSuccess: { rejectedLogRecords: "999999999999999999999" },
      }),
  ],
  [
    "bad-receipt",
    () => Response.json({ partialSuccess: { rejectedLogRecords: "-1" } }),
  ],
] as const)(
  "invalid collector receipt is bounded, never echoed, and logged as %s",
  async (reason, response) => {
    const s = setup(response);

    try {
      const relayResponse = await s.send();
      expect(relayResponse.status).toBe(500);
      expect(s.requests).toHaveLength(1);
      expect(playbackEvents(s.events).map((event) => event.playback)).toEqual([
        { reason },
      ]);
    } finally {
      await s.close();
    }
  }
);

test("missing exporter configuration is retryable", async () => {
  const events: WideEvent[] = [];

  const app = createTestApp({
    logging: {
      onEvent: (event) => {
        events.push(event);
      },
      silent: true,
    },
  });

  try {
    const response = await app.handler(post(), "device");
    expect(response.status).toBe(503);
    expect(playbackEvents(events).map((event) => event.playback)).toEqual([
      { reason: "not-configured" },
    ]);
  } finally {
    await app.dispose();
  }
});

/** The client's view of one upload, and the stage its request event names. */
const outcome = async (s: ReturnType<typeof setup>) => {
  const response = await s.send();
  const [event] = playbackEvents(s.events);

  return {
    body: await response.json(),
    playback: event?.playback,
    retryAfter: response.headers.get("retry-after"),
    status: response.status,
  };
};

test("a collector that never sends headers fails as deadline-before-headers", async () => {
  const s = stalled(10);

  try {
    expect(await outcome(s)).toEqual({
      body: { message: "Playback collector unavailable." },
      playback: { reason: "deadline-before-headers" },
      retryAfter: "1",
      status: 503,
    });
  } finally {
    await s.close();
  }
});

test("a collector that stalls its receipt fails as deadline-reading-receipt", async () => {
  const s = setup(
    () =>
      new Response(
        new ReadableStream({
          start: (controller) => {
            controller.enqueue(new TextEncoder().encode("{"));
          },
        }),
        { headers: { "content-type": "application/json" } }
      ),
    // Long enough for a loaded host to send headers before the deadline.
    100
  );

  try {
    expect(await outcome(s)).toEqual({
      body: { message: "Playback collector unavailable." },
      playback: { reason: "deadline-reading-receipt" },
      retryAfter: "1",
      status: 503,
    });
  } finally {
    await s.close();
  }
});

test("a collector that refuses the connection fails as transport", async () => {
  const closed = Bun.serve({ fetch: () => new Response(), port: 0 });
  const url = closed.url.toString();
  await closed.stop(true);
  const events: WideEvent[] = [];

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
      url,
    },
  });

  try {
    const response = await app.handler(post(), "device");
    expect(response.status).toBe(503);
    expect(response.headers.get("retry-after")).toBe("1");
    const text = JSON.stringify(playbackEvents(events));
    expect(text).not.toContain(url);
    expect(playbackEvents(events).map((event) => event.playback)).toEqual([
      { reason: "transport" },
    ]);
  } finally {
    await app.dispose();
  }
});

test("a collector 503 keeps its retry-after and logs collector-status 503", async () => {
  const s = setup(
    () => new Response("busy", { headers: { "retry-after": "7" }, status: 503 })
  );

  try {
    expect(await outcome(s)).toEqual({
      body: { message: "Playback collector unavailable." },
      playback: { collectorStatus: 503, reason: "collector-status" },
      retryAfter: "7",
      status: 503,
    });
  } finally {
    await s.close();
  }
});

test("an accepted batch logs no failure reason", async () => {
  const s = setup();

  try {
    expect(await outcome(s)).toEqual({
      body: { accepted: fixture.entries.length, rejected: 0 },
      playback: undefined,
      retryAfter: null,
      status: 200,
    });
  } finally {
    await s.close();
  }
});
