// The one Oxlint pass behind `lint` and `lint:baseline` (PAL-3413): which hits fail lint, which
// listed files went stale, which directives name a listed rule, and which runs did not finish.
import assert from "node:assert/strict";
import { describe, test } from "node:test";

import {
  listedRuleDirectives,
  parseReport,
  staleEntries,
  unheldHits,
} from "./check-lint-baseline.mjs";

const baseline = { "enfect/use-clock-service": ["apps/server/src/a.ts"] };
const hit = (rule, file, severity = "error") => ({ file, rule, severity });
const read = (text) => () => text;

const diagnostic = (severity) => ({
  code: "eslint(no-console)",
  filename: "x.ts",
  labels: [{ span: { column: 3, line: 2 } }],
  message: "no",
  severity,
});

const run = (status, diagnostics, extra = {}) => ({
  signal: null,
  status,
  stderr: "",
  stdout: JSON.stringify({ diagnostics, number_of_files: 1 }),
  ...extra,
});

describe("unheldHits", () => {
  test("drops a listed rule's hits in its listed files only", () => {
    const hits = [
      hit("enfect/use-clock-service", "apps/server/src/a.ts"),
      hit("enfect/use-clock-service", "apps/server/src/b.ts"),
      hit("eslint/no-console", "apps/server/src/a.ts"),
    ];

    assert.deepEqual(unheldHits(baseline, hits), hits.slice(1));
  });

  test("keeps every hit with an empty baseline", () => {
    const hits = [hit("eslint/no-console", "x.ts")];
    assert.deepEqual(unheldHits({}, hits), hits);
  });
});

describe("staleEntries", () => {
  test("names a listed file with no hit of its rule", () => {
    assert.deepEqual(
      staleEntries(baseline, [
        hit("eslint/no-console", "apps/server/src/a.ts"),
      ]),
      [{ file: "apps/server/src/a.ts", rule: "enfect/use-clock-service" }]
    );
    assert.deepEqual(
      staleEntries(baseline, [
        hit("enfect/use-clock-service", "apps/server/src/a.ts"),
      ]),
      []
    );
  });
});

describe("listedRuleDirectives", () => {
  for (const line of [
    "// oxlint-disable-next-line enfect/use-clock-service -- why",
    "// oxlint-disable-next-line use-clock-service -- why",
    "// eslint-disable-next-line no-console, enfect/use-clock-service -- why",
    "/* oxlint-disable enfect/use-clock-service -- why */",
  ]) {
    test(`finds ${line}`, () => {
      assert.deepEqual(
        listedRuleDirectives(baseline, read(`const a = 1;\n${line}\n`)),
        [
          {
            file: "apps/server/src/a.ts",
            line: 2,
            rule: "enfect/use-clock-service",
          },
        ]
      );
    });
  }

  test("passes other directives and plain mentions", () => {
    assert.deepEqual(
      listedRuleDirectives(
        baseline,
        read(
          "// oxlint-disable-next-line no-console -- why\n// use-clock-service\n"
        )
      ),
      []
    );
  });
});

describe("parseReport", () => {
  test("reads each diagnostic as a hit", () => {
    assert.deepEqual(parseReport(run(1, [diagnostic("error")]), true), [
      {
        column: 3,
        file: "x.ts",
        line: 2,
        message: "no",
        rule: "eslint/no-console",
        severity: "error",
      },
    ]);
    assert.deepEqual(parseReport(run(0, []), true), []);
    assert.equal(parseReport(run(0, [diagnostic("warning")]), false).length, 1);
    assert.equal(parseReport(run(1, [diagnostic("warning")]), true).length, 1);
  });

  for (const { name, result } of [
    { name: "a crash", result: run(2, [diagnostic("error")]) },
    {
      name: "a pass that hides an error",
      result: run(0, [diagnostic("error")]),
    },
    { name: "a failure with no failing hit", result: run(1, []) },
    { name: "a signal", result: run(null, [], { signal: "SIGKILL" }) },
    { name: "no report", result: run(1, [], { stdout: "" }) },
    {
      name: "no files",
      result: run(0, [], { stdout: '{"diagnostics":[],"number_of_files":0}' }),
    },
  ]) {
    test(`fails ${name}`, () => {
      assert.throws(() => parseReport(result, true));
    });
  }
});
