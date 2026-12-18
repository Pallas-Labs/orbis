#!/usr/bin/env node
// Drives the native lanes. Starts a temporary Orbis service, pairs a device, generates the
// Xcode project with that service's address and token, runs the tests, and exports the
// screenshots the journeys attached.
//
// Usage:
//   node scripts/native-lanes.mjs --unit        # unit tests only
//   node scripts/native-lanes.mjs --journeys    # UI journeys on two simulator clones
//   node scripts/native-lanes.mjs               # both
//   node scripts/native-lanes.mjs --unit --macos # unit tests on the macOS host
//   node scripts/native-lanes.mjs --tvos --journeys # the TV journey on the Apple TV 4K simulator
//
// Options: --name <simulator name>  --udid <simulator UUID>  --out <screenshot directory>
// --only <test> runs only that test, class or bundle; --skip <test> leaves it out. Both repeat.
// --macos runs the unit tests on the macOS destination instead of the simulator.
// --unsigned (with --macos) builds without code signing, for a Mac with no development
// certificate, such as Cortex.
// --tvos runs the OrbisTV scheme on a tvOS simulator (default name "Apple TV 4K (3rd
// generation)", the device type every Mac's tvOS runtime has), with
// silent audio seeded so a playback check never sounds in the room.
// --build-for-testing builds the app and test bundles and starts no service; the destination
// is --udid or --name, and a simulator need not be booted. --test-without-building then runs
// the tests on those products, with the same other options, in the same checkout.

