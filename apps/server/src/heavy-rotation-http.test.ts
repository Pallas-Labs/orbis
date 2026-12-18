// Heavy Rotation through `createApp` over HTTP with a real database.
//
// Ways it could fail:
// - Saving a Playback Position credits no Listening Time, so the shelf never
//   fills from real playback.
// - A seek forward, a jump back, or the reset when a Set finishes counts as
//   listening.
// - A skip forward while playing, a skip while paused, or two devices playing
//   the same Set credits time nobody heard.
// - Listening Time from another Person, from a day outside the window, or for
//   a Set this Person removed reaches the shelf.
// - The shelf shows with fewer than three Sets, or in an order other than the
//   ranking rule's.
// - 3 months or the past year reads the 30-day window, or an unknown range is
//   read as one.
// - Playing the collection queues Sets in another order, or Sets outside it.
//
// The transcript prints the shelf after each step, so a change to these rules
// shows in its snapshot diff.
import { Database } from "bun:sqlite";
import { expect, setSystemTime, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import {
  LibraryResponseSchema,
  ListeningQueueSchema,
} from "@orbis/contracts/http-api";
import { Schema } from "effect";

import { createTestApp as createApp } from "./test-app.js";
import { request, runInOrder, transcript } from "./test-http.js";
import { putPosition, ready, seedSets } from "./test-library.js";
import type { App } from "./test-library.js";

const decodeShelf = Schema.decodeUnknownSync(LibraryResponseSchema);

const decodeQueue = Schema.decodeUnknownSync(
  Schema.Struct({ queue: ListeningQueueSchema })
);

const shelf = async (app: App, range?: string) => {
  const response = await request(app, {
    method: "GET",
    url:
      range === undefined
        ? "/heavy-rotation"
        : `/heavy-rotation?range=${range}`,
  });

  const { sets } = decodeShelf(response.json());

  return `${response.statusCode} ${sets.length === 0 ? "(hidden)" : sets.map((set) => set.id).join(" ")}`;
};

// The service credits a step only when it matches the time since the last save, so the test
// sets the clock and moves it on. Noon keeps every step on one UTC day.
const TODAY = "2026-11-10";
let clock = Date.parse(`${TODAY}T12:00:00Z`);

/** Moves the clock on, then saves a position. */
const putPositionAfter = async (
  app: App,
  setId: string,
  seconds: number,
  afterSeconds: number
) => {
  clock += afterSeconds * 1000;
  setSystemTime(new Date(clock));
  await putPosition(app, setId, seconds);
};

/** Plays a Set from `from` to `to` seconds, saving the position each minute. */
const listen = (app: App, setId: string, from: number, to: number) =>
  runInOrder(
    Array.from(
      { length: Math.floor((to - from) / 60) + 1 },
      (_, step) => from + step * 60
    ),
    async (seconds) => {
      await putPositionAfter(app, setId, seconds, 60);
    }
  );

const listeningTime = (databasePath: string) => {
  const database = new Database(databasePath, { readonly: true });

  try {
    return database
      .query<{ person_id: string; seconds: number; set_id: string }, []>(
        "SELECT person_id, set_id, seconds FROM listening_time ORDER BY set_id, person_id"
      )
      .all()
      .map((row) => `${row.person_id} ${row.set_id} ${row.seconds}`)
      .join(", ");
  } finally {
    database.close();
  }
};

test("transcript: listening fills the shelf, skims and seeks do not", async () => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-rotation-"));
  const databasePath = path.join(directory, "library.sqlite");

  try {
    await seedSets(
      databasePath,
      ready(["a", "b", "c", "d", "e", "f", "g", "h", "i"])
    );
    const seed = new Database(databasePath);

    try {
      // The seeds count days back from the test's clock, which the service reads.
      const insert = seed.query(
        "INSERT INTO listening_time (person_id, day, set_id, seconds) VALUES (?, date(?, ?), ?, ?)"
      );

      // An old binge outside the window, and another Person's listening today.
      insert.run("host", TODAY, "-30 days", "e", 36_000);
      insert.run("someone-else", TODAY, "+0 days", "f", 36_000);
      // Ten minutes of d three weeks ago, inside the window.
      insert.run("host", TODAY, "-21 days", "d", 600);
      // An hour of i seven months ago, inside the past year only.
      insert.run("host", TODAY, "-210 days", "i", 3600);
    } finally {
      seed.close();
    }

    setSystemTime(new Date(clock));
    const app = createApp({ databasePath });

    try {
      const t = transcript();
      t.step("read the shelf", await shelf(app));

      await listen(app, "a", 0, 300);
      t.step("listen to a for 5 minutes", await shelf(app));

      await listen(app, "b", 0, 60);
      await putPositionAfter(app, "b", 590, 5);
      t.step("skim b for a minute, then seek near its end", await shelf(app));

      await listen(app, "c", 0, 180);
      t.step("listen to c for 3 minutes", await shelf(app));

      await putPositionAfter(app, "a", 0, 5);
      await listen(app, "a", 0, 240);
      t.step("jump back in a and hear 4 more minutes", await shelf(app));

      await listen(app, "b", 60, 240);
      t.step("hear 3 more minutes of b", await shelf(app));

      const removed = await request(app, {
        method: "DELETE",
        url: "/sets/c",
      });

      t.step(`remove c (${removed.statusCode})`, await shelf(app));

      await listen(app, "g", 0, 60);
      await putPositionAfter(app, "g", 95, 5);
      await putPositionAfter(app, "g", 100, 5);
      t.step(
        "hear a minute of g, skip 30 s while playing, hear 5 s",
        await shelf(app)
      );

      await putPositionAfter(app, "h", 0, 5);
      await runInOrder([30, 60, 90, 120], async (seconds) => {
        await putPositionAfter(app, "h", seconds, 2);
      });
      await putPositionAfter(app, "h", 150, 600);
      t.step(
        "pause h, skip 30 s four times, wait 10 minutes, skip again",
        await shelf(app)
      );

      // Device A plays g at 100 s and device B at 130 s; each saves every 5 s, in turn.
      await runInOrder([130, 105, 135, 110, 140], async (seconds) => {
        await putPositionAfter(app, "g", seconds, 2.5);
      });
      t.step("two devices play g 30 s apart for 12.5 s", await shelf(app));

      t.step("read 3 months", await shelf(app, "quarter"));
      t.step("read the past year", await shelf(app, "year"));

      // A refused query has no JSON body, so this step reads the status alone.
      const unknown = await app.handler(
        new Request("http://127.0.0.1:4310/heavy-rotation?range=week", {
          headers: { "x-orbis-test-auth": "fixture" },
        }),
        "device"
      );

      t.step("read an unknown range", `${unknown.status}`);

      const played = await request(app, {
        method: "PUT",
        payload: { range: "year" },
        url: "/queue/heavy-rotation",
      });

      const { queue } = decodeQueue(played.json());
      t.step(
        "play the past year",
        `${played.statusCode} ${queue.entries.map((set) => set.id).join(" ")}, active ${queue.activeSetId}`
      );

      t.step("listening time", listeningTime(databasePath));

      expect(t.text()).toMatchInlineSnapshot(`
        "
        read the shelf  -> 200 (hidden)
        listen to a for 5 minutes  -> 200 (hidden)
        skim b for a minute, then seek near its end  -> 200 (hidden)
        listen to c for 3 minutes  -> 200 d a c
        jump back in a and hear 4 more minutes  -> 200 a d c
        hear 3 more minutes of b  -> 200 a d b c
        remove c (200)  -> 200 a d b
        hear a minute of g, skip 30 s while playing, hear 5 s  -> 200 a d b
        pause h, skip 30 s four times, wait 10 minutes, skip again  -> 200 a d b
        two devices play g 30 s apart for 12.5 s  -> 200 a d b
        read 3 months  -> 200 e d a b
        read the past year  -> 200 e i d a b
        read an unknown range  -> 400
        play the past year  -> 200 e i d a b, active e
        listening time  -> host a 540, host b 240, host c 180, host d 600, host e 36000, someone-else f 36000, host g 65, host i 3600
        "
      `);
    } finally {
      await app.dispose();
    }
  } finally {
    setSystemTime();
    await rm(directory, { force: true, recursive: true });
  }
});

