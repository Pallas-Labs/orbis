#!/usr/bin/env node
// Local CI. Runs what the Code quality workflow ran, then posts the `local-ci` and `verify`
// commit statuses on HEAD. Orbis runs no GitHub Actions (PAL-1048), so a green `local-ci` status
// means the checks passed. `verify` is the status the factory's merge rule reads on every product
// repo (factory v2, PAL-1852); for Orbis it is these same checks, so both post the same result.
//
// Usage:
//   bun run ci                    # Linux checks here, macOS checks on a leased Mac
//   bun run ci --mac-host mac     # pin the lease to a Mac host: cortex or mac
//   bun run ci --no-status        # run the checks, post no status
//
// On macOS, the macOS checks run in this checkout unless --mac-host is given. Elsewhere, they
// take the factory's Xcode slot on a Mac through `factory lease run --needs xcode` (PAL-1336),
// which copies this checkout to the Mac, runs them there and exits with their code. FACTORY_CLI
// names the factory command, `~/.local/share/factory/bin/factory` by default. When the diff from
// the merge base with --base changes no file the macOS checks read, it skips them. React Doctor
// reports only issues that HEAD adds against --base (origin/main). Just before posting, it
// checks the checkout still is the starting commit and still clean; otherwise it posts nothing
// (PAL-1138).
//
// When the only failure is that the macOS checks did not run because no Mac lease came free, it
// exits 75 (EX_TEMPFAIL) so a queue can retry it; any check that failed, including beside a lease
// wait that timed out, exits 1. Neither posts a status.
//
// After `bun install`, the Linux lane runs the OrbisKit tests beside the checks that come before
// the web journeys in `bun run check`, and skips the Chromium install when Playwright's browsers
// are already there (PAL-3950). A run that passes on
// an unchanged checkout records the Linux lane's time as the perf.budget metric `check.duration`
// through `factory metrics record-budget`, when the factory command exists; a run whose status
// post fails reports it with `agent-feedback submit --tool verify-orbis` (AGENT_FEEDBACK names
// another command). Neither changes the exit code.
//
// On Vanta the Linux lane first takes one of the places for heavy runs, through factory's heavy-slot
// (HEAVY_SLOT names another command): two run at once, and the next waits up to 15 minutes. The
// recorded time leaves that wait out.

import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { existsSync, readFileSync, realpathSync } from "node:fs";
import { findPackageJSON } from "node:module";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

// The checkout to check is the one this runs in, so a branch without this script can be checked
// with `node <path to>/local-ci.mjs`.
const root = spawnSync("git", ["rev-parse", "--show-toplevel"], {
  encoding: "utf-8",
}).stdout.trim();

const argument = (name, fallback) => {
  const index = process.argv.indexOf(`--${name}`);

  return index === -1 ? fallback : process.argv[index + 1];
};

const postStatus = !process.argv.includes("--no-status");
const macHost = argument("mac-host");
const onThisMac = process.platform === "darwin" && macHost === undefined;

const factory = (
  process.env.FACTORY_CLI ??
  path.join(os.homedir(), ".local/share/factory/bin/factory")
).split(/\s+/u);

const base = argument("base", "origin/main");
const reactDoctor = "react-doctor@0.9.18";

const git = (...args) => {
  const result = spawnSync("git", args, { cwd: root, encoding: "utf-8" });

  if (result.status !== 0) {
    throw new Error(`git ${args.join(" ")} failed: ${result.stderr.trim()}`);
  }

  return result.stdout.trim();
};

// The status names a commit, so the checks must run on exactly that commit.
if (git("status", "--porcelain") !== "") {
  console.error(
    "local-ci: the working tree has changes. Commit or remove them first."
  );
  process.exit(1);
}

const sha = git("rev-parse", "HEAD");

const { scripts } = JSON.parse(
  readFileSync(path.join(root, "package.json"), "utf-8")
);

/// Runs one command and returns its exit code. With `log`, output is collected there
/// instead of streamed, so a parallel lane does not interleave with this one.
const exec = async (command, { log, env } = {}) => {
  const child = spawn(command[0], command.slice(1), {
    cwd: root,
    env: { ...process.env, ...env },
    stdio: ["ignore", log ? "pipe" : "inherit", log ? "pipe" : "inherit"],
  });

  if (log) {
    child.stdout.on("data", (chunk) => {
      log.push(chunk);
    });
    child.stderr.on("data", (chunk) => {
      log.push(chunk);
    });
  }

  try {
    const [code] = await once(child, "close");

    return code ?? 1;
  } catch (error) {
    log?.push(Buffer.from(`${error.message}\n`));

    return 1;
  }
};

