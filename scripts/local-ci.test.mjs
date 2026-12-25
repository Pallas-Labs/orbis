import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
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

// The scripts the run reads from package.json: the native format command the leased macOS step
// runs, and `check` as turbo runs joined by `&&`, as the repository's is.
const CHECKOUT_SCRIPTS = {
  check: "turbo run lint && turbo run e2e",
  "native:format": "true",
};

// A checkout shaped like the repository: a package.json with those scripts and a tracked file
// under apps/apple.
const checkout = (name) => {
  const dir = path.join(scratch, name);
  mkdirSync(path.join(dir, "apps/apple"), { recursive: true });
  writeFileSync(
    path.join(dir, "package.json"),
    JSON.stringify({ scripts: CHECKOUT_SCRIPTS })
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

// Every command the script runs comes from this directory. The last part of `bun run check`
// (`turbo run e2e`, through the sh stub) changes the checkout the way another process in the
// same worktree would; the rest succeed quietly and
// the gh stub records any call, so a test can tell that no status was posted. The factory stub
// stands in for `factory lease run` and `factory metrics record-budget`, so no test waits on a
// real Mac lease or writes a real reading; it exits 1 when LOCAL_CI_TEST_FACTORY is `fail`, or 75
// when it is `75` (no Mac came free), and records its call in LOCAL_CI_TEST_FACTORY_LOG. The bunx
// stub records its call in
// LOCAL_CI_TEST_BUNX_LOG. The OrbisKit tests and `bun run check` fail
// when LOCAL_CI_TEST_KIT and LOCAL_CI_TEST_CHECK are `fail`. The gh stub answers
// the repository name without recording it, or fails when LOCAL_CI_TEST_GH is `no-repo`; its status
// post fails when LOCAL_CI_TEST_GH is `fail`, or `unpushed` for a commit GitHub does not have. The
// agent-feedback stub records its call in LOCAL_CI_TEST_FEEDBACK_LOG.
const bin = (name) => {
  const dir = path.join(scratch, `bin-${name}`);
  mkdirSync(dir, { recursive: true });

  const write = (file, body) => {
    const target = path.join(dir, file);
    writeFileSync(target, `#!/bin/sh\n${body}`);
    chmodSync(target, 0o755);
  };

  write("bun", "exit 0\n");
  write(
    "bunx",
    'if [ -n "$LOCAL_CI_TEST_BUNX_LOG" ]; then echo "$@" >> "$LOCAL_CI_TEST_BUNX_LOG"; fi\nexit 0\n'
  );
  write(
    "sh",
    `if [ -n "$LOCAL_CI_TEST_ORDER_LOG" ]; then echo "start $*" >> "$LOCAL_CI_TEST_ORDER_LOG"; fi
case "$*" in
  *"command -v ffprobe"*) exit 0 ;;
  *"swift test --package-path apps/apple/OrbisKit")
    if [ -n "$LOCAL_CI_TEST_FIFO" ]; then timeout 30 /bin/sh -c 'echo kit > "$LOCAL_CI_TEST_FIFO"' || exit 1; fi
    [ "$LOCAL_CI_TEST_KIT" = "fail" ] && exit 1
    ;;
  *"turbo run lint")
    if [ -n "$LOCAL_CI_TEST_FIFO" ]; then timeout 30 head -n 1 "$LOCAL_CI_TEST_FIFO" > /dev/null || exit 1; fi
    [ "$LOCAL_CI_TEST_CHECK" = "fail" ] && exit 1
    ;;
  *"turbo run e2e")
    case "$LOCAL_CI_TEST_MUTATE" in
      dirty) echo changed >> apps/apple/marker.txt ;;
      commit)
        echo changed >> apps/apple/marker.txt
        git add --all
        git -c user.email=test@example.com -c user.name=Test commit --quiet -m mid-run
        ;;
    esac
    ;;
esac
cat > /dev/null
if [ -n "$LOCAL_CI_TEST_ORDER_LOG" ]; then echo "end $*" >> "$LOCAL_CI_TEST_ORDER_LOG"; fi
exit 0
`
  );
  write(
    "factory",
    'if [ -n "$LOCAL_CI_TEST_FACTORY_LOG" ]; then echo "$@" >> "$LOCAL_CI_TEST_FACTORY_LOG"; fi\ncase "$LOCAL_CI_TEST_FACTORY" in\n  fail) exit 1 ;;\n  75) exit 75 ;;\nesac\nexit 0\n'
  );
  write(
    "gh",
    `case "$*" in
  *full_name*)
    if [ "$LOCAL_CI_TEST_GH" = "no-repo" ]; then echo '{"message":"refused"}'; echo refused >&2; exit 1; fi
    echo Pallas-Labs/orbis
    exit 0
    ;;
esac
echo "$@" >> "$LOCAL_CI_TEST_GH_LOG"
case "$LOCAL_CI_TEST_GH" in
  fail) echo refused >&2; exit 1 ;;
  unpushed) echo "gh: No commit found for SHA: 0 (HTTP 422)" >&2; exit 1 ;;
esac
exit 0
`
  );
  write(
    "heavy-slot",
    'shift\nif [ -n "$LOCAL_CI_TEST_ORDER_LOG" ]; then echo "place taken" >> "$LOCAL_CI_TEST_ORDER_LOG"; fi\n"$@"\nif [ -n "$LOCAL_CI_TEST_ORDER_LOG" ]; then echo "place free" >> "$LOCAL_CI_TEST_ORDER_LOG"; fi\n'
  );
  write(
    "agent-feedback",
    'if [ -n "$LOCAL_CI_TEST_FEEDBACK_LOG" ]; then echo "$@" >> "$LOCAL_CI_TEST_FEEDBACK_LOG"; fi\nexit 0\n'
  );

  return dir;
};

const run = (dir, binDir, env, args = []) =>
  spawnSync(process.execPath, [script, ...args], {
    cwd: dir,
    encoding: "utf-8",
    env: {
      ...process.env,
      AGENT_FEEDBACK: path.join(binDir, "agent-feedback"),
      FACTORY_CLI: path.join(binDir, "factory"),
      HEAVY_SLOT: path.join(binDir, "heavy-slot"),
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

test("a leased Mac wait that ends with no Mac exits 75 when the other checks pass", () => {
  const dir = checkout("lease-timeout");
  const ghLog = path.join(scratch, "gh-lease-timeout.log");

  const result = run(dir, bin("lease-timeout"), {
    LOCAL_CI_TEST_FACTORY: "75",
    LOCAL_CI_TEST_GH_LOG: ghLog,
    LOCAL_CI_TEST_MUTATE: "none",
  });

  assert.equal(result.status, 75, result.stderr);
  assert.match(
    result.stderr,
    /macOS checks did not run because no Mac came free/u
  );
  assert.match(result.stderr, /No status posted/u);
  assert.equal(existsSync(ghLog), false);
});

test("a leased Mac wait that ends with no Mac exits 1 when another check fails too", () => {
  const dir = checkout("lease-timeout-checks-fail");
  const ghLog = path.join(scratch, "gh-lease-timeout-checks-fail.log");

  const result = run(dir, bin("lease-timeout-checks-fail"), {
    LOCAL_CI_TEST_CHECK: "fail",
    LOCAL_CI_TEST_FACTORY: "75",
    LOCAL_CI_TEST_GH_LOG: ghLog,
    LOCAL_CI_TEST_MUTATE: "none",
  });

  assert.equal(result.status, 1, result.stderr);
  assert.match(
    result.stderr,
    /failed at checks: bun run check, part 1 of 2: turbo run lint; macos on a leased Mac/u
  );
  assert.doesNotMatch(result.stderr, /no Mac came free/u);
  assert.equal(existsSync(ghLog), false);
});

test("a leased Mac step that exits 1 exits 1 and posts no status", () => {
  const dir = checkout("lease-exit-1");
  const ghLog = path.join(scratch, "gh-lease-exit-1.log");

  const result = run(dir, bin("lease-exit-1"), {
    LOCAL_CI_TEST_FACTORY: "fail",
    LOCAL_CI_TEST_GH_LOG: ghLog,
    LOCAL_CI_TEST_MUTATE: "none",
  });

  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /failed at macos on a leased Mac/u);
  assert.doesNotMatch(result.stderr, /no Mac came free/u);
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
  assert.doesNotMatch(readFileSync(factoryLog, "utf-8"), /lease/u);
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
  // The step needs this much of the MacBook's hours, not the 90 minutes of a lease that says nothing.
  assert.match(
    readFileSync(factoryLog, "utf-8"),
    /lease run --needs xcode --expect 20m /u
  );
  // No OrbisTests test fails on main, so the lane skips none (PAL-3275).
  assert.doesNotMatch(readFileSync(factoryLog, "utf-8"), /--skip /u);
});

test("a diff that changes only package.json leaves the app build out", () => {
  const dir = checkout("package-only");
  git(dir, "branch", "base");
  writeFileSync(
    path.join(dir, "package.json"),
    JSON.stringify({ scripts: { ...CHECKOUT_SCRIPTS, other: "true" } })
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

test("a passing run records the Linux lane's time as perf.budget check.duration", () => {
  const dir = checkout("budget");
  branch(dir, "apps/web/src/page.ts");
  const factoryLog = path.join(scratch, "factory-budget.log");

  const result = run(
    dir,
    bin("budget"),
    {
      LOCAL_CI_TEST_FACTORY_LOG: factoryLog,
      LOCAL_CI_TEST_GH_LOG: path.join(scratch, "gh-budget.log"),
      LOCAL_CI_TEST_MUTATE: "none",
    },
    ["--base", "base"]
  );

  assert.equal(result.status, 0, result.stderr);
  assert.match(
    readFileSync(factoryLog, "utf-8"),
    new RegExp(
      `^metrics record-budget --repo Pallas-Labs/orbis --kind check --metric check\\.duration --unit ms --value \\d+ --sha ${git(dir, "rev-parse", "HEAD")}$`,
      "mu"
    )
  );
  assert.match(result.stdout, /recorded perf\.budget check\.duration=\d+ ms/u);
});

test("a failed run records no perf.budget reading", () => {
  const dir = checkout("budget-fails");
  const factoryLog = path.join(scratch, "factory-budget-fails.log");

  const result = run(dir, bin("budget-fails"), {
    LOCAL_CI_TEST_FACTORY: "fail",
    LOCAL_CI_TEST_FACTORY_LOG: factoryLog,
    LOCAL_CI_TEST_GH_LOG: path.join(scratch, "gh-budget-fails.log"),
    LOCAL_CI_TEST_MUTATE: "none",
  });

  assert.equal(result.status, 1, result.stderr);
  assert.doesNotMatch(readFileSync(factoryLog, "utf-8"), /record-budget/u);
});

test("a failed status post exits 1 and reports friction to agent-feedback", () => {
  const dir = checkout("post-fails");
  branch(dir, "apps/web/src/page.ts");
  const feedbackLog = path.join(scratch, "feedback-post-fails.log");
  const factoryLog = path.join(scratch, "factory-post-fails.log");

  const result = run(
    dir,
    bin("post-fails"),
    {
      LOCAL_CI_TEST_FACTORY_LOG: factoryLog,
      LOCAL_CI_TEST_FEEDBACK_LOG: feedbackLog,
      LOCAL_CI_TEST_GH: "fail",
      LOCAL_CI_TEST_GH_LOG: path.join(scratch, "gh-post-fails.log"),
      LOCAL_CI_TEST_MUTATE: "none",
    },
    ["--base", "base"]
  );

  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /posting the local-ci status failed/u);
  assert.doesNotMatch(result.stderr, /Push/u);
  assert.match(
    readFileSync(feedbackLog, "utf-8"),
    /^submit --tool verify-orbis --tool-version [0-9a-f]{7} --kind friction --input bun run ci --text local-ci passed but posting the local-ci status/mu
  );
  assert.equal(existsSync(factoryLog), false);
});

test("a status post for a commit GitHub does not have says to push it", () => {
  const dir = checkout("unpushed");
  branch(dir, "apps/web/src/page.ts");

  const result = run(
    dir,
    bin("unpushed"),
    {
      LOCAL_CI_TEST_GH: "unpushed",
      LOCAL_CI_TEST_GH_LOG: path.join(scratch, "gh-unpushed.log"),
      LOCAL_CI_TEST_MUTATE: "none",
    },
    ["--base", "base"]
  );

  assert.equal(result.status, 1, result.stderr);
  assert.match(
    result.stderr,
    new RegExp(`Push ${git(dir, "rev-parse", "HEAD")} first`, "u")
  );
});

test("an unreadable repository name exits 1 before any check or Mac lease", () => {
  const dir = checkout("no-repo");
  const factoryLog = path.join(scratch, "factory-no-repo.log");
  const orderLog = path.join(scratch, "order-no-repo.log");

  const result = run(dir, bin("no-repo"), {
    LOCAL_CI_TEST_FACTORY_LOG: factoryLog,
    LOCAL_CI_TEST_GH: "no-repo",
    LOCAL_CI_TEST_GH_LOG: path.join(scratch, "gh-no-repo.log"),
    LOCAL_CI_TEST_ORDER_LOG: orderLog,
  });

  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /could not read the repository name/u);
  assert.equal(existsSync(factoryLog), false);
  assert.equal(existsSync(orderLog), false);
});

test("a run whose checks fail reports nothing to agent-feedback", () => {
  const dir = checkout("checks-fail");
  const feedbackLog = path.join(scratch, "feedback-checks-fail.log");

  const result = run(dir, bin("checks-fail"), {
    LOCAL_CI_TEST_FACTORY: "fail",
    LOCAL_CI_TEST_FEEDBACK_LOG: feedbackLog,
    LOCAL_CI_TEST_GH_LOG: path.join(scratch, "gh-checks-fail.log"),
    LOCAL_CI_TEST_MUTATE: "none",
  });

  assert.equal(result.status, 1, result.stderr);
  assert.equal(existsSync(feedbackLog), false);
});

test("the OrbisKit tests run beside the JS checks, and each lane reports its own failure", () => {
  const dir = checkout("lanes-fail");
  branch(dir, "apps/web/src/page.ts");
  const ghLog = path.join(scratch, "gh-lanes-fail.log");

  const result = run(
    dir,
    bin("lanes-fail"),
    {
      LOCAL_CI_TEST_CHECK: "fail",
      LOCAL_CI_TEST_GH_LOG: ghLog,
      LOCAL_CI_TEST_KIT: "fail",
      LOCAL_CI_TEST_MUTATE: "none",
    },
    ["--base", "base"]
  );

  assert.equal(result.status, 1, result.stderr);
  assert.match(
    result.stderr,
    /failed at checks: bun run check, part 1 of 2: turbo run lint; orbiskit: Test OrbisKit \(no simulator\)\./u
  );
  // The OrbisKit lane's output is collected and printed whole, after the checks lane.
  assert.match(
    result.stdout,
    /\[orbiskit\] Test OrbisKit \(no simulator\)\n\[orbiskit\] Test OrbisKit \(no simulator\): exited 1/u
  );
  assert.equal(existsSync(ghLog), false);
});

// A checkout with an ignored node_modules that holds a Playwright whose browsers.json names
// each journey browser, and a browser folder that holds the install marker of each name in
// `installed`.
const playwrightCheckout = (name, installed) => {
  const dir = checkout(name);
  const modules = path.join(dir, "node_modules");

  for (const pkg of ["playwright", "playwright-core"]) {
    mkdirSync(path.join(modules, pkg), { recursive: true });
    writeFileSync(
      path.join(modules, pkg, "package.json"),
      JSON.stringify({ name: pkg, version: "1.0.0" })
    );
  }

  writeFileSync(
    path.join(modules, "playwright-core/browsers.json"),
    JSON.stringify({
      browsers: [
        { name: "chromium", revision: "1243" },
        { name: "chromium-headless-shell", revision: "1243" },
        { name: "ffmpeg", revision: "1011" },
      ],
    })
  );
  const browsers = path.join(scratch, `browsers-${name}`);

  for (const folder of installed) {
    mkdirSync(path.join(browsers, folder), { recursive: true });
    writeFileSync(path.join(browsers, folder, "INSTALLATION_COMPLETE"), "");
  }

  writeFileSync(path.join(dir, ".gitignore"), "node_modules/\n");
  git(dir, "add", ".gitignore");
  git(
    dir,
    "-c",
    "user.email=test@example.com",
    "-c",
    "user.name=Test",
    "commit",
    "--quiet",
    "-m",
    "ignore"
  );

  return { browsers, dir };
};

test("installed journey browsers skip the Chromium install", () => {
  const { browsers, dir } = playwrightCheckout("browsers-present", [
    "chromium-1243",
    "chromium_headless_shell-1243",
    "ffmpeg-1011",
  ]);

  const bunxLog = path.join(scratch, "bunx-present.log");

  const result = run(dir, bin("browsers-present"), {
    LOCAL_CI_TEST_BUNX_LOG: bunxLog,
    LOCAL_CI_TEST_GH_LOG: path.join(scratch, "gh-browsers-present.log"),
    LOCAL_CI_TEST_MUTATE: "none",
    PLAYWRIGHT_BROWSERS_PATH: browsers,
  });

  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /skipped: Playwright's browsers are installed/u);
  assert.doesNotMatch(readFileSync(bunxLog, "utf-8"), /playwright install/u);
});

test("a journey browser with no install marker runs the Chromium install", () => {
  const { browsers, dir } = playwrightCheckout("browsers-missing", [
    "chromium-1243",
    "ffmpeg-1011",
  ]);

  const bunxLog = path.join(scratch, "bunx-missing.log");

  const result = run(dir, bin("browsers-missing"), {
    LOCAL_CI_TEST_BUNX_LOG: bunxLog,
    LOCAL_CI_TEST_GH_LOG: path.join(scratch, "gh-browsers-missing.log"),
    LOCAL_CI_TEST_MUTATE: "none",
    PLAYWRIGHT_BROWSERS_PATH: browsers,
  });

  assert.equal(result.status, 0, result.stderr);
  assert.match(
    readFileSync(bunxLog, "utf-8"),
    /^playwright install chromium$/mu
  );
});

test("the OrbisKit tests run beside the checks, and the web journeys start after both end", () => {
  const dir = checkout("order");
  branch(dir, "apps/web/src/page.ts");
  const orderLog = path.join(scratch, "order.log");
  // The OrbisKit stub writes to this pipe and the first check part reads it, so each waits for
  // the other: run one after the other, they would time out.
  const fifo = path.join(scratch, "order.fifo");
  execFileSync("mkfifo", [fifo]);

  const result = run(
    dir,
    bin("order"),
    {
      LOCAL_CI_TEST_FIFO: fifo,
      LOCAL_CI_TEST_GH_LOG: path.join(scratch, "gh-order.log"),
      LOCAL_CI_TEST_MUTATE: "none",
      LOCAL_CI_TEST_ORDER_LOG: orderLog,
    },
    ["--base", "base"]
  );

  assert.equal(result.status, 0, result.stderr);
  const order = readFileSync(orderLog, "utf-8").split("\n");
  const at = (line) => order.findIndex((entry) => entry.endsWith(line));
  assert.ok(
    at("start -c turbo run e2e") >
      at("end -c swift test --package-path apps/apple/OrbisKit")
  );
  assert.ok(at("start -c turbo run e2e") > at("end -c turbo run lint"));
  // The heavy run has its place from before the first check until after the last.
  assert.equal(at("place taken"), 0);
  assert.ok(at("place free") > at("end -c turbo run e2e"));
});
