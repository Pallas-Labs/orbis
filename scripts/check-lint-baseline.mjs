// The ratchet of the lint rules that came in with hits (PAL-2466, PAL-3243), ported from the
// factory's `scripts/lint/rule-baseline.ts`. `lint-rules.baseline.json` maps each such rule to the
// files that held its hits; `oxlint.config.ts` turns the rule off in those files only.
//
// One Oxlint pass serves `lint` and the ratchet (PAL-3413). It lints with the list off, writes the
// report to `.cache/lint/report.json`, and fails each hit the list does not hold, so it fails what
// `oxlint --deny-warnings .` with the list on fails. The ratchet reads that report:
//
//   node scripts/check-lint-baseline.mjs --lint [--deny-warnings]  lints and writes the report
//   node scripts/check-lint-baseline.mjs --report                  fails a listed file with no hit left
//   node scripts/check-lint-baseline.mjs                           the same, after its own lint
//   node scripts/check-lint-baseline.mjs --update-baseline         drops those files
//   node scripts/check-lint-baseline.mjs --seed <rule>             lists the files that hold a new rule's hits
//
// Only `--seed` adds files, and only for a rule the list lacks, in the PR that turns the rule on:
// `scripts/check-lint-integrity.mjs` fails a branch that adds a file for a rule that already ran.
import { spawnSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";

import { Order } from "effect";

const root = path.resolve(import.meta.dirname, "..");

export const baselinePath = path.join(
  import.meta.dirname,
  "lint-rules.baseline.json"
);

// A turbo output of the root `lint` task, which `lint:baseline` depends on.
const reportPath = path.join(root, ".cache/lint/report.json");

/** `typescript-eslint(no-explicit-any)` as Oxlint prints it, to `typescript-eslint/no-explicit-any`. */
export const ruleId = (code) =>
  code.replace(/^(?<plugin>.+)\((?<rule>.+)\)$/u, "$<plugin>/$<rule>");

const key = (rule, file) => `${rule}\t${file}`;

/** Each listed file that no longer holds a hit of its rule. */
export const staleEntries = (baseline, hits) => {
  const held = new Set(hits.map((hit) => key(hit.rule, hit.file)));

  return Object.entries(baseline).flatMap(([rule, files]) =>
    files
      .filter((file) => !held.has(key(rule, file)))
      .map((file) => ({ file, rule }))
  );
};

/** The hits that the list does not hold: what lint with the list on reports. */
export const unheldHits = (baseline, hits) => {
  const held = new Set(
    Object.entries(baseline).flatMap(([rule, files]) =>
      files.map((file) => key(rule, file))
    )
  );

  return hits.filter((hit) => !held.has(key(hit.rule, hit.file)));
};

const directive = /(?:oxlint|eslint)-(?:disable|enable)/u;

/**
 * Each line of a listed file that names its listed rule in a lint directive. With the list on,
 * Oxlint reports such a directive as unused; this pass lints with the list off, so it finds them
 * by text. It matches the rule's name with or without its plugin, in any directive form.
 */
export const listedRuleDirectives = (baseline, readFile) =>
  Object.entries(baseline).flatMap(([rule, files]) => {
    const name = rule.slice(rule.lastIndexOf("/") + 1);

    return files.flatMap((file) =>
      readFile(file)
        .split("\n")
        .flatMap((text, index) =>
          directive.test(text) && text.includes(name)
            ? [{ file, line: index + 1, rule }]
            : []
        )
    );
  });

/**
 * The diagnostics of one Oxlint run, or an error when the run did not finish. Oxlint exits 0 with
 * no failing diagnostic and 1 with one; any other exit, a signal or an unreadable report fails.
 */
export const parseReport = (result, denyWarnings) => {
  if (result.error !== undefined || result.signal !== null) {
    throw new Error(
      `oxlint did not finish: ${result.error ?? result.signal} ${result.stderr}`
    );
  }

  let report;

  try {
    report = JSON.parse(result.stdout);
  } catch {
    throw new Error(`oxlint printed no report: ${result.stderr}`);
  }

  if (!Array.isArray(report.diagnostics) || !(report.number_of_files > 0)) {
    throw new Error(`oxlint linted no files: ${result.stderr}`);
  }

  const failing = report.diagnostics.some(
    (diagnostic) =>
      diagnostic.severity === "error" ||
      (denyWarnings && diagnostic.severity === "warning")
  );

  if (result.status !== (failing ? 1 : 0)) {
    throw new Error(
      `oxlint exited ${result.status} with ${report.diagnostics.length} diagnostics: ${result.stderr}`
    );
  }

  return report.diagnostics.map((diagnostic) => ({
    column: diagnostic.labels?.[0]?.span?.column,
    file: diagnostic.filename,
    line: diagnostic.labels?.[0]?.span?.line,
    message: diagnostic.message,
    rule: ruleId(diagnostic.code ?? ""),
    severity: diagnostic.severity,
  }));
};

/** The baseline without the stale entries, and without a rule whose list is empty. */
export const shrink = (baseline, stale) => {
  const gone = new Set(stale.map((entry) => key(entry.rule, entry.file)));

  return Object.fromEntries(
    Object.entries(baseline)
      .map(([rule, files]) => [
        rule,
        files.filter((file) => !gone.has(key(rule, file))),
      ])
      .filter(([, files]) => files.length > 0)
  );
};

/**
 * The baseline with `rule` mapped to the sorted files that hold its hits. Refuses a rule the
 * baseline already lists with other files, so a second run on its own result changes nothing.
 */
export const seed = (baseline, rule, hits) => {
  const files = [
    ...new Set(hits.filter((hit) => hit.rule === rule).map((hit) => hit.file)),
  ].toSorted(Order.String);

  const listed = baseline[rule];

  if (listed !== undefined && listed.join("\n") !== files.join("\n")) {
    throw new Error(
      `lint-baseline: ${rule} is already listed; --seed only adds a new rule`
    );
  }

  const next = { ...baseline, [rule]: files };

  return Object.fromEntries(
    Object.keys(next)
      .toSorted()
      .flatMap((name) => (next[name].length > 0 ? [[name, next[name]]] : []))
  );
};

/** Lints the repo with the list off, once. */
const lintHits = (denyWarnings) =>
  parseReport(
    spawnSync(
      path.join(root, "node_modules/.bin/oxlint"),
      ["--format=json", ...(denyWarnings ? ["--deny-warnings"] : []), "."],
      {
        cwd: root,
        encoding: "utf-8",
        env: { ...process.env, ORBIS_LINT_BASELINE: "off" },
        maxBuffer: 256 * 1024 * 1024,
      }
    ),
    denyWarnings
  );

// Writes the list in the repo's format, so `bun run format:check` passes on it unchanged.
const write = (baseline) => {
  writeFileSync(baselinePath, `${JSON.stringify(baseline, null, 2)}\n`);
  spawnSync(path.join(root, "node_modules/.bin/oxfmt"), [baselinePath], {
    cwd: root,
  });
};

const lint = (baseline, denyWarnings) => {
  const hits = lintHits(denyWarnings);
  mkdirSync(path.dirname(reportPath), { recursive: true });
  writeFileSync(reportPath, `${JSON.stringify(hits)}\n`);

  const failing = unheldHits(baseline, hits).filter(
    (hit) =>
      hit.severity === "error" || (denyWarnings && hit.severity === "warning")
  );

  const directives = listedRuleDirectives(baseline, (file) =>
    readFileSync(path.join(root, file), "utf-8")
  );

  for (const hit of failing) {
    console.error(
      `${hit.file}:${hit.line}:${hit.column}: ${hit.severity} ${hit.rule}: ${hit.message}`
    );
  }

  for (const entry of directives) {
    console.error(
      `${entry.file}:${entry.line}: a directive names ${entry.rule}, which the baseline turns off in this file`
    );
  }

  const found = failing.length + directives.length;
  console.log(`lint: ${hits.length} hits, ${found} not in the baseline`);

  return found === 0 ? 0 : 1;
};

const main = () => {
  const baseline = JSON.parse(readFileSync(baselinePath, "utf-8"));

  if (process.argv.includes("--lint")) {
    return lint(baseline, process.argv.includes("--deny-warnings"));
  }

  const seedIndex = process.argv.indexOf("--seed");

  if (seedIndex !== -1) {
    const rules = process.argv.slice(seedIndex + 1);
    const hits = lintHits(false);
    let seeded = baseline;

    for (const rule of rules) {
      seeded = seed(seeded, rule, hits);
    }

    write(seeded);

    for (const rule of rules) {
      console.log(
        `lint-baseline: ${rule} lists ${seeded[rule]?.length ?? 0} files`
      );
    }

    return 0;
  }

  const hits = process.argv.includes("--report")
    ? JSON.parse(readFileSync(reportPath, "utf-8"))
    : lintHits(false);

  const stale = staleEntries(baseline, hits);

  if (stale.length === 0) {
    console.log("lint-baseline: every listed file still holds its rule's hit");

    return 0;
  }

  if (process.argv.includes("--update-baseline")) {
    write(shrink(baseline, stale));
    console.log(`lint-baseline: dropped ${stale.length} entries`);

    return 0;
  }

  for (const entry of stale) {
    console.error(
      `lint-baseline: ${entry.file} holds no ${entry.rule} hit now`
    );
  }

  console.error(
    "Run `node scripts/check-lint-baseline.mjs --update-baseline` to drop them, so the rule covers those files."
  );

  return 1;
};

if (import.meta.main) {
  process.exitCode = main();
}