// The clients' own save rhythms, as the service sees them. Ways crediting could fail:
// - The phone saves a whole second each 5 s plus the request's round trip, so its steps are
//   5 s and 6 s while 5.3 s pass between saves. A rule that rounds that time to 5 s and never
//   credits more drops a second from every 6 s step, and an hour reads as 56 minutes.
// - The browser saves each 15 s on the next quarter-second tick, so its steps are 15 s and
//   16 s while 15.25 s pass, and the same rule drops a second from every 16 s step.
// - A rule that counts a matching step whole, with no cap, credits 4 s for each second to a
//   client that saves each second with 4 s steps.
test("transcript: a client's save rhythm credits every second it played", async () => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-rotation-"));
  const databasePath = path.join(directory, "library.sqlite");

  try {
    await seedSets(databasePath, ready(["a", "b", "c"]));
    setSystemTime(new Date(clock));
    const app = createApp({ databasePath });

    try {
      const t = transcript();

      // Ten minutes on the phone: the first save is where counting starts.
      const phone = Array.from({ length: 113 }, (_, save) =>
        Math.floor((save + 1) * 5.3)
      );

      await runInOrder(phone, async (seconds) => {
        await putPositionAfter(app, "a", seconds, 5.3);
      });
      t.step(
        `phone plays a from ${phone[0]} s to ${phone.at(-1)} s, a save each 5.3 s`,
        listeningTime(databasePath)
      );
      // Ten minutes in the browser, which saves fractions and starts at 0 s.
      const browser = Array.from({ length: 40 }, (_, save) => save * 15.25);
      await runInOrder(browser, async (seconds) => {
        await putPositionAfter(app, "b", seconds, 15.25);
      });
      t.step(
        `browser plays b from ${browser[0]} s to ${browser.at(-1)} s, a save each 15.25 s`,
        listeningTime(databasePath)
      );
      // A client that steps 4 s for each second played, inside the slack of a matching step.
      const fast = Array.from({ length: 151 }, (_, save) => save * 4);
      await runInOrder(fast, async (seconds) => {
        await putPositionAfter(app, "c", seconds, 1);
      });
      t.step(
        `a client steps c from 0 s to ${fast.at(-1)} s, a save each 1 s`,
        listeningTime(databasePath)
      );
      expect(t.text()).toMatchInlineSnapshot(`
        "
        phone plays a from 5 s to 598 s, a save each 5.3 s  -> host a 593
        browser plays b from 0 s to 594.75 s, a save each 15.25 s  -> host a 593, host b 595
        a client steps c from 0 s to 600 s, a save each 1 s  -> host a 593, host b 595, host c 300
        "
      `);
    } finally {
      await app.dispose();
    }
  } finally {
    setSystemTime();
    await rm(directory, { force: true, recursive: true });
  }
});

