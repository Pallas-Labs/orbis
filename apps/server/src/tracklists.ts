import type { Cue, Tracklist } from "@orbis/contracts";
import {
  and,
  asc,
  desc,
  eq,
  inArray,
  isNotNull,
  isNull,
  lt,
  lte,
  max,
  min,
  ne,
  or,
  sql,
} from "drizzle-orm";
import type { SQL } from "drizzle-orm";
import { Clock, Duration, Effect, Schedule } from "effect";

import { insertBatches } from "./db/batches.js";
import {
  libraryEntries,
  listens,
  playlistSets,
  queueEntries,
  setCues,
  sets,
  tracklistAsks,
} from "./db/schema.js";
import { Database } from "./db/service.js";
import { LibraryError } from "./errors.js";
import { forgetTagJobs, hasReference } from "./set-jobs.js";
import { afterFailure, afterNone, ASK_GAP_MS } from "./tracklist-plan.js";
import { Versos } from "./versos.js";
import type { TracklistPoll, VersosError } from "./versos.js";
import { epochMillisOf, isoOf } from "./wall-clock.js";

// Waits 250 ms, doubling to a 4 s ceiling, for 8 waits: 19.75 s before the run leaves the answer
// to a later look.
const pollSchedule = Schedule.exponential("250 millis").pipe(
  Schedule.modifyDelay(({ duration }) =>
    Effect.succeed(Duration.min(duration, Duration.seconds(4)))
  ),
  Schedule.upTo({ times: 8 })
);

/**
 * How long a run's claim holds. `tracklist_state` alone does not say where a Tracklist stands:
 * `pending` covers four states, which the run columns and `tracklist_asks` tell apart.
 *
 * - New: pending with no run and no request. Nothing asked Versos yet, or a run ended with no
 *   answer (a restart stopped it, or Versos is not set up).
 * - Running: a run id younger than this lease. Only its holder writes the result.
 * - Asked: no run, and a request Versos has not answered. The service looks again at `due_at`.
 * - Lost: a run id older than this lease. Its worker died before it wrote a result.
 *
 * `claimTracklist` takes all but a running one, and a reader's claim leaves an asked one to its
 * next look. Reading a pending Tracklist claims it (`resumeTracklist` in `routes/save-set.ts`), so
 * new and lost end by themselves.
 */
const RUN_LEASE_MS = 5 * 60_000;

/** The gap between two looks for an answer Versos did not give in the first 20 s. */
const LATE_LOOK_MS = 30_000;

/** Versos allows 60 requests a minute, so one wake looks at a few open requests, not all. */
const LOOKS_AT_ONCE = 10;

/** The shortest time to the next wake, so a Set that cannot be claimed never makes a busy loop. */
const MIN_WAKE_MS = 5000;

/** Versos ends its own run after 15 minutes, so an older request will not be answered. */
const ANSWER_DEADLINE_MS = 16 * 60_000;

/**
 * Who starts a run. A `person` asks for a new scan of any Set. A `reader` opened a Set that has no
 * answer yet. The `service` keeps what a Set shows while it looks.
 */
export type TracklistStarter = "person" | "reader" | "service";

export interface TracklistClaim {
  readonly askedAt: number;
  readonly createdAt: string;
  readonly description: string | null;
  readonly id: string;
  readonly nones: number;
  readonly releasedAt: string | null;
  /** A request that Versos has not answered yet, so the run asks nothing new. */
  readonly requestId: string | null;
  readonly source: (typeof sets.$inferSelect)["source"];
  readonly token: string;
  readonly tries: number;
  readonly url: string;
}

const hasCues = (db: typeof Database.Service, id: string) =>
  db.get<{ readonly present: number }>(sql`
    SELECT 1 AS present FROM ${setCues} WHERE ${setCues.setId} = ${id} LIMIT 1
  `);

