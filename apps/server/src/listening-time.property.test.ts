// Property tests for how Listening Time credits saved Playback Positions and the day it lands on.
// Each property names the fix whose bug class it holds, and runs a fixed seed so a failure
// prints the same counterexample on every machine.
//
// Ways it could fail:
// - A client that plays a Set through, saving whole-second positions at uneven times, is
//   credited less than it played, because each step is capped at its time rounded (PAL-2103).
// - A client that saves faster than its steps advance is credited more than it played (PAL-2103).
// - A seek forward, a step back, or a step far from the time since the last save credits time.
// - A moment is credited to the UTC day instead of the day in the Person's time zone, so a Set
//   heard across midnight UTC splits between two days (PAL-2131).
import { expect, test } from "bun:test";

import * as fc from "fast-check";

import { dayIn, HEAVY_ROTATION, listenedBetween } from "./heavy-rotation.js";

const runs = { numRuns: 500, seed: 3325 } as const;

/** A save rhythm: the seconds between saves, each a timer tick plus a round trip. */
const rhythm = fc.array(
  fc.record({
    roundTrip: fc.double({ max: 0.95, min: 0, noNaN: true }),
    tick: fc.integer({ max: 15, min: 1 }),
  }),
  { maxLength: 200, minLength: 1 }
);

test("PAL-2103: a Set played through is credited every whole second its positions advanced", () => {
  fc.assert(
    fc.property(
      fc.double({ max: 0.999, min: 0, noNaN: true }),
      rhythm,
      (startedAt, saves) => {
        let at = startedAt;
        let position = Math.floor(at);
        let credited = 0;

        for (const { roundTrip, tick } of saves) {
          const elapsed = tick + roundTrip;
          at += elapsed;
          const next = Math.floor(at);
          credited += listenedBetween(position, next, elapsed);
          position = next;
        }

        expect(credited).toBe(position - Math.floor(startedAt));
      }
    ),
    runs
  );
});

test("PAL-2103: a step never counts more than one second past the time since the last save", () => {
  fc.assert(
    fc.property(
      fc.integer({ max: 10_000, min: 0 }),
      fc.integer({ max: 120, min: -120 }),
      fc.double({ max: 120, min: 0, noNaN: true }),
      (from, step, elapsed) => {
        const credit = listenedBetween(from, from + step, elapsed);
        expect(credit).toBeGreaterThanOrEqual(0);
        expect(credit).toBeLessThanOrEqual(
          Math.min(Math.max(step, 0), Math.ceil(elapsed) + 1)
        );
      }
    ),
    runs
  );
});

test("PAL-2103: a seek, a step back, or a step far from its time credits nothing", () => {
  fc.assert(
    fc.property(
      fc.integer({ max: 10_000, min: 0 }),
      fc.oneof(
        fc.integer({ max: 0, min: -600 }),
        fc.integer({ max: 600, min: HEAVY_ROTATION.maxStepSeconds + 1 })
      ),
      fc.double({ max: 600, min: 0, noNaN: true }),
      (from, step, elapsed) => {
        expect(listenedBetween(from, from + step, elapsed)).toBe(0);
      }
    ),
    runs
  );
  fc.assert(
    fc.property(
      fc.integer({ max: HEAVY_ROTATION.maxStepSeconds, min: 1 }),
      fc.double({
        max: 50,
        min: HEAVY_ROTATION.slackSeconds + 0.001,
        noNaN: true,
      }),
      fc.boolean(),
      (step, apart, early) => {
        const elapsed = early || step - apart < 0 ? step + apart : step - apart;
        expect(listenedBetween(0, step, elapsed)).toBe(0);
      }
    ),
    runs
  );
});

const HOUR_MS = 3_600_000;

/**
 * A fixed-offset zone and its offset from UTC in hours. POSIX names flip the sign:
 * `Etc/GMT+8` is eight hours behind UTC.
 */
const fixedZone = fc.integer({ max: 14, min: -12 }).map((hours) => ({
  hours,
  name:
    hours === 0
      ? "Etc/GMT"
      : `Etc/GMT${hours > 0 ? "-" : "+"}${Math.abs(hours)}`,
}));

test("PAL-2131: a moment lands on the day it is in the Person's time zone", () => {
  fc.assert(
    fc.property(
      fc.date({
        max: new Date("2100-01-01T00:00:00Z"),
        min: new Date("2000-01-01T00:00:00Z"),
        noInvalidDate: true,
      }),
      fixedZone,
      (at, zone) => {
        const local = new Date(at.getTime() + zone.hours * HOUR_MS);
        expect(dayIn(at.getTime(), zone.name)).toBe(
          local.toISOString().slice(0, 10)
        );
      }
    ),
    runs
  );
});
