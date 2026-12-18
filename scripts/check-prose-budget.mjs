#!/usr/bin/env node
// Byte ratchet for the always-loaded agent prose (PAL-3343), ported from the factory's
// `scripts/check-prose-budget.ts` (PAL-3156): AGENTS.md and each tracked
// `.agents/skills/*/SKILL.md`. Each file holds at most its byte count in
// scripts/prose-budget.baseline.json, and at most `slack` bytes under it, so the baseline only
// shrinks. `--update-baseline` writes the current sizes, and refuses while a file is above its
// budget.
//
//   node scripts/check-prose-budget.mjs [--update-baseline]
import { execFileSync } from "node:child_process";
import { readFileSync, statSync, writeFileSync } from "node:fs";
import path from "node:path";

/** How far under its budget a file may fall before the baseline must come down. */
export const slack = 2000;

const repoRoot = path.resolve(import.meta.dirname, "..");
const baselineFile = "scripts/prose-budget.baseline.json";
const fix = "run `node scripts/check-prose-budget.mjs --update-baseline`";

/** Each tracked prose file in the checkout at `root`, with its size in bytes, as `wc -c` counts. */
export const proseSizes = (root) =>
  Object.fromEntries(
    execFileSync(
      "git",
      ["ls-files", "-z", "--", "AGENTS.md", ".agents/skills/*/SKILL.md"],
      { cwd: root, encoding: "utf-8" }
    )
      .split("\0")
      .filter((file) => file !== "")
      .map((file) => [file, statSync(path.join(root, file)).size])
  );

/** Each way `sizes` breaks `baseline`; empty when every file holds at its budget. */
export const overBudget = (sizes, baseline) => {
  const fromSizes = Object.entries(sizes).flatMap(([file, bytes]) => {
    const budget = baseline[file];

    if (budget === undefined) {
      return [`${file} has no budget; ${fix}`];
    }

    if (bytes > budget) {
      return [
        `${file} holds ${bytes} bytes, ${bytes - budget} over its budget of ${budget}; cut it`,
      ];
    }

    return budget - bytes > slack
      ? [
          `${file} holds ${bytes} bytes, ${budget - bytes} under its budget of ${budget}; the budget only shrinks, so ${fix}`,
        ]
      : [];
  });

  const gone = Object.keys(baseline)
    .filter((file) => !(file in sizes))
    .map((file) => `${file} is gone; ${fix}`);

  return [...fromSizes, ...gone];
};

/** Checks, or with `--update-baseline` writes, the budget. Returns the exit code. */
export const run = (root = repoRoot, args = process.argv.slice(2)) => {
  const sizes = proseSizes(root);
  const baselinePath = path.join(root, baselineFile);
  const baseline = JSON.parse(readFileSync(baselinePath, "utf-8"));

  if (args.includes("--update-baseline")) {
    const over = Object.entries(sizes)
      .filter(([file, bytes]) => bytes > (baseline[file] ?? Infinity))
      .map(([file]) => file);

    if (over.length > 0) {
      console.error(
        `prose budget: ${over.join(", ")} above budget; the budget only shrinks`
      );

      return 1;
    }

    writeFileSync(baselinePath, `${JSON.stringify(sizes, null, 2)}\n`);
    console.log("prose budget: baseline written");

    return 0;
  }

  const reasons = overBudget(sizes, baseline);

  for (const reason of reasons) {
    console.error(`prose budget: ${reason}`);
  }

  if (reasons.length === 0) {
    console.log(`prose budget: ok, ${Object.keys(sizes).length} files`);
  }

  return reasons.length > 0 ? 1 : 0;
};

if (process.argv[1] && path.resolve(process.argv[1]) === import.meta.filename) {
  process.exitCode = run();
}
