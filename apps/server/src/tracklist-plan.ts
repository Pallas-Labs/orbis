import { epochMillisOf } from "./wall-clock.js";

const MINUTE_MS = 60_000;
const HOUR_MS = 60 * MINUTE_MS;
const DAY_MS = 24 * HOUR_MS;

/**
 * The shortest time between two asks the service starts by itself. Versos shares a daily limit for
 * its model with its own site, so a whole Library must not ask at once.
 */
export const ASK_GAP_MS = 5 * MINUTE_MS;

/**
 * The wait after each failure in a row, of an ask or of a read of a Set's details. After the last one
 * the service stops, and only a person asks again.
 */
const RETRY_AFTER_MS = [
  5 * MINUTE_MS,
  30 * MINUTE_MS,
  2 * HOUR_MS,
  12 * HOUR_MS,
  48 * HOUR_MS,
];

/** The age of a Set at each new ask. A listener may write its Tracklist in a comment later. */
const ASK_AT_AGE_MS = [3, 7, 14, 30, 60].map((days) => days * DAY_MS);

/** An older Set is asked about once more, after this wait. */
const SECOND_LOOK_MS = 30 * DAY_MS;

/** When to ask again after `tries` failures in a row, or null to stop. */
export const afterFailure = (tries: number, now: number): number | null => {
  const wait = RETRY_AFTER_MS[tries - 1];

  return wait === undefined ? null : now + wait;
};

/** When to ask again after Versos said `none` for the `nones`th time, or null to stop. */
export const afterNone = (
  set: { readonly createdAt: string; readonly releasedAt: string | null },
  nones: number,
  now: number
): number | null => {
  const released = epochMillisOf(set.releasedAt ?? set.createdAt);
  const age = ASK_AT_AGE_MS.find((at) => released + at > now);

  if (age !== undefined) {
    return released + age;
  }

  return nones === 1 ? now + SECOND_LOOK_MS : null;
};
