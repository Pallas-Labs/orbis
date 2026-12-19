import { Database } from "bun:sqlite";
import { afterAll, beforeAll, expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import {
  ListeningQueueSchema,
  QueueEventSchema,
} from "@orbis/contracts/http-api";
import { Schema } from "effect";

import { startFixtureServer } from "./fixture-server.js";
import { hashToken } from "./identity.js";
import { createTestApp as createApp } from "./test-app.js";
import { eventStream } from "./test-http.js";

// The union that shipped before `changed` existed: what a cached web bundle decodes with.
const OldEvent = Schema.Union([
  Schema.Struct({ kind: Schema.Literal("queue"), queue: ListeningQueueSchema }),
  Schema.Struct({
    kind: Schema.Literal("presence"),
    presence: Schema.Array(Schema.Unknown),
  }),
  Schema.Struct({ kind: Schema.Literal("heartbeat") }),
]);

const decodeOld = Schema.decodeUnknownSync(Schema.fromJsonString(OldEvent));

const decodeNew = Schema.decodeUnknownSync(
  Schema.fromJsonString(QueueEventSchema)
);

const KEYS = { a1: "a", a2: "a", b1: "b", c1: "c", h1: "host" } as const;

type Key = keyof typeof KEYS;

let root = "";
let url: URL;
let stop: () => Promise<void>;

beforeAll(async () => {
  root = await mkdtemp(path.join(tmpdir(), "orbis-changes-"));
  const databasePath = path.join(root, "library.sqlite");
  await writeFile(
    path.join(root, "devices.json"),
    JSON.stringify({
      keys: Object.entries(KEYS).map(([id, personId]) => ({
        addedAt: "2026-01-01T00:00:00.000Z",
        id,
        label: id,
        lastUsedAt: null,
        personId,
        scope: "daily",
        tokenHash: hashToken(id),
      })),
      people: [
        { id: "host", removed: false, social: false, username: "host" },
        { id: "a", removed: false, social: true, username: "a" },
        { id: "b", removed: false, social: true, username: "b" },
        {
          // c hides from b and does not look at a.
          filters: [
            { appear: false, personId: "b", see: true },
            { appear: true, personId: "a", see: false },
          ],
          id: "c",
          removed: false,
          social: true,
          username: "c",
        },
      ],
      version: 2,
    })
  );
  const migrator = createApp({ databasePath, logging: { silent: true } });
  const health = await migrator.initialize();
  expect(health.status).toBe(200);
  await migrator.dispose();
  const sqlite = new Database(databasePath);
  sqlite.run(
    `INSERT INTO sets (id, url, title, source, tags, created_at, title_edited_by_user, download_state, duration_seconds)
     VALUES ('s1', 'https://www.youtube.com/watch?v=s1xxxxxxxxx', 's1', 'youtube', '[]', '2026-04-01T00:00:00.000Z', 1, 'ready', 600)`
  );

  for (const personId of ["host", "a", "b", "c"]) {
    sqlite.run(
      "INSERT INTO library_entries (person_id, set_id, saved_at, tags) VALUES (?, 's1', '2026-04-01T00:00:00.000Z', '[]')",
      [personId]
    );
  }

  sqlite.close();

  const listeners = startFixtureServer({
    app: createApp({ databasePath, logging: { silent: true } }),
    port: 0,
    token: "seeded-test-fixture",
  });

  url = new URL(listeners.url);
  stop = () => listeners.stop();
});

afterAll(async () => {
  await stop();
  await rm(root, { force: true, recursive: true });
});

type Body =
  | { name: string }
  | { setId: string }
  | { tags: string[] }
  | { text: string };

const Created = Schema.Struct({ id: Schema.String });
const decodeCreated = Schema.decodeUnknownSync(Created);

const call = async (key: Key, route: string, method = "GET", body?: Body) => {
  const init: RequestInit = {
    headers: {
      authorization: `Bearer ${key}`,
      "content-type": "application/json",
    },
    method,
  };

  if (body !== undefined) {
    init.body = JSON.stringify(body);
  }

  const response = await fetch(new URL(route, url), init);
  expect(response.status).toBeLessThan(300);

  return await response.json();
};

/** Opens `/events` and yields raw `data:` payloads in arrival order. */
const open = async (key: Key, route = "/events?changes=1") => {
  const response = await fetch(new URL(route, url), {
    headers: { authorization: `Bearer ${key}` },
  });

  expect(response.status).toBe(200);
  const stream = eventStream(response);

  const attempt = async (): Promise<string> => {
    const raw = await stream.next();

    if (raw === null) {
      throw new Error("The event stream closed");
    }

    const event = decodeNew(raw);

    return event.kind === "changed" ? event.topic : await attempt();
  };

  return {
    close: () => stream.close(),
    data: () => stream.next(),
    /** The next `changed` topic, skipping Queue, Presence, and heartbeat frames. */
    nextTopic: (): Promise<string> => attempt(),
  };
};

const tagA = (tag: string) =>
  call("a2", "/sets/s1/tags", "PATCH", { tags: [tag] });

const tagC = (tag: string) =>
  call("c1", "/sets/s1/tags", "PATCH", { tags: [tag] });

test("a Library change on one device reaches the Person's other device only", async () => {
  const a1 = await open("a1");
  const b1 = await open("b1");

  try {
    await tagA("one");
    expect(await a1.nextTopic()).toBe("library");
    await call("b1", "/playlists", "POST", { name: "Marker" });
    // b's first change is its own: a's Library change never reached b.
    expect(await b1.nextTopic()).toBe("playlist");
  } finally {
    await a1.close();
    await b1.close();
  }
});

test("a Playlist edit reaches a reader but not a Person who cannot read it", async () => {
  const b1 = await open("b1");
  const c1 = await open("c1");

  try {
    const playlist = decodeCreated(
      await call("a2", "/playlists", "POST", { name: "Mix" })
    );

    expect(await b1.nextTopic()).toBe("playlist");
    await call("a2", `/playlists/${playlist.id}`, "PATCH", { name: "Mix 2" });
    expect(await b1.nextTopic()).toBe("playlist");
    await tagC("marker");
    expect(await c1.nextTopic()).toBe("library");
  } finally {
    await b1.close();
    await c1.close();
  }
});

test("a hidden Person's Listen reaches who can see them and nobody else", async () => {
  const a1 = await open("a1");
  const b1 = await open("b1");
  const c1 = await open("c1");

  try {
    await call("c1", "/queue/active", "PUT", { setId: "s1" });
    expect(await c1.nextTopic()).toBe("listen-history");
    expect(await a1.nextTopic()).toBe("listen-history");
    await call("b1", "/sets/s1/tags", "PATCH", { tags: ["after"] });
    expect(await b1.nextTopic()).toBe("library");
    await call("c1", "/queue/completion", "POST", { setId: "s1" });
    expect(await c1.nextTopic()).toBe("listen-history");
    expect(await a1.nextTopic()).toBe("listen-history");
  } finally {
    await a1.close();
    await b1.close();
    await c1.close();
  }
});

test("PAL-4130: the Host's pasted Tracklist reaches every Person who sees the Set", async () => {
  const b1 = await open("b1");
  const c1 = await open("c1");

  try {
    await call("h1", "/sets/s1/tracklist", "PUT", {
      text: "0:10 Artist - Song",
    });
    expect(await b1.nextTopic()).toBe("set");
    expect(await c1.nextTopic()).toBe("set");
    expect(await call("b1", "/sets/s1/tracklist")).toEqual({
      cues: [
        {
          appleMusicId: null,
          artist: "Artist",
          artworkUrl: null,
          position: 0,
          startSeconds: 10,
          title: "Song",
        },
      ],
      state: "ready",
    });
  } finally {
    await b1.close();
    await c1.close();
  }
});

test("an old client decoder reads the plain stream, and would reject a changed frame", async () => {
  const plain = await open("a1", "/events");
  const opted = await open("a1");

  try {
    await tagA("old");
    expect(await opted.nextTopic()).toBe("library");
    const kinds: string[] = [];
    // The plain stream opens with the Queue snapshot; a tag change adds nothing to it.
    await call("a2", "/queue/active", "PUT", { setId: "s1" });

    const readUntilActive = async (): Promise<void> => {
      const raw = await plain.data();

      if (raw === null) {
        throw new Error("The event stream closed");
      }

      const event = decodeOld(raw);
      kinds.push(event.kind);

      if (event.kind === "queue" && event.queue.activeSetId === "s1") {
        return;
      }

      await readUntilActive();
    };

    await readUntilActive();
    expect(kinds).not.toContain("changed");
    expect(() =>
      decodeOld(JSON.stringify({ kind: "changed", topic: "library" }))
    ).toThrow();
  } finally {
    await plain.close();
    await opted.close();
  }
});

test("revoking a key closes its open stream", async () => {
  const a2 = await open("a2", "/events");
  await a2.data();

  // Reads frames as they arrive; the stream's close resolves it with `true`.
  const awaitClose = async (): Promise<boolean> => {
    const raw = await a2.data();

    return raw === null ? true : await awaitClose();
  };

  const closed = awaitClose();
  await call("a1", "/me/devices/a2", "DELETE");
  expect(await closed).toBe(true);
});