/// Runs steps in order and stops at the first failure. Returns the failed step's name.
/// Recursive rather than a loop, so each step is a separate await.
const lane = async (name, [first, ...rest], log) => {
  if (!first) {
    return;
  }

  const [step, command, options = {}] = first;

  const say = (line) => {
    if (log) {
      log.push(Buffer.from(`${line}\n`));
    } else {
      console.log(line);
    }
  };

  const started = performance.now();
  say(`\n[${name}] ${step}`);
  const code = await exec(command, { ...options, log });
  const seconds = ((performance.now() - started) / 1000).toFixed(0);
  say(
    `[${name}] ${step}: ${code === 0 ? "passed" : `exited ${code}`} in ${seconds} s`
  );

  return code === 0
    ? lane(name, rest, log)
    : { code, label: `${name}: ${step}` };
};

const kitTest = "swift test --package-path apps/apple/OrbisKit";

// The browsers `playwright install chromium` fetches: Chromium, its headless shell and ffmpeg.
const journeyBrowsers = ["chromium", "chromium-headless-shell", "ffmpeg"];

// The real folder of package `name` as resolved from folder `from`. A package's own dependencies
// sit beside its real folder, not beside the node_modules link to it.
const packageFolder = (name, from) =>
  realpathSync(
    path.dirname(
      findPackageJSON(name, pathToFileURL(path.join(from, "package.json")))
    )
  );

/// True when each journey browser of the installed Playwright has the INSTALLATION_COMPLETE
/// marker Playwright writes in its folder once an install finishes. `playwright install` takes
/// seconds even when nothing is missing, so the lane skips it then. It reads the revisions from
/// Playwright's own browsers.json; anything it cannot read or does not expect, such as a
/// platform revision override or PLAYWRIGHT_BROWSERS_PATH=0, answers false, and the lane installs.
const journeyBrowsersInstalled = () => {
  try {
    const playwright = packageFolder("playwright", root);

    const core = packageFolder("playwright-core", playwright);

    const { browsers } = JSON.parse(
      readFileSync(path.join(core, "browsers.json"), "utf-8")
    );

    const configured = process.env.PLAYWRIGHT_BROWSERS_PATH;

    if (configured === "0") {
      return false;
    }

    const cache =
      configured ||
      (process.platform === "darwin"
        ? path.join(os.homedir(), "Library/Caches/ms-playwright")
        : path.join(
            process.env.XDG_CACHE_HOME || path.join(os.homedir(), ".cache"),
            "ms-playwright"
          ));

    return journeyBrowsers.every((name) => {
      const browser = browsers.find((entry) => entry.name === name);

      return (
        browser !== undefined &&
        browser.revisionOverrides === undefined &&
        existsSync(
          path.join(
            cache,
            `${name.replaceAll("-", "_")}-${browser.revision}`,
            "INSTALLATION_COMPLETE"
          )
        )
      );
    });
  } catch {
    return false;
  }
};

// `bun run check` is turbo runs joined by `&&`: the checks, then the web journeys alone, which
// miss their time limits beside other work (PAL-2472). The lane runs each part as its own step,
// with node_modules/.bin on PATH as `bun run` puts it, so the OrbisKit tests can run beside the
// parts before the last and finish before the journeys start.
const checkParts = scripts.check.split(" && ");

const checkEnv = {
  PATH: `${path.join(root, "node_modules/.bin")}${path.delimiter}${process.env.PATH}`,
  TURBO_TELEMETRY_DISABLED: "1",
};

const checkStep = (part, index) => [
  `bun run check, part ${index + 1} of ${checkParts.length}: ${part.length > 60 ? `${part.slice(0, 60)}…` : part}`,
  ["sh", "-c", part],
  { env: checkEnv },
];

