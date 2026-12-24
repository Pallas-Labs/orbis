import { readdir, rm } from "node:fs/promises";
import path from "node:path";

import { Array as Arr, Order } from "effect";

import { audioIndexPath, hlsAnswer, makeAudioIndex } from "./audio-pieces.js";

/**
 * Makes the missing HLS indexes for the Ogg files of an audio folder, and checks each against its
 * file: the pieces, joined, must decode to the same sound with no gap between them. It only reads
 * the audio. An index that does not pass is removed again.
 *
 * Usage: nice -n 19 ionice -c 3 bun run backfill:audio-index <audio dir> [<how many>]
 *
 * Prints one JSON line per Set, and exits non-zero when a Set has no index at the end. A second run
 * takes up only those Sets.
 */

interface Sound {
  /** One sum per decoded frame. */
  readonly frames: readonly string[];
  /** The frames that do not begin where the one before them ends. */
  readonly gaps: number;
}

const decoded = async (
  input: string,
  feed?: (write: (bytes: Uint8Array) => Promise<void>) => Promise<void>
): Promise<Sound> => {
  const run = Bun.spawn(
    [
      "ffmpeg",
      "-v",
      "error",
      "-xerror",
      "-i",
      input,
      "-map",
      "0:a",
      "-f",
      "framemd5",
      "-",
    ],
    { stderr: "pipe", stdin: "pipe", stdout: "pipe" }
  );

  const [text, faults] = await Promise.all([
    new Response(run.stdout).text(),
    new Response(run.stderr).text(),
    (async () => {
      await feed?.(async (bytes) => {
        await run.stdin.write(bytes);
        await run.stdin.flush();
      });
      await run.stdin.end();
    })(),
  ]);

  if ((await run.exited) !== 0 || faults !== "") {
    throw new Error(`ffmpeg: ${faults.trim().slice(0, 200)}`);
  }

  const frames: string[] = [];
  let gaps = 0;
  let end: number | undefined;

  for (const row of text.split("\n")) {
    if (row !== "" && !row.startsWith("#")) {
      const cells = row.split(",").map((cell) => cell.trim());
      const at = Number(cells[2]);
      gaps += end === undefined || at === end ? 0 : 1;
      end = at + Number(cells[3]);
      frames.push(cells[5] ?? "");
    }
  }

  return { frames, gaps };
};

/** The pieces and the seconds of an index, once all pieces are decoded beside the Ogg file. */
const checkIndex = async (audioDir: string, setId: string) => {
  const part = async (name: string) => {
    const answer = await hlsAnswer(audioDir, setId, name, "");

    if (answer === null) {
      throw new Error(`The index gives no ${name}.`);
    }

    return answer.body;
  };

  const list = Buffer.from(await part("list")).toString();
  const pieces = list.split("#EXTINF").length - 1;

  const seconds = [...list.matchAll(/#EXTINF:(?<seconds>[\d.]+)/gu)].reduce(
    (sum, match) => sum + Number(match.groups?.seconds),
    0
  );

  const [ogg, joined] = await Promise.all([
    decoded(path.join(audioDir, `${setId}.ogg`)),
    decoded("pipe:0", async (write) => {
      await write(await part("init"));

      for (let number = 0; number < pieces; number += 1) {
        // oxlint-disable-next-line no-await-in-loop -- ffmpeg reads the pieces in their order.
        await write(await part(String(number)));
      }
    }),
  ]);

  if (joined.gaps > 0) {
    throw new Error(`${joined.gaps} gaps between the pieces.`);
  }

  if (joined.frames.join(",") !== ogg.frames.join(",")) {
    throw new Error("The pieces do not decode to the sound of the file.");
  }

  // The index lets only packets of 20 ms through.
  const decodedSeconds = joined.frames.length / 50;

  if (Math.abs(seconds - decodedSeconds) > 0.01) {
    throw new Error(`The list says ${seconds} s, the sound ${decodedSeconds}.`);
  }

  return { pieces, seconds: decodedSeconds };
};

/** What became of one Set: its checked index, or why it has none. */
type Outcome =
  | ({ readonly made: true } & Awaited<ReturnType<typeof checkIndex>>)
  | { readonly made: false; readonly reason: string };

type Report = Outcome & { readonly ms: number; readonly set: string };

const backfillSet = async (
  audioDir: string,
  setId: string
): Promise<Outcome> => {
  const index = audioIndexPath(audioDir, setId);

  try {
    await makeAudioIndex(audioDir, setId);

    return { made: true, ...(await checkIndex(audioDir, setId)) };
  } catch (error) {
    await rm(index, { force: true });

    return { made: false, reason: String(error) };
  }
};

/**
 * One Set after another, so a stream that plays beside this waits for one read at most. A Set
 * released on the way loses its index again, because its audio no longer opens.
 */
export const backfillAudioIndexes = async (
  audioDir: string,
  most: number,
  report: (line: Report) => void
) => {
  const names = await readdir(audioDir);
  const counts = { failed: 0, made: 0, skipped: 0 };

  for (const name of Arr.sort(names, Order.String)) {
    const setId = path.basename(name, ".ogg");

    if (setId === name || counts.made + counts.failed >= most) {
      continue;
    }

    // oxlint-disable-next-line no-await-in-loop -- one Set at a time, as said above.
    if ((await hlsAnswer(audioDir, setId, "list", "")) !== null) {
      counts.skipped += 1;
      continue;
    }

    const started = performance.now();
    // oxlint-disable-next-line no-await-in-loop -- one Set at a time, as said above.
    const outcome = await backfillSet(audioDir, setId);
    counts[outcome.made ? "made" : "failed"] += 1;
    const ms = Math.round(performance.now() - started);
    report({ set: setId, ...outcome, ms });
  }

  return counts;
};

if (import.meta.main) {
  const [audioDir, most = "Infinity"] = process.argv.slice(2);

  if (audioDir === undefined || !(Number(most) > 0)) {
    console.error("Usage: backfill:audio-index <audio dir> [<how many>]");
    process.exit(2);
  }

  const counts = await backfillAudioIndexes(audioDir, Number(most), (line) => {
    console.log(JSON.stringify(line));
  });

  console.log(JSON.stringify(counts));
  process.exitCode = counts.failed === 0 ? 0 : 1;
}
