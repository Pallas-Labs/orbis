// Runs real Oxlint on one fixture per cherry-picked rule (PAL-2466, PAL-3243), so a rule that an
// upgrade renames or breaks fails here instead of passing silently. Ported from the factory's
// `scripts/lint/cherry-picked-rules.test.ts`.
//
// A fixture is named `<plugin>.<rule>.ts` (`.test.ts` for a rule that reads test files), and each
// line marked `✗` must get exactly one report of that rule; no other line may get one. A line that
// holds only `// ✗` marks the line above it, where the formatter moved the mark.
//
// - `lint-plugins/orbis/fixtures/cherry-picked` holds the JS plugins' fixtures. The test lints a
//   copy outside the repo, because eslint-plugin-ai-guard reads a `fixtures/` folder as test code
//   and skips it.
// - `lint-plugins/orbis/fixtures/cherry-picked-typed` holds the `effecttsgo/*` fixtures. Those rules
//   need types, so the test lints them in place, with the folder's tsconfig.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  cpSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { after, describe, test } from "node:test";
import { fileURLToPath } from "node:url";

import { Order } from "effect";

import { cherryPickedPlugins } from "../lint-plugins/cherry-picked.mjs";

const root = path.resolve(import.meta.dirname, "..");
const oxlint = path.join(root, "node_modules/.bin/oxlint");
const jsFixtures = path.join(root, "lint-plugins/orbis/fixtures/cherry-picked");

const typedFixtures = path.join(
  root,
  "lint-plugins/orbis/fixtures/cherry-picked-typed"
);

const fixturesIn = (dir) =>
  readdirSync(dir).filter((file) => file.endsWith(".ts"));

/** `effect.noEagerAcquire.ts` to `effect/noEagerAcquire`. */
const ruleOf = (file) =>
  file.replace(/(?:\.test)?\.ts$/u, "").replace(".", "/");

// A temporary config cannot resolve the repo's packages, so each specifier becomes a file path.
const specifierPath = (specifier) =>
  specifier.startsWith("./")
    ? path.join(root, specifier)
    : fileURLToPath(import.meta.resolve(specifier));

const scratch = mkdtempSync(path.join(tmpdir(), "cherry-picked-"));

after(() => {
  rmSync(scratch, { force: true, recursive: true });
});

/** One Oxlint run with only `rules` on, over `target`; its diagnostics. */
const lint = (name, config, target) => {
  const file = path.join(scratch, `${name}.json`);
  writeFileSync(
    file,
    JSON.stringify({ categories: { correctness: "off" }, ...config })
  );

  const run = spawnSync(oxlint, ["-c", file, "--format=json", target], {
    cwd: root,
    encoding: "utf-8",
  });

  if (run.stdout.trim() === "") {
    throw new Error(`oxlint printed no report: ${run.stderr}`);
  }

  return JSON.parse(run.stdout).diagnostics;
};

const jsFiles = fixturesIn(jsFixtures);
const typedFiles = fixturesIn(typedFixtures);
const cases = path.join(scratch, "cases");

cpSync(jsFixtures, cases, { recursive: true });

const diagnostics = [
  ...lint(
    "plugins",
    {
      jsPlugins: cherryPickedPlugins.map((plugin) => ({
        name: plugin.name,
        specifier: specifierPath(plugin.specifier),
      })),
      rules: Object.fromEntries(jsFiles.map((file) => [ruleOf(file), "error"])),
    },
    cases
  ),
  ...lint(
    "typed",
    {
      options: { typeAware: true },
      plugins: ["effecttsgo"],
      rules: Object.fromEntries(
        typedFiles.map((file) => [ruleOf(file), "error"])
      ),
    },
    typedFixtures
  ),
];

const marks = (dir, file) =>
  readFileSync(path.join(dir, file), "utf-8")
    .split("\n")
    .flatMap((text, index) => {
      if (!text.includes("✗")) {
        return [];
      }

      return [text.trim() === "// ✗" ? index : index + 1];
    });

const reportedLines = (file) => {
  const code = ruleOf(file).replace(
    /^(?<plugin>[^/]+)\/(?<name>.+)$/u,
    "$<plugin>($<name>)"
  );

  return diagnostics
    .flatMap((d) =>
      d.code === code && d.filename.endsWith(`/${file}`)
        ? [d.labels[0]?.span.line ?? 0]
        : []
    )
    .toSorted((a, b) => a - b);
};

describe("the cherry-picked Oxlint rules", () => {
  test("cover every rule the config names from those plugins", () => {
    const config = readFileSync(path.join(root, "oxlint.config.ts"), "utf-8");

    const prefixes = [
      ...cherryPickedPlugins.map((plugin) => `${plugin.name}/`),
      "effecttsgo/",
    ];

    const named = new Set(
      [...config.matchAll(/"(?<rule>[\w-]+\/[\w-]+)": "error"/gu)].flatMap(
        ({ groups: { rule } }) =>
          prefixes.some((prefix) => rule.startsWith(prefix)) ? [rule] : []
      )
    );

    assert.deepEqual(
      [...named].toSorted(Order.String),
      [...jsFiles, ...typedFiles].map(ruleOf).toSorted(Order.String)
    );
  });

  for (const [dir, files] of [
    [jsFixtures, jsFiles],
    [typedFixtures, typedFiles],
  ]) {
    for (const file of files) {
      test(`reports on each marked line of ${file} only`, () => {
        const marked = marks(dir, file);
        assert.ok(marked.length > 0);
        assert.deepEqual(reportedLines(file), marked);
      });
    }
  }
});
