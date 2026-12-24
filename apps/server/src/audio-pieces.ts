import type { FileHandle } from "node:fs/promises";
import { mkdir, open, readFile, writeFile } from "node:fs/promises";
import path from "node:path";

import { Schema } from "effect";

// HLS pieces of a stored Ogg Opus file, cut when a player asks for them (PAL-4710). The Ogg file
// stays as it is. A small index says where each piece begins in it, so a piece is one short read:
// the packets of its pages, unchanged, behind a header that names their sizes.

const SAMPLES_PER_SECOND = 48_000;
const PACKET_SAMPLES = 960;

/** ffmpeg's Ogg pages hold a second of audio each. */
const PAGE_PACKETS = 50;
const PIECE_PAGES = 6;

const OGG_HEADER_BYTES = 27;

/** The highest of a page's three flags, so a page that has it has this value or more. */
const LAST_PAGE_FLAG = 4;

/** Read at a time while the index is made. A page has at most 65,307 bytes. */
const BLOCK_BYTES = 256 * 1024;

/** Stereo at 48 kHz, whose first 312 samples the decoder drops: the head of every file that fits. */
const OPUS_HEAD = Buffer.from("4f707573486561640102380180bb0000000000", "hex");

const AudioIndexSchema = Schema.Struct({
  /** The size of the audio file this index was made from. */
  audioBytes: Schema.Int,
  pieceSeconds: Schema.Int,
  seconds: Schema.Finite,
  /** Where each piece begins in the audio file. */
  starts: Schema.Array(Schema.Int),
});

type AudioIndex = typeof AudioIndexSchema.Type;

const decodeIndex = Schema.decodeUnknownSync(
  Schema.fromJsonString(AudioIndexSchema)
);

/** Every index is in this folder and nothing else is: without it, players get the audio file. */
export const audioIndexPath = (audioDir: string, setId: string) =>
  path.join(audioDir, "hls-index", `${setId}.json`);

interface Page {
  readonly bytes: number;
  readonly last: boolean;
  readonly packets: readonly Buffer[];
  readonly stamp: number;
}

/** The Ogg page that `bytes` begins with, or null when they end inside it. */
const readPage = (bytes: Buffer): Page | null => {
  if (bytes.length < OGG_HEADER_BYTES) {
    return null;
  }

  if (bytes.toString("latin1", 0, 4) !== "OggS") {
    throw new Error("The file is no Ogg file.");
  }

  const packets: Buffer[] = [];
  const bodyAt = OGG_HEADER_BYTES + bytes.readUInt8(26);
  let start = bodyAt;
  let at = bodyAt;
  let whole = true;

  for (const segment of bytes.subarray(OGG_HEADER_BYTES, bodyAt)) {
    at += segment;
    whole = segment < 255;

    if (whole) {
      packets.push(bytes.subarray(start, at));
      start = at;
    }
  }

  if (bytes.length < at) {
    return null;
  }

  if (!whole) {
    throw new Error("A packet runs over the end of its page.");
  }

  return {
    bytes: at,
    last: bytes.readUInt8(5) >= LAST_PAGE_FLAG,
    packets,
    stamp: Number(bytes.readBigInt64LE(6)),
  };
};

/** The kinds of Opus frame that last 20 ms (RFC 6716, table 2). */
const FRAMES_OF_20_MS = new Set([1, 5, 9, 13, 15, 19, 23, 27, 31]);

/**
 * A packet's first byte is its kind times 8, plus 4 for stereo, plus how it counts its frames: 0
 * for one, 3 for a count in the low six bits of the next byte.
 */
const isOneFrameOf20Ms = ([toc = 0, count = 0]: Buffer) =>
  FRAMES_OF_20_MS.has(Math.floor(toc / 8)) &&
  (toc % 4 === 0 || (toc % 4 === 3 && count % 64 === 1));

