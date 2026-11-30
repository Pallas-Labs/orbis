import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { after, test } from "node:test";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("..", import.meta.url));
const script = path.join(root, "scripts/local-ci.mjs");
const scratch = mkdtempSync(path.join(tmpdir(), "local-ci-"));

after(() => {
  rmSync(scratch, { force: true, recursive: true });
});

// Runs git in the scratch checkout and fails the test if it fails.
const git = (cwd, ...args) => {
  const result = spawnSync("git", args, { cwd, encoding: "utf-8" });
  assert.equal(result.status, 0, result.stderr);
  return result.stdout.trim();
};

// A checkout shaped like the repository: a package.json with a native format command, which
// the leased macOS step runs, and a tracked file under apps/apple.
const checkout = (name) => {
  const dir = path.join(scratch, name);
  mkdirSync(path.join(dir, "apps/apple"), { recursive: true });
  writeFileSync(
    path.join(dir, "package.json"),
    JSON.stringify({ scripts: { "native:format": "true" } })
  );
  writeFileSync(path.join(dir, "apps/apple/marker.txt"), "start\n");
  git(dir, "init", "--quiet");
  git(dir, "add", "--all");
  git(
    dir,
    "-c",
    "user.email=test@example.com",
    "-c",
    "user.name=Test",
    "commit",
    "--quiet",
    "-m",
    "start"
  );
  return dir;
};

// Every command the script runs comes from this directory. `bun run check` changes the
// checkout the way another process in the same worktree would; the rest succeed quietly and
// the gh stub records any call, so a test can tell that no status was posted. The factory stub
// stands in for `factory lease run`, so no test waits on a real Mac lease; it fails when
// LOCAL_CI_TEST_FACTORY is `fail`, and records its call in LOCAL_CI_TEST_FACTORY_LOG.
const bin = (name) => {
  const dir = path.join(scratch, `bin-${name}`);
  mkdirSync(dir, { recursive: true });
  const write = (file, body) => {
    const target = path.join(dir, file);
    writeFileSync(target, `#!/bin/sh\n${body}`);
    chmodSync(target, 0o755);
  };
  write(
    "bun",
    `if [ "$1" = "run" ] && [ "$2" = "check" ]; then
  case "$LOCAL_CI_TEST_MUTATE" in
    dirty) echo changed >> apps/apple/marker.txt ;;
    commit)
      echo changed >> apps/apple/marker.txt
      git add --all
      git -c user.email=test@example.com -c user.name=Test commit --quiet -m mid-run
      ;;
  esac
fi
exit 0
`
  );
  write("bunx", "exit 0\n");
  write(
    "sh",
    'case "$*" in\n  *"command -v ffprobe"*) exit 0 ;;\nesac\ncat > /dev/null\nexit 0\n'
  );
  write(
    "factory",
    'if [ -n "$LOCAL_CI_TEST_FACTORY_LOG" ]; then echo "$@" >> "$LOCAL_CI_TEST_FACTORY_LOG"; fi\nif [ "$LOCAL_CI_TEST_FACTORY" = "fail" ]; then exit 1; fi\nexit 0\n'
  );
  write("gh", 'echo "$@" >> "$LOCAL_CI_TEST_GH_LOG"\nexit 0\n');
  return dir;
};

const run = (dir, binDir, env, args = []) =>
  spawnSync(process.execPath, [script, ...args], {
    cwd: dir,
    encoding: "utf-8",
    env: {
      ...process.env,
      FACTORY_CLI: path.join(binDir, "factory"),
      PATH: `${binDir}:${process.env.PATH}`,
      ...env,
    },
  });

test("a tracked file that changes mid-run exits 1 and posts no status", () => {
  const dir = checkout("dirty");
  const ghLog = path.join(scratch, "gh-dirty.log");
  const result = run(dir, bin("dirty"), {
    LOCAL_CI_TEST_GH_LOG: ghLog,
    LOCAL_CI_TEST_MUTATE: "dirty",
  });
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /No status posted/u);
  assert.notEqual(git(dir, "status", "--porcelain"), "");
  assert.equal(existsSync(ghLog), false);
});

test("a HEAD that moves mid-run exits 1 and posts no status", () => {
  const dir = checkout("commit");
  const start = git(dir, "rev-parse", "HEAD");
  const ghLog = path.join(scratch, "gh-commit.log");
  const result = run(dir, bin("commit"), {
    LOCAL_CI_TEST_GH_LOG: ghLog,
    LOCAL_CI_TEST_MUTATE: "commit",
  });
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /No status posted/u);
  assert.notEqual(git(dir, "rev-parse", "HEAD"), start);
  assert.equal(existsSync(ghLog), false);
});

test("a leased Mac step that fails exits 1 and posts no status", () => {
  const dir = checkout("lease-fails");
  const ghLog = path.join(scratch, "gh-lease.log");
  const result = run(dir, bin("lease"), {
    LOCAL_CI_TEST_FACTORY: "fail",
    LOCAL_CI_TEST_GH_LOG: ghLog,
    LOCAL_CI_TEST_MUTATE: "none",
  });
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /failed at macos on a leased Mac/u);
  assert.match(result.stderr, /No status posted/u);
  assert.equal(existsSync(ghLog), false);
});

