import { afterEach, expect, test } from "bun:test";
import {
  mkdir,
  mkdtemp,
  readdir,
  readFile,
  rm,
  symlink,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { Effect } from "effect";

import { audioIndexPath } from "./audio-pieces.js";
import type { LibraryError } from "./errors.js";
import { MediaStore } from "./media-store.js";
import type { MediaStoreOptions } from "./media-store.js";
import { runInOrder } from "./test-http.js";

// Ways these could pass while audio is lost (PAL-4585):
// - an inventory that fails for another reason, such as a missing folder, reads as a stopped probe:
//   the same folder lists its file once ffprobe works;
// - a remux that never started leaves the old file whole: the stand-in writes part of a file first.
const folders: string[] = [];

afterEach(async () => {
  await runInOrder(folders.splice(0), (folder) =>
    rm(folder, { force: true, recursive: true })
  );
});

const folder = async () => {
  const created = await mkdtemp(path.join(tmpdir(), "orbis-media-"));
  folders.push(created);

  return created;
};

const script = async (name: string, body: string) => {
  const file = path.join(await folder(), name);
  await writeFile(file, `#!/bin/sh\nfor last; do :; done\n${body}\n`, {
    mode: 0o755,
  });

  return file;
};

const probeAnswers = (container: string) =>
  `printf '{"format":{"format_name":"${container}","duration":"2.0"}}'`;

const withMedia = <A>(
  options: MediaStoreOptions,
  use: (media: MediaStore["Service"]) => Effect.Effect<A, LibraryError>
) =>
  Effect.runPromise(
    MediaStore.pipe(
      Effect.flatMap(use),
      Effect.provide(MediaStore.layer(options))
    )
  );

test("the inventory names a file it holds but cannot read, and leaves out one that is gone", async () => {
  const audioDir = await folder();

  const ffprobePath = await script(
    "ffprobe",
    `case "$last" in */refused.mp3) exit 1;; */silent.mp3) exit 0;; esac\n${probeAnswers("mp3")}`
  );

  await Promise.all(
    ["good.mp3", "refused.mp3", "silent.mp3", "remux.ogg.part"].map((name) =>
      writeFile(path.join(audioDir, name), "audio")
    )
  );
  // A link to itself is there, but looking at it fails; a link to nothing reads as gone.
  await symlink("loop.mp3", path.join(audioDir, "loop.mp3"));
  await symlink("nothing", path.join(audioDir, "gone.mp3"));

  const { files, unread } = await withMedia(
    { audioDir, ffprobePath },
    (media) => media.inventory()
  );

  expect(files).toEqual([
    { bytes: 5, durationSeconds: 2, format: "mp3", setId: "good" },
  ]);
  expect(new Set(unread)).toEqual(new Set(["loop", "refused", "silent"]));
});

test.each([
  ["does not start", null],
  ["is killed", "kill -9 $$"],
  ["is not found by its wrapper", "exit 127"],
  ["is killed inside its wrapper", "exit 137"],
])("no inventory comes back when ffprobe %s", async (_name, body) => {
  const audioDir = await folder();
  await writeFile(path.join(audioDir, "held.mp3"), "audio");

  const stopped =
    body === null
      ? path.join(audioDir, "no-such-ffprobe")
      : await script("ffprobe", body);

  const refused = await withMedia({ audioDir, ffprobePath: stopped }, (media) =>
    Effect.result(media.inventory())
  );

  expect(refused._tag).toBe("Failure");

  const working = await script("ffprobe", probeAnswers("mp3"));

  const { files } = await withMedia(
    { audioDir, ffprobePath: working },
    (media) => media.inventory()
  );

  expect(files.map((file) => file.setId)).toEqual(["held"]);
});

test.each([
  ["stops part way", "exit 1", "old"],
  ["finishes", "exit 0", "new"],
])(
  "a remux that %s never cuts the stored file",
  async (_name, end, expected) => {
    const audioDir = await folder();
    const ffprobePath = await script("ffprobe", probeAnswers("matroska,webm"));
    const ffmpegPath = await script("ffmpeg", `printf new > "$last"\n${end}`);
    await writeFile(path.join(audioDir, "held.ogg"), "old");
    await writeFile(path.join(audioDir, "held.part"), "download");

    await withMedia({ audioDir, ffmpegPath, ffprobePath }, (media) =>
      Effect.exit(media.storeDownloaded("held", media.partialPath("held")))
    );

    expect(await readFile(path.join(audioDir, "held.ogg"), "utf-8")).toBe(
      expected
    );
    expect(await readdir(audioDir)).not.toContain("held.ogg.part");
  }
);

test("a remux that a stopped process left goes at the next start or with its Set", async () => {
  const audioDir = await folder();
  const left = path.join(audioDir, "held.ogg.part");
  await writeFile(path.join(audioDir, "held.ogg"), "whole");
  await writeFile(left, "part");
  await withMedia({ audioDir }, (media) => media.ensureDirectory);
  expect(await readdir(audioDir)).toEqual(["held.ogg"]);

  await writeFile(left, "part");
  await withMedia({ audioDir }, (media) => media.removeFiles("held"));
  expect(await readdir(audioDir)).toEqual([]);
});

test("PAL-4710: an index is neither audio nor an unread file, and goes with its Set", async () => {
  const audioDir = await folder();
  const ffprobePath = await script("ffprobe", probeAnswers("ogg"));
  const indexes = path.dirname(audioIndexPath(audioDir, "one"));
  await mkdir(indexes);

  await Promise.all(
    ["one", "two", "three"].flatMap((id) => [
      writeFile(path.join(audioDir, `${id}.ogg`), "audio"),
      writeFile(audioIndexPath(audioDir, id), "{}"),
    ])
  );

  const { files, unread } = await withMedia(
    { audioDir, ffprobePath },
    (media) => media.inventory()
  );

  expect(new Set(files.map((file) => file.setId))).toEqual(
    new Set(["one", "two", "three"])
  );
  expect(unread).toEqual([]);

  await withMedia({ audioDir }, (media) => media.removeFiles("one"));
  await Effect.runPromise(MediaStore.removeFiles("two", { audioDir }));
  expect(await readdir(indexes)).toEqual(["three.json"]);
});
