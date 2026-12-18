#!/usr/bin/env node
// Fixed-wait ratchet for the TypeScript and JavaScript tests (PAL-3950), after
// check-swift-concurrency.mjs, which does the same for the Swift tests.
//
// A finding is a call that waits a fixed time in a test file: `Bun.sleep(`, `Bun.sleepSync(`,
// `Effect.sleep(`, `setTimeout(` (bare, or on `globalThis` or `window`), `sleep(` and
// Playwright's `.waitForTimeout(`, and a call of a name a file imports as `setTimeout` or
// `scheduler.wait` from `timers/promises`, such as `delay(` after
// `import { setTimeout as delay } from "node:timers/promises"`. A test that waits a fixed time races the event it waits for,
// and every run pays the wait. Wait on the event itself: the promise, the callback, the emitted
// value, the DOM state or the process exit, or move a fake clock (`TestClock`,
// `vi.useFakeTimers`). A member call such as `socket.setTimeout(` sets a timeout and waits for
// nothing, so it does not count; nor do comments and string contents.
//
// A test file is a tracked or new, unignored file under apps/, packages/ or scripts/ with a
// script extension whose name has `.test.` or `.spec.`, or starts with `test-` or `test.`, or
// that sits in an `e2e`, `test`, `tests` or `__tests__` folder. Mark a wait that is right some
// other way, such as an `Effect.sleep` a `TestClock` moves, with `// fixed-wait: <why>` on its
// line or the line above.
//
// Each finding is keyed by its file and line text and compared with
// scripts/fixed-waits.baseline.json. A finding the baseline does not list fails. A listed finding
// that is gone also fails until `--update-baseline` drops it, so the baseline only shrinks;
// `--update-baseline` refuses while a finding is new, unless no baseline exists yet.
//
//   node scripts/check-fixed-waits.mjs
//   node scripts/check-fixed-waits.mjs --update-baseline
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";

import {
  baselineOf,
  newFindings,
  staleFindings,
} from "./check-swift-concurrency.mjs";

const repoRoot = path.resolve(import.meta.dirname, "..");

const baselinePath = path.join(
  repoRoot,
  "scripts",
  "fixed-waits.baseline.json"
);

const RULE = "fixed-wait";

export const MESSAGE =
  "Fixed wait in a test: wait on the event itself (the promise, the callback, the emitted value, the DOM state) or move a fake clock.";