/// Runs the Linux checks and returns the name of each step that failed. After `bun install`,
/// the OrbisKit tests, which read no node_modules, run beside the checks before the web journeys,
/// with their output collected, so the two lanes do not interleave.
const linux = async () => {
  const installFailed = await lane("checks", [
    ["Install dependencies", ["bun", "install", "--frozen-lockfile"]],
  ]);

  if (installFailed) {
    return [installFailed.label];
  }

  const browser = journeyBrowsersInstalled()
    ? [
        "Install browser for web journey (skipped: Playwright's browsers are installed)",
        ["true"],
      ]
    : [
        "Install browser for web journey",
        ["bunx", "playwright", "install", "chromium"],
      ];

  const kitLog = [];

  // OrbisKit holds the service client and the Listening Queue state, with no UI framework, so
  // its tests run here with no simulator and no Mac lease.
  const kit = lane(
    "orbiskit",
    [["Test OrbisKit (no simulator)", ["sh", "-c", kitTest]]],
    kitLog
  );

  const steps = checkParts.map(checkStep);
  const last = steps.length > 1 ? steps.pop() : undefined;

  const checks = lane("checks", [
    // The HTTP download tests probe audio with ffprobe.
    ["Find ffprobe", ["sh", "-c", "command -v ffprobe"]],
    browser,
    ...steps,
  ]);

  const ends = await Promise.all([checks, kit]);
  const failed = ends.filter(Boolean).map((failure) => failure.label);
  process.stdout.write(Buffer.concat(kitLog));

  if (failed.length > 0) {
    return failed;
  }

  const rest = await lane("checks", [
    ...(last ? [last] : []),
    [
      `React Doctor (apps/web, changed against ${base})`,
      [
        "bunx",
        reactDoctor,
        "apps/web",
        "--scope",
        "changed",
        "--base",
        base,
        "--blocking",
        "error",
        "--no-telemetry",
        "--yes",
      ],
    ],
  ]);

  return rest ? [rest.label] : [];
};

// On a Mac the same tests also compile the Apple-only code the Linux build leaves out: the event
// stream and the diagnostics upload.
const kitMacTest = `${kitTest} --scratch-path apps/apple/OrbisKit/.build`;

const designTest = (scratch) =>
  `swift test --package-path apps/apple/OrbisDesign --scratch-path ${scratch}`;

// The Orbis app target and OrbisTests compile only in an Xcode build, which the package tests
// never start (PAL-3270). The macOS unit lane builds the app unsigned, so any Mac that takes the
// lease can run it, and runs OrbisTests. It also runs `native:format` and the design package's
// tests, and its lane service imports @orbis/contracts, so the copy on the Mac installs and builds
// that first. A test that fails on main is skipped by name until its issue closes; remove the skip
// with the fix.
const knownFailures = [];

const appLane = [
  "bun install --frozen-lockfile",
  "bun run --cwd packages/contracts build",
  // --out keeps the lane's exports in the copy, apart from a journey run's default folder.
  [
    "node scripts/native-lanes.mjs --unit --macos --unsigned --out .cache/local-ci-unit",
    ...knownFailures.map((test) => `--skip ${test}`),
  ].join(" "),
].join(" && ");

// `factory lease run` exits with the command's own code, so a check that itself exited 75 would
// look like a wait for a Mac that never came free. Map that code to 1 inside the lease; the
// lease's own 75 then means only that it gave up waiting for a Mac.
const leasedCommand = (command) =>
  `${command}\nstatus=$?\nif [ "$status" -eq 75 ]; then echo "local-ci: the leased Mac step itself exited 75; reporting it as a failed check" >&2; exit 1; fi\nexit "$status"`;

// One lease for every remote step. The checkout is clean at `sha`, so the copy is that commit. The
// build folders stay in the issue's sat- folder on the Mac until the PR merges, so the next run
// builds warm.
const leasedMacStep = (withApp) => [
  withApp
    ? "Check Swift style, build and test the app, and test the design and OrbisKit packages"
    : "Check Swift style and test the design and OrbisKit packages",
  [
    ...factory,
    "lease",
    "run",
    "--needs",
    "xcode",
    // Without it the factory counts 90 minutes, and refuses the lease when less is left of the
    // MacBook's hours. The step takes about 10 minutes; 20 leaves room for a busy Mac.
    "--expect",
    "20m",
    ...(macHost === undefined ? [] : ["--host", macHost]),
    "--",
    "sh",
    "-c",
    leasedCommand(
      withApp
        ? `${appLane} && ${kitMacTest}`
        : `${scripts["native:format"]} && ${designTest("apps/apple/OrbisDesign/.build")} && ${kitMacTest}`
    ),
  ],
];