// Listening Time began empty when its migration was applied, so the Listens recorded before it
// must reach Heavy Rotation. Ways the history migration could fail:
// - It credits nothing, and Heavy Rotation stays empty for a Person with weeks of Listens.
// - It credits a Listen past its finish, past the next Listen's start, past the moment
//   Listening Time began, or past the Set's length.
// - It credits a Listen after Listening Time began, which live playback already counted.
// - It replaces the Listening Time a Set already has on a day, instead of adding to it.
// - A Listen whose start is a guess credits time when it never finished.
// - One Person's Listens reach another Person's Listening Time.
const BEGAN = "2026-11-11T19:58:54.818Z";

const listeningDays = (databasePath: string) => {
  const database = new Database(databasePath, { readonly: true });

  try {
    return database
      .query<
        { day: string; person_id: string; seconds: number; set_id: string },
        []
      >(
        "SELECT person_id, day, set_id, seconds FROM listening_time ORDER BY person_id, set_id, day"
      )
      .all()
      .map((row) => `${row.person_id} ${row.set_id} ${row.day} ${row.seconds}`)
      .join(", ");
  } finally {
    database.close();
  }
};

test("transcript: Listens from before Listening Time fill Heavy Rotation", async () => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-rotation-"));
  const databasePath = path.join(directory, "library.sqlite");

  try {
    // Sets a to f last 600 to 605 seconds.
    await seedSets(databasePath, ready(["a", "b", "c", "d", "e", "f"]));
    const seed = new Database(databasePath);

    try {
      // The database as it stood before the history migration: Listening Time began at BEGAN.
      seed.run(
        "DELETE FROM __drizzle_migrations WHERE name = '20261111200000_listening_time_history'"
      );
      seed
        .query(
          "UPDATE __drizzle_migrations SET applied_at = ? WHERE name = '20261110000000_listening_time'"
        )
        .run(BEGAN);

      const recordListen = seed.query(
        "INSERT INTO listens (person_id, set_id, started_at, finished_at, start_known) VALUES (?, ?, ?, ?, ?)"
      );

      // a finishes after 8 minutes.
      recordListen.run(
        "host",
        "a",
        "2026-11-01T10:00:00.000Z",
        "2026-11-01T10:08:00.000Z",
        1
      );
      // b plays 4 minutes before c starts; c is left playing far past its length.
      recordListen.run("host", "b", "2026-11-02T10:00:00.000Z", null, 1);
      recordListen.run("host", "c", "2026-11-02T10:04:00.000Z", null, 1);
      // Listens from before Listens were recorded: d finished, e did not.
      recordListen.run(
        "host",
        "d",
        "2026-06-01T00:00:00.000Z",
        "2026-06-01T00:00:00.000Z",
        0
      );
      recordListen.run("host", "e", "2026-06-01T00:00:00.000Z", null, 0);
      // a plays until Listening Time begins, which then credits 300 s of it live.
      recordListen.run("host", "a", "2026-11-11T19:55:00.000Z", null, 1);
      // f starts after Listening Time began; live playback credits it 150 s.
      recordListen.run("host", "f", "2026-11-11T20:30:00.000Z", null, 1);
      // Another Person finishes b.
      recordListen.run(
        "someone-else",
        "b",
        "2026-11-02T10:00:00.000Z",
        "2026-11-02T10:30:00.000Z",
        1
      );

      const live = seed.query(
        "INSERT INTO listening_time (person_id, day, set_id, seconds) VALUES ('host', '2026-11-11', ?, ?)"
      );

      live.run("a", 300);
      live.run("f", 150);
    } finally {
      seed.close();
    }

    setSystemTime(new Date("2026-11-12T12:00:00Z"));
    const app = createApp({ databasePath });

    try {
      const t = transcript();
      t.step("read the shelf", await shelf(app));
      t.step("read the past year", await shelf(app, "year"));
      t.step("listening time", listeningDays(databasePath));
      expect(t.text()).toMatchInlineSnapshot(`
        "
        read the shelf  -> 200 a c b f
        read the past year  -> 200 a d c b f
        listening time  -> host a 2026-11-01 480, host a 2026-11-11 535, host b 2026-11-02 240, host c 2026-11-02 602, host d 2026-06-01 603, host f 2026-11-11 150, someone-else b 2026-11-02 601
        "
      `);
    } finally {
      await app.dispose();
    }
  } finally {
    setSystemTime();
    await rm(directory, { force: true, recursive: true });
  }
});