export const readTracklist = Effect.fn("Tracklists.read")((id: string) =>
  Effect.gen(function* readTracklistEffect() {
    const db = yield* Database;

    const [set] = yield* db
      .select({ state: sets.tracklistState })
      .from(sets)
      .where(eq(sets.id, id))
      .limit(1);

    if (!set) {
      return yield* Effect.fail(
        new LibraryError({ message: "Set not found.", statusCode: 404 })
      );
    }

    // bounded-read: one row for each cue of one Set (primary key Set and position).
    const cues = yield* db
      .select({
        appleMusicId: setCues.appleMusicId,
        artist: setCues.artist,
        artworkUrl: setCues.artworkUrl,
        position: setCues.position,
        startSeconds: setCues.startSeconds,
        title: setCues.title,
      })
      .from(setCues)
      .where(eq(setCues.setId, id))
      .orderBy(asc(setCues.position));

    return { cues, state: set.state } satisfies Tracklist;
  })
);

/** A Set Versos may still answer: somebody holds it, and the Host pasted nothing. */
const wantsVersos = and(
  // An Apple Music Tracklist is the album's songs, never a Versos answer.
  ne(sets.source, "apple-music"),
  // Versos never replaces the Host's own Tracklist.
  eq(sets.tracklistSource, "versos"),
  sql`EXISTS (
    SELECT 1 FROM ${libraryEntries} WHERE ${libraryEntries.setId} = ${sets.id}
    UNION ALL SELECT 1 FROM ${playlistSets} WHERE ${playlistSets.setId} = ${sets.id}
    UNION ALL SELECT 1 FROM ${queueEntries} WHERE ${queueEntries.setId} = ${sets.id}
  )`
);

/** What the service needs to know of a Set to start its next step. */
const dueColumns = {
  detailsState: sets.detailsState,
  id: sets.id,
  source: sets.source,
  tracklistState: sets.tracklistState,
  url: sets.url,
};

/** What a Set must show before each starter may run it. A person may ask for any Set. */
const claimable = (starter: TracklistStarter, now: number) =>
  ({
    person: sql`TRUE`,
    reader: and(
      inArray(sets.tracklistState, ["pending", "failed"]),
      sql`NOT EXISTS (
        SELECT 1 FROM ${tracklistAsks} WHERE ${tracklistAsks.setId} = ${sets.id}
        AND ${tracklistAsks.requestId} IS NOT NULL AND ${tracklistAsks.dueAt} > ${isoOf(now)}
      )`
    ),
    service: ne(sets.tracklistState, "ready"),
  })[starter];

export const claimTracklist = Effect.fn("Tracklists.claim")(
  (id: string, starter: TracklistStarter = "reader") =>
    Effect.gen(function* claimTracklistEffect() {
      const db = yield* Database;
      const token = crypto.randomUUID();
      const now = yield* Clock.currentTimeMillis;

      return yield* db.transaction((tx) =>
        Effect.gen(function* claimInOneStep() {
          const [claimed] = yield* tx
            .update(sets)
            .set({
              tracklistRunId: token,
              tracklistRunStartedAt: isoOf(now),
              tracklistState:
                starter === "service"
                  ? sql`CASE ${sets.tracklistState} WHEN 'none' THEN 'none' ELSE 'pending' END`
                  : "pending",
            })
            .where(
              and(
                eq(sets.id, id),
                wantsVersos,
                claimable(starter, now),
                or(
                  isNull(sets.tracklistRunId),
                  lt(sets.tracklistRunStartedAt, isoOf(now - RUN_LEASE_MS))
                )
              )
            )
            .returning({
              createdAt: sets.createdAt,
              description: sets.description,
              id: sets.id,
              releasedAt: sets.releasedAt,
              source: sets.source,
              url: sets.url,
            });

          if (!claimed) {
            return null;
          }

          const [last] = yield* tx
            .select()
            .from(tracklistAsks)
            .where(eq(tracklistAsks.setId, id))
            .limit(1);

          const requestId = last?.requestId ?? null;

          const ask = {
            askedAt: last && requestId !== null ? last.askedAt : isoOf(now),
            // The next look if this worker dies: just after its claim has run out.
            dueAt: isoOf(now + RUN_LEASE_MS + 1000),
            requestId,
          };

          yield* tx
            .insert(tracklistAsks)
            .values({ ...ask, setId: id })
            .onConflictDoUpdate({ set: ask, target: tracklistAsks.setId });

          return {
            ...claimed,
            askedAt: epochMillisOf(ask.askedAt),
            nones: last?.nones ?? 0,
            requestId,
            token,
            tries: last?.tries ?? 0,
          } satisfies TracklistClaim;
        })
      );
    })
);