import { spawn, spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

const startedAt = performance.now();
const root = path.resolve(import.meta.dirname, "..");
const native = path.join(root, "apps", "apple");

const argument = (name, fallback) => {
  const index = process.argv.indexOf(`--${name}`);

  return index === -1 ? fallback : process.argv[index + 1];
};

const unitOnly = process.argv.includes("--unit");
const journeysOnly = process.argv.includes("--journeys");

// A hosted macOS run proves the tests never touch real pairing storage on the machine that
// runs them, which the simulator run cannot show. Journeys stay simulator-only: the UI test
// bundle is iOS-only, so --macos always means the unit tests.
const macos = process.argv.includes("--macos");
const tvos = process.argv.includes("--tvos");
const unsigned = process.argv.includes("--unsigned");

if (unsigned && !macos) {
  console.error("--unsigned applies only to --macos runs");
  process.exit(2);
}

// The split lane (PAL-2257): a lease builds under an Xcode slot, then tests in the same folder
// under a simulator slot, so the simulator is held only while tests run.
const buildForTesting = process.argv.includes("--build-for-testing");
const testWithoutBuilding = process.argv.includes("--test-without-building");

if (buildForTesting && testWithoutBuilding) {
  console.error(
    "give --build-for-testing or --test-without-building, not both"
  );
  process.exit(2);
}

const simulator = argument(
  "name",
  tvos ? "Apple TV 4K (3rd generation)" : "Orbis Lanes"
);

const simulatorUdid = argument("udid");

const shots = path.resolve(
  argument("out", path.join(tmpdir(), "orbis-lane-shots"))
);

const only = [];

const onlyTests = process.argv.flatMap((value, index, args) =>
  value === "--only" && args[index + 1] ? [args[index + 1]] : []
);

const [onlyTest] = onlyTests;

const skipTests = process.argv.flatMap((value, index, args) =>
  value === "--skip" && args[index + 1] ? [args[index + 1]] : []
);

const parallelJourneys =
  journeysOnly && !macos && !tvos && !unitOnly && !onlyTest;

const workerCount = parallelJourneys ? 2 : 1;

if (onlyTest) {
  only.push(...onlyTests.map((test) => `-only-testing:${test}`));
} else if (macos || unitOnly) {
  only.push("-only-testing:OrbisTests");
} else if (journeysOnly) {
  only.push(
    tvos ? "-only-testing:OrbisTVUITests" : "-only-testing:OrbisUITests"
  );
}

const run = (command, options) => {
  const result = spawnSync(command[0], command.slice(1), {
    encoding: "utf-8",
    ...options,
  });

  if (result.status !== 0) {
    process.stderr.write(result.stdout ?? "");
    process.stderr.write(result.stderr ?? "");
    throw new Error(`${command.join(" ")} exited ${result.status}`);
  }

  return result.stdout ?? "";
};

/// Waits for the service to answer. Any HTTP status means it is listening. Written as a
/// bounded retry rather than a polling loop so each attempt is a separate await.
const waitForService = async (address, deadline = Date.now() + 30_000) => {
  try {
    await fetch(`${address}/health`, { signal: AbortSignal.timeout(5000) });
  } catch (error) {
    if (Date.now() > deadline) {
      throw new Error(`the lane service never answered at ${address}`, {
        cause: error,
      });
    }

    await sleep(250);
    await waitForService(address, deadline);
  }
};

const unusedPort = async (excluded) => {
  const listener = createServer();
  const listening = once(listener, "listening");
  listener.listen(0, "127.0.0.1");
  await listening;
  const { port } = listener.address();
  const closed = once(listener, "close");
  listener.close();
  await closed;

  return port === excluded ? unusedPort(excluded) : port;
};

const dataDirectory = mkdtempSync(path.join(tmpdir(), "orbis-lane-"));
const port = await unusedPort();
const externalAddress = argument("service-address");
const externalToken = argument("service-token");

if (externalAddress && (!externalToken || !onlyTest)) {
  throw new Error(
    "--service-address requires --service-token and --only for a fixture journey."
  );
}

const address = externalAddress ?? `http://127.0.0.1:${port}`;
const seedPort = await unusedPort(port);

const seedAddress = argument(
  "seed-address",
  externalAddress ?? `http://127.0.0.1:${seedPort}`
);

const resultBundle = path.join(native, "DerivedData", "result.xcresult");
let server;
let seedServer;

const stop = () => {
  if (tvos) {
    // A failed TV run must not leave the Set playing on the simulator.
    spawnSync("xcrun", [
      "simctl",
      "terminate",
      simulatorUdid ?? simulator,
      "app.orbis.client",
    ]);
  }

  if (server && server.exitCode === null) {
    server.kill("SIGTERM");
  }

  if (seedServer && seedServer.exitCode === null) {
    seedServer.kill("SIGTERM");
  }

  rmSync(dataDirectory, { force: true, recursive: true });
};

process.on("exit", stop);

process.on("SIGINT", () => {
  process.exit(130);
});

/// Runs one xcodebuild action on the lane's scheme and destination and returns its output.
const xcodebuild = (action, env = {}) =>
  run(
    [
      "xcodebuild",
      "-project",
      "Orbis.xcodeproj",
      "-scheme",
      tvos ? "OrbisTV" : "Orbis",
      "-destination",
      macos
        ? "platform=macOS"
        : `platform=${tvos ? "tvOS" : "iOS"} Simulator,${simulatorUdid ? `id=${simulatorUdid}` : `name=${simulator}`}`,
      // Ad-hoc signing gives the simulator build the entitlement its keychain needs, while
      // leaving the committed project device-ready. The macOS host cannot ad-hoc sign that
      // entitlement, so the macOS run uses automatic signing with the local development
      // identity from project.yml instead, or no signing at all with --unsigned.
      ...(macos ? [] : ["CODE_SIGN_IDENTITY=-"]),
      ...(unsigned ? ["CODE_SIGNING_ALLOWED=NO"] : []),
      "-derivedDataPath",
      path.join(native, "DerivedData"),
      ...(action === "build-for-testing"
        ? []
        : ["-resultBundlePath", resultBundle]),
      ...only,
      ...skipTests.map((test) => `-skip-testing:${test}`),
      ...(parallelJourneys
        ? [
            "-parallel-testing-enabled",
            "YES",
            "-parallel-testing-worker-count",
            String(workerCount),
          ]
        : []),
      action,
    ],
    {
      cwd: native,
      env: { ...process.env, ...env },
      maxBuffer: 32 * 1024 * 1024,
      stdio: ["ignore", "pipe", "inherit"],
    }
  );

const secondsSinceStart = () =>
  Number(((performance.now() - startedAt) / 1000).toFixed(3));

const testLane = async () => {
  let token = externalToken;
  let settingsToken = externalToken;

  if (!externalAddress) {
    token = randomBytes(32).toString("base64url");
    settingsToken = randomBytes(32).toString("base64url");
    server = spawn("bun", ["scripts/fixture.ts"], {
      cwd: root,
      env: {
        ...process.env,
        ORBIS_COBALT_API_KEY: "lane",
        ORBIS_COBALT_URL: `${seedAddress}/cobalt`,
        // The TV journey watches a code expire and the TV replace it, so a request lives 12
        // seconds rather than 2 minutes. Each new request counts as a sign-in attempt, and the
        // journeys stay under the 20 a minute one client may make.
        ORBIS_FIXTURE_APPROVAL_LIFETIME_MS: tvos ? "12000" : "",
        ORBIS_FIXTURE_DATA_DIR: dataDirectory,
        ORBIS_FIXTURE_PORT: String(port),
        ORBIS_FIXTURE_SETTINGS_TOKEN: settingsToken,
        ORBIS_FIXTURE_TOKEN: token,
        ORBIS_OPENROUTER_API_KEY: "",
        ORBIS_YOUTUBE_API_KEY: "",
        ORBIS_YTDLP_BIN: "",
      },
      stdio: ["ignore", "pipe", "inherit"],
    });
    const [readyChunk] = await once(server.stdout, "data");
    const ready = JSON.parse(readyChunk.toString().split(/\r?\n/u)[0]);

    if (
      ready.address !== address ||
      ready.token !== token ||
      ready.settingsToken !== settingsToken
    ) {
      throw new Error("the fixture printed an invalid ready record");
    }

    await waitForService(address);
    console.log(`lane service: ${address}`);
  }

  if (!token) {
    throw new Error("The lane requires a fixture token.");
  }

  // Seed one Set through the service's own HTTP path so a journey has something to find.
  const seeded = await fetch(`${address}/sets`, {
    body: JSON.stringify({
      tags: ["techno"],
      title: "Night session",
      url: "https://www.youtube.com/watch?v=abcdefghijk",
    }),
    headers: {
      authorization: `Bearer ${token}`,
      "content-type": "application/json",
    },
    method: "POST",
    signal: AbortSignal.timeout(30_000),
  });

  if (!seeded.ok) {
    throw new Error(`seeding the lane library failed with ${seeded.status}`);
  }

  if (!externalAddress) {
    seedServer = spawn(
      "bun",
      [
        "scripts/seed-lane-audio.mjs",
        dataDirectory,
        path.join(
          root,
          "scripts",
          "fixtures",
          tvos ? "silent-set.m4a" : "ready-set.m4a"
        ),
        String(seedPort),
        address,
      ],
      { cwd: root, stdio: ["ignore", "ignore", "inherit"] }
    );
    await waitForService(seedAddress);
  }

  // A test-without-building run uses the project and products its build step left.
  if (!testWithoutBuilding) {
    run(["xcodegen", "generate"], { cwd: native });
  }

  rmSync(resultBundle, { force: true, recursive: true });

  // The scheme's test action reads these when the tests run, which is how a journey test
  // receives the address and token it types into the connection screen.
  const testOutput = xcodebuild(
    testWithoutBuilding ? "test-without-building" : "test",
    {
      ORBIS_UI_TEST_ADDRESS: address,
      ORBIS_UI_TEST_SEED_ADDRESS: seedAddress,
      ORBIS_UI_TEST_SETTINGS_TOKEN: settingsToken,
      ORBIS_UI_TEST_TOKEN: token,
    }
  );

  process.stdout.write(testOutput);

  const testWorkers = new Map();

  for (const match of testOutput.matchAll(
    /^Test suite '(?<suite>[^']+)' started on '(?<worker>Clone (?<number>\d+) of .+?) - .+'$/gmu
  )) {
    testWorkers.set(match.groups.suite, {
      directory: `worker-${match.groups.number}`,
      name: match.groups.worker,
    });
  }

  // The export refuses to write into a directory that already holds a manifest, so a second
  // run would fail after the tests passed.
  rmSync(shots, { force: true, recursive: true });
  mkdirSync(shots, { recursive: true });
  writeFileSync(path.join(shots, "xcodebuild.log"), testOutput);
  run(
    [
      "xcrun",
      "xcresulttool",
      "export",
      "attachments",
      "--path",
      resultBundle,
      "--output-path",
      shots,
    ],
    { cwd: native }
  );

  const manifest = JSON.parse(
    readFileSync(path.join(shots, "manifest.json"), "utf-8")
  );

  const workers = new Map();

  for (const test of manifest) {
    for (const attachment of test.attachments) {
      const assignment = testWorkers.get(test.testIdentifier.split("/")[0]);

      if (parallelJourneys && !assignment) {
        throw new Error(`no simulator worker found for ${test.testIdentifier}`);
      }

      const worker = assignment ?? {
        directory: "worker-1",
        name: attachment.deviceName,
      };

      workers.set(worker.name, worker);

      const named = attachment.suggestedHumanReadableName.replace(
        /_(?<iteration>\d+)_[0-9A-F-]{36}(?=\.\w+$)/u,
        (_suffix, iteration) => (iteration === "0" ? "" : `-${iteration}`)
      );

      const directory = parallelJourneys
        ? path.join(
            worker.directory,
            test.testIdentifier
              .replaceAll(/[^a-zA-Z0-9_-]+/gu, "-")
              .replace(/-$/u, "")
          )
        : ".";

      mkdirSync(path.join(shots, directory), { recursive: true });
      const exported = path.join(directory, named);
      renameSync(
        path.join(shots, attachment.exportedFileName),
        path.join(shots, exported)
      );
      attachment.exportedFileName = exported;
    }
  }

  writeFileSync(
    path.join(shots, "manifest.json"),
    `${JSON.stringify(manifest, null, 2)}\n`
  );
  const elapsedSeconds = secondsSinceStart();
  writeFileSync(
    path.join(shots, "lane.json"),
    `${JSON.stringify(
      {
        elapsedSeconds,
        requestedWorkers: workerCount,
        simulator,
        simulatorUdid,
        workers: [...workers.values()],
      },
      null,
      2
    )}\n`
  );
  writeFileSync(
    path.join(shots, "lane.txt"),
    `service=${address}\nsimulator=${simulator}\n`
  );
  console.log(`screenshots: ${shots}`);
  console.log(`lane completed in ${elapsedSeconds}s`);
};

try {
  // A journeys-only run is for UI journeys, so the style gate and the design package are left
  // to the unit run and CI.
  if (!journeysOnly && !onlyTest && !testWithoutBuilding) {
    // swift-format ships with the Xcode toolchain, so the native style gate needs no install.
    run(["bun", "run", "native:format"], { cwd: root });

    // The design system is a package the app links, so its own rules are verified in the same
    // run as the app's tests rather than by a separate command someone has to remember.
    const design = run(["swift", "test"], {
      cwd: path.join(native, "OrbisDesign"),
    });

    const designSummary = /Test run with [^\n]*passed[^\n]*/u.exec(design);
    console.log(`design package: ${designSummary?.[0] ?? "tests passed"}`);
  }

  if (buildForTesting) {
    run(["xcodegen", "generate"], { cwd: native });
    process.stdout.write(xcodebuild("build-for-testing"));
    console.log(`lane built in ${secondsSinceStart()}s`);
  } else {
    await testLane();
  }
} catch (error) {
  console.error(error instanceof Error ? error.message : error);
  process.exitCode = 1;
} finally {
  stop();
}