// A Person's time zone draws the day of their Listening Time (PAL-2131). Midnight UTC is 16:00
// in Los Angeles, so a UTC day split an afternoon's listening in two. Ways it could fail:
// - A save that names a time zone still credits the UTC day, so three minutes across midnight
//   UTC split into two days under the floor and count as nothing.
// - A save that names no time zone forgets the one this Person's client sent before.
// - A Person whose client never sent a time zone stops reading the UTC day.
// - An unknown time zone is stored, and every later save or read fails on it; or it refuses
//   the save, and the client loses its place.
// - Heavy Rotation still reads "today" as the UTC day, so a day ahead of UTC (Auckland) is a
//   day in the future and drops out, or a day behind UTC reads as a day old.
// - Saving a time zone moves the days stored before it.
const listenAt = async (
  app: App,
  setId: string,
  at: string,
  timeZone?: string
) => {
  clock = Date.parse(at);
  await runInOrder([0, 60, 120, 180], async (seconds) => {
    clock += 60_000;
    setSystemTime(new Date(clock));
    await request(app, {
      method: "PUT",
      payload: timeZone === undefined ? { seconds } : { seconds, timeZone },
      url: `/sets/${setId}/position`,
    });
  });
};

const timeZones = (databasePath: string) => {
  const database = new Database(databasePath, { readonly: true });

  try {
    return database
      .query<{ person_id: string; time_zone: string }, []>(
        "SELECT person_id, time_zone FROM person_time_zones ORDER BY person_id"
      )
      .all()
      .map((row) => `${row.person_id} ${row.time_zone}`)
      .join(", ");
  } finally {
    database.close();
  }
};

