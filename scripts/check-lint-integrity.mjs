// The lint integrity check (PAL-2466, PAL-3243), ported from the factory's
// `scripts/check-lint-integrity.ts`, after K-Mistele/anti-slop's `integrity`. With no network, it
// compares the working tree with its merge base on main and fails a branch that weakens the checks
// themselves. A finding is one of:
//
// - a rule of `oxlint.config.ts` (its presets included) that the branch turns off, lowers or drops
//   from an override, an `ignorePatterns` entry it adds, or a JS plugin it removes. It loads both
//   configs, so a spread or a computed rule counts; an override is known by its `files` and
//   `excludeFiles`, so moving one also counts.
// - a file added to `scripts/lint-rules.baseline.json` for a rule the base already ran;
// - a task that the branch drops from the root `check` or `check:commit` script, a check script
//   that it removes from any workspace's `package.json`, a `--deny-warnings` it drops, or a flag
//   that hides failures (`|| true`, `--passWithNoTests`). A check script is `check`,
//   `check:commit`, `check:force`, `ci`, or one that `check` runs as a Turbo task;
// - an added lint, TypeScript or Effect diagnostic suppression with no reason, or an added skipped
//   or focused test with no `quarantine:` comment.
//
// A commit between the merge base and HEAD with a `Lint-weakened: <why>` trailer accepts the
// findings present at that commit: they print, and the check passes. A finding that a later commit
// adds fails until a trailer on that commit or a later one names it (PAL-3301). The trailer in the
// message of the commit being made, which the `commit-msg` hook names in `ORBIS_COMMIT_MSG_FILE`,
// accepts the findings of the working tree. `bun run check` and
// the pre-push hook run it. It runs on Bun, which loads both TypeScript configs.
//
//   bun scripts/check-lint-integrity.mjs            base: origin/main
//   ORBIS_INTEGRITY_BASE=origin/x bun scripts/check-lint-integrity.mjs
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, rmSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const root = path.resolve(import.meta.dirname, "..");
const baselineFile = "scripts/lint-rules.baseline.json";

// --- The resolved Oxlint config ---

const levelSeverity = (level) => {
  if (level === "error" || level === "deny" || level === 2) {
    return 2;
  }

  return level === "warn" || level === 1 ? 1 : 0;
};

/** A rule's severity as Oxlint reads it, from `"error"`, `2` or `["error", {…options}]`. */
export const severityOf = (setting) =>
  levelSeverity(Array.isArray(setting) ? setting[0] : setting);

/** Each rule setting, keyed by where it applies and the rule; a later setting wins, as in Oxlint. */
export const ruleSettings = (config, scope = "root") => {
  const settings = new Map();

  for (const [index, preset] of (config.extends ?? []).entries()) {
    for (const [key, severity] of ruleSettings(
      preset,
      `${scope} extends[${index}]`
    )) {
      settings.set(key, severity);
    }
  }

  for (const [rule, value] of Object.entries(config.rules ?? {})) {
    settings.set(`${scope}\t${rule}`, severityOf(value));
  }

  for (const override of config.overrides ?? []) {
    const where = `${scope} override ${JSON.stringify({
      excludeFiles: override.excludeFiles ?? [],
      files: override.files ?? [],
    })}`;

    for (const [rule, value] of Object.entries(override.rules ?? {})) {
      settings.set(`${where}\t${rule}`, severityOf(value));
    }
  }

  return settings;
};

const pluginNames = (config) =>
  new Set([
    // An entry is a specifier string or `{ name, specifier }`; a string has no `name`.
    ...(config.jsPlugins ?? []).map((plugin) => plugin.name ?? plugin),
    ...(config.overrides ?? []).flatMap((override) => [
      ...pluginNames(override),
    ]),
    ...(config.extends ?? []).flatMap((preset) => [...pluginNames(preset)]),
  ]);

const ignores = (config) =>
  new Set([
    ...(config.ignorePatterns ?? []),
    ...(config.extends ?? []).flatMap((preset) => [...ignores(preset)]),
  ]);