/** Writes where a Set's ask stands, unless another run has taken the Set over. */
const recordAsk = (
  tx: typeof Database.Service,
  claim: TracklistClaim,
  ask: Partial<Omit<typeof tracklistAsks.$inferInsert, "askedAt" | "setId">>
) =>
  tx
    .update(tracklistAsks)
    .set(ask)
    .where(
      and(
        eq(tracklistAsks.setId, claim.id),
        sql`EXISTS (
          SELECT 1 FROM ${sets} WHERE ${sets.id} = ${claim.id}
          AND ${sets.tracklistRunId} = ${claim.token}
        )`
      )
    );

/** Stores a Set's Cues in place of the last ones. Other songs are new evidence for its tags. */
const replaceCues = Effect.fn("Tracklists.replaceCues")(function* replaceCues(
  tx: typeof Database.Service,
  id: string,
  cues: readonly Cue[]
) {
  // bounded-read: one row for each cue of one Set (primary key Set and position).
  const before = yield* tx
    .select({ artist: setCues.artist, title: setCues.title })
    .from(setCues)
    .where(eq(setCues.setId, id))
    .orderBy(asc(setCues.position));

  yield* tx.delete(setCues).where(eq(setCues.setId, id));

  const rows = cues.map((cue) => ({ ...cue, setId: id }));

  for (const batch of insertBatches(setCues, rows)) {
    yield* tx.insert(setCues).values(batch);
  }

  const sameSongs =
    before.length === cues.length &&
    before.every(
      ({ artist, title }, index) =>
        artist === cues[index]?.artist && title === cues[index]?.title
    );

  if (!sameSongs) {
    yield* forgetTagJobs(tx, id);
  }
});

const finishTracklist = Effect.fn("Tracklists.finishTracklist")(
  function* finishTracklistEffect(
    claim: TracklistClaim,
    result: { state: "none" } | { state: "ready"; cues: readonly Cue[] }
  ) {
    const db = yield* Database;

    return yield* db.transaction((tx) =>
      Effect.gen(function* finish() {
        // Only an answer with Cues replaces a Set's Cues, so a refresh that finds nothing
        // leaves the Tracklist the Set already had.
        const kept =
          (result.state === "none" || result.cues.length === 0) &&
          Boolean(yield* hasCues(tx, claim.id));

        const nones = claim.nones + (result.state === "none" ? 1 : 0);

        const again =
          result.state === "none"
            ? afterNone(claim, nones, yield* Clock.currentTimeMillis)
            : null;

        yield* recordAsk(tx, claim, {
          dueAt: again === null ? null : isoOf(again),
          nones,
          requestId: null,
          tries: 0,
        });

        const [owned] = yield* tx
          .update(sets)
          .set({
            tracklistRunId: null,
            tracklistRunStartedAt: null,
            tracklistState: kept ? "ready" : result.state,
          })
          .where(
            and(eq(sets.id, claim.id), eq(sets.tracklistRunId, claim.token))
          )
          .returning({ id: sets.id });

        if (!owned) {
          return false;
        }

        if (!(yield* hasReference(tx, claim.id))) {
          yield* tx
            .update(sets)
            .set({ tracklistState: "pending" })
            .where(eq(sets.id, claim.id));
          yield* tx.delete(setCues).where(eq(setCues.setId, claim.id));

          return false;
        }

        if (kept) {
          return true;
        }

        yield* replaceCues(
          tx,
          claim.id,
          result.state === "ready" ? result.cues : []
        );

        return true;
      })
    );
  }
);