test("transcript: a Person's time zone draws the Listening Time day", async () => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-rotation-"));
  const databasePath = path.join(directory, "library.sqlite");

  try {
    await seedSets(databasePath, ready(["a", "b", "c", "d", "e"]));
    // Each Set plays three minutes from 23:58:30 UTC, 15:58:30 in Los Angeles.
    const beforeMidnight = "2026-11-10T23:57:30Z";
    setSystemTime(new Date(beforeMidnight));
    const app = createApp({ databasePath });

    try {
      const t = transcript();
      await listenAt(app, "c", beforeMidnight);
      t.step(
        "no time zone yet: play c across midnight UTC",
        listeningDays(databasePath)
      );

      await listenAt(app, "a", beforeMidnight, "America/Los_Angeles");
      t.step(
        "play a across midnight UTC in America/Los_Angeles",
        listeningDays(databasePath)
      );

      await listenAt(app, "b", beforeMidnight);
      t.step(
        "play b across midnight UTC, naming no time zone",
        listeningDays(databasePath)
      );

      const unknown = await request(app, {
        method: "PUT",
        payload: { seconds: 200, timeZone: "Mars/Olympus" },
        url: "/sets/b/position",
      });

      t.step(
        `save b in Mars/Olympus (${unknown.statusCode})`,
        timeZones(databasePath)
      );

      await listenAt(app, "d", beforeMidnight, "America/Los_Angeles");
      t.step(
        "play d across midnight UTC; read the shelf on 10 Nov in Los Angeles",
        await shelf(app)
      );

      await request(app, {
        method: "PUT",
        payload: { seconds: 0, timeZone: "Pacific/Auckland" },
        url: "/sets/e/position",
      });
      t.step(
        "save e in Pacific/Auckland; read the shelf on 11 Nov there",
        await shelf(app)
      );
      t.step("time zones", timeZones(databasePath));
      t.step("listening time", listeningDays(databasePath));

      expect(t.text()).toMatchInlineSnapshot(`
        "
        no time zone yet: play c across midnight UTC  -> host c 2026-11-10 60, host c 2026-11-11 120
        play a across midnight UTC in America/Los_Angeles  -> host a 2026-11-10 180, host c 2026-11-10 60, host c 2026-11-11 120
        play b across midnight UTC, naming no time zone  -> host a 2026-11-10 180, host b 2026-11-10 180, host c 2026-11-10 60, host c 2026-11-11 120
        save b in Mars/Olympus (200)  -> host America/Los_Angeles
        play d across midnight UTC; read the shelf on 10 Nov in Los Angeles  -> 200 a b d
        save e in Pacific/Auckland; read the shelf on 11 Nov there  -> 200 a b d c
        time zones  -> host Pacific/Auckland
        listening time  -> host a 2026-11-10 180, host b 2026-11-10 180, host c 2026-11-10 60, host c 2026-11-11 120, host d 2026-11-10 180
        "
      `);
    } finally {
      await app.dispose();
    }
  } finally {
    setSystemTime();
    await rm(directory, { force: true, recursive: true });
  }
});
