#!/usr/bin/env node
// Swift concurrency ratchet for the Apple app (PAL-3073), after check-bounded-reads.mjs.
//
// Two shapes are findings:
//
// - unstructured-task: `Task { … }`, `Task(…) { … }` or `Task.detached` in a Swift file under
//   apps/apple/Orbis or apps/apple/OrbisKit/Sources that declares an `@Observable` model. An
//   unstructured Task outlives the view that started it, and nothing cancels it unless the model
//   keeps its handle. Prefer `.task {}` on the view, or an `async` method that the caller awaits.
// - wall-clock-sleep: `Task.sleep`, `Thread.sleep`, `usleep(` or `sleep(` in OrbisTests,
//   OrbisUITests or OrbisTVUITests. A test that waits a fixed time races the event it waits for.
//   Wait on the event itself: an expectation, a predicate, an awaited value, or a test clock.
//
// Comments and string contents do not count. Each finding is keyed by its file, rule and line
// text, and compared with scripts/swift-concurrency.baseline.json. A finding the baseline does
// not list fails. A listed finding that is gone also fails until `--update-baseline` drops it, so
// the baseline only shrinks; `--update-baseline` refuses while a finding is new.
//
//   node scripts/check-swift-concurrency.mjs
//   node scripts/check-swift-concurrency.mjs --update-baseline
import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";

import { Order } from "effect";

const repoRoot = path.resolve(import.meta.dirname, "..");

const baselinePath = path.join(
  repoRoot,
  "scripts",
  "swift-concurrency.baseline.json"
);

const modelRoots = ["apps/apple/Orbis", "apps/apple/OrbisKit/Sources"];

const testRoots = [
  "apps/apple/OrbisTests",
  "apps/apple/OrbisUITests",
  "apps/apple/OrbisTVUITests",
];

export const MESSAGES = {
  "unstructured-task":
    "Unstructured Task in an @Observable model: start the work from the view's `.task {}` or make the method `async` so the caller awaits it.",
  "wall-clock-sleep":
    "Wall-clock wait in a test: wait on the event itself (an expectation, a predicate, an awaited value) or inject a test clock.",
};

const PATTERNS = {
  "unstructured-task":
    /(?<![\w.]|->\s*)Task(?:\s*<[^<>{}()]*>)?\s*(?:\{|\()|(?<![\w.])Task\s*\.\s*detached\b/gu,
  "wall-clock-sleep":
    /(?<![\w.])(?:Task\s*\.\s*sleep|Thread\s*\.\s*sleep)\b|(?<![\w.]|func\s+)u?sleep\s*\(/gu,
};

/** The Swift source with comments and string contents blanked to spaces; newlines kept. */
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
      // Swift block comments nest.
      let depth = 0;
      let j = i;

      while (j < source.length) {
        const pair = source.slice(j, j + 2);

        if (pair === "/*") {
          depth += 1;
          j += 2;
        } else if (pair === "*/") {
          depth -= 1;
          j += 2;

          if (depth === 0) {
            break;
          }
        } else {
          j += 1;
        }
      }

      blank(i, j);
      i = j;
    } else if (source.startsWith('"""', i)) {
      const end = source.indexOf('"""', i + 3);
      const stop = end === -1 ? source.length : end;
      blank(i + 3, stop);
      i = stop + 3;
    } else if (source[i] === '"') {
      let j = i + 1;

      while (j < source.length && source[j] !== '"' && source[j] !== "\n") {
        j += source[j] === "\\" ? 2 : 1;
      }

      blank(i + 1, j);
      i = j + 1;
    } else {
      i += 1;
    }
  }

  return out.join("");
};

/** The findings of one rule in one Swift file, with their line numbers and line text. */
export const scanSource = (source, file, rule) => {
  const code = blankNonCode(source);
  const lines = source.split("\n");
  const findings = [];

  for (const match of code.matchAll(PATTERNS[rule])) {
    const line = code.slice(0, match.index).split("\n").length;
    findings.push({
      file,
      line,
      message: MESSAGES[rule],
      rule,
      text: lines[line - 1].trim(),
    });
  }

  return findings;
};

/** True when the file declares an `@Observable` type outside comments and strings. */
export const declaresObservable = (source) =>
  /@Observable\b/u.test(blankNonCode(source));

