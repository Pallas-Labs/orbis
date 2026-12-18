// Property tests for the size limits that past fixes put on bodies, statements and timestamps.
// Each property names the fix whose bug class it holds, and runs a fixed seed so a failure
// prints the same counterexample on every machine.
//
// Ways it could fail:
// - A body larger than its cap is read whole because it arrives in chunks that are each under
//   the cap, or a body at the cap is refused, or the bytes come back out of order (PAL-2047).
// - A batched insert binds more than the Group's 100 values in one statement once the statement
//   binds values of its own, or a batch drops, repeats or reorders a row (PAL-1008).
// - The playback upload accepts a wall time whose nanoseconds do not fit the OTLP 64-bit
//   timestamp, so the relay sends a log record the collector refuses (3145cb42).
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";

import { decodePlaybackDiagnosticsBatch } from "@orbis/contracts/http-api";
import * as fc from "fast-check";

import { readCapped } from "./capped-read.js";
import { boundBatches } from "./db/batches.js";

const runs = { numRuns: 300, seed: 3325 } as const;

const streamOf = (chunks: readonly Uint8Array[]) =>
  new ReadableStream<Uint8Array>({
    start(controller) {
      for (const chunk of chunks) {
        controller.enqueue(chunk);
      }

      controller.close();
    },
  });

const joined = (chunks: readonly Uint8Array[]) =>
  chunks.flatMap((chunk) => [...chunk]);

test("PAL-2047: a capped read refuses exactly the bodies over the cap, however they are split", async () => {
  await fc.assert(
    fc.asyncProperty(
      fc.array(fc.uint8Array({ maxLength: 48 }), { maxLength: 12 }),
      fc.nat({ max: 400 }),
      async (chunks, limit) => {
        const total = chunks.reduce((sum, chunk) => sum + chunk.length, 0);
        const read = await readCapped(streamOf(chunks), limit);
        expect(read === null ? null : [...read]).toEqual(
          total > limit ? null : joined(chunks)
        );
      }
    ),
    runs
  );
});

// The Group's Durable Object SQLite binds at most 100 values in one statement.
const GROUP_BIND_LIMIT = 100;

test("PAL-1008: every batch stays within the Group's bind limit and keeps every row once, in order", () => {
  fc.assert(
    fc.property(
      fc.integer({ max: 40, min: 0 }).chain((fixed) =>
        fc.record({
          fixed: fc.constant(fixed),
          perValue: fc.integer({ max: GROUP_BIND_LIMIT - fixed, min: 1 }),
          rows: fc.nat({ max: 600 }),
        })
      ),
      ({ fixed, perValue, rows }) => {
        const values = Array.from({ length: rows }, (_, index) => index);
        const batches = boundBatches(values, { fixed, perValue });

        for (const batch of batches) {
          expect(batch.length).toBeGreaterThan(0);
          expect(fixed + batch.length * perValue).toBeLessThanOrEqual(
            GROUP_BIND_LIMIT
          );
        }

        expect(batches.flat()).toEqual(values);
      }
    ),
    runs
  );
});

const upload = decodePlaybackDiagnosticsBatch(
  JSON.parse(
    readFileSync(
      new URL("fixtures/playback-upload.json", import.meta.url),
      "utf-8"
    )
  )
);

// OTLP's timeUnixNano is a 64-bit unsigned count of nanoseconds.
const OTLP_NANOS_MAX = 2n ** 64n - 1n;

const accepts = (wallTime: number) => {
  try {
    decodePlaybackDiagnosticsBatch({
      ...upload,
      entries: upload.entries.map((entry) => ({ ...entry, wallTime })),
    });

    return true;
  } catch {
    return false;
  }
};

test("3145cb42: every wall time the playback upload accepts fits an OTLP timestamp", () => {
  fc.assert(
    fc.property(
      fc.oneof(
        fc.double({ max: 1e17, min: 0, noNaN: true }),
        fc.double({ max: 2e13, min: 1.8e13, noNaN: true }),
        fc.nat().map((offset) => 18_446_744_073_709 + offset / 1000)
      ),
      (wallTime) => {
        const nanos =
          BigInt(Math.trunc(wallTime)) * 1_000_000n +
          BigInt(Math.round((wallTime % 1) * 1_000_000));

        // Accepted means it fits, and every time that fits by whole milliseconds is accepted.
        expect(accepts(wallTime)).toBe(
          nanos <= OTLP_NANOS_MAX && wallTime <= 18_446_744_073_709
        );
      }
    ),
    runs
  );
});
