import { and, eq, isNull, like, lt, or, sql } from "drizzle-orm";
import { Clock, Effect } from "effect";

import {
  libraryEntries,
  listens,
  playlistSets,
  queueEntries,
  setJobs,
  sets,
} from "./db/schema.js";
import { Database } from "./db/service.js";
import { isoOf } from "./wall-clock.js";

/**
 * How long a claim holds, and how long a failed run waits before a read starts it again. A run id
 * younger than this is running; an older one was lost with its worker, and the next claim takes it.
 */
export const JOB_LEASE_MS = 5 * 60_000;

/** The most runs the service starts by itself. The Host's own run is not counted against it. */
const MAX_ATTEMPTS = 3;

export type SetJob = "tags" | "title" | `tags:${string}`;

export interface JobClaim {
  readonly job: SetJob;
  readonly setId: string;
  readonly token: string;
}

export type ClaimResult =
  | { readonly claim: JobClaim; readonly kind: "claimed" }
  | { readonly kind: "settled" | "running" | "waiting" };

/** Whether any Library, Playlist or queue still holds the Set. */
export const hasReference = (db: typeof Database.Service, id: string) =>
  db.get<{ readonly present: number }>(sql`
    SELECT 1 AS present FROM ${libraryEntries} WHERE ${libraryEntries.setId} = ${id}
    UNION ALL SELECT 1 AS present FROM ${playlistSets} WHERE ${playlistSets.setId} = ${id}
    UNION ALL SELECT 1 AS present FROM ${queueEntries} WHERE ${queueEntries.setId} = ${id}
    LIMIT 1
  `);

/** The same question inside a query over Sets. */
export const heldBySomebody = sql`EXISTS (
  SELECT 1 FROM ${libraryEntries} WHERE ${libraryEntries.setId} = ${sets.id}
  UNION ALL SELECT 1 FROM ${playlistSets} WHERE ${playlistSets.setId} = ${sets.id}
  UNION ALL SELECT 1 FROM ${queueEntries} WHERE ${queueEntries.setId} = ${sets.id}
)`;

/** When somebody last started a Set, inside a query over Sets. */
export const lastListen = sql`(
  SELECT MAX(${listens.startedAt}) FROM ${listens} WHERE ${listens.setId} = ${sets.id}
)`;

/**
 * Takes one background job of a Set, or says why not. One statement, so two workers never both take
 * it. `asked` is the Host's own request: it skips the wait and the attempt limit, and `again` runs a
 * settled job once more.
 */
export const claimJob = Effect.fn("SetJobs.claim")(function* claimJob(
  setId: string,
  job: SetJob,
  options: {
    readonly again?: boolean | undefined;
    readonly asked?: boolean;
  } = {}
) {
  const db = yield* Database;
  const token = crypto.randomUUID();
  const now = yield* Clock.currentTimeMillis;
  const expiredAt = isoOf(now - JOB_LEASE_MS);

  if (!(yield* hasReference(db, setId))) {
    return { kind: "waiting" } satisfies ClaimResult;
  }

  const free = or(
    isNull(setJobs.runStartedAt),
    lt(setJobs.runStartedAt, expiredAt),
    options.asked === true ? isNull(setJobs.runId) : undefined
  );

  const [claimed] = yield* db
    .insert(setJobs)
    .values({
      attempts: 1,
      job,
      runId: token,
      runStartedAt: isoOf(now),
      setId,
    })
    .onConflictDoUpdate({
      set: {
        attempts: sql`${setJobs.attempts} + 1`,
        runId: token,
        runStartedAt: isoOf(now),
      },
      setWhere: sql`${and(
        free,
        options.again === true ? undefined : isNull(setJobs.settledAt),
        options.asked === true ? undefined : lt(setJobs.attempts, MAX_ATTEMPTS)
      )}`,
      target: [setJobs.setId, setJobs.job],
    })
    .returning({ runId: setJobs.runId });

  if (claimed) {
    return {
      claim: { job, setId, token },
      kind: "claimed",
    } satisfies ClaimResult;
  }

  const [held] = yield* db
    .select({ runId: setJobs.runId, settledAt: setJobs.settledAt })
    .from(setJobs)
    .where(and(eq(setJobs.setId, setId), eq(setJobs.job, job)))
    .limit(1);

  if (held && held.settledAt !== null && options.again !== true) {
    return { kind: "settled" } satisfies ClaimResult;
  }

  return {
    kind: held && held.runId !== null ? "running" : "waiting",
  } satisfies ClaimResult;
});

const owned = (claim: JobClaim) =>
  and(
    eq(setJobs.setId, claim.setId),
    eq(setJobs.job, claim.job),
    eq(setJobs.runId, claim.token)
  );

/**
 * Marks a claimed job done, inside the transaction that stores its answer. False means the answer
 * must not be stored: another run took the job over, or nobody holds the Set any more.
 */
export const settleJob = Effect.fn("SetJobs.settle")(function* settleJob(
  tx: typeof Database.Service,
  claim: JobClaim
) {
  const kept = Boolean(yield* hasReference(tx, claim.setId));

  const [settled] = yield* tx
    .update(setJobs)
    .set({
      attempts: 0,
      runId: null,
      runStartedAt: null,
      settledAt: kept ? isoOf(yield* Clock.currentTimeMillis) : null,
    })
    .where(owned(claim))
    .returning({ setId: setJobs.setId });

  return kept && settled !== undefined;
});

/** Makes a Set's tags due again. A run that is out loses its claim, so it stores nothing. */
export const forgetTagJobs = (tx: typeof Database.Service, setId: string) =>
  tx
    .delete(setJobs)
    .where(
      and(
        eq(setJobs.setId, setId),
        or(eq(setJobs.job, "tags"), like(setJobs.job, "tags:%"))
      )
    );

/** Makes a Set's clean title due again. It is read from the title and the creator alone. */
export const forgetTitleJob = (tx: typeof Database.Service, setId: string) =>
  tx
    .delete(setJobs)
    .where(and(eq(setJobs.setId, setId), eq(setJobs.job, "title")));

/**
 * Gives a job back without an answer. A failure keeps its start time, so the next read waits out the
 * lease before it tries again; an interrupted run waits for nothing and spends no attempt.
 */
export const releaseJob = Effect.fn("SetJobs.release")(function* releaseJob(
  claim: JobClaim,
  why: "failed" | "interrupted"
) {
  const db = yield* Database;
  yield* db
    .update(setJobs)
    .set({
      runId: null,
      ...(why === "interrupted" && {
        attempts: sql`max(${setJobs.attempts} - 1, 0)`,
        runStartedAt: null,
      }),
    })
    .where(owned(claim));
});