const keyOf = (file, rule, text) => `${file}\t${rule}\t${text}`;

const countKeys = (keys) => {
  const counts = new Map();

  for (const key of keys) {
    counts.set(key, (counts.get(key) ?? 0) + 1);
  }

  return counts;
};

const baselineKeys = (baseline) =>
  Object.entries(baseline).flatMap(([file, rules]) =>
    Object.entries(rules).flatMap(([rule, texts]) =>
      texts.map((text) => keyOf(file, rule, text))
    )
  );

/** Findings beyond what the baseline lists for their file, rule and line text. */
export const newFindings = (findings, baseline) => {
  const allowed = countKeys(baselineKeys(baseline));

  return findings.filter(({ file, rule, text }) => {
    const key = keyOf(file, rule, text);
    const left = allowed.get(key) ?? 0;
    allowed.set(key, left - 1);

    return left <= 0;
  });
};

/** Baseline entries that no finding matches: code someone fixed or removed. */
export const staleFindings = (findings, baseline) => {
  const found = countKeys(
    findings.map(({ file, rule, text }) => keyOf(file, rule, text))
  );

  return baselineKeys(baseline).flatMap((key) => {
    const left = found.get(key) ?? 0;
    found.set(key, left - 1);

    if (left > 0) {
      return [];
    }

    const [file, rule, text] = key.split("\t");

    return [{ file, rule, text }];
  });
};

/** The baseline object for a set of findings: file → rule → line texts, sorted. */
export const baselineOf = (findings) => {
  const files = new Map();

  for (const { file, rule, text } of findings) {
    const rules = files.get(file) ?? {};
    rules[rule] = [...(rules[rule] ?? []), text];
    files.set(file, rules);
  }

  return Object.fromEntries(
    [...files].toSorted(([a], [b]) => Order.String(a, b))
  );
};

const swiftFiles = (dir) =>
  existsSync(dir)
    ? readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
        const full = path.join(dir, entry.name);

        if (entry.isDirectory()) {
          return swiftFiles(full);
        }

        return entry.isFile() && entry.name.endsWith(".swift") ? [full] : [];
      })
    : [];

const relative = (root, file) =>
  path.relative(root, file).split(path.sep).join("/");

/** Every finding in the Apple app. */
export const scanRepo = (root = repoRoot) => {
  const models = modelRoots
    .flatMap((dir) => swiftFiles(path.join(root, dir)))
    .flatMap((file) => {
      const source = readFileSync(file, "utf-8");

      return declaresObservable(source)
        ? scanSource(source, relative(root, file), "unstructured-task")
        : [];
    });

  const tests = testRoots
    .flatMap((dir) => swiftFiles(path.join(root, dir)))
    .flatMap((file) =>
      scanSource(
        readFileSync(file, "utf-8"),
        relative(root, file),
        "wall-clock-sleep"
      )
    );

  return [...models, ...tests];
};

const writeBaseline = (baseline) => {
  writeFileSync(baselinePath, `${JSON.stringify(baseline, null, 2)}\n`);
};

const main = () => {
  const findings = scanRepo();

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
      `\nswift concurrency: ${offenders.length} new finding(s) beyond scripts/swift-concurrency.baseline.json`
    );
    process.exitCode = 1;

    return;
  }

  const stale = staleFindings(findings, baseline);

  if (process.argv.includes("--update-baseline")) {
    const next = baselineOf(findings);
    writeBaseline(next);
    console.log(
      `swift concurrency: baseline written, ${stale.length} finding(s) dropped, ${findings.length} left in ${Object.keys(next).length} files`
    );

    return;
  }

  if (stale.length > 0) {
    for (const { file, rule, text } of stale) {
      console.error(
        `${file}: the baseline lists a ${rule} finding that is gone\n  ${text}`
      );
    }

    console.error(
      "\nswift concurrency: the baseline only shrinks; run `node scripts/check-swift-concurrency.mjs --update-baseline` to drop these"
    );
    process.exitCode = 1;

    return;
  }

  console.log(
    `swift concurrency: ok, ${findings.length} known finding(s) held at the baseline`
  );
};

if (process.argv[1] && path.resolve(process.argv[1]) === import.meta.filename) {
  main();
}
