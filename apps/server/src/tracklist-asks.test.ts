import { Database as Sqlite } from "bun:sqlite";
import { expect, setSystemTime, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { Effect, Fiber, Layer, Predicate, Redacted, Schema } from "effect";
import { TestClock } from "effect/testing";
import type { WideEvent } from "evlog";

import { layer as databaseLayer } from "./db/database.js";
import { MetadataError } from "./metadata-error.js";
import { Metadata } from "./metadata.js";
import { createTestApp as createApp } from "./test-app.js";
import { pollUntil, request } from "./test-http.js";
import { claimTracklist, runClaimedTracklist } from "./tracklists.js";
import { Versos } from "./versos.js";
import type { TracklistPoll, TracklistRequest } from "./versos.js";
import type { SourceDetails } from "./ytdlp-metadata.js";

const YOUTUBE = "https://www.youtube.com/watch?v=abcdefghijk";
const SOUNDCLOUD = "https://soundcloud.com/example/a-mix";

const details = (description: string | null): SourceDetails => ({
  chapters: [],
  creator: "DJ Example",
  creatorId: null,
  creatorUrl: null,
  description,
  durationSeconds: 300,
  genre: null,
  releasedAt: null,
  tags: [],
  thumbnailUrl: null,
  title: "A mix",
});

const CUES = [
  {
    appleMusicId: null,
    artist: "First Artist",
    artworkUrl: null,
    position: 0,
    startSeconds: 0,
    title: "First song",
  },
];

/** The videos of the one playlist YouTube has here. */
const IMPORTED = ["importfirst", "importnext_", "importlast_"].map(
  (id) => `https://www.youtube.com/watch?v=${id}`
);

const START = Date.parse("2026-01-01T00:00:00.000Z");
const MINUTE = 60_000;
const DAY = 24 * 60 * MINUTE;

const READY: TracklistPoll = { cues: CUES, state: "ready" };

const unreadable = Effect.fail(
  new MetadataError({
    message: "yt-dlp could not read the source.",
    reason: "provider-unavailable",
  })
);

/** One database that outlives the service, so a test can stop the service and start it again. */
const makeGroup = async () => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-asks-"));
  const databasePath = path.join(directory, "library.sqlite");
  const events: WideEvent[] = [];
  const wakes: (number | null)[] = [];
  let now = START;

  const sql = (text: string, ...values: string[]) => {
    const db = new Sqlite(databasePath);

    try {
      return db.query(text).all(...values);
    } finally {
      db.close();
    }
  };

  return {
    databasePath,
    /** Moves the service's clock, which stands still from then on. */
    moveTo: (at: number) => {
      now = at;
      setSystemTime(new Date(at));
    },
    now: () => now,
    /** The log lines of each finished ask. */
    logs: () =>
      events
        .flatMap((event) => event.logs ?? [])
        .filter(
          (entry) =>
            Predicate.hasProperty(entry, "message") &&
            entry.message === "set Tracklist asked"
        ),
    /** Deletes the database and lets the clock run again. */
    remove: () => {
      setSystemTime();

      return rm(directory, { force: true, recursive: true });
    },
    sql,
    start: (
      versos: ReturnType<typeof Versos.layerOf>,
      read: Effect.Effect<SourceDetails, MetadataError> = Effect.succeed(
        details("00:00 First song")
      )
    ) =>
      createApp({
        databasePath,
        logging: {
          onEvent: (event) => {
            events.push(event);
          },
          silent: true,
        },
        metadata: Metadata.layerOf({
          details: () => read,
          enrich: () => Effect.die("title supplied by caller"),
          playlist: () =>
            Effect.succeed({ itemCount: IMPORTED.length, title: "Late mixes" }),
          playlistPage: () =>
            Effect.succeed({
              entries: IMPORTED.length,
              nextPageToken: undefined,
              tracks: IMPORTED.map((url) => ({
                metadata: {
                  artworkLargeUrl: null,
                  artworkUrl: null,
                  creator: "DJ Example",
                  durationSeconds: 300,
                  releasedAt: null,
                  title: "An imported mix",
                },
                url,
              })),
              unavailable: 0,
            }),
        }),
        tracklistAlarm: {
          cancel: () => {
            wakes.push(null);

            return Promise.resolve();
          },
          set: (at) => {
            wakes.push(at);

            return Promise.resolve();
          },
        },
        versos,
      }),
    /** Each time the service set its alarm to; null for a cancelled one. */
    wakes,
  };
};