/**
 * Replaces a Set's Cues with the Host's pasted Tracklist and marks it `pasted`, so no later Versos
 * answer replaces it. Clearing the run id stops a Versos run in flight from writing its answer.
 */
export const savePastedTracklist = Effect.fn("Tracklists.savePasted")(
  function* savePastedTracklistEffect(id: string, cues: readonly Cue[]) {
    const db = yield* Database;

    yield* db.transaction((tx) =>
      Effect.gen(function* savePasted() {
        yield* tx
          .update(sets)
          .set({
            tracklistRunId: null,
            tracklistRunStartedAt: null,
            tracklistSource: "pasted",
            tracklistState: "ready",
          })
          .where(eq(sets.id, id));
        yield* replaceCues(tx, id, cues);
      })
    );
  }
);

/** Ends a run that stored no answer, and says when the service looks at the Set again. */
const releaseClaim = Effect.fn("Tracklists.releaseClaim")(
  function* releaseTracklistClaim(
    claim: TracklistClaim,
    end:
      | { readonly kind: "unanswered"; readonly dueAt: number }
      | { readonly kind: "failed"; readonly dueAt: number | null }
      | { readonly kind: "not-asked"; readonly dueAt: number }
  ) {
    const db = yield* Database;

    return yield* db.transaction((tx) =>
      Effect.gen(function* release() {
        yield* recordAsk(tx, claim, {
          dueAt: end.dueAt === null ? null : isoOf(end.dueAt),
          ...(end.kind === "failed" && {
            requestId: null,
            tries: claim.tries + 1,
          }),
        });

        const [owned] = yield* tx
          .update(sets)
          .set({
            tracklistRunId: null,
            tracklistRunStartedAt: null,
            ...(end.kind !== "unanswered" && {
              // A run that ends without an answer leaves what the Set already had.
              tracklistState: sql`CASE
                WHEN EXISTS (SELECT 1 FROM ${setCues} WHERE ${setCues.setId} = ${claim.id}) THEN 'ready'
                WHEN ${sets.tracklistState} = 'none' THEN 'none'
                ELSE ${end.kind === "failed" ? "failed" : "pending"} END`,
            }),
          })
          .where(
            and(eq(sets.id, claim.id), eq(sets.tracklistRunId, claim.token))
          )
          .returning({ id: sets.id });

        return owned !== undefined;
      })
    );
  }
);

/** One look at an open request. A service that did not answer may still be working on it. */
const lookAt = Effect.fn("Tracklists.look")(function* lookAtRequest(
  requestId: string
) {
  const versos = yield* Versos;

  return yield* versos.poll(requestId).pipe(
    Effect.catchIf(
      ({ reason }) => reason === "unavailable",
      () => Effect.succeed<TracklistPoll>({ state: "pending" })
    )
  );
});

/** What a run may ask of Versos beyond the Set's stored facts. */
export interface AskOptions {
  /** Scan the Set again instead of repeating a stored answer. */
  readonly force?: boolean;
  /** Reads the source's description again before a new request. */
  readonly reread?: Effect.Effect<string | null> | undefined;
}

const askVersos = Effect.fn("Tracklists.ask")(function* askForTracklist(
  claim: TracklistClaim,
  { force = false, reread }: AskOptions
) {
  if (claim.requestId !== null) {
    return yield* lookAt(claim.requestId);
  }

  const versos = yield* Versos;
  const db = yield* Database;

  // Versos reads a YouTube Set's description and comments itself, so none here still asks.
  const { requestId } = yield* versos.request({
    description: reread ? yield* reread : claim.description,
    ...(force && { force: true }),
    source: claim.source,
    url: claim.url,
  });

  yield* recordAsk(db, claim, { requestId });

  return yield* Effect.suspend(() => lookAt(requestId)).pipe(
    Effect.repeat({
      schedule: pollSchedule,
      until: (poll): boolean => poll.state !== "pending",
    })
  );
});

