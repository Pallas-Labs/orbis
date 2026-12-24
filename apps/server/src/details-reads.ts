import { and, desc, eq, isNull, lte, max, min, ne, or, sql } from "drizzle-orm";
import { Clock, Effect } from "effect";

import { detailsReads, sets } from "./db/schema.js";
import { Database } from "./db/service.js";
import { heldBySomebody, lastListen } from "./set-jobs.js";
import { afterFailure } from "./tracklist-plan.js";
import { epochMillisOf, isoOf } from "./wall-clock.js";

/** The shortest time between two reads the service starts, so old Sets come back one by one. */
const READ_GAP_MS = 5 * 60_000;

/** The shortest time to the next wake, so a read that is still out never makes a busy loop. */
const MIN_WAKE_MS = 5000;

/** A Set whose details could not be read and that somebody still holds. Apple Music has none. */
const lacksDetails = and(
  eq(sets.detailsState, "failed"),
  ne(sets.source, "apple-music"),
  heldBySomebody
);

/** The Set whose turn it is: the one somebody played last, then the newest. */
const nextToRead = Effect.fn("DetailsReads.next")(function* nextToRead(
  now: number
) {
  const db = yield* Database;

  const [set] = yield* db
    .select({
      id: sets.id,
      source: sets.source,
      tries: detailsReads.tries,
      url: sets.url,
    })
    .from(sets)
    .leftJoin(detailsReads, eq(detailsReads.setId, sets.id))
    .where(
      and(
        lacksDetails,
        or(isNull(detailsReads.setId), lte(detailsReads.dueAt, isoOf(now)))
      )
    )
    .orderBy(desc(lastListen), desc(sets.createdAt))
    .limit(1);

  return set;
});

const nextReadAllowedAt = Effect.fn("DetailsReads.allowedAt")(
  function* nextReadAllowedAt() {
    const db = yield* Database;

    // bounded-read: an aggregate over one short row for each Set whose read failed.
    const [row] = yield* db
      .select({ readAt: max(detailsReads.readAt) })
      .from(detailsReads);

    const readAt = row?.readAt ?? null;

    return readAt === null ? 0 : epochMillisOf(readAt) + READ_GAP_MS;
  }
);

/**
 * Takes the Set whose details the service reads now, if any. The try and the next one are stored
 * before the read starts, so a restart during a read neither loses the Set nor reads it at once.
 */
export const claimDetailsRead = Effect.fn("DetailsReads.claim")(
  function* claimDetailsRead() {
    const db = yield* Database;
    const now = yield* Clock.currentTimeMillis;

    if ((yield* nextReadAllowedAt()) > now) {
      return null;
    }

    const set = yield* nextToRead(now);

    if (!set) {
      return null;
    }

    const tries = (set.tries ?? 0) + 1;
    const dueAt = afterFailure(tries, now);

    const read = {
      dueAt: dueAt === null ? null : isoOf(dueAt),
      readAt: isoOf(now),
      tries,
    };

    yield* db
      .insert(detailsReads)
      .values({ ...read, setId: set.id })
      .onConflictDoUpdate({ set: read, target: detailsReads.setId });

    return set;
  }
);

/** Gives a try back when nobody was there to read, so an offline node uses up no Set's tries. */
export const returnDetailsRead = Effect.fn("DetailsReads.return")(
  function* returnDetailsRead(setId: string) {
    const db = yield* Database;

    yield* db
      .update(detailsReads)
      .set({
        dueAt: sql`${detailsReads.readAt}`,
        tries: sql`max(${detailsReads.tries} - 1, 0)`,
      })
      .where(eq(detailsReads.setId, setId));
  }
);

/** When the service has a Set to read next, or null when nothing is left. Never sooner than `wait`. */
export const nextDetailsRead = Effect.fn("DetailsReads.nextRead")(
  function* nextDetailsRead(wait: number = MIN_WAKE_MS) {
    const db = yield* Database;
    const now = yield* Clock.currentTimeMillis;

    const nextDue = Effect.fnUntraced(function* nextDue() {
      if (yield* nextToRead(now)) {
        return now;
      }

      // bounded-read: an aggregate over one short row for each Set whose read failed.
      const [row] = yield* db
        .select({ dueAt: min(detailsReads.dueAt) })
        .from(detailsReads)
        .innerJoin(sets, eq(sets.id, detailsReads.setId))
        .where(lacksDetails);

      const dueAt = row?.dueAt ?? null;

      return dueAt === null ? null : epochMillisOf(dueAt);
    });

    const dueAt = yield* nextDue();

    return dueAt === null
      ? null
      : Math.max(dueAt, yield* nextReadAllowedAt(), now + wait);
  }
);
