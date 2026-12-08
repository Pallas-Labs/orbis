import { DateTime, Option } from "effect";

/**
 * The wall clock for code that runs outside an Effect fiber and has no runtime to ask: Durable
 * Object handlers, synchronous trust-store edits, scripts and the defaults of injectable clocks.
 * Effect code reads `Clock` instead, so `TestClock` can drive it; this is the one read it cannot.
 * The Worker bundles this module, so it imports nothing from `node:`.
 */
// oxlint-disable-next-line enfect/use-clock-service -- the one wall-clock read for code with no Effect fiber; Effect code reads Clock.
export const wallClockMillis = (): number => Date.now();

/**
 * The moment a date string names, in milliseconds, or NaN for text that is not a date. Unlike
 * `Date.parse`, a date-time with no zone reads as UTC, not local time.
 */
export const epochMillisOf = (text: string): number =>
  Option.match(DateTime.make(text), {
    onNone: () => Number.NaN,
    onSome: DateTime.toEpochMillis,
  });

/** A moment in milliseconds as an ISO 8601 string. */
export const isoOf = (millis: number): string =>
  DateTime.formatIso(DateTime.makeUnsafe(millis));
