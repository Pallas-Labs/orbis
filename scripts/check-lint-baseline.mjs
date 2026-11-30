// The ratchet of the lint rules that came in with hits (PAL-2466, PAL-3243), ported from the
// factory's `scripts/lint/rule-baseline.ts`. `lint-rules.baseline.json` maps each such rule to the
// files that held its hits; `oxlint.config.ts` turns the rule off in those files only. This script
// lints with the list off and compares:
//
//   node scripts/check-lint-baseline.mjs                    fails a listed file with no hit left
//   node scripts/check-lint-baseline.mjs --update-baseline  drops those files
//   node scripts/check-lint-baseline.mjs --seed <rule>      lists the files that hold a new rule's hits
//
// Only `--seed` adds files, and only for a rule the list lacks, in the PR that turns the rule on:
// `scripts/check-lint-integrity.mjs` fails a branch that adds a file for a rule that already ran.
import { spawnSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";

const root = path.resolve(import.meta.dirname, "..");
export const baselinePath = path.join(
  import.meta.dirname,
  "lint-rules.baseline.json"
);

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
  ].toSorted((a, b) => a.localeCompare(b));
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

const lintHits = () => {
  const result = spawnSync(
    path.join(root, "node_modules/.bin/oxlint"),
    ["--format=json", "."],
    {
      cwd: root,
      encoding: "utf-8",
      env: { ...process.env, ORBIS_LINT_BASELINE: "off" },
      maxBuffer: 256 * 1024 * 1024,
    }
  );
  if (result.stdout.trim() === "") {
    throw new Error(`oxlint printed no report: ${result.stderr}`);
  }
  return JSON.parse(result.stdout).diagnostics.map((diagnostic) => ({
    file: diagnostic.filename,
    rule: ruleId(diagnostic.code),
  }));
};

// Writes the list in the repo's format, so `bun run format:check` passes on it unchanged.
const write = (baseline) => {
  writeFileSync(baselinePath, `${JSON.stringify(baseline, null, 2)}\n`);
  spawnSync(path.join(root, "node_modules/.bin/oxfmt"), [baselinePath], {
    cwd: root,
  });
};

const main = () => {
  const baseline = JSON.parse(readFileSync(baselinePath, "utf-8"));
  const seedIndex = process.argv.indexOf("--seed");
  if (seedIndex !== -1) {
    const rules = process.argv.slice(seedIndex + 1);
    const hits = lintHits();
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
  const stale = staleEntries(baseline, lintHits());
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
