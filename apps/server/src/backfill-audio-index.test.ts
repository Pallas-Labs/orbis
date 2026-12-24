import { expect, test } from "bun:test";
import { mkdtemp, readdir, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { audioIndexPath } from "./audio-pieces.js";
import { backfillAudioIndexes } from "./backfill-audio-index.js";
import { opusTone } from "./test-ogg.js";

test("the backfill makes and checks the missing indexes, and leaves the audio as it was", async () => {
  const audioDir = await mkdtemp(path.join(tmpdir(), "orbis-backfill-"));

  try {
    await Promise.all([
      // With the 312 samples that the decoder drops, each ends with a whole packet.
      opusTone(path.join(audioDir, "a.ogg"), 13.0135),
      opusTone(path.join(audioDir, "b.ogg"), 7.0135),
      opusTone(path.join(audioDir, "mono.ogg"), 1, 1),
      writeFile(path.join(audioDir, "other.mp3"), "audio"),
    ]);
    const before = await readFile(path.join(audioDir, "a.ogg"));

    const lines: Parameters<Parameters<typeof backfillAudioIndexes>[2]>[0][] =
      [];

    const run = async (most: number) =>
      await backfillAudioIndexes(audioDir, most, (line) => {
        lines.push(line);
      });

    expect(await run(1)).toEqual({ failed: 0, made: 1, skipped: 0 });
    expect(await run(9)).toEqual({ failed: 1, made: 1, skipped: 1 });
    expect(lines).toMatchObject([
      { made: true, pieces: 3, set: "a" },
      { made: true, pieces: 2, set: "b" },
      { made: false, set: "mono" },
    ]);
    const indexes = path.dirname(audioIndexPath(audioDir, "a"));
    const made = await readdir(indexes);
    expect(new Set(made)).toEqual(new Set(["a.json", "b.json"]));
    expect(before.equals(await readFile(path.join(audioDir, "a.ogg")))).toBe(
      true
    );
  } finally {
    await rm(audioDir, { force: true, recursive: true });
  }
});