// The macOS lane reads only Apple sources (the Swift packages, the app, `.swift-format` and the
// generated flags are all under apps/apple), the `native:format` script in package.json and the
// two lane scripts. A diff from the merge base with --base that touches none of them cannot change
// its result, so the run skips it and posts without a Mac (PAL-3264). The app build reads the same
// files except package.json, so a diff that reaches the lane only through package.json leaves it
// out. With no merge base, or no change at all (HEAD is the base, so there is no diff to scope
// by), every step runs.
const appInputs = [
  "apps/apple/",
  "scripts/local-ci.mjs",
  "scripts/native-lanes.mjs",
];

const macInputs = [...appInputs, "package.json"];

const changedFiles = () => {
  const mergeBase = spawnSync("git", ["merge-base", base, sha], {
    cwd: root,
    encoding: "utf-8",
  });

  if (mergeBase.status !== 0) {
    return;
  }

  const changed = git(
    "diff",
    "--name-only",
    "--no-renames",
    mergeBase.stdout.trim(),
    sha
  )
    .split("\n")
    .filter(Boolean);

  return changed.length === 0 ? undefined : changed;
};

const reaches = (changed, inputs) =>
  changed === undefined ||
  changed.some((file) =>
    inputs.some((input) =>
      input.endsWith("/") ? file.startsWith(input) : file === input
    )
  );

const mac = async (skipReason, withApp) => {
  const log = [];

  if (skipReason !== undefined) {
    log.push(Buffer.from(`\n[macos] skipped: ${skipReason}\n`));

    return { log };
  }

  const failure = onThisMac
    ? await lane(
        "macos",
        [
          ["Check Swift style", ["sh", "-c", scripts["native:format"]]],
          [
            "Test the design package",
            ["sh", "-c", designTest("apps/apple/OrbisDesign/.build")],
          ],
          ["Test OrbisKit on macOS", ["sh", "-c", kitMacTest]],
        ],
        log
      )
    : await lane("macos on a leased Mac", [leasedMacStep(withApp)], log);

  return { code: failure?.code, failed: failure?.label, log };
};

const heavySlot =
  process.env.HEAVY_SLOT ??
  path.join(os.homedir(), ".local/share/factory/bin/heavy-slot");

/// Waits for a place for this heavy run where the host has heavy-slot, and returns the process that
/// has it: `cat`, which ends with its input, so also when this process is killed.
const takePlace = async () => {
  if (!existsSync(heavySlot)) {
    return;
  }

  const holder = spawn(
    heavySlot,
    ["Orbis bun run ci", "bash", "-c", "echo; exec cat"],
    { cwd: root, stdio: ["pipe", "pipe", "inherit"] }
  );

  await Promise.race([once(holder.stdout, "data"), once(holder, "close")]);
  // The checks' own tests commit and must not wait for a second place.
  process.env.HEAVY_SLOT_HELD = "1";

  return holder;
};

/// The repository the statuses go to, as owner/name. It asks the REST API, because GitHub can refuse
/// GraphQL, which `gh repo view` uses, while it still takes the status post (PAL-4525).
const repositoryName = () => {
  const found = spawnSync(
    "gh",
    ["api", "repos/{owner}/{repo}", "--jq", ".full_name"],
    { cwd: root, encoding: "utf-8" }
  );

  const name = found.status === 0 ? found.stdout.trim() : "";

  if (name === "") {
    console.error(
      `local-ci: could not read the repository name from GitHub, so no status could be posted. No checks run.\n${found.stderr || found.error?.message || ""}`
    );
    process.exit(1);
  }

  return name;
};

console.log(`local-ci: ${sha} on Node ${process.version}`);

// Read before the checks start, so a run that could not post takes no Mac lease.
const repo = postStatus ? repositoryName() : undefined;

const changed = changedFiles();

const skipReason = reaches(changed, macInputs)
  ? undefined
  : `no change to apps/apple/, package.json, scripts/local-ci.mjs or scripts/native-lanes.mjs since ${base}`;

const withApp = reaches(changed, appInputs);
const macRun = mac(skipReason, withApp);
const place = await takePlace();

const linuxStarted = performance.now();
const linuxFailures = await linux();
const linuxMs = Math.round(performance.now() - linuxStarted);

place?.stdin.end();

const linuxFailed = linuxFailures.length > 0;
const { code: macCode, failed: macFailed, log } = await macRun;

process.stdout.write(Buffer.concat(log));

// On this Mac the app lane shares the checkout's node_modules, so it starts after the Linux lane's
// `bun install` and `bun run check` have finished with them.
const appFailure =
  onThisMac && skipReason === undefined && withApp && !linuxFailed && !macFailed
    ? await lane("macos app", [
        ["Build and test the app on macOS", ["sh", "-c", appLane]],
      ])
    : undefined;

