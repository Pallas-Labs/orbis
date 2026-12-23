// When a Playback Position was heard, through `createApp` over HTTP with a real database and a
// clock the test moves.
//
// Ways it could fail:
// - A place one device heard first and sent last goes over the place another device heard after
//   it (PAL-4361).
// - A place heard later is refused because it is a smaller number of seconds.
// - A refused place answers without the newer one, so the device goes on with its own.
// - A refused place still counts Listening Time, or shows this Person as listening to the Set.
// - A device whose clock runs ahead claims a time to come, and no other place is taken until then.
// - An app that sends no time, or a place saved before the service kept one, stops working.
import { Database } from "bun:sqlite";
import { expect, setSystemTime, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { createTestApp as createApp, storedKey } from "./test-app.js";
import { relativeTime, request, transcript } from "./test-http.js";
import {
  playNext,
  putPosition,
  queueOf,
  ready,
  savedSet,
  seedSets,
} from "./test-library.js";
import type { App } from "./test-library.js";

const NOON = Date.parse("2026-12-22T12:00:00Z");

const DEVICES = { phone: "phone-key-token", tv: "tv-key-token" } as const;

const line = (set: {
  readonly playbackPositionSavedAt?: number;
  readonly playbackPositionSeconds: number;
}) =>
  `${set.playbackPositionSeconds} s, ${
    set.playbackPositionSavedAt === undefined
      ? "no time"
      : `heard at ${relativeTime(set.playbackPositionSavedAt, NOON)}`
  }`;

/** Moves the service's clock to `seconds` past noon. */
const at = (seconds: number) => {
  setSystemTime(NOON + seconds * 1000);
};

/** A place `device` sends now. `heard` is in seconds past noon; without it, no time is sent. */
const send = async (
  app: App,
  device: keyof typeof DEVICES,
  seconds: number,
  heard?: number
) => {
  const { response, set } = await putPosition(app, "a", seconds, {
    ...(heard !== undefined && { savedAt: NOON + heard * 1000 }),
    token: DEVICES[device],
  });

  expect(response.statusCode).toBe(200);

  return line(set);
};

const withDevices = async (
  run: (app: App, databasePath: string) => Promise<void>
) => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-place-time-"));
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
    await seedSets(databasePath, ready(["a"]));
    const app = createApp({ databasePath, devicesPath });

    try {
      await run(app, databasePath);
    } finally {
      await app.dispose();
    }
  } finally {
    setSystemTime();
    await rm(directory, { force: true, recursive: true });
  }
};

test("transcript: the place heard last wins, in whichever order two devices send theirs", async () => {
  await withDevices(async (app) => {
    const t = transcript();

    at(50);
    t.step(
      "tv hears 50 s at +50s, sent at once",
      await send(app, "tv", 50, 50)
    );
    at(90);
    t.step(
      "phone sends 100 s, heard at +0s with no network",
      await send(app, "phone", 100, 0)
    );
    t.step("the Set", line(await savedSet(app, "a")));

    at(200);
    t.step("tv sends 80 s, heard at +120s", await send(app, "tv", 80, 120));
    t.step(
      "phone sends 30 s, heard at +150s",
      await send(app, "phone", 30, 150)
    );
    t.step(
      "phone sends 30 s again, its answer was lost",
      await send(app, "phone", 30, 150)
    );
    await playNext(app, "a");
    const { entries } = await queueOf(app);
    t.step("the queue", entries.map((set) => line(set)).join(", "));

    expect(t.text()).toMatchInlineSnapshot(`
      "
      tv hears 50 s at +50s, sent at once  -> 50 s, heard at +50s
      phone sends 100 s, heard at +0s with no network  -> 50 s, heard at +50s
      the Set  -> 50 s, heard at +50s
      tv sends 80 s, heard at +120s  -> 80 s, heard at +2m
      phone sends 30 s, heard at +150s  -> 30 s, heard at +2m30s
      phone sends 30 s again, its answer was lost  -> 30 s, heard at +2m30s
      the queue  -> 30 s, heard at +2m30s
      "
    `);
  });
});

test("transcript: a time to come, no time, and a place with no time", async () => {
  await withDevices(async (app, databasePath) => {
    const t = transcript();

    t.step("the Set, never heard", line(await savedSet(app, "a")));
    at(0);
    t.step(
      "phone sends 10 s, an hour ahead",
      await send(app, "phone", 10, 3600)
    );
    at(5);
    t.step("tv sends 20 s, heard at +5s", await send(app, "tv", 20, 5));
    at(60);
    t.step("an older app sends 15 s", await send(app, "phone", 15));

    const database = new Database(databasePath);
    database.run("UPDATE playback_positions SET saved_at = NULL");
    database.close();
    t.step(
      "the Set, saved before the time was kept",
      line(await savedSet(app, "a"))
    );
    t.step("tv sends 40 s, heard at +30s", await send(app, "tv", 40, 30));

    expect(t.text()).toMatchInlineSnapshot(`
      "
      the Set, never heard  -> 0 s, no time
      phone sends 10 s, an hour ahead  -> 10 s, heard at +0s
      tv sends 20 s, heard at +5s  -> 20 s, heard at +5s
      an older app sends 15 s  -> 15 s, heard at +1m
      the Set, saved before the time was kept  -> 15 s, no time
      tv sends 40 s, heard at +30s  -> 40 s, heard at +30s
      "
    `);
  });
});

test("a refused place counts nothing and shows nobody listening", async () => {
  await withDevices(async (app, databasePath) => {
    const rows = (table: string) => {
      const database = new Database(databasePath, { readonly: true });

      try {
        return database
          .query<{ count: number }, []>(
            `SELECT COUNT(*) AS count FROM ${table}`
          )
          .get()?.count;
      } finally {
        database.close();
      }
    };

    at(100);
    await send(app, "tv", 100, 100);
    expect(rows("presence_legacy_reports")).toBe(1);

    // 10 s further than the place held, 10 s before it: a step the time does not match.
    at(110);
    await send(app, "phone", 110, 90);
    expect(rows("presence_legacy_reports")).toBe(1);
    expect(rows("listening_time")).toBe(0);

    // The same place, heard 10 s after it, is 10 s of listening.
    await send(app, "phone", 110, 110);
    expect(rows("presence_legacy_reports")).toBe(2);
    expect(rows("listening_time")).toBe(1);
  });
});

// The service before PAL-4361 did not know `savedAt`. This is how a service reads a field it does
// not know, so an app that sends the time works against it. It passes on that service too.
test("a place works with a field the service does not know", async () => {
  await withDevices(async (app) => {
    const response = await request(app, {
      headers: { authorization: `Bearer ${DEVICES.phone}` },
      method: "PUT",
      payload: { fromANewerApp: 1, seconds: 70 },
      url: "/sets/a/position",
    });

    const set = await savedSet(app, "a");

    expect(response.statusCode).toBe(200);
    expect(set.playbackPositionSeconds).toBe(70);
  });
});
