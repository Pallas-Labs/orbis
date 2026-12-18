import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { ListeningQueueSchema } from "@orbis/contracts/http-api";
import { Schema } from "effect";

import { revokeKey } from "./admin.js";
import { startFixtureServer } from "./fixture-server.js";
import { hashToken } from "./identity.js";
import { createTestApp as createApp } from "./test-app.js";
import { eventStream } from "./test-http.js";

const decodeIdOnly = Schema.decodeUnknownSync(
  Schema.Struct({ id: Schema.String })
);

// Presence has its own test; these frames are about the Queue.
const Event = Schema.Union([
  Schema.Struct({ kind: Schema.Literal("queue"), queue: ListeningQueueSchema }),
  Schema.Struct({ kind: Schema.Literal("heartbeat") }),
  Schema.Struct({
    kind: Schema.Literal("presence"),
    presence: Schema.Array(Schema.Unknown),
  }),
]);

const decodeEventJson = Schema.decodeUnknownSync(Schema.fromJsonString(Event));

const frames = (response: Response) => {
  const stream = eventStream(response);

  const nextFrame = async () => {
    const raw = await stream.next();

    if (raw === null) {
      throw new Error("The event stream closed");
    }

    return decodeEventJson(raw);
  };

  const attempt = async (): Promise<ReturnType<typeof decodeEventJson>> => {
    const event = await nextFrame();

    return event.kind === "presence" ? await attempt() : event;
  };

  return {
    close: () => stream.close(),
    /** The next frame that is not a Presence frame, which this suite leaves to its own test. */
    next: (): Promise<ReturnType<typeof decodeEventJson>> => attempt(),
  };
};

test("live Queue snapshots stay personal and reconnect to current state", async () => {
  const root = await mkdtemp(path.join(tmpdir(), "orbis-events-"));
  const databasePath = path.join(root, "library.sqlite");
  await writeFile(
    path.join(root, "devices.json"),
    JSON.stringify({
      keys: ["a1", "a2", "b1"].map((id) => ({
        addedAt: "2026-01-01T00:00:00.000Z",
        id,
        label: id,
        lastUsedAt: null,
        personId: id[0],
        scope: "daily",
        tokenHash: hashToken(id),
      })),
      people: ["host", "a", "b"].map((id) => ({
        autoDownload: false,
        id,
        removed: false,
        username: id,
      })),
      version: 2,
    })
  );

  const listeners = startFixtureServer({
    app: createApp({ databasePath, logging: { silent: true } }),
    port: 0,
    token: "seeded-test-fixture",
  });

  const address = listeners.url;

  const call = (
    key: string,
    route: string,
    method = "GET",
    payload?:
      | { title: string; url: string }
      | { name: string }
      | { setIds: string[] }
      | { playlistId: string }
      | { setId: string }
  ) => {
    const init: RequestInit = {
      headers: {
        authorization: `Bearer ${key}`,
        "content-type": "application/json",
      },
      method,
    };

    if (payload !== undefined) {
      init.body = JSON.stringify(payload);
    }

    return fetch(new URL(route, address), init);
  };

  const opened: ReturnType<typeof frames>[] = [];

  try {
    const unpaired = await fetch(new URL("/events", address));
    expect(unpaired.status).toBe(403);
    const streamA = await call("a1", "/events");
    expect(streamA.status).toBe(200);
    expect(streamA.headers.get("content-type")).toContain("text/event-stream");
    expect(streamA.headers.get("cache-control")).toContain("no-cache");
    const a = frames(streamA);
    opened.push(a);
    const b = frames(await call("b1", "/events"));
    opened.push(b);
    expect(await a.next()).toEqual({
      kind: "queue",
      queue: { activeSetId: null, entries: [] },
    });
    expect(await b.next()).toEqual({
      kind: "queue",
      queue: { activeSetId: null, entries: [] },
    });

    const saved = await call("a2", "/sets", "POST", {
      title: "Remote playlist Set",
      url: "https://www.youtube.com/watch?v=abcdefghijk",
    });

    expect(saved.status).toBe(201);
    const set = decodeIdOnly(await saved.json());
    const db = new Database(databasePath);
    db.run(
      "UPDATE sets SET download_state = 'ready', retained_audio_format = 'm4a', retained_audio_bytes = 100 WHERE id = ?",
      [set.id]
    );
    db.close();

    const playlistResponse = await call("a2", "/playlists", "POST", {
      name: "Remote picks",
    });

    const playlist = decodeIdOnly(await playlistResponse.json());

    const members = await call("a2", `/playlists/${playlist.id}/sets`, "PUT", {
      setIds: [set.id],
    });

    expect(members.status).toBe(200);

    const start = await call("a2", "/queue/playlist", "PUT", {
      playlistId: playlist.id,
    });

    expect(start.status).toBe(200);
    const changed = await a.next();
    expect(changed.kind).toBe("queue");

    if (changed.kind !== "queue") {
      throw new Error("Expected Queue snapshot");
    }

    expect<string | null>(changed.queue.activeSetId).toBe(set.id);
    expect(changed.queue.entries.map((entry): string => entry.id)).toEqual([
      set.id,
    ]);
    const peer = frames(await call("a2", "/events"));
    opened.push(peer);
    expect(await peer.next()).toEqual(changed);

    // Person b's own Queue change is the barrier: had a's change reached b's stream, it
    // would arrive before b's own snapshot.
    const own = await call("b1", "/sets", "POST", {
      title: "Person b's Set",
      url: "https://www.youtube.com/watch?v=bbbbbbbbbbb",
    });

    expect(own.status).toBe(201);
    const ownSet = decodeIdOnly(await own.json());
    const ownDb = new Database(databasePath);
    ownDb.run(
      "UPDATE sets SET download_state = 'ready', retained_audio_format = 'm4a', retained_audio_bytes = 100 WHERE id = ?",
      [ownSet.id]
    );
    ownDb.close();

    const ownActive = await call("b1", "/queue/active", "PUT", {
      setId: ownSet.id,
    });

    expect(ownActive.status).toBe(200);
    const bFrame = await b.next();

    const quiet =
      bFrame.kind === "queue" && bFrame.queue.activeSetId === ownSet.id;

    expect(quiet).toBe(true);
    await a.close();
    const reconnected = frames(await call("a1", "/events"));
    opened.push(reconnected);
    expect(await reconnected.next()).toEqual(changed);

    const finish = await call("a2", "/queue/completion", "POST", {
      setId: set.id,
    });

    expect(finish.status).toBe(200);
    const completed = await reconnected.next();
    expect(completed).toEqual({
      kind: "queue",
      queue: { activeSetId: null, entries: [] },
    });
    expect(await peer.next()).toEqual(completed);
    revokeKey(path.join(root, "devices.json"), "a1");
    const replay = await call("a2", "/queue/active", "PUT", { setId: set.id });
    expect(replay.status).toBe(200);
    await assert.rejects(reconnected.next(), /The event stream closed/u);
    await mkdir(path.resolve(import.meta.dir, "../../../.cache/queue-events"), {
      recursive: true,
    });
    await writeFile(
      path.resolve(import.meta.dir, "../../../.cache/queue-events/http.json"),
      JSON.stringify({ changed, completed, otherPersonQuiet: quiet }, null, 2)
    );
  } finally {
    await Promise.all(opened.map((stream) => stream.close().catch(() => null)));
    await listeners.stop();
    await rm(root, { force: true, recursive: true });
  }
});
