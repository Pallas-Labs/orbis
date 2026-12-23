// The fence (PAL-1543) checks itself. Each part can fail in a way that lets bad code through
// silently, so each test below plants the bad code and expects a refusal:
//
// - A lint rule stops reporting its shape, or reports a shape it should allow: the fixture's
//   `expect:` lines no longer match what real Oxlint reports.
// - The bounded-read scanner misses a read, flags a bounded one, or the baseline stops
//   shrinking: planted sources and baselines give the wrong findings.
// - The Swift concurrency ratchet misses an unstructured Task in an @Observable model or a
//   wall-clock wait in a test, flags one in a comment or string, or its baseline stops shrinking.
// - The fixed-wait ratchet misses a sleep in a TypeScript or JavaScript test, flags a member
//   call such as `socket.setTimeout(`, a comment, a string or a marked wait, or reads a file
//   that is not a test.
// - The host check misses a tailnet address, a `.ts.net` name or a home path, flags a stand-in
//   such as `example.test`, or keeps an allow entry that no longer allows anything.
// - A Swift file makes sound without muting it, so a test or a simulator plays through the Mac's
//   speakers (PAL-4459).
// - The agent guard lets `--no-verify` or another hook bypass through, or refuses quoted text.
// - `bun install` in one worktree writes its own path into the git hooks that every worktree
//   shares, or a commit passes unchecked because its worktree has no lefthook (PAL-4436).
// - A tsconfig keeps Effect warnings out of the tsrs exit code: a planted warning passes tsrs.
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import {
  appendFileSync,
  chmodSync,
  cpSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { describe, test } from "node:test";

import { decide, refusal } from "./agent-guard.mjs";
import { newFindings, scanSource, staleReads } from "./check-bounded-reads.mjs";
import {
  isTestFile,
  scanRepo as scanWaitsRepo,
  scanSource as scanWaits,
} from "./check-fixed-waits.mjs";
import { run as checkHosts } from "./check-host-addresses.mjs";
import {
  blankNonCode,
  declaresObservable,
  newFindings as newSwiftFindings,
  scanRepo as scanSwiftRepo,
  scanSource as scanSwift,
  staleFindings as staleSwiftFindings,
} from "./check-swift-concurrency.mjs";

const root = path.resolve(import.meta.dirname, "..");
const bin = (name) => path.join(root, "node_modules/.bin", name);

const scan = (source) =>
  scanSource(source, "apps/server/src/x.ts").map(
    ({ line, rule }) => `${line} ${rule}`
  );

const rawRead = (text) => ({
  file: "apps/server/src/x.ts",
  read: text,
  rule: "raw-select",
});

const hookInput = (tool, command) =>
  JSON.stringify({ tool_input: { command }, tool_name: tool });

describe("orbis lint rules", () => {
  test("real Oxlint reports each fixture line marked `expect:` and nothing else", () => {
    const fixtures = path.join(root, "lint-plugins/orbis/fixtures");
    const file = path.join(fixtures, "fence.ts");

    const run = spawnSync(
      bin("oxlint"),
      ["-c", path.join(fixtures, "oxlintrc.json"), "-f", "json", file],
      { cwd: root, encoding: "utf-8" }
    );

    const reported = JSON.parse(run.stdout)
      .diagnostics.map(
        (diagnostic) =>
          `${diagnostic.labels[0].span.line} ${diagnostic.code.replace(/^(?<plugin>\w+)\((?<rule>.+)\)$/u, "$<plugin>/$<rule>")}`
      )
      .toSorted();

    const expected = readFileSync(file, "utf-8")
      .split("\n")
      .flatMap((line, index) => {
        const here = /\/\/ expect: (?<rule>orbis\/[\w-]+)$/u.exec(line);
        const next = /\/\/ expect-next: (?<rule>orbis\/[\w-]+)$/u.exec(line);

        if (here !== null) {
          return [`${index + 1} ${here.groups.rule}`];
        }

        return next === null ? [] : [`${index + 2} ${next.groups.rule}`];
      })
      .toSorted();

    assert.ok(expected.length >= 10);
    assert.deepEqual(reported, expected);
  });
});

describe("bounded reads", () => {
  test("finds a Drizzle select with no limit", () => {
    assert.deepEqual(
      scan(
        "const rows = yield* db\n  .select({ id: sets.id })\n  .from(sets)\n  .where(eq(sets.state, 'ready'));"
      ),
      ["1 drizzle-select"]
    );
  });

  test("allows a limit, one row, aggregates, a subquery and an annotation", () => {
    assert.deepEqual(
      scan(
        [
          "const a = yield* db.select().from(sets).limit(50);",
          "const b = yield* db.select().from(sets).where(eq(sets.id, id)).get();",
          "const c = yield* db.select({ n: count() }).from(sets);",
          "const d = yield* db.select({ n: sql<number>`COUNT(*)` }).from(sets);",
          "const e = yield* db.delete(sets).where(inArray(sets.id, db.select({ id: old.id }).from(old)));",
          "// bounded-read: one row per Person, and a Group holds a handful of People.",
          "const f = yield* db.select().from(people);",
        ].join("\n")
      ),
      []
    );
  });

  test("finds a read that a wrapper runs, but not one an operator composes", () => {
    assert.deepEqual(
      scan(
        [
          "const a = yield* execute(db.select().from(sets));",
          "const b = yield* Effect.tryPromise(() => db.select().from(sets).all());",
          "const c = yield* execute(db.select().from(sets).where(notInArray(sets.id, db.select({ id: old.id }).from(old))));",
          "const d = yield* execute(db.select().from(sets).where(exists(db.select().from(old).where(eq(old.id, sets.id)))).limit(5));",
        ].join("\n")
      ),
      ["1 drizzle-select", "2 drizzle-select", "3 drizzle-select"]
    );
  });

  test("finds grouped aggregates and raw SQL with no LIMIT", () => {
    assert.deepEqual(
      scan(
        [
          "const a = yield* db.select({ n: count() }).from(sets).groupBy(sets.state);",
          'const b = db.query("SELECT id FROM sets WHERE state = ?").all(state);',
          'const c = db.query("SELECT id FROM sets LIMIT 10").all();',
          'const d = db.query("SELECT count(*) AS n FROM sets").get();',
        ].join("\n")
      ),
      ["1 drizzle-select", "2 raw-select"]
    );
  });

  test("the baseline holds known reads, fails new ones, and only shrinks", () => {
    const baseline = {
      "apps/server/src/x.ts": {
        "raw-select": ["SELECT a FROM t", "SELECT b FROM t"],
      },
    };

    const findings = [rawRead("SELECT a FROM t"), rawRead("SELECT a FROM t")];
    assert.deepEqual(newFindings(findings, baseline), [
      rawRead("SELECT a FROM t"),
    ]);
    assert.deepEqual(staleReads(findings, baseline), [
      rawRead("SELECT b FROM t"),
    ]);
  });
});

const swiftLines = (source, rule) =>
  scanSwift(source, "apps/apple/Orbis/X.swift", rule).map(({ line }) => line);

const swiftFinding = (text) => ({
  file: "apps/apple/OrbisTests/X.swift",
  rule: "wall-clock-sleep",
  text,
});

describe("swift concurrency", () => {
  test("finds unstructured Tasks, but not Task APIs, types or text", () => {
    assert.deepEqual(
      swiftLines(
        [
          "work = Task { [weak self] in await self?.load() }",
          "Task(priority: .low) { await save() }",
          "let handle = Task<Void, Never> { await save() }",
          "Task.detached { await save() }",
          "try await Task.sleep(for: .seconds(1))",
          "var work: Task<Void, Never>?",
          "func start() -> Task<Bool, Never> {",
          "group.addTask { await save() }",
          "// Task { await save() }",
          '/* outer /* Task { } */ Task { } */ let text = "Task { }"',
        ].join("\n"),
        "unstructured-task"
      ),
      [1, 2, 3, 4]
    );
  });

  test("finds wall-clock waits in tests, but not a function named sleep", () => {
    assert.deepEqual(
      swiftLines(
        [
          "try await Task.sleep(for: .milliseconds(50))",
          "usleep(200_000)",
          "Thread.sleep(forTimeInterval: 1)",
          "sleep(13)",
          "func sleep(_ duration: Duration) async throws {",
          "try await clock.sleep(for: .seconds(1))",
          '// usleep(1) and "Task.sleep"',
        ].join("\n"),
        "wall-clock-sleep"
      ),
      [1, 2, 3, 4]
    );
  });

  test("scopes Tasks to files that declare an @Observable model", () => {
    assert.equal(declaresObservable("@Observable\nfinal class Model {}"), true);
    assert.equal(declaresObservable("// @Observable\nstruct V {}"), false);
  });

  test("a Task.sleep planted in a test fails against the real baseline", () => {
    const dir = mkdtempSync(path.join(tmpdir(), "orbis-swift-"));

    try {
      for (const folder of ["apps/apple/OrbisTests", "apps/apple/Orbis"]) {
        mkdirSync(path.join(dir, folder), { recursive: true });
      }

      writeFileSync(
        path.join(dir, "apps/apple/OrbisTests/PlantedTests.swift"),
        "func testWaits() async throws {\n  try await Task.sleep(for: .seconds(1))\n}\n"
      );
      writeFileSync(
        path.join(dir, "apps/apple/Orbis/Planted.swift"),
        "@Observable final class Planted {\n  func go() { Task { await go() } }\n}\n"
      );

      const baseline = JSON.parse(
        readFileSync(
          path.join(root, "scripts/swift-concurrency.baseline.json"),
          "utf-8"
        )
      );

      assert.deepEqual(
        newSwiftFindings(scanSwiftRepo(dir), baseline).map(
          ({ file, line, rule }) => `${file}:${line} ${rule}`
        ),
        [
          "apps/apple/Orbis/Planted.swift:2 unstructured-task",
          "apps/apple/OrbisTests/PlantedTests.swift:2 wall-clock-sleep",
        ]
      );
    } finally {
      rmSync(dir, { force: true, recursive: true });
    }
  });

  test("the baseline holds known findings, fails new ones, and only shrinks", () => {
    const baseline = {
      "apps/apple/OrbisTests/X.swift": {
        "wall-clock-sleep": ["usleep(1)", "usleep(2)"],
      },
    };

    const findings = [swiftFinding("usleep(1)"), swiftFinding("usleep(1)")];
    assert.deepEqual(newSwiftFindings(findings, baseline), [
      swiftFinding("usleep(1)"),
    ]);
    assert.deepEqual(staleSwiftFindings(findings, baseline), [
      swiftFinding("usleep(2)"),
    ]);
  });

  test("the repository holds at its baseline", () => {
    const run = spawnSync(
      process.execPath,
      [path.join(root, "scripts/check-swift-concurrency.mjs")],
      { cwd: root, encoding: "utf-8" }
    );

    assert.equal(run.status, 0, run.stderr);
  });
});

// Everything in Apple's frameworks that makes sound and that Orbis could reach for. MusicKit's
// player is left out: it plays nothing in a simulator, and no test plays it.
const soundMaker =
  /\bAV(?:Queue)?Player\s*(?:\.\s*init\s*)?\(|:\s*AV(?:Queue)?Player\s*=\s*\.init\b|\bAV(?:AudioPlayer|AudioEngine|MIDIPlayer|SampleBufferAudioRenderer|SpeechSynthesizer)\b|\bAudioServicesPlay\w+|\bNSSound\b|\bNSBeep\b|\bUNNotificationSound\b/u;

/** The lines that make a sound the next line does not mute. */
const loudLines = (source) => {
  const lines = blankNonCode(source).split("\n");

  return lines.flatMap((line, index) =>
    soundMaker.test(line) && !/\.isMuted = true\b/u.test(lines[index + 1] ?? "")
      ? [index + 1]
      : []
  );
};

describe("silent tests", () => {
  test("finds a player that the next line does not mute, and every other sound", () => {
    const source = [
      "let muted = AVPlayer(playerItem: item)",
      "if Self.isSilent { muted.isMuted = true }",
      "let loud = AVPlayer(playerItem: item)",
      "loud.play()",
      "let queue: AVQueuePlayer = .init(items: [])",
      "let clip = try AVAudioPlayer(contentsOf: url)",
      "AudioServicesPlaySystemSound(1104)",
      "NSSound.beep()",
      "// AVPlayer(playerItem: item) in a comment",
      "private(set) var player: AVPlayer?",
      "let item = AVPlayerItem(url: url)",
    ].join("\n");

    assert.deepEqual(loudLines(source), [3, 5, 6, 7, 8]);
  });

  test("every player in the Swift app and its tests is muted where it is made", () => {
    const files = execFileSync("git", ["ls-files", "apps/apple/*.swift"], {
      cwd: root,
      encoding: "utf-8",
    })
      .trim()
      .split("\n");

    const loud = files.flatMap((file) =>
      loudLines(readFileSync(path.join(root, file), "utf-8")).map(
        (line) => `${file}:${line}`
      )
    );

    assert.ok(files.includes("apps/apple/Orbis/AVPlayerEngine.swift"));

    assert.deepEqual(
      loud,
      [],
      "Mute the player on the line after it is made, as AVPlayerEngine.load does."
    );
  });
});

const waitLines = (source) =>
  scanWaits(source, "apps/server/src/x.test.ts").map(({ line }) => line);

describe("fixed waits", () => {
  test("finds fixed waits, but not member timeouts, comments, strings or marked waits", () => {
    assert.deepEqual(
      waitLines(
        [
          "await Bun.sleep(25);",
          'await Effect.runPromise(Effect.sleep("1 second"));',
          "await setTimeout(100);",
          "await page.waitForTimeout(300);",
          "await sleep(5);",
          "globalThis.setTimeout(done, 10);",
          "socket.setTimeout(3000, () => {});",
          "function sleep(ms) {",
          "// await Bun.sleep(25);",
          'const text = "Bun.sleep(25)";',
          "// fixed-wait: a TestClock moves this sleep",
          'yield* Effect.sleep("5 minutes");',
          "await Bun.sleep(1); // fixed-wait: the poll interval",
        ].join("\n")
      ),
      [1, 2, 3, 4, 5, 6]
    );
  });

  test("finds a call of a name imported as setTimeout from timers/promises", () => {
    assert.deepEqual(
      waitLines(
        [
          'import { setTimeout as delay } from "node:timers/promises";',
          "await delay(500);",
          "const delayed = redelay(5);",
          "await page.delay(5);",
        ].join("\n")
      ),
      [2]
    );
  });

  test("reads test files and helpers, not product code or the Swift app", () => {
    assert.deepEqual(
      [
        "apps/server/src/audio.test.ts",
        "apps/server/src/test-http.ts",
        "apps/web/e2e/helpers.mjs",
        "apps/web/src/queue.spec.tsx",
        "apps/server/src/audio.ts",
        "apps/apple/OrbisTests/e2e/x.ts",
        "docs/test-plan.ts",
      ].map(isTestFile),
      [true, true, true, true, false, false, false]
    );
  });

  test("a sleep planted in a server test fails against the real baseline", () => {
    const dir = mkdtempSync(path.join(tmpdir(), "orbis-waits-"));

    try {
      mkdirSync(path.join(dir, "apps/server/src"), { recursive: true });
      writeFileSync(
        path.join(dir, "apps/server/src/planted.test.ts"),
        'test("waits", async () => {\n  await Bun.sleep(25);\n});\n'
      );
      execFileSync("git", ["init", "-q"], { cwd: dir });

      const baseline = JSON.parse(
        readFileSync(
          path.join(root, "scripts/fixed-waits.baseline.json"),
          "utf-8"
        )
      );

      assert.deepEqual(
        newSwiftFindings(scanWaitsRepo(dir), baseline).map(
          ({ file, line }) => `${file}:${line}`
        ),
        ["apps/server/src/planted.test.ts:2"]
      );
    } finally {
      rmSync(dir, { force: true, recursive: true });
    }
  });

  test("the repository holds at its baseline", () => {
    const run = spawnSync(
      process.execPath,
      [path.join(root, "scripts/check-fixed-waits.mjs")],
      { cwd: root, encoding: "utf-8" }
    );

    assert.equal(run.status, 0, run.stderr);
  });
});

// Each planted value is built from parts so this file names none of them.
const planted = {
  "home-path": ["/", "home", "/", "someone", "/.cache/x"].join(""),
  "tailnet-host": ["vanta", "tail0000", "ts", "net"].join("."),
  "tailnet-ip": ["100", "77", "1", "2"].join("."),
};

/// A git repo holding `files` (path to text), checked by the host check. Returns the exit code
/// and what it printed.
const checkRepo = (files) => {
  const repo = mkdtempSync(path.join(tmpdir(), "orbis-hosts-"));

  try {
    for (const [file, text] of Object.entries(files)) {
      const target = path.join(repo, file);
      mkdirSync(path.dirname(target), { recursive: true });
      writeFileSync(target, text);
    }

    execFileSync("git", ["init", "-q"], { cwd: repo });
    execFileSync("git", ["add", "."], { cwd: repo });
    const said = [];

    const code = checkHosts(repo, (line) => {
      said.push(line);
    });

    return { code, said: said.join("\n") };
  } finally {
    rmSync(repo, { force: true, recursive: true });
  }
};

describe("host addresses", () => {
  test("refuses each kind of host detail in a tracked file", () => {
    for (const [rule, value] of Object.entries(planted)) {
      const { code, said } = checkRepo({ "docs/x.md": `see ${value} here\n` });
      assert.equal(code, 1, rule);
      assert.match(said, new RegExp(`docs/x\\.md:1 ${rule}: `, "u"));
    }

    const upper = planted["tailnet-host"].toUpperCase();
    assert.match(checkRepo({ "a.md": upper }).said, /tailnet-host/u);
  });

  test("passes stand-ins and addresses outside the tailnet range", () => {
    const { code, said } = checkRepo({
      "a.ts": [
        "https://orbis.example.test:8444",
        "192.0.2.11 198.51.100.4 203.0.113.9 100.63.0.1 100.128.0.1 10.100.64.1 1.100.64.1.2",
        "~/.cache/x <vanta-tailnet-ip> <funnel-host> an address on `ts.net`",
      ].join("\n"),
    });

    assert.equal(code, 0, said);
  });

  test("an allow entry with a reason passes its match, and fails once the match is gone", () => {
    const ip = planted["tailnet-ip"];

    const allow = JSON.stringify([
      { match: ip, path: "a.md", reason: "fixture" },
    ]);

    const allowFile = "scripts/host-addresses.allow.json";
    assert.equal(checkRepo({ "a.md": ip, [allowFile]: allow }).code, 0);
    const gone = checkRepo({ "a.md": "nothing", [allowFile]: allow });
    assert.equal(gone.code, 1);
    assert.match(gone.said, /which is gone/u);
    assert.throws(
      () =>
        checkRepo({
          "a.md": ip,
          [allowFile]: JSON.stringify([{ match: ip, path: "a.md" }]),
        }),
      /needs path, match and reason/u
    );
  });
});

describe("agent guard", () => {
  test("refuses each way to skip the hooks", () => {
    for (const command of [
      "git commit --no-verify -m wip",
      "git commit -nm wip",
      "git push --no-verify origin HEAD",
      "LEFTHOOK=0 git commit -m wip",
      "git -c core.hooksPath=/dev/null commit -m wip",
      'git commit "--no-verify" -m wip',
      "git push '--no-verify'",
      "git push --no-veri\\fy",
      "git push --no-'verify'",
      "git push $'--no-verify'",
      "git commit -m wip --no-verif",
      "git commit '-n' -m wip",
      'git commit -m "wip" -n',
      "git commit --message='a b' --no-verify",
      'bash -c "git commit --no-verify -m wip"',
      "X=$'--no-verify'; git commit $X -m wip",
      'X=--no-verify; git commit "$X" -m wip',
      "export X=--no-verify; git push $X",
      "X=-n; git commit $X -m wip",
    ]) {
      assert.notEqual(refusal(command), null, command);
    }
  });

  test("passes ordinary commands and quoted text that names a flag", () => {
    for (const command of [
      "git commit -m 'never use --no-verify'",
      'git commit -am "skip -n and --no-verify"',
      "git commit --message='never --no-verify'",
      "git commit -F msg.txt",
      "git commit -m \"$(cat <<'EOF'\nnever use --no-verify\nEOF\n)\"",
      'gh pr comment 1 --body "git push --no-verify passes"',
      "git push --force-with-lease origin HEAD:topic",
      "git --no-pager log -n 5",
      "ls -n",
      "bun run check",
      'git push origin "$BRANCH"',
      'B=topic; git push origin "$B"',
      "git commit -m 'X=--no-verify'",
      "X=--no-verify",
    ]) {
      assert.equal(refusal(command), null, command);
    }
  });

  test("answers Claude Code with a deny decision for Bash only", () => {
    assert.equal(
      JSON.parse(decide(hookInput("Bash", "git commit --no-verify")))
        .hookSpecificOutput.permissionDecision,
      "deny"
    );
    assert.equal(decide(hookInput("Read", "git commit --no-verify")), "");
    assert.equal(decide("not json"), "");
  });
});

describe("shared git hooks", () => {
  const { scripts } = JSON.parse(
    readFileSync(path.join(root, "package.json"), "utf-8")
  );

  const platform = `lefthook-${process.platform}-${process.arch}`;

  // A repository with this one's hook setup, and a `check` that only says it ran.
  const withWorktrees = (body) => {
    const dir = realpathSync(mkdtempSync(path.join(tmpdir(), "hooks-")));
    const main = path.join(dir, "main");
    const stubs = path.join(dir, "stubs");

    const env = Object.fromEntries(
      Object.entries(process.env).filter(([name]) => !name.startsWith("GIT_"))
    );

    // The compiler patch in `prepare` has no part in the hooks.
    mkdirSync(stubs);
    writeFileSync(path.join(stubs, "effect-tsgo"), "#!/bin/sh\n");
    chmodSync(path.join(stubs, "effect-tsgo"), 0o755);

    const run = (cwd, command, args, extraPath = "") =>
      spawnSync(command, args, {
        cwd,
        encoding: "utf-8",
        env: { ...env, PATH: `${extraPath}${stubs}:${env.PATH}` },
      });

    const git = (cwd, ...args) => {
      const result = run(cwd, "git", args);
      assert.equal(result.status, 0, result.stderr);
    };

    // What `bun install` leaves: lefthook in this worktree, then its `prepare` script.
    const install = (worktree) => {
      const modules = path.join(worktree, "node_modules");
      const lefthook = realpathSync(path.join(root, "node_modules/lefthook"));
      cpSync(lefthook, path.join(modules, "lefthook"), { recursive: true });
      cpSync(
        realpathSync(path.join(lefthook, "..", platform)),
        path.join(modules, platform),
        { recursive: true }
      );
      mkdirSync(path.join(modules, ".bin"));
      symlinkSync(
        "../lefthook/bin/index.js",
        path.join(modules, ".bin/lefthook")
      );

      const result = run(
        worktree,
        "sh",
        ["-c", scripts.prepare],
        `${path.join(modules, ".bin")}:`
      );

      assert.equal(result.status, 0, result.stderr);
    };

    const commit = (worktree) => {
      const result = run(worktree, "git", [
        "commit",
        "--allow-empty",
        "-m",
        "wip",
      ]);

      return { output: result.stdout + result.stderr, status: result.status };
    };

    const hooks = () => {
      const folder = path.join(main, ".git/hooks");

      return readdirSync(folder)
        .filter((name) => !name.endsWith(".sample"))
        .map((name) => readFileSync(path.join(folder, name), "utf-8"));
    };

    try {
      mkdirSync(main);
      git(main, "init", "-q");
      git(main, "config", "user.name", "Test");
      git(main, "config", "user.email", "test@example.test");
      cpSync(path.join(root, "lefthook.yml"), path.join(main, "lefthook.yml"));
      cpSync(
        path.join(root, "scripts/portable-hooks.mjs"),
        path.join(main, "scripts/portable-hooks.mjs")
      );
      writeFileSync(
        path.join(main, "package.json"),
        JSON.stringify({ scripts: { check: "echo the-check-ran" } })
      );
      writeFileSync(path.join(main, ".gitignore"), "node_modules\n");
      git(main, "add", ".");
      git(main, "commit", "-qm", "start");
      const [a, b] = ["a", "b"].map((name) => path.join(dir, name));
      git(main, "worktree", "add", "-q", a);
      git(main, "worktree", "add", "-q", b);
      body({ a, b, commit, dir, git, hooks, install, main });
    } finally {
      rmSync(dir, { force: true, recursive: true });
    }
  };

  test("a commit runs its checks after the worktree that installed last is gone", () => {
    withWorktrees(({ a, b, commit, dir, git, hooks, install, main }) => {
      install(a);
      install(b);
      assert.equal(hooks().length, 2);
      assert.ok(hooks().every((hook) => !hook.includes(dir)));

      git(main, "worktree", "remove", "--force", b);
      const { output, status } = commit(a);
      assert.equal(status, 0, output);
      assert.match(output, /the-check-ran/u);
    });
  });

  test("a commit does not write its worktree into the hooks when lefthook.yml changed", () => {
    withWorktrees(({ a, commit, dir, hooks, install }) => {
      install(a);
      appendFileSync(
        path.join(a, "lefthook.yml"),
        "\npost-merge:\n  commands:\n    noop:\n      run: echo merged\n"
      );
      const { output, status } = commit(a);
      assert.equal(status, 0, output);
      assert.match(output, /the-check-ran/u);
      assert.ok(hooks().every((hook) => !hook.includes(dir)));
    });
  });

  test("a worktree with no install refuses the commit", () => {
    withWorktrees(({ a, b, commit, install }) => {
      install(b);
      const { output, status } = commit(a);
      assert.notEqual(status, 0, output);
      assert.doesNotMatch(output, /the-check-ran/u);
    });
  });
});

describe("Effect diagnostics", () => {
  test("no tsconfig keeps an Effect diagnostic out of the tsrs exit code", () => {
    const tsconfigs = execFileSync(
      "git",
      [
        "ls-files",
        "--cached",
        "--others",
        "--exclude-standard",
        "--",
        ":(glob)**/tsconfig*.json",
      ],
      { cwd: root, encoding: "utf-8" }
    )
      .split("\n")
      .filter((file) => file !== "");

    const loosened = tsconfigs.filter((file) =>
      /"ignoreEffect\w*InTscExitCode"\s*:\s*true/u.test(
        readFileSync(path.join(root, file), "utf-8")
      )
    );

    assert.ok(tsconfigs.length >= 6);
    assert.deepEqual(loosened, []);
  });

  test("a floating Effect and a chained provide at warning severity fail tsrs", () => {
    const run = spawnSync(
      bin("tsrs"),
      ["-p", "scripts/fixtures/effect-diagnostics/tsconfig.json"],
      { cwd: root, encoding: "utf-8" }
    );

    assert.match(run.stdout, /warning TS377001: .*effect\(floatingEffect\)/u);
    assert.match(run.stdout, /warning TS377033/u);
    assert.notEqual(run.status, 0);
  });

  test("a type error fails tsrs, so it still gates what tsc gated", () => {
    const dir = mkdtempSync(path.join(tmpdir(), "tsrs-type-error-"));

    try {
      writeFileSync(
        path.join(dir, "bad.ts"),
        'export const n: number = "x";\n'
      );
      writeFileSync(
        path.join(dir, "tsconfig.json"),
        JSON.stringify({
          compilerOptions: { noEmit: true, strict: true, types: [] },
          files: ["bad.ts"],
        })
      );

      const run = spawnSync(bin("tsrs"), ["-p", dir], {
        cwd: root,
        encoding: "utf-8",
      });

      assert.match(run.stdout, /error TS2322/u);
      assert.notEqual(run.status, 0);
    } finally {
      rmSync(dir, { force: true, recursive: true });
    }
  });
});