/** Reads the whole file and throws unless every page is whole and in its place. */
const readIndex = async (file: FileHandle): Promise<AudioIndex> => {
  const { size } = await file.stat();
  const block = Buffer.alloc(BLOCK_BYTES);
  const starts: number[] = [];
  let at = 0;
  let pages = 0;
  let packets = 0;
  let ahead: number | undefined;
  let ended = false;

  const take = (page: Page) => {
    if (ended) {
      throw new Error("The file goes on after its last page.");
    }

    pages += 1;
    ended = page.last;

    if (pages === 1) {
      if (!Buffer.concat(page.packets).equals(OPUS_HEAD)) {
        throw new Error("The audio is not stereo Opus as ffmpeg stores it.");
      }

      return;
    }

    if (pages === 2) {
      if (page.packets.length !== 1) {
        throw new Error("The file's tags are not a page of their own.");
      }

      return;
    }

    if (
      page.packets.length > PAGE_PACKETS ||
      page.packets.length === 0 ||
      (!page.last && page.packets.length < PAGE_PACKETS) ||
      !page.packets.every(isOneFrameOf20Ms)
    ) {
      throw new Error("A page does not hold a second of audio.");
    }

    if ((pages - 3) % PIECE_PAGES === 0) {
      starts.push(at);
    }

    packets += page.packets.length;
    const samples = packets * PACKET_SAMPLES;
    ahead ??= page.stamp - samples;
    // The audio can end inside its last packet.
    const cut = ahead + samples - page.stamp;

    if (cut < 0 || cut >= (page.last ? PACKET_SAMPLES : 1)) {
      throw new Error("The file's time stamps do not follow its audio.");
    }
  };

  while (at < size) {
    // oxlint-disable-next-line no-await-in-loop -- each block begins where the pages of the last end.
    const { bytesRead } = await file.read(block, 0, BLOCK_BYTES, at);
    const from = at;

    for (
      let page = readPage(block.subarray(0, bytesRead));
      page !== null;
      page = readPage(block.subarray(at - from, bytesRead))
    ) {
      take(page);
      at += page.bytes;
    }

    if (at === from) {
      throw new Error("The file ends inside a page.");
    }
  }

  if (!ended || packets === 0) {
    throw new Error("The file has no last page.");
  }

  return {
    audioBytes: size,
    pieceSeconds: PIECE_PAGES,
    seconds: (packets * PACKET_SAMPLES) / SAMPLES_PER_SECOND,
    starts,
  };
};

const oggPath = (audioDir: string, setId: string) =>
  path.join(audioDir, `${setId}.ogg`);

/**
 * Checks every page of a Set's Ogg file and writes its index. Rejects for a file that does not
 * fit, which then has no index and plays from `/audio` alone. A write cut short leaves no index
 * either: what it wrote does not parse.
 */
export const makeAudioIndex = async (
  audioDir: string,
  setId: string
): Promise<void> => {
  await using file = await open(oggPath(audioDir, setId));
  const index = await readIndex(file);
  const target = audioIndexPath(audioDir, setId);
  await mkdir(path.dirname(target), { recursive: true });
  await writeFile(target, JSON.stringify(index));
};

const u16 = (...values: number[]) => {
  const bytes = Buffer.alloc(values.length * 2);

  for (const [index, value] of values.entries()) {
    bytes.writeUInt16BE(value, index * 2);
  }

  return bytes;
};

const u32 = (...values: number[]) => {
  const bytes = Buffer.alloc(values.length * 4);

  for (const [index, value] of values.entries()) {
    bytes.writeUInt32BE(value, index * 4);
  }

  return bytes;
};

const box = (name: string, ...parts: Uint8Array[]) => {
  const body = Buffer.concat(parts);

  return Buffer.concat([
    u32(body.length + 8),
    Buffer.from(name, "latin1"),
    body,
  ]);
};

/** How a picture is turned and scaled, which a file of audio must state too: not at all. */
const UNITY = u32(0x1_00_00, 0, 0, 0, 0x1_00_00, 0, 0, 0, 0x40_00_00_00);

/** What a player reads before the first piece. It is the same for every file that fits. */
const INIT = Buffer.concat([
  box("ftyp", Buffer.from("iso5\0\0\u0002\0iso5iso6mp41", "latin1")),
  box(
    "moov",
    box(
      "mvhd",
      u32(0, 0, 0, 1000, 0, 0x1_00_00),
      u16(0x1_00, 0),
      u32(0, 0),
      UNITY,
      u32(0, 0, 0, 0, 0, 0, 2)
    ),
    box(
      "trak",
      box(
        "tkhd",
        u32(3, 0, 0, 1, 0, 0, 0, 0),
        u16(0, 1, 0x1_00, 0),
        UNITY,
        u32(0, 0)
      ),
      box(
        "mdia",
        box("mdhd", u32(0, 0, 0, SAMPLES_PER_SECOND, 0), u16(0x55_c4, 0)),
        box(
          "hdlr",
          u32(0, 0),
          Buffer.from("soun"),
          u32(0, 0, 0),
          Buffer.from("SoundHandler\0")
        ),
        box(
          "minf",
          box("smhd", u32(0, 0)),
          box("dinf", box("dref", u32(0, 1), box("url ", u32(1)))),
          box(
            "stbl",
            box(
              "stsd",
              u32(0, 1),
              box(
                "Opus",
                u16(0, 0, 0, 1, 0, 0, 0, 0, 2, 16, 0, 0),
                u32(SAMPLES_PER_SECOND * 2 ** 16),
                // OpusHead's own values, with the longer ones the other way round.
                box(
                  "dOps",
                  Uint8Array.of(0, 2),
                  u16(312),
                  u32(SAMPLES_PER_SECOND),
                  Uint8Array.of(0, 0, 0)
                )
              )
            ),
            box("stts", u32(0, 0)),
            box("stsc", u32(0, 0)),
            box("stsz", u32(0, 0, 0)),
            box("stco", u32(0, 0))
          )
        )
      )
    ),
    box("mvex", box("trex", u32(0, 1, 1, 0, 0, 0)))
  ),
]);

