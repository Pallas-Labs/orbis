// Ported from the factory's `scripts/check-lint-integrity.test.ts` (PAL-3243). Each case plants a
// way a branch could weaken the checks and expects the finding, or plants a harmless change and
// expects none.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { describe, test } from "node:test";

import {
  addedLines,
  baselineFindings,
  checkSteps,
  configFindings,
  lineFindings,
  missingModuleOf,
  scriptFindings,
  weakenedReasons,
} from "./check-lint-integrity.mjs";

const messages = (findings) => findings.map((finding) => finding.message);

describe("configFindings", () => {
  const base = {
    extends: [{ rules: { "no-console": "error" } }],
    ignorePatterns: ["dist/**"],
    jsPlugins: [{ name: "orbis" }],
    overrides: [{ files: ["apps/**"], rules: { "orbis/x": "error" } }],
    rules: { curly: "error" },
  };

  test("passes an unchanged config and one that adds rules", () => {
    assert.deepEqual(configFindings(base, base), []);
    assert.deepEqual(
      configFindings(base, {
        ...base,
        rules: { curly: "error", eqeqeq: ["error", "always"] },
      }),
      []
    );
  });

  test("fails a rule lowered, dropped or turned off in a new override", () => {
    const head = {
      ...base,
      extends: [{ rules: { "no-console": "warn" } }],
      overrides: [
        { files: ["apps/**"], rules: {} },
        { files: ["apps/legacy/**"], rules: { curly: "off" } },
      ],
    };

    assert.deepEqual(messages(configFindings(base, head)), [
      "no-console drops from 2 to 1 in root extends[0]",
      'orbis/x is gone from root override {"excludeFiles":[],"files":["apps/**"]}',
      'curly is turned off in root override {"excludeFiles":[],"files":["apps/legacy/**"]}',
    ]);
  });

  test("fails an added ignore pattern and a removed JS plugin", () => {
    const head = {
      ...base,
      ignorePatterns: ["dist/**", "apps/**"],
      jsPlugins: [],
    };

    assert.deepEqual(messages(configFindings(base, head)), [
      "ignorePatterns adds apps/**",
      "the JS plugin orbis is gone",
    ]);
  });
});

describe("baselineFindings", () => {
  test("fails a file added for a rule that already ran, not for a new rule", () => {
    const findings = baselineFindings(
      { "a/old": ["x.ts"] },
      { "a/new": ["y.ts"], "a/old": ["x.ts", "z.ts"] },
      new Set(["a/old"])
    );

    assert.deepEqual(messages(findings), [
      "z.ts joins the baseline of a/old, which already ran; fix the hit instead",
    ]);
  });
});

describe("checkSteps", () => {
  test("reads the task names of each turbo run step and keeps other steps whole", () => {
    assert.deepEqual(
      checkSteps(
        "turbo run lint typecheck --concurrency=100% --continue && turbo run e2e && node x.mjs"
      ),
      ["lint", "typecheck", "e2e", "node x.mjs"]
    );
  });
});

describe("scriptFindings", () => {
  const base = {
    "apps/server/package.json": {
      dev: "bun --watch src/node.ts",
      typecheck: "tsrs --noEmit",
    },
    "package.json": {
      check: "turbo run lint typecheck --continue && turbo run e2e",
      "check:commit": "turbo run lint typecheck",
      lint: "oxlint --deny-warnings .",
    },
  };

  test("passes added tasks and a changed script that is not a check", () => {
    assert.deepEqual(
      scriptFindings(base, {
        "apps/server/package.json": { typecheck: "tsrs --noEmit" },
        "package.json": {
          ...base["package.json"],
          check: "turbo run lint knip typecheck --continue && turbo run e2e",
        },
      }),
      []
    );
  });

  test("fails a dropped task, flag or script, and a flag that hides failures", () => {
    const head = {
      "apps/server/package.json": { dev: "bun src/node.ts" },
      "package.json": {
        check: "turbo run lint typecheck",
        "check:commit": "turbo run lint",
        lint: "oxlint .",
      },
    };

    assert.deepEqual(messages(scriptFindings(base, head)), [
      "check no longer runs `e2e`",
      "check:commit no longer runs `typecheck`",
      "the script typecheck is gone",
      "lint drops --deny-warnings",
    ]);
    assert.deepEqual(
      messages(
        scriptFindings(base, {
          ...base,
          "package.json": {
            ...base["package.json"],
            lint: "oxlint --deny-warnings . || true",
          },
        })
      ),
      ["lint adds `|| true`"]
    );
  });
});