type App = ReturnType<Awaited<ReturnType<typeof makeGroup>>["start"]>;

const save = async (app: App, url = YOUTUBE) => {
  const saved = await request(app, {
    method: "POST",
    payload: { title: "My mix", url },
    url: "/sets",
  });

  return String(saved.json().id);
};

const tryAgain = (app: App, id: string) =>
  request(app, { method: "POST", url: `/sets/${id}/tracklist/retry` });

/** What the Library lists for a Set. Unlike a read of its Tracklist, this starts nothing. */
const listed = async (app: App, id: string) => {
  const library = await request(app, { method: "GET", url: "/sets" });

  return library
    .json()
    .sets.find((set: { readonly id: string }) => set.id === id).tracklistState;
};

const until = (check: () => boolean | Promise<boolean>) =>
  pollUntil(async () => ((await check()) ? true : null), {
    message: "Expected background work to finish.",
  });

const answering = (
  asked: TracklistRequest[],
  poll: (requestId: string) => TracklistPoll
) =>
  Versos.layerOf({
    poll: (requestId) => Effect.sync(() => poll(requestId)),
    request: (input) =>
      Effect.sync(() => ({ requestId: `job-${asked.push(input)}` })),
  });

test.each([
  ["whose YouTube details cannot be read", YOUTUBE, unreadable, null],
  [
    "with an empty YouTube description",
    YOUTUBE,
    Effect.succeed(details("")),
    "",
  ],
  [
    "with no SoundCloud description",
    SOUNDCLOUD,
    Effect.succeed(details(null)),
    null,
  ],
] as const)(
  "PAL-4552: a Set %s still asks Versos",
  async (_name, url, read, description) => {
    const group = await makeGroup();
    const asked: TracklistRequest[] = [];

    const app = group.start(
      answering(asked, () => READY),
      read
    );

    try {
      const id = await save(app, url);
      await until(async () => (await listed(app, id)) === "ready");
      expect(asked).toEqual([
        {
          description,
          source: url === YOUTUBE ? "youtube" : "soundcloud",
          url,
        },
      ]);
      // The ask is over, so the service takes back the alarm it set in case it died.
      await until(() => group.wakes.at(-1) === null);
    } finally {
      await app.dispose();
      await group.remove();
    }
  }
);

