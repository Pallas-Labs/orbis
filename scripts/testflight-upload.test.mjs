import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { chmod, mkdir, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { describe, test } from "node:test";

const root = path.resolve(import.meta.dirname, "..");
const script = path.join(root, "scripts/testflight/upload.sh");

// Stands in for launchd: runs the plist's bash command in a process group of its own, with only the
// plist's environment, and ends that group when the job's first process ends or is booted out.
const launchctl = `#!${process.execPath}
import { spawn } from "node:child_process";
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
const [verb, , file] = process.argv.slice(2);
const state = process.env.HOME + "/job.pid";
const end = (pid) => { try { process.kill(-pid, "SIGTERM"); } catch {} };
if (verb === "bootstrap") {
  const plist = readFileSync(file, "utf8");
  const strings = (text) => [...text.matchAll(/<string>([^<]*)<\\/string>/gu)].map(([, value]) => value);
  const argv = strings(/<array>(.*?)<\\/array>/su.exec(plist)[1]);
  const env = Object.fromEntries(
    [...plist.split("EnvironmentVariables")[1].matchAll(/<key>([A-Z_]+)<\\/key><string>([^<]*)</gu)].map(([, key, value]) => [key, value])
  );
  const cwd = /WorkingDirectory<\\/key><string>([^<]*)/u.exec(plist)[1];
  const job = spawn("/bin/bash", argv.slice(argv.indexOf("/bin/bash") + 1), {
    cwd, detached: true, env: { ...env, HOME: process.env.HOME }, stdio: "ignore",
  });
  writeFileSync(state, String(job.pid));
  job.unref();
} else if (verb === "bootout") {
  if (existsSync(state)) end(Number(readFileSync(state, "utf8")));
  rmSync(state, { force: true });
} else {
  process.stdout.write("state = running\\n");
}
`;

// `asc xcode export` writes the artifact; an archive of FAIL_SCHEME's platform fails, and one with
// a \`held\` pipe in HOME holds it open until it is ended.
const asc = `#!/bin/sh
echo "$*" >> "$HOME/asc.log"
echo "$PATH" > "$HOME/asc.path"
case "$1 $2" in
"xcode archive")
  if [ -p "$HOME/held" ]; then exec "$(dirname "$0")/held-build" "$HOME/held"; fi
  case "$*" in *"platform=$(cat "$HOME/fails" 2>/dev/null || echo none)"*) exit 65 ;; esac ;;
"xcode export")
  while [ $# -gt 0 ]; do case "$1" in --ipa-path | --pkg-path) echo app > "$2" ;; esac; shift; done ;;
esac
`;

const heldBuild = `#!${process.execPath}
import { openSync, writeSync } from "node:fs";
const pipe = openSync(process.argv[2], "w");
writeSync(pipe, "building ");
setTimeout(() => writeSync(pipe, "finished"), 20_000);
`;

// The lease runs its command here, and the Mac is this host.
const factory = `#!/bin/sh
echo "$*" >> "$HOME/factory.log"
while [ "$1" != -- ]; do shift; done
shift
exec "$@"
`;

const ssh = `#!/bin/sh
shift
exec sh -c "$*"
`;

const setUp = async () => {
  const home = await mkdtemp(path.join(tmpdir(), "orbis-testflight-"));
  const bin = path.join(home, ".local/bin");
  await mkdir(bin, { recursive: true });

  const tools = {
    asc,
    factory,
    "held-build": heldBuild,
    "launchctl.mjs": launchctl,
    ssh,
    xcodegen: "#!/bin/sh\n",
  };

  await Promise.all(
    Object.entries(tools).map(async ([name, text]) => {
      const file = path.join(bin, name.replace(".mjs", ""));
      await writeFile(file, text);
      await chmod(file, 0o755);
    })
  );
  // A file with no extension is CommonJS unless its folder says otherwise.
  await writeFile(path.join(bin, "package.json"), '{"type":"module"}');
  await writeFile(path.join(home, "notes.txt"), "Try the new player.\n");

  const env = {
    ...process.env,
    ASC_KEY_PATH: "key",
    FACTORY_BIN: path.join(bin, "factory"),
    HOME: home,
    ORBIS_TESTFLIGHT_SSH: "mac",
    PATH: `${bin}:${process.env.PATH}`,
  };

  return { env, home };
};

const read = (home, name) => readFile(path.join(home, name), "utf-8");

const run = async (command, args, env = process.env) => {
  const child = spawn(command, args, { cwd: root, env });
  const errors = child.stderr.setEncoding("utf-8").toArray();
  child.stdout.resume();
  const [code] = await once(child, "close");
  const stderr = await errors;

  return { code, stderr: stderr.join("") };
};

// A whole build, from the agent's host.
const ship = (home, env) =>
  run(
    "bash",
    [script, "all", "--build", "7", "--notes", path.join(home, "notes.txt")],
    env
  );

describe("scripts/testflight/upload.sh", { concurrency: true }, () => {
  test("ships each platform: one lease per archive, and the upload outside it", async () => {
    const { env, home } = await setUp();
    assert.deepEqual(await ship(home, env), { code: 0, stderr: "" });
    const leasesText = await read(home, "factory.log");
    const leases = leasesText.trim().split("\n");
    assert.equal(leases.length, 3);
    assert.ok(
      leases.every((line) =>
        /^lease run .*--host mac .*-- bash scripts\/testflight\/upload\.sh archive /u.test(
          line
        )
      )
    );

    const uploadsText = await read(home, "asc.log");

    const uploads = uploadsText
      .split("\n")
      .filter((line) => line.startsWith("publish testflight"));

    assert.equal(uploads.length, 3);
    assert.ok(
      uploads.every((line) => line.includes("--test-notes Try the new player."))
    );
    assert.match(
      uploads.find((line) => line.includes("MAC_OS")),
      /--pkg \S+ --version 0\.1\.0 --build-number 7/u
    );
  });

  test("a failed platform does not stop the others, and the script fails", async () => {
    const { env, home } = await setUp();
    await writeFile(path.join(home, "fails"), "iOS");
    const { code, stderr } = await ship(home, env);
    assert.equal(code, 1);
    assert.match(stderr, /build 7 failed on IOS\n/u);
    const log = await read(home, "asc.log");
    assert.equal(log.match(/publish testflight/gu).length, 2);
  });

  for (const signal of ["SIGTERM", "SIGKILL"]) {
    test(`the build stops when the lease ends its command with ${signal}`, async () => {
      const { env, home } = await setUp();
      const pipe = path.join(home, "held");
      await run("mkfifo", [pipe]);

      const lease = spawn(
        "bash",
        [script, "archive", "--platform", "IOS", "--build", "7"],
        { cwd: root, env, stdio: "ignore" }
      );

      // Reads until the build, the pipe's only writer, is gone.
      const build = spawn("cat", [pipe]);
      const ended = once(build, "close");

      const [output] = await once(build.stdout, "data");
      const rest = build.stdout.toArray();
      lease.kill(signal);
      await ended;
      const later = await rest;
      assert.equal(`${output}${later.join("")}`, "building ");
    });
  }
});