describe("lineFindings", () => {
  test("fails a suppression with no reason and passes one with a reason", () => {
    assert.deepEqual(
      messages(
        lineFindings("a.ts", 1, "// oxlint-disable-next-line curly", "")
      ),
      ["oxlint-disable-next-line with no ` -- <reason>`"]
    );
    assert.deepEqual(
      lineFindings(
        "a.ts",
        1,
        "// oxlint-disable-next-line curly -- generated code",
        ""
      ),
      []
    );
    assert.deepEqual(messages(lineFindings("a.ts", 1, "// @ts-ignore", "")), [
      "@ts-ignore with no reason",
    ]);
    assert.deepEqual(
      messages(
        lineFindings(
          "a.ts",
          1,
          "// @effect-diagnostics-next-line floatingEffect:off",
          ""
        )
      ),
      ["@effect-diagnostics-next-line with no ` -- <reason>`"]
    );
    assert.deepEqual(
      lineFindings("a.ts", 1, '"// oxlint-disable-next-line curly"', ""),
      []
    );
  });

  test("fails a skipped test unless a quarantine comment names it", () => {
    assert.deepEqual(
      messages(lineFindings("a.test.ts", 3, 'test.skip("x", () => {});', "")),
      ["a test marked .skip with no `// quarantine: PAL-N <why>` above it"]
    );
    assert.deepEqual(
      lineFindings(
        "a.test.ts",
        3,
        'test.skip("x", () => {});',
        "// quarantine: PAL-12 host gone"
      ),
      []
    );
  });

  test("skips fixtures, which hold deliberate findings", () => {
    assert.deepEqual(
      lineFindings(
        "lint-plugins/orbis/fixtures/a.ts",
        1,
        "// eslint-disable",
        ""
      ),
      []
    );
  });
});

describe("addedLines", () => {
  test("numbers each added line in the new file", () => {
    const diff = [
      "diff --git a/a.ts b/a.ts",
      "--- a/a.ts",
      "+++ b/a.ts",
      "@@ -1,0 +2,2 @@",
      "+one",
      "+two",
      "@@ -9 +11 @@",
      "-old",
      "+new",
    ].join("\n");

    assert.deepEqual(addedLines(diff), [
      { file: "a.ts", line: 2, text: "one" },
      { file: "a.ts", line: 3, text: "two" },
      { file: "a.ts", line: 11, text: "new" },
    ]);
  });
});

describe("missingModuleOf", () => {
  test("names the package a failed import could not find", () => {
    assert.equal(
      missingModuleOf(
        "error: Cannot find module '@foldkit/oxlint-plugin/recommended.json' from '/repo/oxlint.config.ts'"
      ),
      "@foldkit/oxlint-plugin/recommended.json"
    );
  });

  test("names nothing for another failure", () => {
    assert.equal(missingModuleOf("SyntaxError: Unexpected token"), undefined);
  });
});

describe("weakenedReasons", () => {
  test("reads each Lint-weakened trailer and nothing else", () => {
    assert.deepEqual(
      weakenedReasons(
        "Co-Authored-By: A <a@example.test>\nLint-weakened: vendored plugin\nlint-weakened:  pin move \n"
      ),
      ["vendored plugin", "pin move"]
    );
    assert.deepEqual(weakenedReasons("Lint-weakened:\n"), []);
  });
});

const config = (rules, ignorePatterns = []) =>
  `export default ${JSON.stringify({ ignorePatterns, rules })};\n`;

