import { Database as Sqlite } from "bun:sqlite";
import { afterEach, beforeEach, expect, setSystemTime, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { Effect } from "effect";

import { MetadataError } from "./metadata-error.js";
import { Metadata } from "./metadata.js";
import type { EnrichedMetadata } from "./metadata.js";
import { TagProposer } from "./tag-proposer.js";
import { createTestApp as createApp } from "./test-app.js";
import { idIn, request, waitUntil } from "./test-http.js";
import type { SourceDetails } from "./ytdlp-metadata.js";

const START = Date.parse("2026-01-01T00:00:00.000Z");
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;

const DETAILS: SourceDetails = {
  chapters: [{ startSeconds: 0, title: "Opening" }],
  creator: "Harbour",
  creatorId: "harbour-id",
  creatorUrl: null,
  description: "A night by the sea.",
  durationSeconds: 3600,
  genre: "Music",
  releasedAt: null,
  tags: ["ambient"],
  thumbnailUrl: null,
  title: "Night mix",
};

const offline = Effect.fail(
  new MetadataError({
    message: "Audio node is unavailable.",
    reason: "reader-offline",
  })
);

const unreadable = Effect.fail(
  new MetadataError({
    message: "yt-dlp could not read the source.",
    reason: "provider-unavailable",
  })
);

const linkOf = (video: string) => `https://www.youtube.com/watch?v=${video}`;

let directory = "";
let now = START;

/** What a details read brings; a test changes it. */
let read: Effect.Effect<SourceDetails, MetadataError> = unreadable;

/** What the provider's fallback adds to a Set's metadata; a test changes it. */
let extras: Pick<EnrichedMetadata, "extras"> = {};

/** Each details read: the video, and the minutes since the start. */
let reads: (readonly [video: string, minute: number])[] = [];

/** The description each tag run read. */
let tagged: (string | null)[] = [];
let wake: number | null = null;

const moveTo = (at: number) => {
  now = at;
  setSystemTime(new Date(at));
};

beforeEach(async () => {
  directory = await mkdtemp(path.join(tmpdir(), "orbis-details-"));
  read = unreadable;
  extras = {};
  reads = [];
  tagged = [];
  wake = null;
  moveTo(START);
});

afterEach(async () => {
  setSystemTime();
  await rm(directory, { force: true, recursive: true });
});

const sql = (text: string, ...values: string[]) => {
  const db = new Sqlite(path.join(directory, "library.sqlite"));

  try {
    return db.query(text).all(...values);
  } finally {
    db.close();
  }
};

/** The service over a database that outlives it, so a test can stop it and start it again. */
const open = () =>
  createApp({
    databasePath: path.join(directory, "library.sqlite"),
    detailsAlarm: {
      cancel: () => {
        wake = null;

        return Promise.resolve();
      },
      set: (at) => {
        wake = at;

        return Promise.resolve();
      },
    },
    logging: { silent: true },
    metadata: Metadata.layerOf({
      details: ({ url }) =>
        Effect.suspend(() => {
          reads.push([url.slice(-11), (now - START) / MINUTE]);

          return read;
        }),
      enrich: ({ url }) =>
        Effect.succeed({
          ...extras,
          artworkLargeUrl: null,
          artworkUrl: null,
          creator: "Harbour",
          durationSeconds: 3600,
          releasedAt: null,
          title: `Mix ${url.slice(-11)}`,
        }),
    }),
    tagProposer: TagProposer.layerOf({
      propose: ({ set }) =>
        Effect.sync(() => {
          tagged.push(set.description);

          return {
            about: [],
            set: { id: set.id, title: set.title },
            tags: [{ facet: "vibe" as const, name: "Dreamy" }],
          };
        }),
    }),
  });

type App = ReturnType<typeof open>;

const save = async (app: App, video: string) => {
  const id = idIn(
    await request(app, {
      method: "POST",
      payload: { url: linkOf(video) },
      url: "/sets",
    })
  );

  await waitUntil(
    () =>
      sql(
        "SELECT 1 FROM sets WHERE id = ? AND details_state = 'failed' AND EXISTS (SELECT 1 FROM set_jobs WHERE set_id = sets.id AND settled_at IS NOT NULL)",
        id
      ).length === 1,
    { message: "The first details read or tag run did not end" }
  );

  return id;
};

/** Runs the alarm until it has started one read. A read that is still out makes it look again. */
const startRead = async (app: App) => {
  const before = reads.length;
  await waitUntil(
    async () => {
      await app.readDueDetails();

      return reads.length > before;
    },
    { message: "The service read no details" }
  );
};

/** Runs the alarm at the time it is set to. */
const runAlarm = async (app: App) => {
  const at = wake ?? now;
  moveTo(at);
  await startRead(app);
  await waitUntil(() => wake !== at, {
    message: "The next read was not planned",
  });
};

const stored = (id: string) =>
  sql(
    "SELECT description, details_state AS state, genre, source_tags AS tags, title FROM sets WHERE id = ?",
    id
  );

test("PAL-4642: an old failed Set gets its details, also when a restart stops the first read", async () => {
  const first = open();
  const id = await save(first, "oldfailedse");
  await request(first, {
    method: "PATCH",
    payload: { title: "My own title" },
    url: `/sets/${id}/title`,
  });
  await request(first, {
    method: "PATCH",
    payload: { tags: ["mine"] },
    url: `/sets/${id}/tags`,
  });
  const before = stored(id);
  expect(before).toMatchObject([{ description: null, state: "failed" }]);
  expect(tagged).toEqual([null]);

  // The service stops in the middle of the read it started by itself.
  read = Effect.never;
  moveTo(START + HOUR);
  await startRead(first);
  await first.dispose();
  wake = null;
  expect(stored(id)).toEqual(before);

  read = Effect.succeed(DETAILS);

  // A Group that its alarm wakes for a due Set must not move that alarm later: it would not run.
  moveTo(START + 2 * HOUR);
  const woken = open();
  await waitUntil(() => wake === now, {
    message: "A due Set was not planned for now at the start",
  });
  await woken.dispose();
  wake = null;
  moveTo(START + HOUR);
  const second = open();

  try {
    await waitUntil(() => wake === START + HOUR + 5 * MINUTE, {
      message: "The next read was not planned at the start",
    });
    await runAlarm(second);
    await waitUntil(() => tagged.length === 2, {
      message: "The tags did not run again",
    });

    expect(stored(id)).toMatchObject([
      {
        description: DETAILS.description,
        genre: "Music",
        state: "filled",
        tags: '["ambient"]',
        title: "Mix oldfailedse",
      },
    ]);

    const library = await request(second, { method: "GET", url: "/sets" });
    expect(library.json().sets).toMatchObject([
      { tags: ["mine"], title: "My own title" },
    ]);
    // One more tag run, which reads the new description, and nothing left to read.
    expect(tagged).toEqual([null, DETAILS.description]);
    expect(wake).toBeNull();
    moveTo(START + 30 * 24 * HOUR);
    await second.readDueDetails();
    expect(reads).toHaveLength(3);
  } finally {
    await second.dispose();
  }
});

test("PAL-4642: a Set that can never be read is tried six times, with growing waits", async () => {
  const app = open();

  try {
    await save(app, "neverreadab");

    const runEveryAlarm = async (): Promise<void> => {
      if (wake !== null) {
        await runAlarm(app);
        await runEveryAlarm();
      }
    };

    await runEveryAlarm();

    const minutes = reads.slice(1).map(([, minute]) => Math.round(minute));

    const waits = minutes
      .slice(1)
      .map((at, index) => at - (minutes[index] ?? 0));

    expect(waits).toEqual([5, 30, 120, 720, 2880]);
    expect(tagged).toHaveLength(1);

    moveTo(now + 365 * 24 * HOUR);
    await app.readDueDetails();
    expect(reads).toHaveLength(7);
  } finally {
    await app.dispose();
  }
});

test("PAL-4642: failed Sets are read one at a time, five minutes apart, the one played last first", async () => {
  let app = open();

  try {
    const ids: string[] = [];

    for (const video of ["neverplayed", "playedbefor", "playedlates"]) {
      // oxlint-disable-next-line no-await-in-loop -- the Sets are saved in this order.
      ids.push(await save(app, video));
    }

    const [, before = "", latest = ""] = ids;

    for (const [id, startedAt] of [
      [before, "2025-12-29"],
      [latest, "2025-12-31"],
    ] as const) {
      sql(
        "INSERT INTO listens (person_id, set_id, started_at) VALUES ('host', ?, ?)",
        id,
        startedAt
      );
    }

    read = Effect.succeed(DETAILS);
    reads = [];
    await startRead(app);
    await waitUntil(
      () =>
        sql("SELECT 1 FROM sets WHERE details_state = 'filled'").length === 1,
      { message: "The first read was not stored" }
    );
    // A restart keeps the gap, also when the alarm runs for another reason.
    await app.dispose();
    app = open();
    await app.readDueDetails();
    expect(sql("SELECT set_id FROM details_reads")).toEqual([
      { set_id: latest },
    ]);
    expect(wake).toBe(now + 5 * MINUTE);
    await runAlarm(app);
    await runAlarm(app);

    expect(reads).toEqual([
      ["playedlates", 0],
      ["playedbefor", 5],
      ["neverplayed", 10],
    ]);
    expect(wake).toBeNull();
  } finally {
    await app.dispose();
  }
});

test("PAL-4642: a read for a save goes first", async () => {
  const app = open();

  try {
    await save(app, "failedbefor");
    read = Effect.never;
    await request(app, {
      method: "POST",
      payload: { url: linkOf("savedjustno") },
      url: "/sets",
    });
    await waitUntil(() => reads.length === 2, {
      message: "The new Set's details were not read",
    });
    await app.readDueDetails();
    expect(sql("SELECT 1 FROM details_reads")).toEqual([]);
    // It looks again soon.
    expect(wake).toBe(now + 5000);
  } finally {
    await app.dispose();
  }
});

const triesOf = (id: string) =>
  sql("SELECT tries FROM details_reads WHERE set_id = ?", id);

test("PAL-4642: a read that found no reader uses up no try, and comes back after the gap", async () => {
  const app = open();

  try {
    const id = await save(app, "nodeoffline");
    read = offline;

    const failOffline = async (left: number): Promise<void> => {
      await runAlarm(app);
      await waitUntil(() => wake === now + 5 * MINUTE, {
        message: "The read did not come back after the gap",
      });
      expect(triesOf(id)).toEqual([{ tries: 0 }]);

      if (left > 1) {
        await failOffline(left - 1);
      }
    };

    // One more than the six tries a Set has.
    await failOffline(7);

    read = Effect.succeed(DETAILS);
    await runAlarm(app);
    await waitUntil(() => tagged.length === 2, {
      message: "The tags did not run again",
    });
    expect(tagged).toEqual([null, DETAILS.description]);
  } finally {
    await app.dispose();
  }
});

test("PAL-4642: details that a person's retry of the metadata brings count as read", async () => {
  const app = open();

  try {
    const id = await save(app, "retriedbyme");
    await runAlarm(app);
    expect(triesOf(id)).toEqual([{ tries: 1 }]);

    extras = { extras: DETAILS };
    await request(app, { method: "POST", url: `/sets/${id}/metadata` });
    await waitUntil(() => tagged.length === 2, {
      message: "The tags did not run again",
    });
    expect(tagged).toEqual([null, DETAILS.description]);
    expect(triesOf(id)).toEqual([{ tries: 0 }]);
    moveTo(now + HOUR);
    await app.readDueDetails();
    expect(reads).toHaveLength(2);
    expect(wake).toBeNull();
  } finally {
    await app.dispose();
  }
});

test("PAL-4642: a Set keeps its details when a later read of them fails", async () => {
  const app = open();

  try {
    read = Effect.succeed(DETAILS);

    const url = linkOf("readalready");

    const id = idIn(
      await request(app, { method: "POST", payload: { url }, url: "/sets" })
    );

    await waitUntil(() => tagged.length === 1, {
      message: "The tags did not run",
    });

    read = unreadable;
    await request(app, { method: "DELETE", url: `/sets/${id}` });
    await request(app, { method: "POST", payload: { url }, url: "/sets" });
    await waitUntil(() => reads.length === 2, {
      message: "The Set was not read when it was saved again",
    });
    await waitUntil(
      async () => {
        await app.readDueDetails();

        return wake === null;
      },
      { message: "The second read did not end" }
    );
    expect(stored(id)).toMatchObject([
      { description: DETAILS.description, state: "filled" },
    ]);
    expect(reads).toHaveLength(2);
  } finally {
    await app.dispose();
  }
});

test("PAL-4642: a start with nothing to read leaves the alarm that wakes the Group", async () => {
  await open().dispose();
  wake = now;
  const app = open();

  try {
    await request(app, { method: "GET", url: "/sets" });
    expect(wake).toBe(now);
    await app.readDueDetails();
    expect(wake).toBeNull();
  } finally {
    await app.dispose();
  }
});

test("PAL-4642: a Set nobody holds is not read again", async () => {
  const app = open();

  try {
    const id = await save(app, "letgoofthis");
    await request(app, { method: "DELETE", url: `/sets/${id}` });
    await app.readDueDetails();
    expect(reads).toHaveLength(1);
    expect(wake).toBeNull();
  } finally {
    await app.dispose();
  }
});
