import assert from "node:assert/strict";
import { mkdir, writeFile } from "node:fs/promises";
import path from "node:path";

import { Miniflare } from "miniflare";

import broadFixture from "../../server/src/fixtures/playback-report-upload.json";
import timingFixture from "../../server/src/fixtures/playback-timing-upload.json";
import fixture from "../../server/src/fixtures/playback-upload.json";
import { workerModules } from "./worker-modules.js";

const artifact = path.resolve(
  import.meta.dir,
  "../../../.cache/api-playback",
  crypto.randomUUID()
);

await mkdir(artifact, { recursive: true });

const requests: unknown[] = [];

const collector = Bun.serve({
  fetch: async (request) => {
    // The Group's own events and spans share this collector.
    const { pathname } = new URL(request.url);

    if (pathname === "/v1/logs" || pathname === "/v1/traces") {
      return Response.json({});
    }

    // A local tool (T3's port scan) can GET any new port; the relay only POSTs.
    if (request.method !== "POST") {
      return new Response(null, { status: 404 });
    }

    assert.equal(request.headers.get("user-agent"), "Orbis-Playback-Relay/1");
    assert.equal(request.headers.get("cf-access-client-id"), "fixture-id");
    assert.equal(
      request.headers.get("cf-access-client-secret"),
      "fixture-secret"
    );
    requests.push(await request.json());

    return Response.json({});
  },
  hostname: "127.0.0.1",
  port: 0,
});

const bundle = await Bun.build({
  entrypoints: [path.join(import.meta.dir, "worker.ts")],
  external: ["cloudflare:workers", "node:*"],
  target: "browser",
});

assert.equal(bundle.success, true, String(bundle.logs));

const [output] = bundle.outputs;

assert.ok(output !== undefined);

const runtime = new Miniflare({
  bindings: {
    AUDIO_NODE_URL: "https://audio.example",
    SIGNOZ_OTLP_ACCESS_CLIENT_ID: "fixture-id",
    SIGNOZ_OTLP_ACCESS_CLIENT_SECRET: "fixture-secret",
    SIGNOZ_OTLP_URL: collector.url.toString(),
    STREAM_GRANT_SECRET: "ab".repeat(32),
  },
  compatibilityDate: "2026-07-30",
  compatibilityFlags: ["nodejs_compat"],
  durableObjects: { GROUP: { className: "Group", useSQLite: true } },
  durableObjectsPersist: path.join(artifact, "storage"),
  modules: workerModules(await output.text()),
});

try {
  // On a busy host, workerd can close a kept connection as the next request reuses it.
  const seeded = await runtime.dispatchFetch("http://orbis/api/__seed", {
    headers: { connection: "close" },
  });

  assert.equal(seeded.status, 200);

  const send = (body: BodyInit) =>
    runtime.dispatchFetch("http://orbis/api/diagnostics/playback", {
      body,
      headers: {
        authorization: "Bearer smoke-token",
        connection: "close",
        "content-type": "application/json",
      },
      method: "POST",
    });

  const valid = await send(JSON.stringify(fixture));
  assert.equal(valid.status, 200, await valid.clone().text());
  assert.deepEqual(await valid.json(), {
    accepted: fixture.entries.length,
    rejected: 0,
  });
  const broad = await send(JSON.stringify(broadFixture));
  assert.equal(broad.status, 200, await broad.clone().text());
  assert.deepEqual(await broad.json(), {
    accepted: broadFixture.entries.length,
    rejected: 0,
  });
  const timing = await send(JSON.stringify(timingFixture));
  assert.equal(timing.status, 200, await timing.clone().text());
  assert.deepEqual(await timing.json(), {
    accepted: timingFixture.entries.length,
    rejected: 0,
  });
  const timingNames = JSON.stringify(requests.at(-1));

  for (const name of [
    "playback.play_held",
    "playback.sound_started",
    "playback.download",
    "playback.scrub",
    "playback.api",
  ]) {
    assert.ok(timingNames.includes(`"${name}"`), name);
  }

  const unknownField = structuredClone(timingFixture);
  Object.assign(unknownField.entries[0]?.event.download?._0 ?? {}, {
    private: "x",
  });
  const refused = await send(JSON.stringify(unknownField));
  assert.equal(refused.status, 400, await refused.clone().text());

  const stream = new ReadableStream({
    pull(controller) {
      controller.enqueue(new Uint8Array(8192).fill(32));
    },
  });

  const oversized = await send(stream);
  assert.equal(oversized.status, 413, await oversized.clone().text());
  assert.equal(requests.length, 3);
  await writeFile(
    path.join(artifact, "otlp.json"),
    JSON.stringify(requests, null, 2)
  );
  await writeFile(
    path.join(artifact, "result.json"),
    JSON.stringify({
      chunked: oversized.status,
      collectorRequests: requests.length,
      refused: refused.status,
      timing: timing.status,
      valid: valid.status,
    })
  );
  process.stdout.write(`Playback Group passed: ${artifact}\n`);
} finally {
  await runtime.dispose();
  await collector.stop(true);
}
