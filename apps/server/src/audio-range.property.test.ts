// Property test for byte ranges on the fixture's audio route, through `createApp` with a real
// database and a file on disk. AVPlayer reads a Set with a range on every request, so each
// answer is checked against the file's own bytes. A fixed seed makes a failure print the same
// file size and header on every machine.
//
// Ways it could fail:
// - A suffix range `bytes=-N` answers from byte N instead of the last N bytes (85648920).
// - A range whose last byte comes before its first answers a body instead of a 416.
// - A range past the end answers a body, or one that runs past the end is not cut at the end.
// - The Content-Range header names other bytes than the body holds.
import { Database as Sqlite } from "bun:sqlite";
import { expect, test } from "bun:test";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import * as fc from "fast-check";

import { createTestApp as createApp } from "./test-app.js";
import { seedSets } from "./test-library.js";

const runs = { numRuns: 150, seed: 3325 } as const;

/** One side of a range: a byte offset, or nothing. */
const side = (size: number) =>
  fc.option(fc.nat({ max: size + 40 }), { freq: 4, nil: null });

/**
 * The bytes a range asks for under RFC 9110, or null when none of the file satisfies it.
 * A suffix `-N` asks for the last N bytes; a range that runs past the end stops at the end.
 */
const satisfied = (first: number | null, last: number | null, size: number) => {
  if (first === null) {
    return last === null || last === 0
      ? null
      : { end: size - 1, start: Math.max(size - last, 0) };
  }

  if (first >= size || (last !== null && last < first)) {
    return null;
  }

  return { end: Math.min(last ?? size - 1, size - 1), start: first };
};

test("85648920: every byte range answers the bytes it names, or a 416", async () => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-ranges-"));
  const databasePath = path.join(directory, "library.sqlite");
  const audioDir = path.join(directory, "audio");

  try {
    await seedSets(databasePath, [{ downloadState: "ready", id: "s" }]);
    const database = new Sqlite(databasePath);

    try {
      database.run(
        "UPDATE sets SET retained_audio_format = 'mp3' WHERE id = 's'"
      );
    } finally {
      database.close();
    }

    await mkdir(audioDir);
    const app = createApp({ audio: { audioDir }, databasePath });

    try {
      await fc.assert(
        fc.asyncProperty(
          fc
            .uint8Array({ maxLength: 2048, minLength: 1 })
            .chain((bytes) =>
              fc.tuple(
                fc.constant(bytes),
                side(bytes.length),
                side(bytes.length)
              )
            )
            .filter(([, first, last]) => first !== null || last !== null),
          async ([bytes, first, last]) => {
            await writeFile(path.join(audioDir, "s.mp3"), bytes);

            const answer = await app.handler(
              new Request("http://127.0.0.1:4310/sets/s/audio", {
                headers: {
                  range: `bytes=${first ?? ""}-${last ?? ""}`,
                  "x-orbis-test-auth": "fixture",
                },
              }),
              "device"
            );

            const wanted = satisfied(first, last, bytes.length);
            const body = new Uint8Array(await answer.arrayBuffer());
            expect({
              body: [...body],
              range: answer.headers.get("content-range"),
              status: answer.status,
            }).toEqual(
              wanted === null
                ? { body: [], range: `bytes */${bytes.length}`, status: 416 }
                : {
                    body: [...bytes.subarray(wanted.start, wanted.end + 1)],
                    range: `bytes ${wanted.start}-${wanted.end}/${bytes.length}`,
                    status: 206,
                  }
            );
          }
        ),
        runs
      );
    } finally {
      await app.dispose();
    }
  } finally {
    await rm(directory, { force: true, recursive: true });
  }
});
