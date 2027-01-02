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
// clone reads its lists. A clone takes the value its number names, as `LaneService` does. A build
// only prints its arguments.
const xcodebuild = `#!${process.execPath}
if (process.argv.includes("build-for-testing")) {
  console.log(process.argv.slice(2).join("\\n"));
  process.exit();
}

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

if (process.env.LANE_TEST_FAILS) {
  console.log("Test suite 'PeopleUITests' started on 'Clone 2 of iPhone - Orbis (1)'");
  process.exit(65);
}
`;

// Stands in for xcresulttool: after a failed run the bundle holds one picture, unless the
// bundle cannot be read.
const xcrun = `#!${process.execPath}
import { writeFileSync } from "node:fs";
const failure = process.env.LANE_TEST_FAILS;
if (failure === "unreadable") process.exit(1);
const out = process.argv.indexOf("--output-path");
if (out !== -1) {
  const directory = process.argv[out + 1];
  if (failure) writeFileSync(directory + "/raw.png", "picture");
  writeFileSync(directory + "/manifest.json", JSON.stringify(failure ? [{
    attachments: [{
      deviceName: "Clone 2 of iPhone",
      exportedFileName: "raw.png",
      suggestedHumanReadableName: "people_0_00000000-0000-0000-0000-000000000000.png",
    }],
    testIdentifier: "PeopleUITests/testPeople()",
  }] : []));
}
if (process.argv.includes("test-results")) {
  console.log(JSON.stringify({ result: failure ? "Failed" : "Passed" }));
}
`;

/// Runs a lane, the journeys unless told otherwise, with the stand-ins and returns its result and
/// output folder.
const runLane = async (t, env = {}, lanes = ["--journeys"]) => {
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
    ["scripts/native-lanes.mjs", ...lanes, "--out", out],
    {
      cwd: root,
      encoding: "utf-8",
      env: {
        ...process.env,
        ...env,
        PATH: `${tools}${path.delimiter}${process.env.PATH}`,
      },
    }
  );

  return { lane, out };
};

const testResult = async (out) =>
  JSON.parse(await readFile(path.join(out, "test-results.json"), "utf-8"))
    .result;

test("what a journey makes on one clone does not show on the other", async (t) => {
  const { lane, out } = await runLane(t);
  assert.equal(lane.status, 0, lane.stderr);
  assert.equal(await testResult(out), "Passed");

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

test("a failed run saves its pictures and results, and the lane still fails", async (t) => {
  const { lane, out } = await runLane(t, { LANE_TEST_FAILS: "tests" });

  assert.equal(lane.status, 1, lane.stderr);
  assert.match(lane.stderr, /xcodebuild .* exited 65/u);
  assert.doesNotMatch(lane.stdout, /lane completed/u);
  assert.equal(await testResult(out), "Failed");
  assert.match(
    await readFile(path.join(out, "xcodebuild.log"), "utf-8"),
    /Test suite 'PeopleUITests' started/u
  );

  const picture = "worker-2/PeopleUITests-testPeople/people.png";
  assert.equal(await readFile(path.join(out, picture), "utf-8"), "picture");
  const manifest = await readFile(path.join(out, "manifest.json"), "utf-8");
  assert.equal(
    JSON.parse(manifest)[0].attachments[0].exportedFileName,
    picture
  );
});

test("a failed run whose bundle cannot be read still reports the test failure", async (t) => {
  const { lane, out } = await runLane(t, { LANE_TEST_FAILS: "unreadable" });

  assert.equal(lane.status, 1, lane.stderr);
  assert.match(lane.stderr, /results were not saved/u);
  assert.match(lane.stderr, /xcodebuild .* exited 65/u);
  assert.match(
    await readFile(path.join(out, "xcodebuild.log"), "utf-8"),
    /Test suite 'PeopleUITests' started/u
  );
});

test("only the macOS host of the unit tests is built as a background app", async (t) => {
  const built = async (...lanes) => {
    const { lane } = await runLane(t, {}, [
      ...lanes,
      "--build-for-testing",
      "--only",
      "OrbisTests",
    ]);

    assert.equal(lane.status, 0, lane.stderr);
    assert.match(lane.stdout, /^build-for-testing$/mu);

    return lane.stdout.includes("LSBackgroundOnly");
  };

  assert.equal(await built("--unit", "--macos"), true);
  assert.equal(await built("--unit"), false);
  assert.equal(await built("--tvos"), false);
});