export const configFindings = (base, head) => {
  const file = "oxlint.config.ts";
  const before = ruleSettings(base);
  const after = ruleSettings(head);
  const findings = [];

  for (const [key, severity] of before) {
    const [where, rule] = key.split("\t");
    const now = after.get(key);

    if (severity > 0 && now === undefined) {
      findings.push({ file, message: `${rule} is gone from ${where}` });
    } else if (now !== undefined && now < severity) {
      findings.push({
        file,
        message: `${rule} drops from ${severity} to ${now} in ${where}`,
      });
    }
  }

  for (const [key, severity] of after) {
    const [where, rule] = key.split("\t");

    if (severity === 0 && !before.has(key)) {
      findings.push({ file, message: `${rule} is turned off in ${where}` });
    }
  }

  const ignoredBefore = ignores(base);

  for (const pattern of ignores(head)) {
    if (!ignoredBefore.has(pattern)) {
      findings.push({ file, message: `ignorePatterns adds ${pattern}` });
    }
  }

  const pluginsAfter = pluginNames(head);

  for (const plugin of pluginNames(base)) {
    if (!pluginsAfter.has(plugin)) {
      findings.push({ file, message: `the JS plugin ${plugin} is gone` });
    }
  }

  return findings;
};

/** Every rule the config turns on somewhere. */
export const enabledRules = (config) =>
  new Set(
    [...ruleSettings(config)].flatMap(([key, severity]) =>
      severity > 0 ? [key.split("\t")[1] ?? ""] : []
    )
  );

// --- The rule baseline ---

export const baselineFindings = (base, head, ranBefore) =>
  Object.entries(head).flatMap(([rule, files]) =>
    ranBefore.has(rule)
      ? files
          .filter((file) => !(base[rule] ?? []).includes(file))
          .map((file) => ({
            file: baselineFile,
            message: `${file} joins the baseline of ${rule}, which already ran; fix the hit instead`,
          }))
      : []
  );

// --- package.json scripts ---

/**
 * What a `check` script runs: each `turbo run` step's task names, and each other step whole.
 * `turbo run lint test --continue && turbo run e2e` runs `lint`, `test` and `e2e`.
 */
export const checkSteps = (script) =>
  script
    .split("&&")
    .map((step) => step.trim())
    .filter((step) => step !== "")
    .flatMap((step) => {
      const words = step.split(/\s+/u);

      if (words[0] !== "turbo" || words[1] !== "run") {
        return [step];
      }

      return words.slice(2).filter((word) => !word.startsWith("-"));
    });

const hidingFlags = ["|| true", "--passWithNoTests", "--no-verify", "--silent"];

/**
 * Findings for the scripts of each `package.json`, keyed by its path. The root's `check` names the
 * check tasks; a workspace script of that name is a check script too.
 */
export const scriptFindings = (base, head) => {
  const findings = [];
  const tasks = new Set(checkSteps(base["package.json"]?.check ?? ""));

  for (const name of ["check", "check:commit"]) {
    const after = checkSteps(head["package.json"]?.[name] ?? "");

    for (const step of new Set(
      checkSteps(base["package.json"]?.[name] ?? "")
    )) {
      if (!after.includes(step)) {
        findings.push({
          file: "package.json",
          message: `${name} no longer runs \`${step}\``,
        });
      }
    }
  }

  const isCheckScript = (name) =>
    ["check", "check:commit", "check:force", "ci"].includes(name) ||
    tasks.has(name);

  for (const [file, scripts] of Object.entries(base)) {
    for (const [name, before] of Object.entries(scripts)) {
      if (!isCheckScript(name)) {
        continue;
      }

      const after = head[file]?.[name];

      if (after === undefined) {
        findings.push({ file, message: `the script ${name} is gone` });
        continue;
      }

      if (
        before.includes("--deny-warnings") &&
        !after.includes("--deny-warnings")
      ) {
        findings.push({ file, message: `${name} drops --deny-warnings` });
      }

      for (const flag of hidingFlags) {
        if (after.includes(flag) && !before.includes(flag)) {
          findings.push({ file, message: `${name} adds \`${flag}\`` });
        }
      }
    }
  }

  return findings;
};

// --- Added lines ---

const sourceFile = /\.(?:[cm]?[jt]sx?)$/u;
const testFile = /(?:\/__tests__\/|\/e2e\/|\.(?:test|spec)\.[cm]?[jt]sx?$)/u;

// Fixtures hold deliberate findings for the rules' own tests.
const fixtureDir = /(?:^|\/)fixtures\//u;

