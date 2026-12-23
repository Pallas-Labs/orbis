// The programs the web journeys run that no lockfile or tracked file pins. Turbo replays the
// journeys only when none of their inputs changed, and one of those inputs is the file this writes,
// so a new Bun, Node, ffprobe or browser starts them again. `bun run check` and `bun run test` write
// it (`journey-tools`) in the turbo run before the journeys, because Turbo reads the inputs of a
// whole run at its start.
import { execFileSync } from "node:child_process";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import path from "node:path";

import { chromium } from "playwright";

const file = path.resolve(import.meta.dirname, "../.cache/journey-tools.json");

const firstLine = (command, ...args) =>
  execFileSync(command, args, { encoding: "utf-8" }).split("\n", 1)[0];

/// Starts the browser the way the journeys do, so this is the version they get.
const browserVersion = async () => {
  const browser = await chromium.launch({ headless: true });

  try {
    return browser.version();
  } finally {
    await browser.close();
  }
};

/** The host and each program's version, as the file holds them. */
export const readTools = async () => {
  const tools = {
    browser: await browserVersion(),
    bun: firstLine("bun", "--revision"),
    ffprobe: firstLine("ffprobe", "-version"),
    host: `${process.platform} ${process.arch}`,
    node: process.version,
  };

  return `${JSON.stringify(tools, undefined, 2)}\n`;
};

/** What the file says now, or an empty string when there is none. */
export const recordedTools = async () => {
  try {
    return await readFile(file, "utf-8");
  } catch {
    return "";
  }
};

if (import.meta.main) {
  await mkdir(path.dirname(file), { recursive: true });
  await writeFile(file, await readTools());
}