/** Piece `number`, whose pages are `ogg`. */
const pieceOf = (ogg: Buffer, number: number, pieceSeconds: number) => {
  const packets: Buffer[] = [];

  for (let at = 0; at < ogg.length;) {
    const page = readPage(ogg.subarray(at));

    if (page === null) {
      throw new Error("The piece ends inside a page.");
    }

    packets.push(...page.packets);
    at += page.bytes;
  }

  const sizes = packets.map(({ length }) => length);
  const samplesBefore = number * pieceSeconds * SAMPLES_PER_SECOND;

  const headerWith = (audioAt: number) =>
    box(
      "moof",
      box("mfhd", u32(0, number + 1)),
      box(
        "traf",
        // Each packet's length in time stands here once, for all of them.
        box("tfhd", u32(0x02_00_28, 1, PACKET_SAMPLES, 0x2_00_00_00)),
        box("tfdt", u32(0x1_00_00_00, 0, samplesBefore)),
        box("trun", u32(0x2_01, sizes.length, audioAt, ...sizes))
      )
    );

  const { length } = headerWith(0);

  return Buffer.concat([headerWith(length + 8), box("mdat", ...packets)]);
};

/** The list of a Set's pieces. Each address holds the grant, because a player adds none itself. */
const listOf = (index: AudioIndex, grant: string): string => {
  const { pieceSeconds, seconds, starts } = index;
  const query = `grant=${encodeURIComponent(grant)}`;
  const address = (part: string | number) => `audio?${query}&hls=${part}`;

  return [
    "#EXTM3U",
    "#EXT-X-VERSION:7",
    `#EXT-X-TARGETDURATION:${pieceSeconds}`,
    "#EXT-X-PLAYLIST-TYPE:VOD",
    `#EXT-X-MAP:URI="${address("init")}"`,
    ...starts.flatMap((_, number) => [
      `#EXTINF:${Math.min(pieceSeconds, seconds - number * pieceSeconds).toFixed(2)},`,
      address(number),
    ]),
    "#EXT-X-ENDLIST",
    "",
  ].join("\n");
};

interface HlsAnswer {
  readonly body: Uint8Array<ArrayBuffer>;
  readonly contentType: string;
}

/**
 * One part of a Set's audio as HLS: `list`, `init`, or the number of a piece. Null when the Set
 * has no such part, or its index was made from another file than the one stored now.
 */
export const hlsAnswer = async (
  audioDir: string,
  setId: string,
  part: string,
  grant: string
): Promise<HlsAnswer | null> => {
  let audio: FileHandle;
  let index: AudioIndex;

  try {
    index = decodeIndex(
      await readFile(audioIndexPath(audioDir, setId), "utf-8")
    );
    audio = await open(oggPath(audioDir, setId));
  } catch {
    return null;
  }

  // The file is open from here on, so a release cannot cut the piece short.
  await using file = audio;
  const { size } = await file.stat();

  if (size !== index.audioBytes) {
    return null;
  }

  if (part === "list") {
    return {
      body: Buffer.from(listOf(index, grant)),
      contentType: "application/vnd.apple.mpegurl",
    };
  }

  if (part === "init") {
    return { body: INIT, contentType: "audio/mp4" };
  }

  const number = /^\d+$/u.test(part) ? Number(part) : -1;
  const start = index.starts[number];

  if (start === undefined) {
    return null;
  }

  const ogg = Buffer.alloc((index.starts[number + 1] ?? size) - start);
  await file.read(ogg, 0, ogg.length, start);

  return {
    body: pieceOf(ogg, number, index.pieceSeconds),
    contentType: "audio/mp4",
  };
};