const PATTERN =
  /(?<![\w.$])(?:Bun\s*\.\s*sleep(?:Sync)?|Effect\s*\.\s*sleep|(?:globalThis\s*\.\s*|window\s*\.\s*)?setTimeout|(?<!function\s+)sleep)\s*\(|\.\s*waitForTimeout\s*\(/gu;

const EXEMPT = /\/\/\s*fixed-wait:\s*\S/u;

const TIMERS_IMPORT =
  /import\s*\{(?<names>[^}]*)\}\s*from\s*["'](?:node:)?timers\/promises["']/gu;

/** The names a file gives `setTimeout` or `scheduler` from `timers/promises` other than their own. */
const timerAliases = (source) =>
  [...source.matchAll(TIMERS_IMPORT)].flatMap((match) =>
    match.groups.names.split(",").flatMap((part) => {
      const alias =
        /^\s*(?:setTimeout|scheduler)\s+as\s+(?<alias>[\w$]+)\s*$/u.exec(part);

      return alias ? [alias.groups.alias] : [];
    })
  );

/** Where the string or template that opens at `start` closes, or the source's end. */
const stringEnd = (source, start) => {
  const quote = source[start];

  for (let j = start + 1; j < source.length; j += source[j] === "\\" ? 2 : 1) {
    if (source[j] === quote || (quote !== "`" && source[j] === "\n")) {
      return j;
    }
  }

  return source.length;
};

/** The source with comments and string contents blanked to spaces; newlines kept. */
export const blankNonCode = (source) => {
  const out = [...source];

  const blank = (from, to) => {
    for (let j = from; j < to; j += 1) {
      if (out[j] !== "\n") {
        out[j] = " ";
      }
    }
  };

  let i = 0;

  while (i < source.length) {
    const two = source.slice(i, i + 2);

    if (two === "//") {
      const end = source.indexOf("\n", i);
      const stop = end === -1 ? source.length : end;
      blank(i, stop);
      i = stop;
    } else if (two === "/*") {
      const end = source.indexOf("*/", i + 2);
      const stop = end === -1 ? source.length : end + 2;
      blank(i, stop);
      i = stop;
    } else if (source[i] === '"' || source[i] === "'" || source[i] === "`") {
      // A template's `${…}` is blanked with its text: a wait inside one is missed.
      const end = stringEnd(source, i);
      blank(i + 1, end);
      i = end + 1;
    } else {
      i += 1;
    }
  }

  return out.join("");
};

/** The fixed waits in one file, with their line numbers and line text. */
export const scanSource = (source, file) => {
  const code = blankNonCode(source);
  const lines = source.split("\n");
  const aliases = timerAliases(source);

  const aliased =
    aliases.length === 0
      ? []
      : [
          ...code.matchAll(
            new RegExp(
              `(?<![\\w.$])(?:${aliases.map((name) => name.replaceAll("$", "\\$")).join("|")})\\s*(?:\\.\\s*wait\\s*)?\\(`,
              "gu"
            )
          ),
        ];

  return [...code.matchAll(PATTERN), ...aliased]
    .toSorted((a, b) => a.index - b.index)
    .flatMap((match) => {
      const line = code.slice(0, match.index).split("\n").length;
      const text = lines[line - 1];

      if (EXEMPT.test(text) || EXEMPT.test(lines[line - 2] ?? "")) {
        return [];
      }

      return [{ file, line, message: MESSAGE, rule: RULE, text: text.trim() }];
    });
};

const SCRIPT = /\.(?:[cm]?[jt]s|[jt]sx)$/u;
const TEST_NAME = /(?:\.(?:test|spec)\.|^test[-.])/u;
const TEST_FOLDER = /(?:^|\/)(?:e2e|test|tests|__tests__)\//u;

/** True for a path, relative to the repo, that the ratchet reads as a test file. */
export const isTestFile = (file) =>
  /^(?:apps|packages|scripts)\//u.test(file) &&
  !file.startsWith("apps/apple/") &&
  !file.includes("node_modules/") &&
  SCRIPT.test(file) &&
  (TEST_NAME.test(path.posix.basename(file)) || TEST_FOLDER.test(file));

/** Every finding in the checkout at `root`. */
export const scanRepo = (root = repoRoot) =>
  execFileSync(
    "git",
    ["ls-files", "-z", "--cached", "--others", "--exclude-standard"],
    { cwd: root, encoding: "utf-8", maxBuffer: 64 * 1024 * 1024 }
  )
    .split("\0")
    .filter((file) => isTestFile(file) && existsSync(path.join(root, file)))
    .toSorted()
    .flatMap((file) =>
      scanSource(readFileSync(path.join(root, file), "utf-8"), file)
    );

const main = () => {
  const findings = scanRepo();
  const update = process.argv.includes("--update-baseline");

  if (update && !existsSync(baselinePath)) {
    writeFileSync(
      baselinePath,
      `${JSON.stringify(baselineOf(findings), null, 2)}\n`
    );
    console.log(
      `fixed waits: first baseline written with ${findings.length} finding(s)`
    );

    return;
  }

  const baseline = existsSync(baselinePath)
    ? JSON.parse(readFileSync(baselinePath, "utf-8"))
    : {};

  const offenders = newFindings(findings, baseline);

  if (offenders.length > 0) {
    for (const finding of offenders) {
      console.error(
        `${finding.file}:${finding.line} ${finding.rule}: ${finding.message}\n  ${finding.text}`
      );
    }

    console.error(
      `\nfixed waits: ${offenders.length} new finding(s) beyond scripts/fixed-waits.baseline.json`
    );
    process.exitCode = 1;

    return;
  }

  const stale = staleFindings(findings, baseline);

  if (update) {
    const next = baselineOf(findings);
    writeFileSync(baselinePath, `${JSON.stringify(next, null, 2)}\n`);
    console.log(
      `fixed waits: baseline written, ${stale.length} finding(s) dropped, ${findings.length} left in ${Object.keys(next).length} files`
    );

    return;
  }

  if (stale.length > 0) {
    for (const { file, text } of stale) {
      console.error(
        `${file}: the baseline lists a fixed wait that is gone\n  ${text}`
      );
    }

    console.error(
      "\nfixed waits: the baseline only shrinks; run `node scripts/check-fixed-waits.mjs --update-baseline` to drop these"
    );
    process.exitCode = 1;

    return;
  }

  console.log(
    `fixed waits: ok, ${findings.length} known finding(s) held at the baseline`
  );
};

if (process.argv[1] && path.resolve(process.argv[1]) === import.meta.filename) {
  main();
}