// PAL-3301: a trailer accepts only the findings present at the commit that carries it. Each case
// builds a repository whose `main` holds a small config, commits a branch on it, and runs the
// script there with Bun, as the hooks do.
describe("Lint-weakened trailers", () => {
  const script = path.join(import.meta.dirname, "check-lint-integrity.mjs");
  // The copy runs from the scripts folder of the temporary repository, as this one does here.
  const copied = path.join("scripts", path.basename(script));

  // The `commit-msg` hook runs this test with Git's own variables set; the repository must not
  // see them, nor the hook's message file.
  const env = Object.fromEntries(
    Object.entries(process.env).filter(
      ([key]) =>
        !key.startsWith("GIT_") &&
        key !== "ORBIS_COMMIT_MSG_FILE" &&
        key !== "ORBIS_INTEGRITY_BASE"
    )
  );

  const repo = () => {
    const dir = mkdtempSync(path.join(tmpdir(), "lint-integrity-"));

    const git = (...args) => {
      const result = spawnSync(
        "git",
        [
          "-c",
          "core.hooksPath=/dev/null",
          "-c",
          "commit.gpgsign=false",
          "-c",
          "user.name=Test",
          "-c",
          "user.email=test@example.test",
          ...args,
        ],
        { cwd: dir, encoding: "utf-8", env }
      );

      assert.equal(result.status, 0, result.stderr);
    };

    const write = (file, text) => {
      mkdirSync(path.dirname(path.join(dir, file)), { recursive: true });
      writeFileSync(path.join(dir, file), text);
    };

    const commit = (message, files) => {
      for (const [file, text] of Object.entries(files)) {
        write(file, text);
      }

      git("add", "-A");
      git("commit", "-q", "-m", message);
    };

    git("init", "-q", "-b", "main");
    write(copied, readFileSync(script, "utf-8"));
    commit("base", {
      "oxlint.config.ts": config({ curly: "error", eqeqeq: "error" }),
    });
    git("switch", "-q", "-c", "branch");

    const run = (extraEnv = {}) =>
      spawnSync("bun", [copied], {
        cwd: dir,
        encoding: "utf-8",
        env: { ...env, ORBIS_INTEGRITY_BASE: "main", ...extraEnv },
      });

    return { commit, dir, run, write };
  };

  const suppression = "// oxlint-disable-next-line curly\nif (a) b();\n";

  test("fails a finding added after the commit that carries the trailer", () => {
    const { commit, dir, run } = repo();

    try {
      commit("vendor\n\nLint-weakened: vendored code", {
        "oxlint.config.ts": config({ curly: "error", eqeqeq: "error" }, [
          "vendor/**",
        ]),
      });
      commit("relax", {
        "oxlint.config.ts": config({ curly: "error", eqeqeq: "off" }, [
          "vendor/**",
        ]),
      });
      const result = run();
      assert.equal(result.status, 1, result.stdout + result.stderr);
      assert.match(result.stderr, /eqeqeq drops from 2 to 0/u);
      assert.doesNotMatch(result.stderr, /ignorePatterns adds vendor/u);
    } finally {
      rmSync(dir, { force: true, recursive: true });
    }
  });

  test("passes when a trailer comes on or after each finding", () => {
    const { commit, dir, run } = repo();

    try {
      commit("vendor", {
        "oxlint.config.ts": config({ curly: "error", eqeqeq: "error" }, [
          "vendor/**",
        ]),
      });
      commit("relax\n\nLint-weakened: vendored code and a legacy module", {
        "oxlint.config.ts": config({ curly: "error", eqeqeq: "off" }, [
          "vendor/**",
        ]),
      });
      const result = run();
      assert.equal(result.status, 0, result.stdout + result.stderr);
    } finally {
      rmSync(dir, { force: true, recursive: true });
    }
  });

  test("keeps an accepted suppression accepted when later lines move it", () => {
    const { commit, dir, run } = repo();

    try {
      commit("suppress\n\nLint-weakened: generated code", {
        "a.ts": suppression,
      });
      commit("move", { "a.ts": `const a = 1;\n${suppression}` });
      assert.equal(run().status, 0);
      commit("again", { "a.ts": `const a = 1;\n${suppression}${suppression}` });
      const result = run();
      assert.equal(result.status, 1, result.stdout + result.stderr);
      assert.match(result.stderr, /a\.ts:4: oxlint-disable-next-line/u);
    } finally {
      rmSync(dir, { force: true, recursive: true });
    }
  });

  test("passes the findings of the working tree when the commit being made carries a trailer", () => {
    const { commit, dir, run, write } = repo();

    try {
      commit("vendor\n\nLint-weakened: vendored code", {
        "oxlint.config.ts": config({ curly: "error", eqeqeq: "error" }, [
          "vendor/**",
        ]),
      });
      write(
        "oxlint.config.ts",
        config({ curly: "error", eqeqeq: "off" }, ["vendor/**"])
      );
      assert.equal(run().status, 1);
      write("message", "relax\n\nLint-weakened: legacy module\n");

      const result = run({
        ORBIS_COMMIT_MSG_FILE: path.join(dir, "message"),
      });

      assert.equal(result.status, 0, result.stdout + result.stderr);
    } finally {
      rmSync(dir, { force: true, recursive: true });
    }
  });
});