test("PAL-4552: a pending Set whose details failed long ago asks Versos when somebody opens it", async () => {
  const group = await makeGroup();
  const first = group.start(Versos.unconfigured(), unreadable);
  const id = await save(first);
  await until(
    () =>
      group.sql("SELECT 1 FROM sets WHERE details_state = 'failed'").length ===
      1
  );
  await first.dispose();
  group.sql("UPDATE sets SET tracklist_state = 'pending'");
  const asked: TracklistRequest[] = [];
  const app = group.start(answering(asked, () => READY));

  try {
    expect(await listed(app, id)).toBe("pending");
    await request(app, { method: "GET", url: `/sets/${id}/tracklist` });
    await until(async () => (await listed(app, id)) === "ready");
    expect(asked).toHaveLength(1);
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test("PAL-4552: Try again makes Versos scan again, also when the source cannot be read", async () => {
  const group = await makeGroup();
  const asked: TracklistRequest[] = [];

  const app = group.start(
    // Versos repeats the answer it stored unless the request asks for a new scan.
    answering(asked, (requestId) => {
      const forced = asked[Number(requestId.slice(4)) - 1]?.force;

      return forced === true ? READY : { state: "none" };
    }),
    unreadable
  );

  try {
    const id = await save(app);
    await until(async () => (await listed(app, id)) === "none");
    await tryAgain(app, id);
    await until(async () => (await listed(app, id)) === "ready");
    expect(asked.map(({ force }) => force)).toEqual([undefined, true]);
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test("PAL-4552: Try again on a server without Versos keeps the Cues a Set has", async () => {
  const group = await makeGroup();
  const first = group.start(answering([], () => READY));
  const id = await save(first);
  await until(async () => (await listed(first, id)) === "ready");
  await first.dispose();
  const app = group.start(Versos.unconfigured());

  try {
    await tryAgain(app, id);
    await until(async () => (await listed(app, id)) === "ready");

    const kept = await request(app, {
      method: "GET",
      url: `/sets/${id}/tracklist`,
    });

    expect(kept.json()).toEqual({ cues: CUES, state: "ready" });
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test("PAL-4677: on a server without Versos every search for a Tracklist ends", async () => {
  const group = await makeGroup();
  const app = group.start(Versos.unconfigured());

  /** Where the search ends. One that never ends stops the test. */
  const ended = (id: string) =>
    pollUntil(async () => {
      const state = await listed(app, id);

      return state === "pending" ? null : state;
    });

  try {
    const id = await save(app);
    expect(await ended(id)).toBe("failed");

    for (const state of ["none", "failed", "pending"]) {
      group.sql("UPDATE sets SET tracklist_state = ?", state);
      // oxlint-disable-next-line no-await-in-loop -- Each search starts from the state set before it.
      await tryAgain(app, id);
      // oxlint-disable-next-line no-await-in-loop -- The search must end before the next one starts.
      expect(await ended(id)).toBe("failed");
    }

    // A Set that an earlier version left pending ends when somebody opens it.
    group.sql("UPDATE sets SET tracklist_state = 'pending'");
    await request(app, { method: "GET", url: `/sets/${id}/tracklist` });
    expect(await ended(id)).toBe("failed");
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test("PAL-4677: a Set saved without Versos is asked about once the server has it", async () => {
  const group = await makeGroup();
  group.moveTo(START);
  const first = group.start(Versos.unconfigured());
  const id = await save(first);
  await until(async () => (await listed(first, id)) === "failed");
  await first.dispose();
  const { asks, versos } = recording(group, () => READY);
  const app = group.start(versos);

  try {
    await app.initialize();
    await runAlarms(group, app);
    expect(await listed(app, id)).toBe("ready");
    // Its turn comes five minutes after the search that could not ask.
    expect(minutesOf(asks)).toEqual([5]);
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test("PAL-4552: a failed Versos run leaves the Set failed and logs Versos's reason", async () => {
  const group = await makeGroup();

  const app = group.start(
    Versos.layer({
      fetch: (_url, init) =>
        Promise.resolve(
          init.method === "POST"
            ? Response.json({ requestId: "job-1" })
            : Response.json({
                reason: "youtube:quota_exceeded",
                state: "failed",
              })
        ),
      key: Redacted.make("private-key"),
      url: "https://versos.example.test",
    })
  );

  try {
    const id = await save(app);
    await until(async () => (await listed(app, id)) === "failed");
    await until(() => group.logs().length > 0);
    expect(group.logs()).toEqual([
      expect.objectContaining({
        level: "warn",
        message: "set Tracklist asked",
        reason: "youtube:quota_exceeded",
        set: id,
        state: "failed",
        tookMs: expect.any(Number),
      }),
    ]);
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test("PAL-4552: a look that Versos refuses for its limit of requests a minute does not end the ask", async () => {
  const group = await makeGroup();
  let looks = 0;

  const app = group.start(
    Versos.layer({
      fetch: (_url, init) => {
        if (init.method === "POST") {
          return Promise.resolve(Response.json({ requestId: "job-1" }));
        }

        looks += 1;

        return Promise.resolve(
          looks === 1
            ? Response.json({ error: "Too many requests" }, { status: 429 })
            : Response.json(READY)
        );
      },
      key: Redacted.make("private-key"),
      url: "https://versos.example.test",
    })
  );

  try {
    const id = await save(app);
    await until(async () => (await listed(app, id)) === "ready");
    expect(looks).toBe(2);
  } finally {
    await app.dispose();
    await group.remove();
  }
});

/** Runs one claimed Set against `versos` on a clock the test moves, and says how it ended. */
const runFor = (
  databasePath: string,
  id: string,
  versos: ReturnType<typeof Versos.layerOf>,
  time: "1 minute"
) =>
  Effect.runPromise(
    Effect.gen(function* runOnTestClock() {
      yield* TestClock.setTime(Date.parse("2026-01-01T00:00:00.000Z"));
      const claim = yield* claimTracklist(id, "person");

      if (!claim) {
        return yield* Effect.die("the Set could not be claimed");
      }

      const run = yield* Effect.forkChild(runClaimedTracklist(claim));
      yield* TestClock.adjust(time);

      return yield* Fiber.join(run);
    }).pipe(
      Effect.provide(
        Layer.mergeAll(
          databaseLayer({
            databasePath,
            migrationsFolder: path.resolve(import.meta.dir, "../drizzle"),
          }),
          versos,
          TestClock.layer()
        )
      )
    )
  );

test("PAL-4552: an answer Versos gives after a restart is stored, and nothing is asked twice", async () => {
  const group = await makeGroup();
  const asked: TracklistRequest[] = [];
  let answer: TracklistPoll = { state: "pending" };
  let looks = 0;

  const versos = answering(asked, () => {
    looks += 1;

    return answer;
  });

  const first = group.start(Versos.unconfigured());
  const id = await save(first);
  await first.dispose();

  // Versos still works after the 20 s a run waits, so the run ends and the request stays open.
  const outcome = await runFor(group.databasePath, id, versos, "1 minute");
  expect(outcome).toBe("pending");
  expect(asked).toHaveLength(1);
  // The run ended 20 s after the test clock's start, so its next look is due.
  group.moveTo(START + MINUTE);
  group.wakes.length = 0;
  const app = group.start(versos);

  try {
    await app.initialize();
    // The restarted service states when it looks next, or the open request would wait for a reader.
    expect(group.wakes).toEqual([expect.any(Number)]);
    await app.readDueTracklists();
    // Versos is not done, so the next look is half a minute away, and nobody else asks before it.
    await until(
      () =>
        group.sql(
          "SELECT 1 FROM tracklist_asks WHERE due_at > ?",
          "2026-01-01T00:01:00.000Z"
        ).length === 1
    );
    await until(
      () =>
        group.sql("SELECT 1 FROM sets WHERE tracklist_run_id IS NULL")
          .length === 1
    );
    looks = 0;

    const opened = await request(app, {
      method: "GET",
      url: `/sets/${id}/tracklist`,
    });

    expect(opened.json()).toEqual({ cues: [], state: "pending" });
    // This request's round trip outlasts the start of any look the read before it forked.
    await listed(app, id);
    expect(looks).toBe(0);

    answer = READY;
    group.moveTo(START + 1.5 * MINUTE);
    await app.readDueTracklists();
    await until(async () => (await listed(app, id)) === "ready");
    expect(asked).toHaveLength(1);
    // Nothing is open any more, so the last word to the alarm is to stay off.
    await until(() => group.wakes.at(-1) === null);
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test("PAL-4552: a request Versos never answers ends as failed after its deadline", async () => {
  const group = await makeGroup();
  const asked: TracklistRequest[] = [];
  const versos = answering(asked, () => ({ state: "pending" }));
  const first = group.start(Versos.unconfigured());
  const id = await save(first);
  await first.dispose();
  await runFor(group.databasePath, id, versos, "1 minute");
  const app = group.start(versos);

  try {
    // The request carries the test clock's 2026-01-01, which is long past its deadline.
    await app.readDueTracklists();
    await until(async () => (await listed(app, id)) === "failed");
    await until(() => group.logs().length > 0);
    expect(group.logs()).toEqual([
      expect.objectContaining({ reason: "timed-out", state: "failed" }),
    ]);
  } finally {
    await app.dispose();
    await group.remove();
  }
});

type Group = Awaited<ReturnType<typeof makeGroup>>;

/** Waits until no run holds a Set, then lets the service state its next wake. */
const settle = async (group: Group, app: App) => {
  await until(
    () =>
      group.sql("SELECT 1 FROM sets WHERE tracklist_run_id IS NOT NULL")
        .length === 0
  );
  // Nothing is due twice at one time, so this call only plans.
  await app.readDueTracklists();
};

/** Runs the service as its alarm would, until it plans nothing more or woke `most` times. */
const runAlarms = async (group: Group, app: App, most = 20): Promise<void> => {
  await settle(group, app);
  const at = group.wakes.at(-1) ?? null;

  if (at !== null && most > 0) {
    group.moveTo(at);
    await app.readDueTracklists();
    await runAlarms(group, app, most - 1);
  }
};

/** Versos with one answer for every request, and what each request found. */
const recording = (group: Group, answer: () => TracklistPoll) => {
  const asks: {
    readonly at: number;
    readonly force: boolean;
    /** What the Set showed while Orbis asked. */
    readonly shown: unknown;
    readonly url: string;
  }[] = [];

  return {
    asks,
    versos: Versos.layerOf({
      poll: () => Effect.sync(answer),
      request: ({ force = false, url }) =>
        Effect.sync(() => {
          asks.push({
            at: group.now() - START,
            force,
            shown: group.sql(
              "SELECT tracklist_state AS state FROM sets WHERE url = ?",
              url
            ),
            url,
          });

          return { requestId: `job-${asks.length}` };
        }),
    }),
  };
};

const decodeRow = Schema.decodeUnknownSync(
  Schema.Struct({ id: Schema.String })
);

const minutesOf = (asks: readonly { readonly at: number }[]) =>
  asks.map(({ at }) => at / MINUTE);

const daysOf = (asks: readonly { readonly at: number }[]) =>
  asks.map(({ at }) => at / DAY);

test("PAL-4575: a failed ask repeats by itself with growing gaps, across a restart, and then stops", async () => {
  const group = await makeGroup();
  group.moveTo(START);

  const { asks, versos } = recording(group, () => ({
    reason: "youtube:quota_exceeded",
    state: "failed",
  }));

  const first = group.start(versos);
  const id = await save(first);
  await until(() => asks.length === 1);
  await runAlarms(group, first, 1);
  await settle(group, first);
  await first.dispose();
  group.wakes.length = 0;
  const app = group.start(versos);

  try {
    await app.initialize();
    // The restart keeps the planned time and asks nothing before it.
    expect(group.wakes).toEqual([START + 35 * MINUTE]);
    await app.readDueTracklists();
    expect(asks).toHaveLength(2);
    await runAlarms(group, app);
    expect(minutesOf(asks)).toEqual([0, 5, 35, 155, 875, 3755]);
    expect(await listed(app, id)).toBe("failed");
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test.each([429, 503])(
  "PAL-4575: a request that Versos answers with one %d is sent again by itself",
  async (status) => {
    const group = await makeGroup();
    group.moveTo(START);
    let requests = 0;

    const app = group.start(
      Versos.layer({
        fetch: (_url, init) => {
          if (init.method !== "POST") {
            return Promise.resolve(Response.json(READY));
          }

          requests += 1;

          return Promise.resolve(
            requests === 1
              ? Response.json({ error: "Not now" }, { status })
              : Response.json({ requestId: "job-2" })
          );
        },
        key: Redacted.make("private-key"),
        url: "https://versos.example.test",
      })
    );

    try {
      const id = await save(app);
      await until(async () => (await listed(app, id)) === "failed");
      expect(group.sql("SELECT due_at FROM tracklist_asks")).toEqual([
        { due_at: new Date(START + 5 * MINUTE).toISOString() },
      ]);
      await runAlarms(group, app, 1);
      await until(async () => (await listed(app, id)) === "ready");
      expect(requests).toBe(2);
    } finally {
      await app.dispose();
      await group.remove();
    }
  }
);

test("PAL-4575: a success after a failure starts the gaps anew", async () => {
  const group = await makeGroup();
  group.moveTo(START);
  let answer: TracklistPoll = { reason: "run_failed", state: "failed" };
  const { asks, versos } = recording(group, () => answer);
  const app = group.start(versos);

  try {
    const id = await save(app);
    await until(() => asks.length === 1);
    await runAlarms(group, app, 1);
    await settle(group, app);
    expect(group.wakes.at(-1)).toBe(group.now() + 30 * MINUTE);
    answer = { state: "none" };
    await tryAgain(app, id);
    await settle(group, app);
    answer = { reason: "run_failed", state: "failed" };
    await tryAgain(app, id);
    await settle(group, app);
    expect(group.wakes.at(-1)).toBe(group.now() + 5 * MINUTE);
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test.each([
  ["5 days ago", -5, [0, 2, 9, 25, 55]],
  ["two years ago", -730, [0, 30]],
] as const)(
  "PAL-4575: a Set released %s without a Tracklist is asked about again, then left alone",
  async (_name, released, days) => {
    const group = await makeGroup();
    group.moveTo(START);
    const { asks, versos } = recording(group, () => ({ state: "none" }));

    const app = group.start(
      versos,
      Effect.succeed({
        ...details(""),
        releasedAt: new Date(START + released * DAY).toISOString(),
      })
    );

    try {
      const id = await save(app);
      await until(() => asks.length === 1);
      await runAlarms(group, app);
      expect(daysOf(asks)).toEqual([...days]);
      // A later ask scans again, and the Set does not say that it is being looked for.
      expect(asks.slice(1)).toEqual(
        asks
          .slice(1)
          .map((ask) => ({ ...ask, force: true, shown: [{ state: "none" }] }))
      );
      expect(await listed(app, id)).toBe("none");
    } finally {
      await app.dispose();
      await group.remove();
    }
  }
);

const youtube = (name: string) => `https://www.youtube.com/watch?v=${name}`;

/** Sets saved before Orbis kept its asks. None was asked about. */
const saveOld = async (group: Group, names: readonly string[]) => {
  const app = group.start(Versos.unconfigured());
  const ids = new Map<string, string>();

  for (const [index, name] of names.entries()) {
    group.moveTo(START - (names.length - index) * DAY);
    // oxlint-disable-next-line no-await-in-loop -- Each Set is saved a day after the one before it.
    ids.set(name, await save(app, youtube(name)));
  }

  await settle(group, app);
  await app.dispose();
  group.sql("DELETE FROM tracklist_asks");
  group.sql("UPDATE sets SET tracklist_state = 'failed'");

  return (name: string) => ids.get(name) ?? "";
};

test("PAL-4575: Sets that were never asked about take turns, five minutes apart, across a restart", async () => {
  const group = await makeGroup();

  const idOf = await saveOld(group, [
    "playedbefor",
    "playedlates",
    "savedfirst_",
    "savedbefore",
    "savedlatest",
    "hostspasted",
    "hasitscues_",
  ]);

  for (const [name, day] of [
    ["playedbefor", "2025-12-29"],
    ["playedlates", "2025-12-31"],
  ] as const) {
    group.sql(
      "INSERT INTO listens (person_id, set_id, started_at) VALUES ('host', ?, ?)",
      idOf(name),
      `${day}T00:00:00.000Z`
    );
  }

  group.sql(
    "UPDATE sets SET tracklist_state = 'none' WHERE id = ?",
    idOf("savedbefore")
  );
  group.sql(
    "UPDATE sets SET tracklist_source = 'pasted' WHERE id = ?",
    idOf("hostspasted")
  );
  group.sql(
    "UPDATE sets SET tracklist_state = 'ready' WHERE id = ?",
    idOf("hasitscues_")
  );
  group.moveTo(START);
  const { asks, versos } = recording(group, () => READY);
  const first = group.start(versos);
  await first.initialize();
  await runAlarms(group, first, 1);
  await settle(group, first);
  // A Set that waits for its turn does not say that it is being looked for.
  expect(await listed(first, idOf("savedlatest"))).toBe("failed");
  await first.dispose();
  group.wakes.length = 0;
  const app = group.start(versos);

  try {
    await app.initialize();
    expect(group.wakes).toHaveLength(1);
    await app.readDueTracklists();
    expect(asks).toHaveLength(2);
    // Somebody who asks waits for no turn.
    await tryAgain(app, idOf("savedbefore"));
    await settle(group, app);
    expect(asks).toHaveLength(3);
    await runAlarms(group, app);
    expect(asks.map(({ url }) => url)).toEqual(
      [
        "playedlates",
        "playedbefor",
        "savedbefore",
        "savedlatest",
        "savedfirst_",
      ].map(youtube)
    );
    // The third is the person's own ask; the next turn is five minutes after it.
    expect(minutesOf(asks)).toEqual([0, 5, 5, 10, 15]);
    expect(asks.every(({ force }) => force)).toBe(true);
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test("PAL-4575: an old Set whose details and Tracklist both failed gets its turn", async () => {
  const group = await makeGroup();
  const first = group.start(Versos.unconfigured(), unreadable);
  const id = await save(first);
  await until(
    () =>
      group.sql("SELECT 1 FROM sets WHERE details_state = 'failed'").length ===
      1
  );
  await settle(group, first);
  await first.dispose();
  group.sql("DELETE FROM tracklist_asks");
  group.sql("UPDATE sets SET tracklist_state = 'failed'");
  group.moveTo(START);
  group.wakes.length = 0;
  const { asks, versos } = recording(group, () => READY);
  const app = group.start(versos, unreadable);

  try {
    await app.initialize();
    // Nobody opens the Set: the service plans its turn when it starts.
    expect(group.wakes).toEqual([expect.any(Number)]);
    await runAlarms(group, app);
    expect(asks.map(({ url }) => url)).toEqual([YOUTUBE]);
    expect(await listed(app, id)).toBe("ready");
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test("PAL-4575: a Set whose details were never read gets them before its turn's ask", async () => {
  const group = await makeGroup();
  await saveOld(group, ["neverread__"]);
  group.sql(
    "UPDATE sets SET details_state = 'pending', tracklist_state = 'pending', description = NULL"
  );
  group.moveTo(START);
  const asked: TracklistRequest[] = [];
  const app = group.start(answering(asked, () => READY));

  try {
    await app.readDueTracklists();
    await until(() => asked.length === 1);
    expect(asked[0]?.description).toBe("00:00 First song");
    await settle(group, app);
    expect(group.wakes.at(-1)).toBeNull();
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test("PAL-4575: a restart while Versos works keeps the request and asks nothing again", async () => {
  const group = await makeGroup();
  group.moveTo(START);
  let answer: TracklistPoll = { state: "pending" };
  const { asks, versos } = recording(group, () => answer);
  const first = group.start(versos);
  const id = await save(first);
  await until(
    () =>
      group.sql("SELECT 1 FROM tracklist_asks WHERE request_id IS NOT NULL")
        .length === 1
  );
  await first.dispose();
  answer = READY;
  const app = group.start(versos);

  try {
    await app.initialize();
    await runAlarms(group, app);
    expect(await listed(app, id)).toBe("ready");
    expect(asks).toHaveLength(1);
  } finally {
    await app.dispose();
    await group.remove();
  }
});

test("PAL-4575: the Sets of a playlist import wait for their turn, and opening one asks at once", async () => {
  const group = await makeGroup();
  group.moveTo(START);
  const { asks, versos } = recording(group, () => READY);
  const app = group.start(versos);

  try {
    const own = await save(app);
    await until(async () => (await listed(app, own)) === "ready");

    await request(app, {
      method: "POST",
      payload: { url: "https://www.youtube.com/playlist?list=PLmixes" },
      url: "/playlists/import",
    });
    await until(
      () =>
        group.sql("SELECT 1 FROM sets WHERE details_state = 'filled'")
          .length ===
        IMPORTED.length + 1
    );
    // The import states when the first of them has its turn, or nothing would wake the service.
    await until(() => group.wakes.at(-1) === START + 5 * MINUTE);
    // Only the Set somebody saved by itself was asked about at once.
    expect(asks.map(({ url }) => url)).toEqual([YOUTUBE]);

    const [opened] = group.sql(
      "SELECT id FROM sets WHERE url = ?",
      youtube("importfirst")
    );

    const { id } = decodeRow(opened);
    await request(app, { method: "GET", url: `/sets/${id}/tracklist` });
    await until(async () => (await listed(app, id)) === "ready");
    expect(asks.map(({ url }) => url)).toEqual([
      YOUTUBE,
      youtube("importfirst"),
    ]);
    await runAlarms(group, app);
    expect(asks).toHaveLength(4);
    expect(minutesOf(asks)).toEqual([0, 0, 5, 10]);
  } finally {
    await app.dispose();
    await group.remove();
  }
});
