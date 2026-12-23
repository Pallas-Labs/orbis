#!/usr/bin/env node
// Fails when simulator-scope.json leaves out a simulator test that a change reaches (PAL-2063, PAL-2267).
// `factory journeys` runs only the tests that the rules matching a changed path name, and a named rule
// hides the fallback. So when a type declared in one file is used in a file that a named rule matches,
// the declaring file's rules must also name that rule's tests: a change to `AudioPlayer` must run the
// tests of every screen that plays through it, on iOS and on tvOS.
//
//   node scripts/check-simulator-scope.mjs
//
// It reads type declarations (struct, class, enum, protocol, actor, typealias) that are not private. A file
// that no named rule matches takes its first fallback, so the fallback's tests are its own: the iOS
// fallback runs every iOS test, but no tvOS test. A use in a file that only the fallback, or a named rule
// with the fallback's tests, matches asks for nothing on that platform: that file already runs them all,
// and asking every type it uses for every test would undo the map. A file that `ignore` drops from the
// fallback runs no test of its own, so the tests its types reach must come from a named rule. It also
// fails on a glob that matches no tracked file, such as one a rename left behind.
//
// It reads each file as the rule's platform compiles it: a type inside `#if os(tvOS)` counts for tvOS
// tests only, and one inside `#if os(macOS)` for none, since no simulator test runs on the Mac.
import { execFileSync } from "node:child_process";
import fs from "node:fs";

import { Order } from "effect";

export const APP_DIR = "apps/apple/Orbis/";

/** A glob as an anchored regular expression, the way `factory journeys` reads it. */
export const globPattern = (glob) => {
  let source = "";

  for (let i = 0; i < glob.length; i += 1) {
    const char = glob[i];

    if (char === "*" && glob[i + 1] === "*") {
      if (glob[i + 2] === "/") {
        source += "(?:.*/)?";
        i += 2;
      } else {
        source += ".*";
        i += 1;
      }
    } else if (char === "*") {
      source += "[^/]*";
    } else if (char === "?") {
      source += "[^/]";
    } else {
      source += "\\^$.+(){}[]|".includes(char) ? `\\${char}` : char;
    }
  }

  return new RegExp(`^${source}$`, "u");
};

const matches = (rule, path) =>
  rule.paths.some((glob) => globPattern(glob).test(path));

/**
 * The rules a changed path takes, the way `factory journeys` picks them: every named rule that matches
 * it, or else its first matching fallback, unless `ignore` drops it from the fallback.
 */
export const rulesOf = (scope, path) => {
  const named = scope.rules.filter(
    (rule) => rule.fallback !== true && matches(rule, path)
  );

  const fallback = scope.rules.find(
    (rule) => rule.fallback === true && matches(rule, path)
  );

  const ignored = (scope.ignore ?? []).some((glob) =>
    globPattern(glob).test(path)
  );

  return named.length > 0 || ignored || fallback === undefined
    ? named
    : [fallback];
};

/** The tests a change to `path` runs, by platform: `factory journeys`'s `scopeOf` for one path. */
export const testsOf = (scope, path) => {
  const stem = (path.split("/").pop() ?? path).replace(/\.[^.]*$/u, "");
  const byPlatform = {};

  for (const rule of rulesOf(scope, path)) {
    const tests = rule.tests.map((test) => test.replaceAll("{stem}", stem));
    byPlatform[rule.platform] = [
      ...new Set([...(byPlatform[rule.platform] ?? []), ...tests]),
    ].toSorted(Order.String);
  }

  return byPlatform;
};

/** Each glob in `scope` that matches none of `paths`, such as one left behind by a rename. */
export const deadGlobs = (scope, paths) =>
  [
    ...new Set([
      ...(scope.ignore ?? []),
      ...scope.rules.flatMap((rule) => rule.paths),
    ]),
  ].filter((glob) => !paths.some((path) => globPattern(glob).test(path)));

const platformOs = { ios: "iOS", tvos: "tvOS" };

/** Whether an `#if` condition holds on `platform`; undefined when the platform does not decide it. */
const conditionHolds = (condition, platform) => {
  if (condition.includes("||")) {
    return;
  }

  const terms = condition.split("&&").map((part) => {
    const { name, negated, value } =
      /^\s*(?<negated>!?)(?<name>os|canImport)\((?<value>\w+)\)\s*$/u.exec(part)
        ?.groups ?? {};

    if (name === "os") {
      return (value === platformOs[platform]) !== (negated === "!");
    }

    return value === "UIKit" || value === "AppKit"
      ? (value === "UIKit") !== (negated === "!")
      : undefined;
  });

  if (terms.some((term) => term === false)) {
    return false;
  }

  return terms.every((term) => term === true) ? true : undefined;
};

/**
 * The lines of a Swift file that `platform` compiles, without the indent that swift-format gives the
 * lines inside `#if`. A condition the platform does not decide, such as `DEBUG`, keeps every branch.
 */
