import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmod,
  mkdir,
  mkdtemp,
  readFile,
  rm,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { test } from "node:test";

const root = path.resolve(import.meta.dirname, "..");

// Another process on this host: just before each server starts, it tries to bind every loopback
// port the script has already named to that server, and logs what the OS answered (PAL-4434).
const portTaker = `
import { once } from "node:events";
import { appendFileSync } from "node:fs";
import { createServer } from "node:net";

const { HELD_PORTS_LOG, ORBIS_COBALT_URL = "", ORBIS_FIXTURE_PORT = "" } = process.env;
const named = [ORBIS_COBALT_URL, ORBIS_FIXTURE_PORT, ...process.argv.slice(2)]
  .map((value) => /^(?:http:\\/\\/127\\.0\\.0\\.1:)?(\\d+)(?:\\/|$)/u.exec(value)?.[1])
  .filter((port) => Number(port) > 0);

for (const port of named) {
  const other = createServer();
  const failed = once(other, "error");
  const bound = once(other, "listening");
  other.listen(Number(port), "127.0.0.1");
  const [error] = await Promise.race([failed, bound]);
  other.close();
  appendFileSync(HELD_PORTS_LOG, port + " " + (error?.code ?? "free") + "\\n");
}
`;

// Runs the port taker, then becomes the real bun, so a signal still reaches the server.
const bun = `#!/bin/sh
"${process.execPath}" "$(dirname "$0")/port-taker.mjs" "$@" || exit 1
exec "$(PATH="$REAL_PATH" command -v bun)" "$@"
`;

// Stands in for the tool each script runs against its services: it must reach the service
// through the held port while the script waits for it.
const xcodebuild = `#!${process.execPath}
const { ORBIS_UI_TEST_ADDRESS, ORBIS_UI_TEST_SEED_ADDRESS } = process.env;

for (const address of [ORBIS_UI_TEST_ADDRESS, ORBIS_UI_TEST_SEED_ADDRESS]) {
  await fetch(address + "/health");
}
`;

const xcrun = `#!${process.execPath}
import { writeFileSync } from "node:fs";
const out = process.argv.indexOf("--output-path");
if (out !== -1) writeFileSync(process.argv[out + 1] + "/manifest.json", "[]");
`;

// Prints every line the smoke test looks for, with the Sets the service holds.
const orbis = `#!${process.execPath}
const response = await fetch(process.env.ORBIS_ADDRESS + "/sets", {
  headers: { authorization: "Bearer " + process.env.ORBIS_TOKEN },
});
const { sets } = await response.json();
console.log("The queue is empty. Added to the queue. The service reported 404.");
for (const { id, title } of sets) {
  console.log("> " + id + "  " + title + "\\n  " + id + "  " + title);
}
process.exitCode = process.argv[3] === "missing" ? 1 : 0;
`;

const swift = '#!/bin/sh\ndirname "$0"\n';

/** Runs `command` with the stand-ins and returns its result and each named port's bind answer. */
const runWithPortTaker = async (t, command) => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-held-ports-"));
  t.after(async () => {
    await rm(directory, { force: true, recursive: true });
  });
  const tools = path.join(directory, "bin");
  const log = path.join(directory, "ports.log");
  await mkdir(tools);
  await writeFile(path.join(tools, "package.json"), '{"type":"module"}');
  await writeFile(path.join(tools, "port-taker.mjs"), portTaker);
  await writeFile(log, "");
  await Promise.all(
    Object.entries({
      bun,
      orbis,
      swift,
      xcodebuild,
      xcodegen: "#!/bin/sh\n",
      xcrun,
    }).map(async ([name, source]) => {
      await writeFile(path.join(tools, name), source);
      await chmod(path.join(tools, name), 0o755);
    })
  );

  const result = spawnSync(
    command[0],
    [...command.slice(1), "--out", path.join(directory, "out")],
    {
      cwd: root,
      encoding: "utf-8",
      env: {
        ...process.env,
        HELD_PORTS_LOG: log,
        PATH: `${tools}${path.delimiter}${process.env.PATH}`,
        REAL_PATH: process.env.PATH,
      },
    }
  );

  const ports = await readFile(log, "utf-8");

  return { ports: ports.trim().split("\n"), result };
};

for (const command of [
  [
    process.execPath,
    "scripts/native-lanes.mjs",
    "--only",
    "OrbisTests/HeldPorts",
  ],
  ["bun", "scripts/orbis-cli-smoke.mjs"],
]) {
  test(`${command[1]} holds each port from the pick until its server is behind it`, async (t) => {
    const { ports, result } = await runWithPortTaker(t, command);

    assert.equal(result.status, 0, result.stdout + result.stderr);

    for (const port of ports) {
      assert.match(port, /^\d+ EADDRINUSE$/u);
    }
  });
}
