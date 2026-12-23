import { Database as Sqlite } from "bun:sqlite";
import { expect, setSystemTime, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { Effect, Fiber, Layer, Predicate, Redacted } from "effect";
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
    /** The log lines of each finished ask. */
    logs: () =>
      events
        .flatMap((event) => event.logs ?? [])
        .filter(
          (entry) =>
            Predicate.hasProperty(entry, "message") &&
            entry.message === "set Tracklist asked"
        ),
    remove: () => rm(directory, { force: true, recursive: true }),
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
  setSystemTime(new Date("2026-01-01T00:01:00.000Z"));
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
    setSystemTime(new Date("2026-01-01T00:01:30.000Z"));
    await app.readDueTracklists();
    await until(async () => (await listed(app, id)) === "ready");
    expect(asked).toHaveLength(1);
    // Nothing is open any more, so the last word to the alarm is to stay off.
    await until(() => group.wakes.at(-1) === null);
  } finally {
    setSystemTime();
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
