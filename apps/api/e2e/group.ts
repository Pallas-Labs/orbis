import { Database as BunDatabase } from "bun:sqlite";

import "../../server/src/trust-storage-bun.js";
import assert from "node:assert/strict";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import path from "node:path";

import { Effect, Layer, Schema } from "effect";
import { HttpServerResponse } from "effect/http";
import { Miniflare } from "miniflare";

import serverPackage from "../../server/package.json" with { type: "json" };
import { createPortableApp } from "../../server/src/app-core.js";
import { releaseAudio } from "../../server/src/audio-release.js";
import { layer } from "../../server/src/db/database.js";
import { hashToken } from "../../server/src/identity.js";
import { pollUntil, runInOrder } from "../../server/src/test-http.js";
import { audioLayer } from "../src/audio.js";
import { workerModules } from "./worker-modules.js";

const artifact = path.resolve(
  import.meta.dir,
  "../../../.cache/api-group",
  crypto.randomUUID()
);

await mkdir(artifact, { recursive: true });

const bundle = await Bun.build({
  entrypoints: [path.join(import.meta.dir, "worker.ts")],
  external: ["cloudflare:workers", "node:*"],
  target: "browser",
});

assert.equal(bundle.success, true, String(bundle.logs));

const [output] = bundle.outputs;

assert.ok(output !== undefined);

const script = await output.text();

const production = await readFile(
  path.join(import.meta.dir, "../dist/index.js"),
  "utf-8"
);

assert.doesNotMatch(production, /bun:sqlite|node:fs|Bun\.|yt-dlp|cobalt/u);

/** What the Group logged; it goes to the console too, for a run that fails. */
const groupLog: string[] = [];

const options = {
  bindings: {
    AUDIO_NODE_URL: "https://audio.example",
    ORBIS_COMMIT: "0123456789abcdef0123456789abcdef01234567",
    STREAM_GRANT_SECRET: "ab".repeat(32),
  },
  compatibilityDate: "2026-07-30",
  compatibilityFlags: ["nodejs_compat"],
  durableObjects: { GROUP: { className: "Group", useSQLite: true } },
  durableObjectsPersist: path.join(artifact, "storage"),
  handleStructuredLogs: ({ message }: { message: string }) => {
    groupLog.push(message);
    console.log(message);
  },
  modules: workerModules(script),
};

const decodeRequestEvent = Schema.decodeUnknownSync(
  Schema.Struct({ durationMs: Schema.Finite, timestamp: Schema.String })
);

/** The Group's event for the `count`th request to `route`: its own times, free of a busy host's delays here. */
const requestEvent = async (route: string, count = 1) => {
  const line = await pollUntil(
    () =>
      Promise.resolve(
        groupLog.filter((text) => text.includes(`"path":"${route}"`))[count - 1]
      ),
    { message: `the Group logged no request ${count} to ${route}` }
  );

  return decodeRequestEvent(JSON.parse(line));
};

/**
 * Reads an event stream until `stop` holds for a chunk, and returns that chunk, or null when
 * `ms` passes first. A timeout cancels the reader, which ends the pending read.
 */
const readUntil = async (
  reader: ReadableStreamDefaultReader<Uint8Array>,
  stop: (chunk: ReadableStreamReadResult<Uint8Array>) => boolean,
  ms: number
): Promise<ReadableStreamReadResult<Uint8Array> | null> => {
  const timeout = AbortSignal.timeout(ms);

  const cancel = () => {
    void reader.cancel("timed out");
  };

  timeout.addEventListener("abort", cancel, { once: true });

  const read = async (): Promise<ReadableStreamReadResult<Uint8Array>> => {
    const chunk = await reader.read();

    return chunk.done || stop(chunk) ? chunk : await read();
  };

  const chunk = await read();
  timeout.removeEventListener("abort", cancel);

  return timeout.aborted ? null : chunk;
};

