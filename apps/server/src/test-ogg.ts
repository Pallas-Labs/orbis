import path from "node:path";

const ffmpeg = async (...args: readonly string[]) => {
  const run = Bun.spawn(["ffmpeg", "-v", "error", "-y", ...args], {
    stdout: "pipe",
  });

  const output = await new Response(run.stdout).text();

  if ((await run.exited) !== 0) {
    throw new Error("ffmpeg could not make the test audio.");
  }

  return output.trim();
};

/** A tone as Opus in the container that `file` names, in stereo unless `channels` says otherwise. */
export const opusTone = async (file: string, seconds: number, channels = 2) => {
  await ffmpeg(
    "-f",
    "lavfi",
    "-i",
    `sine=frequency=440:duration=${seconds}`,
    "-ac",
    String(channels),
    "-c:a",
    "libopus",
    file
  );

  return path.basename(file);
};

/** The size and the sum of each packet in an audio file, whatever container holds them. */
export const packetsOf = async (file: string) => {
  const rows = await ffmpeg(
    "-i",
    file,
    "-map",
    "0:a",
    "-c",
    "copy",
    "-f",
    "framemd5",
    "-"
  );

  return rows
    .split("\n")
    .filter((row) => !row.startsWith("#"))
    .map((row) => row.split(",").slice(4, 6).join(" "));
};
