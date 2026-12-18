// Property tests for the Listening Queue through `createApp` over HTTP with a real database.
// Each run empties the queue in the database, then sends a random sequence of queue actions and
// checks the queue after every answer. A fixed seed makes a failure print the same
// shrunk sequence on every machine.
//
// Ways it could fail:
// - Playing a Set keeps the Sets before it, or the Set it replaces, so the queue grows with every
//   Set started and left unfinished (PAL-2128).
// - Playing a Set drops a Set that was still ahead of the one playing.
// - An action leaves a Set in the queue twice, or an active Set that is not in the queue.
// - A refused Set without Retained Audio changes the queue.
// - Playing a Playlist shuffled keeps Sets from the queue before it, drops a playable member, or
//   starts something other than its first entry (PAL-1792).
import { Database as Sqlite } from "bun:sqlite";
import { expect, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import * as fc from "fast-check";

import { createTestApp as createApp } from "./test-app.js";
import { request, runInOrder } from "./test-http.js";
import { queueIn, queueOf, ready, seedSets } from "./test-library.js";
import type { App, Queue } from "./test-library.js";

const runs = { numRuns: 40, seed: 3325 } as const;

const PLAYABLE = ["a", "b", "c", "d", "e", "f"] as const;

/** A Set with no Retained Audio, which the queue refuses. */
const SILENT = "n";
const SEEDS = [...ready(PLAYABLE), { downloadState: "none", id: SILENT }];

type Action =
  | { readonly kind: "play" | "next" | "end" | "complete"; readonly id: string }
  | { readonly kind: "playlist"; readonly ids: readonly string[] };

const anySet = fc.constantFrom(...PLAYABLE, SILENT);

const action: fc.Arbitrary<Action> = fc.oneof(
  fc.record({
    id: anySet,
    kind: fc.constantFrom("play", "next", "end", "complete"),
  }),
  fc.record({
    ids: fc.uniqueArray(anySet, { maxLength: 7 }),
    kind: fc.constant("playlist"),
  })
);

const idsOf = (queue: Queue) => queue.entries.map((entry): string => entry.id);

const createPlaylist = async (app: App, name: string) => {
  const created = await request(app, {
    method: "POST",
    payload: { name },
    url: "/playlists",
  });

  expect(created.statusCode).toBe(201);

  return String(created.json().id);
};

const setMembers = async (
  app: App,
  playlistId: string,
  ids: readonly string[]
) => {
  const members = await request(app, {
    method: "PUT",
    payload: { setIds: ids },
    url: `/playlists/${playlistId}/sets`,
  });

  expect(members.statusCode).toBe(200);
};

/** Sends one action. A Playlist action first makes `playlistId` hold its members. */
const send = async (app: App, playlistId: string, step: Action) => {
  switch (step.kind) {
    case "play": {
      return await request(app, {
        method: "PUT",
        payload: { setId: step.id },
        url: "/queue/active",
      });
    }

    case "next":
    case "end": {
      return await request(app, {
        method: "POST",
        payload: { placement: step.kind, setId: step.id },
        url: "/queue/entries",
      });
    }

    case "complete": {
      return await request(app, {
        method: "POST",
        payload: { setId: step.id },
        url: "/queue/completion",
      });
    }

    case "playlist": {
      await setMembers(app, playlistId, step.ids);

      return await request(app, {
        method: "PUT",
        payload: { order: "shuffled", playlistId },
        url: "/queue/playlist",
      });
    }

    default: {
      return step satisfies never;
    }
  }
};

/** Whether `later` holds every id of `earlier`, in the same order. */
const keepsInOrder = (later: readonly string[], earlier: readonly string[]) =>
  earlier.every(
    (id, index) =>
      index === 0 || later.indexOf(id) > later.indexOf(earlier[index - 1] ?? "")
  ) && earlier.every((id) => later.includes(id));

/** The ids that were still ahead of what played now, and of `id`. */
const aheadOf = (ids: readonly string[], active: string | null, id: string) =>
  ids.slice(
    Math.max(ids.indexOf(id), active === null ? -1 : ids.indexOf(active)) + 1
  );

/** The rules every queue answer keeps, whatever the action. */
const checkQueueRules = (queue: Queue) => {
  const ids = idsOf(queue);
  expect(new Set(ids).size).toBe(ids.length);
  expect(queue.activeSetId === null || ids.includes(queue.activeSetId)).toBe(
    true
  );
};

const checkStep = (
  step: Action,
  answer: Awaited<ReturnType<typeof send>>,
  before: Queue,
  after: Queue
) => {
  const was = idsOf(before);
  const now = idsOf(after);

  // Only playing or queueing a Set names a Set the queue must refuse.
  const refused =
    step.kind !== "playlist" && step.kind !== "complete" && step.id === SILENT;

  expect(answer.statusCode >= 400).toBe(refused);
  // A refusal changes nothing, and its answer holds no queue.
  expect(refused ? before : after).toEqual(after);

  if (refused) {
    return;
  }

  expect(queueIn(answer)).toEqual(after);
  checkQueueRules(after);

  switch (step.kind) {
    case "play": {
      // PAL-2128: the Set playing is first, and nothing ahead of it was dropped.
      expect<(string | null | undefined)[]>([
        after.activeSetId,
        now[0],
      ]).toEqual([step.id, step.id]);

      const ahead = aheadOf(was, before.activeSetId, step.id).filter(
        (id) => id !== step.id
      );

      expect(now.slice(1)).toEqual(ahead);

      return;
    }

    case "playlist": {
      // PAL-1792: the queue is exactly the Playlist's playable members, first one playing.
      const playable = step.ids.filter((id) => id !== SILENT);
      expect(now).toHaveLength(playable.length);
      expect(new Set(now)).toEqual(new Set(playable));
      expect<string | null>(after.activeSetId).toBe(now[0] ?? null);

      return;
    }

    case "next":
    case "end": {
      expect<string | null>(after.activeSetId).toBe(before.activeSetId);
      expect(new Set(now)).toEqual(new Set([...was, step.id]));
      expect(
        keepsInOrder(
          now,
          was.filter((id) => id !== step.id)
        )
      ).toBe(true);

      return;
    }

    case "complete": {
      const finished = before.activeSetId === step.id;
      expect(now).toEqual(finished ? was.filter((id) => id !== step.id) : was);
      expect<string | null>(after.activeSetId).toBe(
        finished ? (was[was.indexOf(step.id) + 1] ?? null) : before.activeSetId
      );

      return;
    }

    default: {
      step satisfies never;
    }
  }
};

test("PAL-2128, PAL-1792: every queue action keeps what lies ahead and nothing behind", async () => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-queue-property-"));
  const databasePath = path.join(directory, "library.sqlite");

  try {
    await seedSets(databasePath, SEEDS);
    const app = createApp({ databasePath });
    // Each run starts from an empty queue written past the app, so no queue action under test
    // takes part in the reset.
    const database = new Sqlite(databasePath);

    try {
      const shuffled = await createPlaylist(app, "Shuffled");
      await fc.assert(
        fc.asyncProperty(
          fc.array(action, { maxLength: 14, minLength: 1 }),
          async (steps) => {
            database.run("DELETE FROM queue_entries");
            let before = await queueOf(app);
            expect(before).toEqual({ activeSetId: null, entries: [] });
            await runInOrder(steps, async (step) => {
              const answer = await send(app, shuffled, step);
              const after = await queueOf(app);
              checkStep(step, answer, before, after);
              before = after;
            });
          }
        ),
        runs
      );
    } finally {
      database.close();
      await app.dispose();
    }
  } finally {
    await rm(directory, { force: true, recursive: true });
  }
});
