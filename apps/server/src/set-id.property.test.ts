// Property tests for the branded Set id at the service's HTTP edge (PAL-3073), through
// `createApp` with a real database. The brand is compile-time only, so the service must read and
// answer Set ids exactly as it did before it. One app holds a fixed sample of generated ids; each
// property draws from that sample, and a fixed seed makes a failure print the same case on every
// machine.
//
// Ways it could fail:
// - A Set route answers with an id other than the plain string the database holds, so the Apple
//   and web clients cannot find the Set again.
// - Decoding a branded path or body id refuses a Set id the service stored, or a request Set id
//   over its 100-character cap reaches the queue.
import { expect, test } from "bun:test";

import * as fc from "fast-check";

import { request } from "./test-http.js";
import { ready, setsInLibrary, withSeededApp } from "./test-library.js";

const seed = 3073;
const runs = { numRuns: 30, seed } as const;

const ids = [
  ...new Set(
    fc.sample(fc.stringMatching(/^[A-Za-z0-9_-]{1,40}$/u), {
      numRuns: 12,
      seed,
    })
  ),
];

test("each Set route answers with the plain id the database holds, and a long id is refused", async () => {
  await withSeededApp(ready(ids), async (app) => {
    const listed = await setsInLibrary(app);
    expect(new Set(listed.map((set): string => set.id))).toEqual(new Set(ids));

    await fc.assert(
      fc.asyncProperty(fc.constantFrom(...ids), async (id) => {
        const read = await request(app, {
          method: "GET",
          url: `/sets/${encodeURIComponent(id)}`,
        });

        expect(read.statusCode).toBe(200);
        expect(read.json()).toMatchObject({ id });

        const played = await request(app, {
          method: "PUT",
          payload: { setId: id },
          url: "/queue/active",
        });

        expect(played.statusCode).toBe(200);
        expect(played.json()).toMatchObject({ queue: { activeSetId: id } });
      }),
      runs
    );

    await fc.assert(
      fc.asyncProperty(
        fc.string({ maxLength: 140, minLength: 101 }),
        async (long) => {
          const refused = await request(app, {
            method: "PUT",
            payload: { setId: long },
            url: "/queue/active",
          });

          expect(refused.statusCode).toBe(400);
        }
      ),
      runs
    );
  });
});
