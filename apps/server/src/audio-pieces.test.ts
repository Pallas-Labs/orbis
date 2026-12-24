import { afterEach, expect, test } from "bun:test";
import {
  mkdtemp,
  readdir,
  readFile,
  rename,
  rm,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { audioIndexPath, hlsAnswer, makeAudioIndex } from "./audio-pieces.js";
import { runInOrder } from "./test-http.js";
import { opusTone, packetsOf } from "./test-ogg.js";

// Ways these could pass while a listener hears a fault (PAL-4710):
// - the pieces hold the right packets under wrong times: each piece's own start is read back;
// - a file is refused for another reason than the one named: each case names its reason;
// - a player reads the pieces otherwise than ffmpeg does: only a real player shows that.
const folders: string[] = [];

afterEach(async () => {
  await runInOrder(folders.splice(0), (folder) =>
    rm(folder, { force: true, recursive: true })
  );
});

const withTone = async (seconds: number, channels?: number) => {
  const audioDir = await mkdtemp(path.join(tmpdir(), "orbis-pieces-"));
  folders.push(audioDir);
  const file = path.join(audioDir, "set.ogg");
  await opusTone(file, seconds, channels);

  return { audioDir, file };
};

const partOf = async (audioDir: string, part: string) => {
  const answer = await hlsAnswer(audioDir, "set", part, "grant");

  return answer === null ? null : Buffer.from(answer.body);
};

/** Why a file gets no index. */
const refusal = async (audioDir: string) => {
  try {
    await makeAudioIndex(audioDir, "set");

    return "none";
  } catch (error) {
    return String(error);
  }
};

/** Where a piece begins, in samples, as its `tfdt` box says. */
const startOf = (piece: Buffer) =>
  Number(piece.readBigUInt64BE(piece.indexOf("tfdt") + 8));

test("a grant with odd characters comes back whole from the list's addresses", async () => {
  const { audioDir } = await withTone(1);
  await makeAudioIndex(audioDir, "set");
  const grant = "9.a&b c+d#e.signature";
  const list = await hlsAnswer(audioDir, "set", "list", grant);

  const lines = Buffer.from(list?.body ?? "")
    .toString()
    .split("\n");

  const address = lines.find((line) => line.startsWith("audio?")) ?? "";
  const { searchParams } = new URL(address, "http://node/sets/set/");
  expect(searchParams.get("grant")).toBe(grant);
  expect(searchParams.get("hls")).toBe("0");
});

test("the pieces hold every packet of the Ogg file, each piece at its own time", async () => {
  const { audioDir, file } = await withTone(14.5);
  const before = await readFile(file);
  await makeAudioIndex(audioDir, "set");
  const list = await partOf(audioDir, "list");
  expect(list?.toString()).toMatchInlineSnapshot(`
    "#EXTM3U
    #EXT-X-VERSION:7
    #EXT-X-TARGETDURATION:6
    #EXT-X-PLAYLIST-TYPE:VOD
    #EXT-X-MAP:URI="audio?grant=grant&hls=init"
    #EXTINF:6.00,
    audio?grant=grant&hls=0
    #EXTINF:6.00,
    audio?grant=grant&hls=1
    #EXTINF:2.52,
    audio?grant=grant&hls=2
    #EXT-X-ENDLIST
    "
  `);

  const names = ["init", "0", "1", "2"];
  const parts = await Promise.all(names.map((name) => partOf(audioDir, name)));
  const pieces = parts.map((part) => part ?? Buffer.alloc(0));
  expect(pieces.slice(1).map(startOf)).toEqual([0, 288_000, 576_000]);
  const joined = path.join(audioDir, "joined.mp4");
  await writeFile(joined, Buffer.concat(pieces));
  const packets = await packetsOf(joined);
  expect(packets.length).toBe(726);
  expect(packets).toEqual(await packetsOf(file));
  expect(await partOf(audioDir, "3")).toBeNull();
  expect(await partOf(audioDir, "../set")).toBeNull();
  expect(before.equals(await readFile(file))).toBe(true);
});

/** Where each page of an Ogg file begins. */
const pagesOf = (bytes: Buffer) => {
  const pages: number[] = [];

  for (let at = bytes.indexOf("OggS"); at !== -1;) {
    pages.push(at);
    at = bytes.indexOf("OggS", at + 1);
  }

  return pages;
};

const without = (bytes: Buffer, page: number) => {
  const pages = pagesOf(bytes);

  return Buffer.concat([
    bytes.subarray(0, pages[page]),
    bytes.subarray(pages[page + 1]),
  ]);
};

test.each<[string, string, (bytes: Buffer) => Buffer]>([
  [
    "ends inside a page",
    "ends inside a page",
    (bytes) => bytes.subarray(0, -9),
  ],
  [
    "lost its last page",
    "no last page",
    (bytes) => bytes.subarray(0, pagesOf(bytes).at(-1)),
  ],
  ["lost a page", "time stamps", (bytes) => without(bytes, 4)],
  [
    "has another file behind it",
    "goes on after its last page",
    (bytes) => Buffer.concat([bytes, bytes]),
  ],
  ["is no Ogg file", "no Ogg file", () => Buffer.alloc(4096, 7)],
])("a file that %s gets no index", async (_name, reason, change) => {
  const { audioDir, file } = await withTone(8);
  await writeFile(file, change(await readFile(file)));

  expect(await refusal(audioDir)).toContain(reason);
  expect(await readdir(audioDir)).toEqual(["set.ogg"]);
});

test("mono audio gets no index, because the pieces' header says stereo", async () => {
  const { audioDir } = await withTone(2, 1);

  expect(await refusal(audioDir)).toContain("not stereo Opus");
  expect(await partOf(audioDir, "list")).toBeNull();
});

test("an index of another audio file, or one cut short, gives no list and no piece", async () => {
  const { audioDir, file } = await withTone(8);
  await makeAudioIndex(audioDir, "set");
  const index = audioIndexPath(audioDir, "set");
  const text = await readFile(index, "utf-8");
  expect(await partOf(audioDir, "list")).not.toBeNull();

  await writeFile(index, text.slice(0, -1));
  expect(await partOf(audioDir, "list")).toBeNull();

  await writeFile(index, text);
  await opusTone(file, 9);
  expect(await partOf(audioDir, "list")).toBeNull();
  expect(await partOf(audioDir, "0")).toBeNull();
});

test("a piece asked for as its audio goes comes whole or not at all", async () => {
  const { audioDir, file } = await withTone(14.5);
  await makeAudioIndex(audioDir, "set");
  const whole = await partOf(audioDir, "1");
  const asked: Promise<Buffer | null>[] = [];

  // The audio goes and comes back many times, so it goes at every step of some answer.
  await runInOrder(Array.from({ length: 300 }), async () => {
    asked.push(partOf(audioDir, "1"), partOf(audioDir, "1"));
    await rename(file, `${file}.gone`);
    asked.push(partOf(audioDir, "1"), partOf(audioDir, "1"));
    await rename(`${file}.gone`, file);
  });

  const pieces = await Promise.all(asked);
  expect(
    pieces.every(
      (piece) => piece === null || (whole !== null && piece.equals(whole))
    )
  ).toBe(true);
});