// Marks the starting commit as the base branch, then commits one new file on top, as a PR does.
const branch = (dir, file) => {
  git(dir, "branch", "base");
  mkdirSync(path.dirname(path.join(dir, file)), { recursive: true });
  writeFileSync(path.join(dir, file), "change\n");
  git(dir, "add", "--all");
  git(
    dir,
    "-c",
    "user.email=test@example.com",
    "-c",
    "user.name=Test",
    "commit",
    "--quiet",
    "-m",
    "change"
  );
};

test("a diff with no Apple file takes no Mac lease and posts the skip", () => {
  const dir = checkout("web-only");
  branch(dir, "apps/web/src/page.ts");
  const ghLog = path.join(scratch, "gh-web-only.log");
  const factoryLog = path.join(scratch, "factory-web-only.log");
  const result = run(
    dir,
    bin("web-only"),
    {
      LOCAL_CI_TEST_FACTORY_LOG: factoryLog,
      LOCAL_CI_TEST_GH_LOG: ghLog,
      LOCAL_CI_TEST_MUTATE: "none",
    },
    ["--base", "base"]
  );
  assert.equal(result.status, 0, result.stderr);
  assert.equal(existsSync(factoryLog), false);
  assert.match(result.stdout, /\[macos\] skipped: no change to apps\/apple\//u);
  const posts = readFileSync(ghLog, "utf-8");
  assert.match(posts, /context=verify/u);
  // GitHub refuses a status description over 140 characters (PAL-3303).
  const descriptions = [
    ...posts.matchAll(/description=(?<text>.*?) --silent/gu),
  ].map((match) => match.groups.text);
  assert.equal(descriptions.length, 2);
  for (const description of descriptions) {
    assert.match(description, /macOS checks skipped/u);
    assert.ok(description.length <= 140, description);
  }
});

test("a diff that changes apps/apple still runs the macOS checks on a leased Mac", () => {
  const dir = checkout("apple");
  branch(dir, "apps/apple/Orbis/View.swift");
  const ghLog = path.join(scratch, "gh-apple.log");
  const factoryLog = path.join(scratch, "factory-apple.log");
  const result = run(
    dir,
    bin("apple"),
    {
      LOCAL_CI_TEST_FACTORY_LOG: factoryLog,
      LOCAL_CI_TEST_GH_LOG: ghLog,
      LOCAL_CI_TEST_MUTATE: "none",
    },
    ["--base", "base"]
  );
  assert.equal(result.status, 0, result.stderr);
  assert.match(readFileSync(factoryLog, "utf-8"), /lease run --needs xcode/u);
  assert.match(readFileSync(ghLog, "utf-8"), /macOS checks on a leased Mac/u);
});

test("a HEAD with no change from the base still runs the macOS checks", () => {
  const dir = checkout("no-diff");
  git(dir, "branch", "base");
  const factoryLog = path.join(scratch, "factory-no-diff.log");
  const result = run(
    dir,
    bin("no-diff"),
    {
      LOCAL_CI_TEST_FACTORY_LOG: factoryLog,
      LOCAL_CI_TEST_GH_LOG: path.join(scratch, "gh-no-diff.log"),
      LOCAL_CI_TEST_MUTATE: "none",
    },
    ["--base", "base"]
  );
  assert.equal(result.status, 0, result.stderr);
  assert.match(readFileSync(factoryLog, "utf-8"), /lease run --needs xcode/u);
});

// The app target and OrbisTests compile only in an Xcode build, which the package tests never
// start (PAL-3270). A diff under apps/apple runs the macOS unit lane in the same lease; a diff
// that reaches the macOS lane only through package.json keeps the package-only step.
test("a diff that changes the app builds and tests it in the leased Mac step", () => {
  const dir = checkout("app-build");
  branch(dir, "apps/apple/Orbis/AppModel.swift");
  const factoryLog = path.join(scratch, "factory-app-build.log");
  const result = run(
    dir,
    bin("app-build"),
    {
      LOCAL_CI_TEST_FACTORY_LOG: factoryLog,
      LOCAL_CI_TEST_GH_LOG: path.join(scratch, "gh-app-build.log"),
      LOCAL_CI_TEST_MUTATE: "none",
    },
    ["--base", "base"]
  );
  assert.equal(result.status, 0, result.stderr);
  assert.match(
    readFileSync(factoryLog, "utf-8"),
    /native-lanes\.mjs --unit --macos --unsigned/u
  );
  // No OrbisTests test fails on main, so the lane skips none (PAL-3275).
  assert.doesNotMatch(readFileSync(factoryLog, "utf-8"), /--skip /u);
});

test("a diff that changes only package.json leaves the app build out", () => {
  const dir = checkout("package-only");
  git(dir, "branch", "base");
  writeFileSync(
    path.join(dir, "package.json"),
    JSON.stringify({ scripts: { "native:format": "true", other: "true" } })
  );
  git(
    dir,
    "-c",
    "user.email=test@example.com",
    "-c",
    "user.name=Test",
    "commit",
    "--quiet",
    "--all",
    "-m",
    "change"
  );
  const factoryLog = path.join(scratch, "factory-package-only.log");
  const result = run(
    dir,
    bin("package-only"),
    {
      LOCAL_CI_TEST_FACTORY_LOG: factoryLog,
      LOCAL_CI_TEST_GH_LOG: path.join(scratch, "gh-package-only.log"),
      LOCAL_CI_TEST_MUTATE: "none",
    },
    ["--base", "base"]
  );
  assert.equal(result.status, 0, result.stderr);
  const call = readFileSync(factoryLog, "utf-8");
  assert.match(call, /lease run --needs xcode/u);
  assert.doesNotMatch(call, /native-lanes/u);
});
