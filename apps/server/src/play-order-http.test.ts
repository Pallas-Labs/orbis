// The order of one device's plays, through `createApp` over HTTP with a real database.
//
// Ways it could fail:
// - A play that a newer one replaced lands late and takes the queue back, so the end of the newer
//   Set is not counted and the older Set starts (PAL-4358).
// - The late play opens a Listen, although nobody heard it.
// - The number of one device holds back another device, a new launch of the app, or an app that
//   sends no number, and a play does nothing.
// - A play a newer app sends fails on a service that does not know one of its fields.
import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { createTestApp as createApp, storedKey } from "./test-app.js";
import { idIn, request, runInOrder, transcript } from "./test-http.js";
import { complete, queueIn, ready, seedSets } from "./test-library.js";
import type { App } from "./test-library.js";

interface Turn {
  readonly number: number;
  readonly run: string;
}

const DEVICES = { phone: "phone-key-token", tv: "tv-key-token" } as const;

const put = async (
  app: App,
  device: keyof typeof DEVICES,
  url: string,
  payload: Record<string, string | readonly string[] | Turn | number>
) => {
  const response = await request(app, {
    headers: { authorization: `Bearer ${DEVICES[device]}` },
    method: "PUT",
    payload,
    url,
  });

  expect(response.statusCode).toBe(200);

  const queue = queueIn(response);

  return queue.entries
    .map((entry) =>
      entry.id === queue.activeSetId ? `[${entry.id}*]` : entry.id
    )
    .join(" ");
};

const rowsOf = (databasePath: string, sql: string): string => {
  const database = new Database(databasePath, { readonly: true });

  try {
    return database
      .query(sql)
      .values()
      .map((row) => row.join(" "))
      .join(", ");
  } finally {
    database.close();
  }
};

const listensOf = (databasePath: string) =>
  rowsOf(
    databasePath,
    "SELECT set_id, CASE WHEN finished_at IS NULL THEN 'open' ELSE 'finished' END FROM listens ORDER BY id"
  );

const withDevices = async (
  run: (app: App, databasePath: string) => Promise<void>
) => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-play-order-"));
  const databasePath = path.join(directory, "library.sqlite");
  const devicesPath = path.join(directory, "devices.json");

  try {
    await writeFile(
      devicesPath,
      JSON.stringify({
        keys: [
          storedKey("phone", "host", DEVICES.phone, "daily"),
          storedKey("tv", "host", DEVICES.tv, "daily"),
        ],
        people: [{ id: "host", removed: false, username: "host" }],
        version: 2,
      })
    );
    await seedSets(databasePath, ready(["a", "b", "c"]));
    const app = createApp({ databasePath, devicesPath });

    try {
      await run(app, databasePath);
    } finally {
      await app.dispose();
    }
  } finally {
    await rm(directory, { force: true, recursive: true });
  }
};

test("transcript: a play that lands after a newer one of its device changes nothing", async () => {
  await withDevices(async (app, databasePath) => {
    const t = transcript();
    const run = "launch-1";

    t.step(
      "phone plays b, its 2nd play",
      await put(app, "phone", "/queue/active", {
        play: { number: 2, run },
        setId: "b",
      })
    );
    t.step(
      "phone's 1st play, of a, lands late",
      await put(app, "phone", "/queue/active", {
        play: { number: 1, run },
        setId: "a",
      })
    );
    t.step("Listens", listensOf(databasePath));

    const ended = await complete(app, "b");
    t.step("b ends", ended.queue.activeSetId ?? "(empty)");
    t.step("Listens", listensOf(databasePath));

    t.step(
      "phone plays a list, its 4th play",
      await put(app, "phone", "/queue/sets", {
        play: { number: 4, run },
        setIds: ["c", "b"],
      })
    );
    t.step(
      "phone's 3rd play, of a, lands late",
      await put(app, "phone", "/queue/active", {
        play: { number: 3, run },
        setId: "a",
      })
    );
    t.step(
      "phone sends its 4th play again",
      await put(app, "phone", "/queue/sets", {
        play: { number: 4, run },
        setIds: ["c", "b"],
      })
    );

    expect(t.text()).toMatchInlineSnapshot(`
      "
      phone plays b, its 2nd play  -> [b*]
      phone's 1st play, of a, lands late  -> [b*]
      Listens  -> b open
      b ends  -> (empty)
      Listens  -> b finished
      phone plays a list, its 4th play  -> [c*] b
      phone's 3rd play, of a, lands late  -> [c*] b
      phone sends its 4th play again  -> [c*] b
      "
    `);
  });
});