/** Whether `index` falls inside a string that opens earlier on the line. */
const insideString = (line, index) => {
  let quote;

  for (let position = 0; position < index; position += 1) {
    const char = line[position];

    if (quote !== undefined) {
      if (char === "\\") {
        position += 1;
      } else if (char === quote) {
        quote = undefined;
      }
    } else if (char === '"' || char === "'" || char === "`") {
      quote = char;
    }
  }

  return quote !== undefined;
};

const lintDirective =
  /(?:\/\/|\/\*)\s*(?<kind>(?:oxlint|eslint)-disable(?:-next-line|-line)?|@effect-diagnostics(?:-next-line)?)(?<rest>[^\n]*?)(?:\*\/|$)/gu;

const tsDirective =
  /\/\/\s*@ts-(?<kind>ignore|nocheck|expect-error)(?<rest>.*)$/gu;

const skippedTest =
  /\b(?:it|test|describe|suite)(?:\.\w+)*\.(?<modifier>skip|only|todo)\s*\(/u;

/** Findings on one added line; `above` is the line before it in the new file. */
export const lineFindings = (file, line, text, above) => {
  if (!sourceFile.test(file) || fixtureDir.test(file)) {
    return [];
  }

  const findings = [];

  for (const match of text.matchAll(lintDirective)) {
    if (insideString(text, match.index)) {
      continue;
    }

    if (!/(?:^|\s)--\s*\S/u.test(match.groups.rest)) {
      findings.push({
        file,
        line,
        message: `${match.groups.kind} with no \` -- <reason>\``,
      });
    }
  }

  for (const match of text.matchAll(tsDirective)) {
    if (insideString(text, match.index)) {
      continue;
    }

    if (!/[A-Za-z]{3,}/u.test(match.groups.rest)) {
      findings.push({
        file,
        line,
        message: `@ts-${match.groups.kind} with no reason`,
      });
    }
  }

  const skipped = skippedTest.exec(text);

  if (
    testFile.test(file) &&
    skipped !== null &&
    !insideString(text, skipped.index) &&
    !/quarantine:/u.test(`${above}\n${text}`)
  ) {
    findings.push({
      file,
      line,
      message: `a test marked .${skipped.groups.modifier} with no \`// quarantine: PAL-N <why>\` above it`,
    });
  }

  return findings;
};

/** The added lines of a zero-context `git diff`, with their line numbers in the new file. */
export const addedLines = (diff) => {
  const added = [];
  let file = "";
  let line = 0;

  for (const text of diff.split("\n")) {
    if (text.startsWith("+++ ")) {
      file = text.startsWith("+++ b/") ? text.slice(6) : "";
      continue;
    }

    const hunk = /^@@ -\d+(?:,\d+)? \+(?<start>\d+)(?:,\d+)? @@/u.exec(text);

    if (hunk !== null) {
      line = Number(hunk.groups.start);
      continue;
    }

    if (file === "" || text.startsWith("--- ")) {
      continue;
    }

    if (text.startsWith("+")) {
      added.push({ file, line, text: text.slice(1) });
      line += 1;
    }
  }

  return added;
};

/**
 * The package a failed import names when it cannot be found. A branch that removes a lint plugin's
 * package cannot load the base's config, which imports it, with the branch's `node_modules`.
 */
export const missingModuleOf = (message) =>
  /Cannot find (?:module|package) '(?<name>[^']+)'/u.exec(message)?.groups
    ?.name;

// --- Running it ---

const git = (args) => {
  const result = spawnSync("git", args, {
    cwd: root,
    encoding: "utf-8",
    maxBuffer: 256 * 1024 * 1024,
  });

  if (result.status !== 0) {
    throw new Error(`git ${args.join(" ")}: ${result.stderr.trim()}`);
  }

  return result.stdout;
};

const showAt = (base, file) => {
  const result = spawnSync("git", ["show", `${base}:${file}`], {
    cwd: root,
    encoding: "utf-8",
    maxBuffer: 64 * 1024 * 1024,
  });

  return result.status === 0 ? result.stdout : undefined;
};

/** Loads a config module with the rule baseline off, so its overrides are not counted. */
const loadConfig = async (file) => {
  process.env.ORBIS_LINT_BASELINE = "off";
  const loaded = await import(`${pathToFileURL(file).href}?t=${Date.now()}`);

  return loaded.default;
};