const failures = [...linuxFailures, macFailed, appFailure?.label].filter(
  Boolean
);

if (failures.length > 0) {
  if (
    !onThisMac &&
    skipReason === undefined &&
    macCode === 75 &&
    failures.length === 1
  ) {
    console.error(
      "\nlocal-ci: the macOS checks did not run because no Mac came free (factory lease run exited 75). No status posted."
    );
    process.exit(75);
  }

  console.error(
    `\nlocal-ci: failed at ${failures.join("; ")}. No status posted.`
  );
  process.exit(1);
}

// The status names the commit the checks started on, so that commit must still be HEAD and
// the tree still clean. Another process may edit or commit in this worktree during the run.
const head = git("rev-parse", "HEAD");
const changes = git("status", "--porcelain");
const unchanged = head === sha && changes === "";

/// Records the Linux lane's time as perf.budget `check.duration` (observe mode: no limit). The
/// Linux lane, not the whole run, because a Mac lease can wait for a slot. Best effort: only when
/// the factory command exists, within 30 s, and a failure changes nothing.
const recordBudget = () => {
  if (!unchanged || !(process.env.FACTORY_CLI || existsSync(factory[0]))) {
    return;
  }

  const recorded = spawnSync(
    factory[0],
    [
      ...factory.slice(1),
      "metrics",
      "record-budget",
      "--repo",
      "Pallas-Labs/orbis",
      "--kind",
      "check",
      "--metric",
      "check.duration",
      "--unit",
      "ms",
      "--value",
      String(linuxMs),
      "--sha",
      sha,
    ],
    { cwd: root, encoding: "utf-8", timeout: 30_000 }
  );

  console.log(
    recorded.status === 0
      ? `local-ci: recorded perf.budget check.duration=${linuxMs} ms.`
      : "local-ci: could not record perf.budget check.duration; the result stands."
  );
};

/// Reports a fault of the gate itself, not of the code it checks, to the agent-feedback sink.
/// It never blocks or fails: agent-feedback exits 0 and prints one line.
const reportFriction = (text) => {
  spawnSync(
    process.env.AGENT_FEEDBACK ?? "agent-feedback",
    [
      "submit",
      "--tool",
      "verify-orbis",
      "--tool-version",
      sha.slice(0, 7),
      "--kind",
      "friction",
      "--input",
      "bun run ci",
      "--text",
      text,
    ],
    { cwd: root, stdio: "inherit", timeout: 30_000 }
  );
};

if (!postStatus) {
  recordBudget();
  console.log("\nlocal-ci: passed. --no-status: no status posted.");
  process.exit(0);
}

if (!unchanged) {
  const moved = head === sha ? "" : `, now ${head}`;
  const dirty = changes === "" ? "" : `, with changes:\n${changes}`;
  console.error(
    `\nlocal-ci: the checkout changed during the run. Started at ${sha}${moved}${dirty}. No status posted.`
  );
  process.exit(1);
}

const macWhere = onThisMac ? "this Mac" : (macHost ?? "a leased Mac");

// GitHub refuses a description over 140 characters, so the skip names no path; the log line
// above holds the whole reason (PAL-3303).
const description =
  skipReason === undefined
    ? `bun run ci passed (macOS checks on ${macWhere})`
    : "bun run ci passed (macOS checks skipped: the diff reaches no Apple input)";

const contexts = ["local-ci", "verify"];

for (const context of contexts) {
  const posted = spawnSync(
    "gh",
    [
      "api",
      `repos/${repo}/statuses/${sha}`,
      "-f",
      "state=success",
      "-f",
      `context=${context}`,
      "-f",
      `description=${description}`,
      "--silent",
    ],
    { cwd: root, encoding: "utf-8" }
  );

  if (posted.status !== 0) {
    const why = (posted.stderr || posted.error?.message || "").trim();

    // GitHub's answer for a commit it does not have.
    const hint = why.includes("No commit found for SHA")
      ? ` Push ${sha} first.`
      : "";

    console.error(
      `\nlocal-ci: passed, but posting the ${context} status failed.${hint}\n${why}`
    );
    reportFriction(
      `local-ci passed but posting the ${context} status on ${sha} failed: ${why.slice(0, 500)}`
    );
    process.exit(1);
  }
}

recordBudget();

console.log(
  `\nlocal-ci: passed. Posted ${contexts.map((context) => `${context}=success`).join(" and ")} on ${repo}@${sha}.`
);