test("transcript: numbers count for one launch of one device only", async () => {
  await withDevices(async (app, databasePath) => {
    const t = transcript();

    t.step(
      "phone plays a, its 9th play",
      await put(app, "phone", "/queue/active", {
        play: { number: 9, run: "launch-1" },
        setId: "a",
      })
    );
    t.step(
      "tv plays b, its 1st play",
      await put(app, "tv", "/queue/active", {
        play: { number: 1, run: "tv-launch" },
        setId: "b",
      })
    );
    t.step(
      "phone, installed again, plays c, its 1st play",
      await put(app, "phone", "/queue/active", {
        play: { number: 1, run: "launch-2" },
        setId: "c",
      })
    );
    t.step(
      "an older app on the phone plays a, with no number",
      await put(app, "phone", "/queue/active", { setId: "a" })
    );
    t.step(
      "kept",
      rowsOf(
        databasePath,
        "SELECT key_id, run, number FROM play_orders ORDER BY key_id"
      )
    );

    expect(t.text()).toMatchInlineSnapshot(`
      "
      phone plays a, its 9th play  -> [a*]
      tv plays b, its 1st play  -> [b*]
      phone, installed again, plays c, its 1st play  -> [c*]
      an older app on the phone plays a, with no number  -> [a*]
      kept  -> phone launch-2 1, tv tv-launch 1
      "
    `);
  });
});

test("a revoked key's newest play goes at the Person's next numbered play", async () => {
  await withDevices(async (app, databasePath) => {
    await put(app, "tv", "/queue/active", {
      play: { number: 1, run: "tv-launch" },
      setId: "a",
    });

    const revoked = await request(app, {
      headers: { authorization: `Bearer ${DEVICES.phone}` },
      method: "DELETE",
      url: "/me/devices/tv",
    });

    expect(revoked.statusCode).toBe(200);
    await put(app, "phone", "/queue/active", {
      play: { number: 1, run: "launch-1" },
      setId: "b",
    });

    expect(rowsOf(databasePath, "SELECT key_id FROM play_orders")).toBe(
      "phone"
    );
  });
});

/** The five requests that start playback, each on a queue it can fill with `a`. */
const everyPlay = async (app: App) => {
  const headers = { authorization: `Bearer ${DEVICES.phone}` };

  const playlist = await request(app, {
    headers,
    method: "POST",
    payload: { name: "Closing" },
    url: "/playlists",
  });

  const playlistId = idIn(playlist);

  const members = await request(app, {
    headers,
    method: "PUT",
    payload: { setIds: ["a"] },
    url: `/playlists/${playlistId}/sets`,
  });

  expect(members.statusCode).toBe(200);

  const collection = await request(app, {
    headers,
    method: "POST",
    payload: {
      creatorId: null,
      minimumMinutes: 0,
      name: "Everything",
      range: "month",
      source: null,
      tag: null,
    },
    url: "/collections",
  });

  return [
    ["/queue/active", { setId: "a" }],
    ["/queue/sets", { setIds: ["a"] }],
    ["/queue/playlist", { playlistId }],
    ["/queue/collection", { collectionId: idIn(collection) }],
    ["/queue/heavy-rotation", { range: "month" }],
  ] as const;
};

test("each of the five plays is left out when it lands late", async () => {
  await withDevices(async (app) => {
    const plays = await everyPlay(app);
    const run = "launch-1";

    await put(app, "phone", "/queue/active", {
      play: { number: 2, run },
      setId: "b",
    });

    await runInOrder(plays, async ([url, payload]) => {
      const queue = await put(app, "phone", url, {
        ...payload,
        play: { number: 1, run },
      });

      expect(queue, url).toBe("[b*]");
    });
  });
});

// The service before PAL-4358 did not know `play`. This is how a service reads a field it does
// not know, so an app that numbers its plays works against it. It passes on that service too.
test("each of the five plays works with a field the service does not know", async () => {
  await withDevices(async (app) => {
    await runInOrder(await everyPlay(app), async ([url, payload]) => {
      await put(app, "phone", url, { ...payload, fromANewerApp: 1 });
    });
  });
});