/** The config at a commit, or in the working tree when `rev` is undefined. */
const loadConfigAt = async (rev) => {
  if (rev === undefined) {
    return await loadConfig(path.join(root, "oxlint.config.ts"));
  }

  if (showAt(rev, "oxlint.config.ts") === undefined) {
    return {};
  }

  // The commit's config with the files it imports, under `node_modules/.cache`: its packages
  // resolve from the repo's `node_modules`, and `oxlint .` and `oxfmt --check .`, which run beside
  // this check in `bun run check`, never read it. Each commit gets its own folder, because Bun
  // caches each imported file by its path.
  const dir = path.join(
    root,
    "node_modules/.cache",
    `lint-integrity-${process.pid}-${rev}`
  );

  mkdirSync(dir, { recursive: true });

  try {
    const paths = git([
      "ls-tree",
      "--name-only",
      rev,
      "--",
      "oxlint.config.ts",
      "lint-plugins",
      baselineFile,
    ])
      .split("\n")
      .filter((line) => line !== "");

    const archive = spawnSync(
      "git",
      ["archive", "--format=tar", rev, ...paths],
      { cwd: root, maxBuffer: 256 * 1024 * 1024 }
    );

    const untar = spawnSync("tar", ["-x", "-C", dir], {
      input: archive.stdout,
    });

    if (archive.status !== 0 || untar.status !== 0) {
      throw new Error(`cannot extract the config of ${rev}`);
    }

    return await loadConfig(path.join(dir, "oxlint.config.ts"));
  } finally {
    rmSync(dir, { force: true, recursive: true });
  }
};

/**
 * The base's config, or none and one finding when a package it imports is gone from the branch;
 * then the compared commit's own config stands in for it, so only that finding needs a
 * `Lint-weakened` reason.
 */
const baseConfigOf = async (base) => {
  try {
    return { config: await loadConfigAt(base), findings: [] };
  } catch (error) {
    const missing = missingModuleOf(String(error));

    if (missing === undefined) {
      throw error;
    }

    return {
      config: undefined,
      findings: [
        {
          file: "oxlint.config.ts",
          message: `the base config imports ${missing}, which this branch removes, so its rules are not compared`,
        },
      ],
    };
  }
};

const jsonAt = (text) => (text === undefined ? {} : JSON.parse(text));

const readHead = (file) =>
  existsSync(path.join(root, file))
    ? readFileSync(path.join(root, file), "utf-8")
    : undefined;

/** A file at a commit, or in the working tree when `rev` is undefined. */
const readAt = (rev, file) =>
  rev === undefined ? readHead(file) : showAt(rev, file);

/** The scripts of each tracked `package.json`, at `base` and at `rev`. */
const scriptsAt = (base, rev) => {
  const files = git(["ls-files", "--", "package.json", "*/package.json"])
    .split("\n")
    .filter((file) => file !== "" && !file.includes("node_modules/"));

  const head = Object.fromEntries(
    files.map((file) => [file, jsonAt(readAt(rev, file)).scripts ?? {}])
  );

  const before = Object.fromEntries(
    files.map((file) => [file, jsonAt(showAt(base, file)).scripts ?? {}])
  );

  return { before, head };
};

/**
 * Every finding at `rev`, or in the working tree when `rev` is undefined, against `base`. When the
 * config at a commit cannot load, it gives no config findings, so its trailer accepts none.
 */
const findingsAt = async (base, baseConfig, rev) => {
  let config;

  try {
    config = await loadConfigAt(rev);
  } catch (error) {
    if (rev === undefined) {
      throw error;
    }
  }

  const configured =
    config === undefined
      ? []
      : [
          ...baseConfig.findings,
          ...configFindings(baseConfig.config ?? config, config),
          ...baselineFindings(
            jsonAt(showAt(base, baselineFile)),
            jsonAt(readAt(rev, baselineFile)),
            enabledRules(baseConfig.config ?? config)
          ),
        ];

  // Each file is read once: at a commit, each read is a `git show`.
  const lines = new Map();

  const fileLines = (file) => {
    if (!lines.has(file)) {
      lines.set(file, (readAt(rev, file) ?? "").split("\n"));
    }

    return lines.get(file);
  };

  const scripts = scriptsAt(base, rev);

  return [
    ...configured,
    ...scriptFindings(scripts.before, scripts.head),
    ...addedLines(
      git([
        "diff",
        "--unified=0",
        "--no-color",
        "--no-ext-diff",
        base,
        ...(rev === undefined ? [] : [rev]),
      ])
    ).flatMap((added) =>
      lineFindings(
        added.file,
        added.line,
        added.text,
        fileLines(added.file)[added.line - 2] ?? ""
      ).map((finding) => ({ ...finding, text: added.text }))
    ),
  ];
};