const failedAsk = ({ reason }: VersosError) =>
  Effect.succeed({ reason, state: "failed" as const });

/**
 * Asks Versos for the claimed Set's Tracklist, or looks for the answer to a request it still has
 * open. Logs one line when the ask is over, never with the Set's title.
 */
export const runClaimedTracklist = Effect.fn("Tracklists.runClaimed")(
  (claim: TracklistClaim, options: AskOptions = {}) =>
    Effect.gen(function* runClaimedTracklistEffect() {
      const versos = yield* Versos;

      if (!versos.configured) {
        yield* releaseClaim(claim, {
          dueAt: yield* Clock.currentTimeMillis,
          kind: "not-asked",
        });
        yield* Effect.logWarning(
          "set Tracklist skipped: Versos is not configured"
        ).pipe(Effect.annotateLogs({ set: claim.id }));

        return "pending" as const;
      }

      const poll = yield* askVersos(claim, options).pipe(
        Effect.catchTag("VersosError", failedAsk)
      );

      const now = yield* Clock.currentTimeMillis;
      const tookMs = now - claim.askedAt;

      if (poll.state === "pending" && tookMs < ANSWER_DEADLINE_MS) {
        yield* releaseClaim(claim, {
          dueAt: now + LATE_LOOK_MS,
          kind: "unanswered",
        });

        return "pending" as const;
      }

      const answer =
        poll.state === "pending"
          ? ({ reason: "timed-out", state: "failed" } as const)
          : poll;

      const stored =
        answer.state === "failed"
          ? yield* releaseClaim(claim, {
              dueAt: afterFailure(claim.tries + 1, now),
              kind: "failed",
            })
          : yield* finishTracklist(claim, answer);

      if (!stored) {
        return "pending" as const;
      }

      const log =
        answer.state === "failed" ? Effect.logWarning : Effect.logInfo;

      yield* log("set Tracklist asked").pipe(
        Effect.annotateLogs({
          set: claim.id,
          state: answer.state,
          tookMs,
          ...(answer.state === "failed" && { reason: answer.reason }),
          ...(answer.state === "ready" && { cues: answer.cues.length }),
        })
      );

      return answer.state;
    }).pipe(
      Effect.onInterrupt(() =>
        Clock.currentTimeMillis.pipe(
          Effect.flatMap((now) =>
            releaseClaim(claim, { dueAt: now, kind: "unanswered" })
          )
        )
      )
    )
);

/**
 * A Set whose turn to be asked has come: it was never asked, or its planned ask is due. The plan
 * goes first, then the Set somebody played last, then the newest one.
 */
const nextToAsk = Effect.fn("Tracklists.nextToAsk")(function* nextToAsk(
  now: number
) {
  const db = yield* Database;

  const lastListen = sql`(
    SELECT MAX(${listens.startedAt}) FROM ${listens} WHERE ${listens.setId} = ${sets.id}
  )`;

  const [row] = yield* db
    .select(dueColumns)
    .from(sets)
    .leftJoin(tracklistAsks, eq(tracklistAsks.setId, sets.id))
    .where(
      and(
        wantsVersos,
        claimable("service", now),
        or(
          isNull(tracklistAsks.setId),
          and(
            isNull(tracklistAsks.requestId),
            lte(tracklistAsks.dueAt, isoOf(now))
          )
        )
      )
    )
    .orderBy(
      sql`${tracklistAsks.dueAt} IS NULL`,
      asc(tracklistAsks.dueAt),
      desc(lastListen),
      desc(sets.createdAt)
    )
    .limit(1);

  return row;
});

/**
 * Whether Versos is being asked about a Set, or will be as soon as its details are read. The
 * service ends each of these states by itself.
 */