export const sourceOn = (platform, source) => {
  const blocks = [];
  const lines = [];

  for (const line of source.split("\n")) {
    const { condition = "", directive } =
      /^\s*#(?<directive>if|elseif|else|endif)\b(?<condition>[^\n]*)$/u.exec(
        line
      )?.groups ?? {};

    if (directive === undefined) {
      if (blocks.every((block) => block.compiled)) {
        const indent = "  ".repeat(blocks.length);
        lines.push(line.startsWith(indent) ? line.slice(indent.length) : line);
      }
    } else if (directive === "endif") {
      blocks.pop();
    } else {
      const before = directive === "if" ? undefined : blocks.pop();

      const holds =
        directive === "else" ? true : conditionHolds(condition, platform);

      blocks.push({
        compiled: before?.decided !== true && holds !== false,
        decided: before?.decided === true || holds === true,
      });
    }
  }

  return lines.join("\n");
};

// Top-level only: a nested type is named through its outer type, which this finds.
const declaration =
  /^(?:@\w+(?:\([^)\n]*\))?\s+)*(?<modifiers>(?:(?:public|private|fileprivate|internal|final|open|nonisolated|indirect)\s+)*)(?:struct|class|enum|protocol|actor|typealias)\s+(?<name>[A-Z]\w*)/gmu;

/** The top-level type names a Swift file declares that other files can use. */
export const declaredTypes = (source) =>
  [...source.matchAll(declaration)].flatMap(({ groups }) =>
    /\b(?:private|fileprivate)\b/u.test(groups.modifiers) ? [] : [groups.name]
  );

const withoutComments = (source) => source.replaceAll(/\/\/[^\n]*/gu, "");

/** True when `test` runs as part of `tests`: listed itself, or its whole target is. */
const covers = (tests, test) =>
  tests.includes(test) || tests.includes(test.split("/")[0]);

/**
 * Each test that a change to an app file reaches but its rules leave out: the file declares a type that a
 * file of another named rule uses, on any platform. The tests of every rule that matches the file count,
 * or of its first fallback when no named rule matches it. `files` maps each app Swift path to its source.
 */
export const scopeProblems = (scope, files) => {
  // A named rule that names a fallback's tests is a catch-all too, so a use in its files asks for nothing.
  const consumerRules = scope.rules.filter(
    (rule) =>
      rule.fallback !== true &&
      !scope.rules.some(
        (other) =>
          other.fallback === true &&
          other.platform === rule.platform &&
          other.tests.length === rule.tests.length &&
          other.tests.every((test) => rule.tests.includes(test))
      )
  );

  const views = Object.keys(platformOs).map((platform) => ({
    files: new Map(
      [...files].map(([path, source]) => {
        const text = sourceOn(platform, source);

        return [
          path,
          { declared: declaredTypes(text), text: withoutComments(text) },
        ];
      })
    ),
    rules: consumerRules.filter((rule) => rule.platform === platform),
  }));

  const problems = [];

  for (const path of files.keys()) {
    const own = rulesOf(scope, path);
    const tests = own.flatMap((rule) => rule.tests);
    const missing = new Map();

    for (const view of views) {
      const { declared: names } = view.files.get(path);

      for (const [other, used] of view.files) {
        const consumers = view.rules.filter(
          (rule) => !own.includes(rule) && matches(rule, other)
        );

        if (other === path || consumers.length === 0) {
          continue;
        }

        for (const name of names) {
          if (
            used.declared.includes(name) ||
            !new RegExp(`\\b${name}\\b`, "u").test(used.text)
          ) {
            continue;
          }

          for (const test of consumers.flatMap((rule) => rule.tests)) {
            if (!(covers(tests, test) || missing.has(test))) {
              missing.set(test, `${name} in ${other}`);
            }
          }
        }
      }
    }

    for (const [test, use] of missing) {
      problems.push(`${path} needs ${test}: ${use} uses a type it declares`);
    }
  }

  return problems;
};

const main = () => {
  const scope = JSON.parse(fs.readFileSync("simulator-scope.json", "utf-8"));

  const tracked = execFileSync("git", ["ls-files"], { encoding: "utf-8" })
    .split("\n")
    .filter((path) => path !== "");

  const files = new Map(
    tracked
      .filter((path) => path.startsWith(APP_DIR) && path.endsWith(".swift"))
      .map((path) => [path, fs.readFileSync(path, "utf-8")])
  );

  const problems = [
    ...deadGlobs(scope, tracked).map(
      (glob) => `${glob} matches no tracked file`
    ),
    ...scopeProblems(scope, files),
  ];

  for (const problem of problems) {
    console.error(`simulator-scope.json: ${problem}`);
  }

  if (problems.length > 0) {
    process.exit(1);
  }

  console.log(
    `simulator-scope.json: every glob matches a file and every rule names the tests its types reach (${files.size} files)`
  );
};

if (process.argv[1] === import.meta.filename) {
  main();
}