/**
 * A finding's identity across commits: its file and message, and for an added line its text, not
 * its number, which later lines move.
 */
const findingKey = (finding) =>
  [finding.file, finding.message, finding.text?.trim() ?? ""].join("\t");

/**
 * The findings that no accepted set covers. Each set is the findings at one commit with a
 * `Lint-weakened` trailer; a finding counts once per copy, so a second copy of an accepted line
 * is new.
 */
export const unacceptedFindings = (findings, acceptedSets) => {
  const allowed = new Map();

  for (const set of acceptedSets) {
    const counts = new Map();

    for (const finding of set) {
      const key = findingKey(finding);
      counts.set(key, (counts.get(key) ?? 0) + 1);
    }

    for (const [key, count] of counts) {
      allowed.set(key, Math.max(allowed.get(key) ?? 0, count));
    }
  }

  return findings.filter((finding) => {
    const key = findingKey(finding);
    const left = allowed.get(key) ?? 0;
    allowed.set(key, left - 1);

    return left <= 0;
  });
};

/** The `Lint-weakened:` values in one message, as `git interpret-trailers` reads its trailers. */
export const weakenedReasons = (trailers) =>
  trailers
    .split("\n")
    .flatMap((line) => {
      const match = /^Lint-weakened:\s*(?<why>.*)$/iu.exec(line);

      return match === null ? [] : [match.groups.why.trim()];
    })
    .filter((why) => why !== "");

/**
 * The commits between the base and HEAD with a `Lint-weakened` trailer, and the commit being made
 * when its message has one: the `commit-msg` hook names its file in `ORBIS_COMMIT_MSG_FILE`. A
 * `rev` of undefined is the working tree.
 */
const acceptingCommits = (base) => {
  const committed = git([
    "log",
    "--format=%H%x00%(trailers:key=Lint-weakened,valueonly,separator=%x3B )%x1e",
    `${base}..HEAD`,
  ])
    .split("\u001E")
    .map((record) => record.trim().split("\0"))
    .filter(([, why]) => (why ?? "").trim() !== "")
    .map(([rev, why]) => ({ rev, why: why.trim() }));

  const pending = process.env.ORBIS_COMMIT_MSG_FILE;

  const reasons =
    pending === undefined || pending === ""
      ? []
      : weakenedReasons(git(["interpret-trailers", "--parse", pending]));

  return reasons.length === 0
    ? committed
    : [...committed, { rev: undefined, why: reasons.join("; ") }];
};

const printFindings = (findings, print) => {
  for (const finding of findings) {
    const where =
      finding.line === undefined
        ? finding.file
        : `${finding.file}:${finding.line}`;

    print(`${where}: ${finding.message}`);
  }
};

const main = async () => {
  const ref = process.env.ORBIS_INTEGRITY_BASE ?? "origin/main";
  const base = git(["merge-base", ref, "HEAD"]).trim();
  const baseConfig = await baseConfigOf(base);
  const findings = await findingsAt(base, baseConfig);
  console.log(`lint-integrity: compared with ${ref} at ${base.slice(0, 12)}`);

  if (findings.length === 0) {
    console.log("lint-integrity: no check is weaker");

    return 0;
  }

  const accepting = acceptingCommits(base);
  const acceptedSets = [];

  for (const { rev } of accepting) {
    acceptedSets.push(
      rev === undefined
        ? findings
        : // oxlint-disable-next-line no-await-in-loop -- each commit's config loads in turn; a branch holds few trailers
          await findingsAt(base, baseConfig, rev)
    );
  }

  const open = unacceptedFindings(findings, acceptedSets);
  const accepted = findings.filter((finding) => !open.includes(finding));

  if (accepted.length > 0) {
    printFindings(accepted, console.log);
    console.log(
      `lint-integrity: accepted by Lint-weakened: ${accepting.map(({ why }) => why).join("; ")}`
    );
  }

  if (open.length === 0) {
    return 0;
  }

  printFindings(open, console.error);
  console.error(
    "lint-integrity: fix each finding above, or name why in a `Lint-weakened: <why>` trailer on the commit that adds it or a later one. A trailer accepts only the findings present at its commit."
  );

  return 1;
};

if (import.meta.main) {
  process.exitCode = await main();
}