export const isBeingAsked = Effect.fn("Tracklists.isBeingAsked")(
  function* isBeingAsked(id: string) {
    const db = yield* Database;

    const [row] = yield* db
      .select({ id: sets.id })
      .from(sets)
      .leftJoin(tracklistAsks, eq(tracklistAsks.setId, sets.id))
      .where(
        and(
          eq(sets.id, id),
          ne(sets.source, "apple-music"),
          // A Set with a Tracklist can keep a request that nobody looks at any more.
          ne(sets.tracklistState, "ready"),
          or(
            isNotNull(sets.tracklistRunId),
            isNotNull(tracklistAsks.requestId),
            and(
              eq(sets.tracklistState, "pending"),
              eq(sets.detailsState, "pending")
            )
          )
        )
      )
      .limit(1);

    return row !== undefined;
  }
);

/** When the service may start its next ask. Every ask counts, whoever started it. */
const nextAskAllowedAt = Effect.fn("Tracklists.nextAskAllowedAt")(
  function* nextAskAllowedAt() {
    const db = yield* Database;

    // bounded-read: an aggregate over one short row for each Set.
    const [row] = yield* db
      .select({ askedAt: max(tracklistAsks.askedAt) })
      .from(tracklistAsks);

    const askedAt = row?.askedAt ?? null;

    return askedAt === null ? 0 : epochMillisOf(askedAt) + ASK_GAP_MS;
  }
);

/** What the service does now: a look at each open request that is due, and at most one new ask. */
export const dueTracklists = Effect.fn("Tracklists.due")(function* due(
  now: number
) {
  const db = yield* Database;

  const looks = yield* db
    .select(dueColumns)
    .from(tracklistAsks)
    .innerJoin(sets, eq(sets.id, tracklistAsks.setId))
    .where(
      and(
        isNotNull(tracklistAsks.requestId),
        lte(tracklistAsks.dueAt, isoOf(now)),
        wantsVersos,
        claimable("service", now)
      )
    )
    .orderBy(asc(tracklistAsks.dueAt))
    .limit(LOOKS_AT_ONCE);

  const ask =
    (yield* nextAskAllowedAt()) <= now ? yield* nextToAsk(now) : undefined;

  return ask ? [...looks, ask] : looks;
});

/** When the service has something to do next, or null when nothing is left. */
export const nextTracklistLook = Effect.fn("Tracklists.nextLook")(
  function* nextLook() {
    const db = yield* Database;
    const now = yield* Clock.currentTimeMillis;

    const firstDue = Effect.fnUntraced(function* firstDue(request: SQL) {
      // bounded-read: an aggregate over one short row for each Set.
      const [row] = yield* db
        .select({ dueAt: min(tracklistAsks.dueAt) })
        .from(tracklistAsks)
        .innerJoin(sets, eq(sets.id, tracklistAsks.setId))
        .where(and(request, wantsVersos, claimable("service", now)));

      const dueAt = row?.dueAt ?? null;

      return dueAt === null ? null : epochMillisOf(dueAt);
    });

    const look = yield* firstDue(isNotNull(tracklistAsks.requestId));
    const ask = yield* firstDue(isNull(tracklistAsks.requestId));
    const waiting = (yield* nextToAsk(now)) !== undefined;
    const allowedAt = yield* nextAskAllowedAt();

    const times = [
      look,
      waiting ? allowedAt : null,
      ask === null ? null : Math.max(ask, allowedAt),
    ].filter((at) => at !== null);

    return times.length === 0
      ? null
      : Math.max(Math.min(...times), now + MIN_WAKE_MS);
  }
);

export const runTracklist = Effect.fn("Tracklists.run")((id: string) =>
  Effect.uninterruptibleMask((restore) =>
    Effect.gen(function* runTracklistEffect() {
      const claim = yield* claimTracklist(id);

      return claim ? yield* restore(runClaimedTracklist(claim)) : "pending";
    })
  )
);
