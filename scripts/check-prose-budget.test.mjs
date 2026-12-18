// Ported from the factory's `scripts/check-prose-budget.test.ts` (PAL-3156).
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { afterEach, describe, test } from "node:test";

import { overBudget, proseSizes, run, slack } from "./check-prose-budget.mjs";

const repos = [];

/** A git repo that tracks `files`, each with its text. */
const repoWith = (files) => {
  const root = mkdtempSync(path.join(tmpdir(), "prose-budget-"));
  repos.push(root);
  execFileSync("git", ["init", "-q"], { cwd: root });

  for (const [name, text] of Object.entries(files)) {
    const file = path.join(root, name);
    mkdirSync(path.dirname(file), { recursive: true });
    writeFileSync(file, text);
  }

  execFileSync("git", ["add", "."], { cwd: root });

  return root;
};

const fix = "run `node scripts/check-prose-budget.mjs --update-baseline`";

describe("prose budget", () => {
  afterEach(() => {
    for (const root of repos.splice(0)) {
      rmSync(root, { force: true, recursive: true });
    }
  });

  test("sizes AGENTS.md and each skill's SKILL.md in bytes, as wc -c does, and no other file", () => {
    const root = repoWith({
      ".agents/skills/a/SKILL.md": "x".repeat(10),
      ".agents/skills/a/other.md": "x".repeat(99),
      "AGENTS.md": "Möte\n",
      "docs/AGENTS.md": "x".repeat(99),
    });

    writeFileSync(path.join(root, ".agents/skills/b.md"), "untracked");
    assert.deepEqual(proseSizes(root), {
      ".agents/skills/a/SKILL.md": 10,
      "AGENTS.md": 6,
    });
  });

  test("passes a file at or just under its budget", () => {
    assert.deepEqual(
      overBudget({ "AGENTS.md": 100 }, { "AGENTS.md": 100 }),
      []
    );
    assert.deepEqual(
      overBudget({ "AGENTS.md": 100 }, { "AGENTS.md": 100 + slack }),
      []
    );
  });

  test("fails a file that grew past its budget", () => {
    assert.deepEqual(overBudget({ "AGENTS.md": 101 }, { "AGENTS.md": 100 }), [
      "AGENTS.md holds 101 bytes, 1 over its budget of 100; cut it",
    ]);
  });

  test("fails a file far under its budget, so the baseline comes down", () => {
    assert.equal(
      overBudget({ "AGENTS.md": 100 }, { "AGENTS.md": 101 + slack }).length,
      1
    );
  });

  test("fails a new skill with no budget and a budget whose file is gone", () => {
    assert.deepEqual(
      overBudget(
        { ".agents/skills/new/SKILL.md": 5 },
        { ".agents/skills/old/SKILL.md": 5 }
      ),
      [
        `.agents/skills/new/SKILL.md has no budget; ${fix}`,
        `.agents/skills/old/SKILL.md is gone; ${fix}`,
      ]
    );
  });

  test("--update-baseline lowers the budget but refuses to raise it", () => {
    const baseline = "scripts/prose-budget.baseline.json";

    const root = repoWith({
      "AGENTS.md": "x".repeat(10),
      [baseline]: JSON.stringify({ "AGENTS.md": 50 }),
    });

    assert.equal(run(root, ["--update-baseline"]), 0);
    assert.deepEqual(
      JSON.parse(readFileSync(path.join(root, baseline), "utf-8")),
      { "AGENTS.md": 10 }
    );
    assert.equal(run(root, []), 0);
    writeFileSync(path.join(root, "AGENTS.md"), "x".repeat(11));
    assert.equal(run(root, []), 1);
    assert.equal(run(root, ["--update-baseline"]), 1);
  });
});