/**
 * An Orbis Link's three routes answer without a key under workerd, with absolute `/api`
 * image and `/s/<id>` addresses, and the image is a 1200x630 PNG drawn from local Artwork.
 * The Worker's cache answers repeat image requests, so each image version reaches the Group
 * once, and a key-gated route never enters that cache.
 */
const checkShareRoutes = async (
  miniflare: Miniflare,
  id: string,
  keyed: (route: string) => Promise<Response>
) => {
  const artwork = await Bun.file(
    path.join(import.meta.dir, "../../server/src/fixtures/share-artwork.jpg")
  ).bytes();

  const host = Bun.serve({
    fetch: () =>
      new Response(artwork, { headers: { "content-type": "image/jpeg" } }),
    hostname: "127.0.0.1",
    port: 0,
  });

  try {
    const seeded = await miniflare.dispatchFetch(
      `http://orbis/api/__share?${new URLSearchParams({
        artwork: `${host.url.origin}/maxresdefault.jpg`,
        creator: "Boiler Room",
        title: "Peggy Gou | Boiler Room Seoul",
      })}`
    );

    assert.equal(seeded.status, 200);

    const json = await miniflare.dispatchFetch(
      `http://orbis/api/share/sets/${id}`
    );

    assert.equal(json.status, 200, await json.clone().text());
    const shared = await json.json();
    assert.equal(shared.title, "Peggy Gou | Boiler Room Seoul");

    const pageResponse = await miniflare.dispatchFetch(
      `http://orbis/api/share/sets/${id}/page`
    );

    assert.equal(pageResponse.status, 200);
    const page = await pageResponse.text();

    // Miniflare hands the Worker its loopback origin; production hands it orbis.p11a.xyz.
    const origin =
      /<meta property="og:url" content="(?<origin>https?:\/\/[^/"]+)\/s\//u.exec(
        page
      )?.groups?.origin;

    assert.ok(origin !== undefined);
    assert.ok(
      page.includes(`<meta property="og:url" content="${origin}/s/${id}">`)
    );

    const imageOf = (html: string) => {
      const image =
        /<meta property="og:image" content="(?<image>[^"]+)">/u.exec(html)
          ?.groups?.image;

      assert.ok(image !== undefined);
      assert.match(
        image,
        new RegExp(
          `^${origin}/api/share/sets/${id}/image\\.png\\?v=[0-9a-f]{16}$`,
          "u"
        )
      );

      return image.slice(origin.length);
    };

    const imagePath = imageOf(page);
    assert.doesNotMatch(page, /Group smoke/u);
    const caches = await miniflare.getCaches();
    const cache = caches.default;

    const cacheKey = (route: string) =>
      `https://${new URL(origin).host}${route}`;

    const arrivals = async () => {
      const response = await miniflare.dispatchFetch(
        "http://orbis/api/__share-image-arrivals"
      );

      return Number(await response.text());
    };

    /** Waits for the Worker's `waitUntil` to store the image, which ends after the response. */
    const stored = async (route: string) => {
      const hit = await pollUntil(() => cache.match(cacheKey(route)), {
        attempts: 100,
        interval: 50,
        message: `${route} never entered the Worker's cache`,
      });

      await hit.arrayBuffer();
    };

    const fetchImage = async (route: string) => {
      const image = await miniflare.dispatchFetch(`http://orbis${route}`, {
        redirect: "manual",
      });

      assert.equal(image.status, 200, route);
      assert.equal(image.headers.get("content-type"), "image/png");
      assert.equal(
        image.headers.get("cache-control"),
        "public, max-age=31536000, immutable"
      );

      return Buffer.from(await image.arrayBuffer());
    };

    const before = await arrivals();
    const png = await fetchImage(imagePath);
    await stored(imagePath);

    const repeats = [
      imagePath,
      `${imagePath}&x=1`,
      imagePath.replace("/share/sets/", "/share//sets/").replace("?", "?x=2&"),
    ];

    await runInOrder(repeats, async (route) => {
      const repeat = await fetchImage(route);
      assert.ok(repeat.equals(png), route);
    });
    const afterRepeats = await arrivals();
    const repeatArrivals = afterRepeats - before;
    assert.equal(repeatArrivals, 1);

    const unversioned = await miniflare.dispatchFetch(
      `http://orbis/api/share/sets/${id}/image.png`,
      { redirect: "manual" }
    );

    assert.equal(unversioned.status, 302);
    assert.equal(unversioned.headers.get("location"), `${origin}${imagePath}`);
    assert.equal(unversioned.headers.get("cache-control"), "no-store");
    await unversioned.arrayBuffer();

    const retitled = await miniflare.dispatchFetch(
      `http://orbis/api/__share?${new URLSearchParams({
        artwork: `${host.url.origin}/maxresdefault.jpg`,
        creator: "Boiler Room",
        title: "Peggy Gou | Boiler Room Seoul (Extended)",
      })}`
    );

    assert.equal(retitled.status, 200);

    const newPageResponse = await miniflare.dispatchFetch(
      `http://orbis/api/share/sets/${id}/page`
    );

    const newPage = await newPageResponse.text();
    const newImagePath = imageOf(newPage);
    assert.notEqual(newImagePath, imagePath);
    const beforeRetitle = await arrivals();
    const newPng = await fetchImage(newImagePath);
    assert.ok(!newPng.equals(png));
    await stored(newImagePath);
    const newRepeat = await fetchImage(newImagePath);
    assert.ok(newRepeat.equals(newPng));
    const afterRetitle = await arrivals();
    const retitleArrivals = afterRetitle - beforeRetitle;
    assert.equal(retitleArrivals, 1);

    const me = await keyed("/me?v=1");
    assert.equal(me.status, 200);
    await me.arrayBuffer();
    await runInOrder(
      [
        "/api/me?v=1",
        `/api/share/sets/${id}/image.png`,
        `/api/share/sets/${id}/image.png?v=0000000000000000`,
      ],
      async (route) => {
        assert.equal(await cache.match(cacheKey(route)), undefined, route);
      }
    );

    const header = new DataView(png.buffer, png.byteOffset, png.byteLength);
    assert.equal(new TextDecoder().decode(png.subarray(12, 16)), "IHDR");
    assert.deepEqual([header.getUint32(16), header.getUint32(20)], [1200, 630]);
    await writeFile(path.join(artifact, "share-image.png"), png);
    await writeFile(path.join(artifact, "share-image-retitled.png"), newPng);
    await writeFile(path.join(artifact, "share-page.html"), page);

    const unknown = await miniflare.dispatchFetch(
      `http://orbis/api/share/sets/${crypto.randomUUID()}/image.png`
    );

    assert.equal(unknown.status, 404);

    return {
      imageArrivals: { repeated: repeatArrivals, retitled: retitleArrivals },
      page: true,
      png: png.length,
    };
  } finally {
    await host.stop(true);
  }
};

