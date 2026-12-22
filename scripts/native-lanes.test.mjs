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

// Stands in for xcodebuild: a journey on clone 1 makes a Playlist and saves a Set, then each
// clone reads its lists. A clone takes the value its number names, as `LaneService` does.
const xcodebuild = `#!${process.execPath}
const values = (name) => process.env["ORBIS_UI_TEST_" + name].split(",");

const call = async (clone, method, route, body) => {
  const own = (name) => values(name)[clone - 1] ?? values(name)[0];
  const response = await fetch(own("ADDRESS") + route, {
    body: body && JSON.stringify(body),
    headers: {
      authorization: "Bearer " + own("TOKEN"),
      "content-type": "application/json",
    },
    method,
  });

  if (!response.ok) {
    throw new Error(route + " answered " + response.status);
  }

  return await response.json();
};

await call(1, "POST", "/playlists", { name: "From clone 1" });
await call(1, "POST", "/sets", {
  title: "Set from clone 1",
  url: "https://www.youtube.com/watch?v=zzzzzzzzzzz",
});

const seen = async (clone) => ({
  playlists: (await call(clone, "GET", "/playlists")).playlists.map(({ name }) => name),
  sets: (await call(clone, "GET", "/sets")).sets.map(({ title }) => title),
});

console.log(JSON.stringify({
  arguments: process.argv.slice(2),
  clones: [await seen(1), await seen(2)],
}));
`;

const xcrun = `#!${process.execPath}
import { writeFileSync } from "node:fs";
const out = process.argv.indexOf("--output-path");
if (out !== -1) writeFileSync(process.argv[out + 1] + "/manifest.json", "[]");
`;

test("what a journey makes on one clone does not show on the other", async (t) => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-lanes-test-"));
  t.after(async () => {
    await rm(directory, { force: true, recursive: true });
  });
  const tools = path.join(directory, "bin");
  await mkdir(tools);
  await writeFile(path.join(tools, "package.json"), '{"type":"module"}');
  await Promise.all(
    Object.entries({ xcodebuild, xcodegen: "#!/bin/sh\n", xcrun }).map(
      async ([name, source]) => {
        await writeFile(path.join(tools, name), source);
        await chmod(path.join(tools, name), 0o755);
      }
    )
  );

  const out = path.join(directory, "out");

  const lane = spawnSync(
    process.execPath,
    ["scripts/native-lanes.mjs", "--journeys", "--out", out],
    {
      cwd: root,
      encoding: "utf-8",
      env: {
        ...process.env,
        PATH: `${tools}${path.delimiter}${process.env.PATH}`,
      },
    }
  );

  assert.equal(lane.status, 0, lane.stderr);

  const log = await readFile(path.join(out, "xcodebuild.log"), "utf-8");
  const run = JSON.parse(log);
  const workers = run.arguments.indexOf("-parallel-testing-worker-count");
  assert.equal(run.arguments[workers + 1], "2");
  assert.deepEqual(run.clones, [
    {
      playlists: ["From clone 1"],
      sets: ["Set from clone 1", "Night session"],
    },
    { playlists: [], sets: ["Night session"] },
  ]);
});
