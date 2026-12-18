// Counts the hits of lint rules that Orbis does not run yet, before a PR turns them on (PAL-3247).
// It lints the repo with only the named rules on, over the files `oxlint.config.ts` lints, and
// prints one line per rule with its hits in runtime code and in test code.
//
//   node scripts/trial-lint-rules.mjs effect/noSequentialEffectAll enfect/use-clock-service
//   node scripts/trial-lint-rules.mjs --json <rule>...   prints each hit as JSON instead
import { spawnSync } from "node:child_process";
import { rmSync, writeFileSync } from "node:fs";
import path from "node:path";

import { cherryPickedPlugins } from "../lint-plugins/cherry-picked.mjs";
import config from "../oxlint.config.ts";
import { ruleId } from "./check-lint-baseline.mjs";

const root = path.resolve(import.meta.dirname, "..");
const TEST_CODE = /\.(?:test|spec)\.[cm]?[jt]sx?$|\/(?:e2e|evals)\//u;

const args = process.argv.slice(2);
const json = args.includes("--json");
const rules = args.filter((arg) => arg !== "--json");

if (rules.length === 0) {
  console.error("Name the rules to count, as <plugin>/<rule>.");
  process.exit(2);
}

// The config sits in the repo root, so `ignorePatterns` resolve as they do in `oxlint.config.ts`.
const file = path.join(root, `.trial-lint-rules-${process.pid}.json`);

writeFileSync(
  file,
  JSON.stringify({
    categories: { correctness: "off" },
    ignorePatterns: config.ignorePatterns,
    jsPlugins: cherryPickedPlugins.map((plugin) => ({
      name: plugin.name,
      specifier: plugin.specifier.startsWith("./")
        ? path.join(root, plugin.specifier)
        : plugin.specifier,
    })),
    plugins: [],
    rules: Object.fromEntries(rules.map((rule) => [rule, "error"])),
  })
);

let run;

try {
  run = spawnSync(
    path.join(root, "node_modules/.bin/oxlint"),
    ["-c", file, "--format=json", "."],
    { cwd: root, encoding: "utf-8", maxBuffer: 256 * 1024 * 1024 }
  );
} finally {
  rmSync(file, { force: true });
}

if (run.stdout.trim() === "") {
  throw new Error(`oxlint printed no report: ${run.stderr}`);
}

const hits = JSON.parse(run.stdout).diagnostics.map((diagnostic) => ({
  file: diagnostic.filename,
  line: diagnostic.labels[0]?.span.line ?? 0,
  rule: ruleId(diagnostic.code),
}));

if (json) {
  console.log(JSON.stringify(hits, null, 2));
} else {
  for (const rule of rules) {
    const own = hits.filter((hit) => hit.rule === rule);
    const tests = own.filter((hit) => TEST_CODE.test(hit.file));
    const files = new Set(own.map((hit) => hit.file));
    console.log(
      `${rule}: ${own.length} hits in ${files.size} files (runtime ${own.length - tests.length}, test ${tests.length})`
    );
  }
}