let runtime = new Miniflare(options);

try {
  const health = await runtime.dispatchFetch("http://orbis/api/health");
  assert.equal(health.status, 200, await health.clone().text());
  assert.deepEqual(await health.json(), {
    commit: options.bindings.ORBIS_COMMIT,
    status: "ok",
    version: serverPackage.version,
  });
  assert.notEqual(health.headers.get("x-smoke-group") ?? "", "");
  const second = await runtime.dispatchFetch("http://other/api/health");
  assert.equal(
    health.headers.get("x-smoke-group"),
    second.headers.get("x-smoke-group")
  );
  const unavailable = await runtime.dispatchFetch("http://orbis/api/sets");
  assert.equal(unavailable.status, 403);

  const schemaResponse = await runtime.dispatchFetch(
    "http://orbis/api/__schema"
  );

  const schema = await schemaResponse.json();
  const seeded = await runtime.dispatchFetch("http://orbis/api/__seed");
  assert.equal(seeded.status, 200);

  const call = (
    route: string,
    method = "GET",
    body?: Record<string, string | string[] | boolean>,
    token = "smoke-token"
  ) =>
    runtime.dispatchFetch(`http://orbis/api${route}`, {
      body: JSON.stringify(body),
      headers: {
        "CF-Connecting-IP": "192.0.2.1",
        authorization: `Bearer ${token}`,
        // The Worker closes a connection that idles for 5 s, and a POST that reuses it is not sent again.
        connection: "close",
        "content-type": "application/json",
      },
      method,
      signal: AbortSignal.timeout(90_000),
    });

  const me = await call("/me");
  assert.equal(me.status, 200, await me.clone().text());

  const savedResponse = await call("/sets", "POST", {
    tags: [],
    title: "Group smoke",
    url: "https://youtu.be/abcdefghijk",
  });

  assert.equal(savedResponse.status, 201, await savedResponse.clone().text());
  const saved = await savedResponse.json();
  assert.ok(saved.id !== undefined && saved.id !== "");

  const share = await checkShareRoutes(runtime, saved.id, (route) =>
    call(route)
  );

  const playlistResponse = await call("/playlists", "POST", {
    name: "Group smoke playlist",
  });

  assert.equal(
    playlistResponse.status,
    201,
    await playlistResponse.clone().text()
  );
  const playlist = await playlistResponse.json();

  const edited = await call(`/playlists/${playlist.id}/sets`, "PUT", {
    setIds: [saved.id],
  });

  assert.equal(edited.status, 200, await edited.clone().text());

  const renamed = await call(`/playlists/${playlist.id}`, "PATCH", {
    name: "Edited in Group",
  });

  assert.equal(renamed.status, 200, await renamed.clone().text());

  const lookResponse = await call("/admin/people/host/keys", "POST", {
    label: "design looks",
    readOnly: true,
  });

  assert.equal(lookResponse.status, 201, await lookResponse.clone().text());
  const lookKey = await lookResponse.json();

  const keyResponse = await call("/admin/people/host/keys", "POST", {
    label: "event reader",
  });

  assert.equal(keyResponse.status, 201, await keyResponse.clone().text());
  const eventKey = await keyResponse.json();
  const events = await call("/events", "GET", undefined, eventKey.token);
  assert.equal(events.status, 200);
  assert.ok(events.body);
  const reader = events.body.getReader();
  const first = await reader.read();
  assert.match(new TextDecoder().decode(first.value), /queue/u);

  const heartbeat = await readUntil(
    reader,
    (chunk) => new TextDecoder().decode(chunk.value).includes('"heartbeat"'),
    40_000
  );

  assert.equal(heartbeat?.done, false);
  const revoked = await call(`/admin/keys/${eventKey.id}`, "DELETE");
  assert.equal(revoked.status, 200, await revoked.clone().text());
  const end = await readUntil(reader, () => false, 35_000);
  assert.equal(end?.done, true);

  // The Group wrote every key again for the two changes above, and this one still only reads.
  const lookRead = await call("/playlists", "GET", undefined, lookKey.token);
  assert.equal(lookRead.status, 200);

  const lookWrite = await call(
    `/playlists/${playlist.id}`,
    "PATCH",
    { name: "Changed by a look" },
    lookKey.token
  );

  assert.equal(lookWrite.status, 403, await lookWrite.clone().text());
  const revokedSignIn = await call("/me", "GET", undefined, eventKey.token);
  assert.equal(revokedSignIn.status, 401);
  await Promise.all(
    Array.from({ length: 21 }, () => call("/me", "GET", undefined, "bad-key"))
  );
  const limited = await call("/me", "GET", undefined, "bad-key");
  assert.equal(limited.status, 429);

  const differentAddress = await runtime.dispatchFetch("http://orbis/api/me", {
    headers: {
      "CF-Connecting-IP": "192.0.2.2",
      authorization: "Bearer bad-key",
    },
  });

  assert.equal(differentAddress.status, 401);
  const jobs = await runtime.dispatchFetch("http://orbis/api/__jobs");
  assert.deepEqual(await jobs.json(), [{ state: "queued" }]);
  const databasePath = path.join(artifact, "bun.sqlite");
  await Effect.runPromise(
    Effect.scoped(
      Layer.build(
        layer({
          databasePath,
          migrationsFolder: path.resolve(
            import.meta.dir,
            "../../server/drizzle"
          ),
        })
      )
    )
  );
  const db = new BunDatabase(databasePath);

  const bunSchema = db
    .query(
      "SELECT type, name, tbl_name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name"
    )
    .all();

  db.close();
  assert.deepEqual(schema, bunSchema);
  const bunToken = "bun-parity-host-key";
  const trustPath = path.join(artifact, "bun-devices.json");
  await writeFile(
    trustPath,
    JSON.stringify({
      keys: [
        {
          addedAt: "2026-01-01T00:00:00.000Z",
          id: "bun-parity-key",
          label: "Bun parity",
          lastUsedAt: null,
          personId: "host",
          scope: "daily",
          tokenHash: hashToken(bunToken),
        },
      ],
      people: [{ id: "host", removed: false, username: "host" }],
      version: 2,
    })
  );

  const app = createPortableApp({
    audio: audioLayer,
    audioResponse: () => HttpServerResponse.empty({ status: 404 }),
    database: layer({
      databasePath,
      migrationsFolder: path.resolve(import.meta.dir, "../../server/drizzle"),
    }),
    logging: { pretty: false, silent: true },
    releaseAudio,
    streamSecret: Buffer.from("ab".repeat(32), "hex"),
    trustPath,
  });

  try {
    const bunSaved = await app.handler(
      new Request("http://localhost/sets", {
        body: JSON.stringify({
          tags: [],
          title: "Injected database",
          url: "https://youtu.be/abcdefghijk",
        }),
        headers: {
          authorization: `Bearer ${bunToken}`,
          "content-type": "application/json",
        },
        method: "POST",
      })
    );

    assert.equal(bunSaved.status, 201, await bunSaved.clone().text());
    const injected = new BunDatabase(databasePath, { readonly: true });
    assert.deepEqual(
      injected.query("SELECT title_override FROM library_entries").all(),
      [{ title_override: "Injected database" }]
    );
    injected.close();
  } finally {
    await app.dispose();
  }

  const approvalCall = (
    route: string,
    body: Record<string, string>,
    client: string,
    token?: string
  ) => {
    const headers = new Headers({
      "CF-Connecting-IP": client,
      connection: "close",
      "content-type": "application/json",
    });

    if (token !== undefined) {
      headers.set("authorization", `Bearer ${token}`);
    }

    return runtime.dispatchFetch(`http://orbis/api${route}`, {
      body: JSON.stringify(body),
      headers,
      method: "POST",
      signal: AbortSignal.timeout(90_000),
    });
  };

  const tvAddress = "192.0.2.20";
  const phoneAddress = "192.0.2.21";

  const startApproval = async () => {
    const response = await approvalCall(
      "/sign-in/requests",
      { label: "Group journey TV", platform: "tvOS" },
      tvAddress
    );

    assert.equal(response.status, 201, await response.clone().text());
    assert.equal(response.headers.get("cache-control"), "no-store");
    const started = await response.json();
    assert.match(started.code, /^\d{6}$/u);

    return started;
  };

  const waitApproval = (secret: string) =>
    approvalCall("/sign-in/requests/wait", { secret }, tvAddress);

  const approvalRequest = await startApproval();
  const pendingWait = await waitApproval(approvalRequest.secret);

  assert.equal(pendingWait.status, 200, await pendingWait.clone().text());

  const { durationMs: approvalRequestPendingAfterMs } = await requestEvent(
    "/sign-in/requests/wait"
  );

  assert.deepEqual(await pendingWait.json(), { status: "pending" });
  assert.ok(
    approvalRequestPendingAfterMs >= 24_500 &&
      approvalRequestPendingAfterMs <= 27_000,
    `pending after ${approvalRequestPendingAfterMs} ms`
  );
  let openWaitSettled = false;

  const openWait = (async () => {
    const response = await waitApproval(approvalRequest.secret);
    openWaitSettled = true;

    return response;
  })();

  const found = await approvalCall(
    "/me/sign-in-requests/find",
    { code: approvalRequest.code },
    phoneAddress,
    "smoke-token"
  );

  assert.equal(found.status, 200, await found.clone().text());
  const foundRequest = await found.json();
  assert.equal(foundRequest.label, "Group journey TV");
  assert.equal(openWaitSettled, false, "the wait is open during approval");

  const approval = await approvalCall(
    "/me/sign-in-requests/approve",
    { code: approvalRequest.code },
    phoneAddress,
    "smoke-token"
  );

  assert.equal(approval.status, 200, await approval.clone().text());
  const collected = await openWait;
  assert.equal(collected.status, 200, await collected.clone().text());
  const approvalEvent = await requestEvent("/me/sign-in-requests/approve");
  const collectedEvent = await requestEvent("/sign-in/requests/wait", 2);

  const approvalApprovedWithinMs = Math.abs(
    Date.parse(collectedEvent.timestamp) - Date.parse(approvalEvent.timestamp)
  );

  assert.ok(
    approvalApprovedWithinMs < 1000,
    `approved after ${approvalApprovedWithinMs} ms`
  );
  const approved = await collected.json();
  assert.equal(approved.status, "approved");
  assert.deepEqual(approved.person, { id: "host", username: "host" });
  const tvMe = await call("/me", "GET", undefined, approved.key);
  assert.equal(tvMe.status, 200, await tvMe.clone().text());
  const tvPerson = await tvMe.json();
  assert.equal(tvPerson.id, "host");
  const droppedRequest = await startApproval();
  const written = await runtime.dispatchFetch("http://orbis/api/__write");
  assert.equal(written.status, 200);
  await runtime.dispose();
  runtime = new Miniflare(options);
  const restored = await runtime.dispatchFetch("http://orbis/api/__read");
  assert.deepEqual(await restored.json(), [{ value: "persisted" }]);
  const restoredSignIn = await call("/me");
  assert.equal(restoredSignIn.status, 200);
  const persistedSets = await call("/sets");
  assert.equal(persistedSets.status, 200, await persistedSets.clone().text());
  const restoredLibrary = await persistedSets.json();
  assert.equal(restoredLibrary.sets[0].id, saved.id);
  const dropped = await waitApproval(droppedRequest.secret);
  assert.equal(dropped.status, 404, await dropped.clone().text());
  await writeFile(
    path.join(artifact, "result.json"),
    `${JSON.stringify(
      {
        approvalApprovedWithinMs,
        approvalDroppedOnRestart: true,
        approvalRequestPendingAfterMs,
        authenticatedApi: true,
        downloadsQueued: true,
        editedPlaylist: playlist.id,
        events: true,
        health: "ok",
        heartbeat: true,
        injectedDatabaseUsed: true,
        persistsAcrossRestart: true,
        rateLimitByClientAddress: true,
        revokedStreamClosed: true,
        savedSet: saved.id,
        schema,
        schemaMatchesBun: true,
        share,
        singleton: true,
      },
      null,
      2
    )}\n`
  );
  console.log(`Group smoke passed. ${path.join(artifact, "result.json")}`);
} finally {
  await runtime.dispose();
}
