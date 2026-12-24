import assert from "node:assert/strict";
import {
  copyFile,
  mkdir,
  readdir,
  rename,
  rm,
  symlink,
  writeFile,
} from "node:fs/promises";
import path from "node:path";

import type { SaveSetInput } from "@orbis/contracts";
import { AudioStateSchema, SavedSetSchema } from "@orbis/contracts/http-api";
import { Schema } from "effect";
import { Miniflare } from "miniflare";

import { startAudioNode } from "../../server/src/audio-node.js";
import { configureLogging } from "../../server/src/logging.js";
import type { LoggingOptions } from "../../server/src/logging.js";
import {
  pollUntil,
  runInOrder,
  waitUntil,
} from "../../server/src/test-http.js";
import { workerModules } from "./worker-modules.js";

// A real node and a real Group: audio the node holds but cannot read stays, and so does its
// Set's ready Download (PAL-4585). Ways this journey could pass while audio is lost:
// - it reads the Set or the folder before the Group has settled the inventory, or before the
//   node has run the Group's `release`: `settled` waits for a Download that comes after both;
// - the stand-in never fails a probe: each step also checks what the node logged;
// - the node process keeps an earlier probe's result: each step starts a new node.

const decodeSavedSet = Schema.decodeUnknownSync(SavedSetSchema);
const decodeAudioState = Schema.decodeUnknownSync(AudioStateSchema);

const MissingAudioEvent = Schema.Struct({
  event: Schema.Literal("group-audio-missing"),
  level: Schema.String,
  lost: Schema.Number,
  ready: Schema.Number,
  sets: Schema.Array(Schema.String),
});

const decodeMissingAudio = Schema.decodeUnknownSync(MissingAudioEvent);

const artifact = path.resolve(
  import.meta.dir,
  "../../../.cache/unread-audio",
  crypto.randomUUID()
);

const audioDir = path.join(artifact, "audio");
const fixture = path.join(artifact, "fixture.mp3");
const ffprobePath = path.join(artifact, "ffprobe");
const mode = path.join(artifact, "ffprobe-mode");

await mkdir(audioDir, { recursive: true });

const generated = Bun.spawn([
  "ffmpeg",
  "-v",
  "error",
  "-f",
  "lavfi",
  "-i",
  "sine=frequency=440:duration=1",
  fixture,
]);

assert.equal(await generated.exited, 0);

/** The mode file holds `ok`, `killed`, or the name of the one file ffprobe refuses. */
const installProbe = () =>
  writeFile(
    ffprobePath,
    `#!/bin/sh\nfor last; do :; done\nmode=$(cat ${JSON.stringify(mode)})\n[ "$mode" = killed ] && kill -9 $$\n[ "$mode" = "$(basename "$last")" ] && { echo refused >&2; exit 1; }\nexec ffprobe "$@"\n`,
    { mode: 0o755 }
  );

await writeFile(mode, "ok");

await installProbe();

const bundle = await Bun.build({
  entrypoints: [path.join(import.meta.dir, "node-worker.ts")],
  external: ["cloudflare:workers", "node:*"],
  target: "browser",
});

assert.equal(bundle.success, true, String(bundle.logs));

const [output] = bundle.outputs;

assert.ok(output !== undefined);

const groupLog: string[] = [];

const runtime = new Miniflare({
  bindings: {
    AUDIO_NODE_URL: "https://audio.example",
    STREAM_GRANT_SECRET: "ab".repeat(32),
  },
  compatibilityDate: "2026-07-30",
  compatibilityFlags: ["nodejs_compat"],
  durableObjects: { GROUP: { className: "Group", useSQLite: true } },
  durableObjectsPersist: path.join(artifact, "storage"),
  handleStructuredLogs: ({ message }: { message: string }) => {
    groupLog.push(message);
  },
  modules: workerModules(await output.text()),
});

const request = (route: string, method = "GET", body?: SaveSetInput) =>
  runtime.dispatchFetch(`http://orbis/api${route}`, {
    body: body === undefined ? undefined : JSON.stringify(body),
    headers: {
      authorization: "Bearer client-token",
      // The Worker drops a connection that idles between steps, and a POST on it is not retried.
      connection: "close",
      "content-type": "application/json",
    },
    method,
  });

const save = async (name: string) => {
  const response = await request("/sets", "POST", {
    tags: [],
    title: name,
    url: `https://soundcloud.com/fixture/${name}`,
  });

  assert.equal(response.status, 201, await response.clone().text());

  return decodeSavedSet(await response.json()).id;
};

const stateOf = async (id: string) => {
  const response = await request(`/sets/${id}/audio/state`);

  return decodeAudioState(await response.json()).state;
};

const reached = (id: string, state: string) =>
  waitUntil(async () => (await stateOf(id)) === state, {
    message: `Set ${id} never reached ${state}`,
  });

const missingAudio = () =>
  groupLog
    .flatMap((text) => text.split("\n"))
    .flatMap((line) =>
      line.includes('"event":"group-audio-missing"')
        ? [decodeMissingAudio(JSON.parse(line))]
        : []
    );

const fileOf = (id: string) => path.join(audioDir, `${id}.mp3`);

const steps: string[] = [];

let settledCount = 0;

/**
 * Waits until the Group has settled the newest inventory and the node has run each command
 * that came of it. The Group starts a Download only after the pass, and the node takes
 * commands in order. This node has no backend, so the Download then reads failed.
 */
const settled = async () => {
  settledCount += 1;
  await reached(await save(`after-pass-${settledCount}`), "failed");
};

type WideEvent = Parameters<NonNullable<LoggingOptions["onEvent"]>>[0];

/** Starts a node, runs `step` beside it, then stops it, as one life of the service. */
const withNode = async (
  step: (named: (event: string) => readonly WideEvent[]) => Promise<void>
) => {
  const events: WideEvent[] = [];
  const { host } = await runtime.ready;

  const node = await startAudioNode({
    audioDir,
    ffprobePath,
    groupUrl: `ws://${host}/api/node`,
    logging: {
      onEvent: (event) => {
        events.push(event);
      },
      silent: true,
    },
    nodeKey: "node-token",
    reconnectDelayMs: 10,
  });

  try {
    await step((name) => events.filter((event) => event.event === name));
  } finally {
    await node.close();
  }
};

const names = ["one", "two", "three", "four", "five"];
const ids: string[] = [];

/** Every Set but `gone` is ready with its file; each Set in `gone` is at none without one. */
const assertHeld = async (step: string, gone: readonly string[] = []) => {
  const states = await Promise.all(ids.map((id) => stateOf(id)));
  const files = await readdir(audioDir);
  assert.deepEqual(
    ids.map((id, index) => [
      names[index],
      states[index],
      files.includes(`${id}.mp3`),
    ]),
    ids.map((id, index) =>
      gone.includes(id)
        ? [names[index], "none", false]
        : [names[index], "ready", true]
    ),
    step
  );
  steps.push(step);
};

configureLogging({ silent: true });

try {
  const seeded = await request("/__seed-node");
  assert.equal(await seeded.text(), "seeded");
  await runInOrder(names, async (name) => {
    ids.push(await save(name));
  });
  await Promise.all(ids.map((id) => copyFile(fixture, fileOf(id))));
  const [first = "", second = ""] = ids;

  await withNode(async () => {
    await settled();
    await assertHeld("every probe works");
  });

  // ffprobe ran and refused one file among good ones.
  await writeFile(mode, `${first}.mp3`);
  await withNode(async (named) => {
    await settled();
    await assertHeld("ffprobe refuses one file");
    assert.equal(named("node-link-connected")[0]?.unread, 1);
  });
  await writeFile(mode, "ok");
  await withNode(async () => {
    await settled();
    await assertHeld("ffprobe reads the refused file again");
  });

  // The file is there, but the node cannot look at it.
  await rename(fileOf(first), fixture);
  await symlink(fileOf(first), fileOf(first));
  await withNode(async (named) => {
    await settled();
    await assertHeld("one file cannot be looked at");
    assert.equal(named("node-link-connected")[0]?.unread, 1);
  });
  await rm(fileOf(first));
  await copyFile(fixture, fileOf(first));
  await withNode(async () => {
    await settled();
    await assertHeld("the node can look at the file again");
  });

  // ffprobe cannot run, so no inventory goes out until it can.
  const outages = [
    { down: () => rm(ffprobePath), name: "is missing", up: installProbe },
    {
      down: () => writeFile(mode, "killed"),
      name: "is killed",
      up: () => writeFile(mode, "ok"),
    },
  ];

  await runInOrder(outages, async ({ down, name, up }) => {
    await down();
    await withNode(async (named) => {
      await waitUntil(() => named("node-link-reconnecting").length >= 3, {
        message: "the node did not try again",
      });
      assert.deepEqual(named("node-link-connected"), []);
      await assertHeld(`ffprobe ${name}`);
      await up();
      await settled();
      assert.equal(named("node-link-connected")[0]?.files, ids.length);
      await assertHeld(`ffprobe works again after it ${name}`);
    });
  });
  assert.deepEqual(missingAudio(), []);

  // A file that is really gone still moves its Set to none.
  await rm(fileOf(second));
  await withNode(async () => {
    await settled();
    await assertHeld("one file is gone", [second]);
  });

  const others = ids.slice(2);
  await Promise.all(others.map((id) => rm(fileOf(id))));
  await withNode(async () => {
    await settled();
    await assertHeld("three files are gone", [second, ...others]);
  });

  const events = await pollUntil(() => {
    const found = missingAudio();

    return Promise.resolve(found.length === 2 ? found : null);
  });

  assert.deepEqual(
    events.map(({ level, lost, ready, sets }) => ({
      level,
      lost,
      ready,
      sets: sets.toSorted(),
    })),
    [
      { level: "warn", lost: 1, ready: 5, sets: [second] },
      { level: "error", lost: 3, ready: 4, sets: others.toSorted() },
    ]
  );

  // A Set at none with a file that reads and one that does not: neither file goes.
  const unreadCopy = path.join(audioDir, `${second}.ogg`);
  await copyFile(fixture, fileOf(second));
  await copyFile(fixture, unreadCopy);
  await writeFile(mode, `${second}.ogg`);
  await withNode(async () => {
    await settled();
    const files = await readdir(audioDir);
    assert.deepEqual(
      files.filter((file) => file.startsWith(second)).toSorted(),
      [`${second}.mp3`, `${second}.ogg`]
    );
    assert.equal(await stateOf(second), "none");
    steps.push("a Set at none has an unread file");
  });

  await writeFile(
    path.join(artifact, "result.json"),
    `${JSON.stringify({ events, steps }, null, 2)}\n`
  );
  console.log(steps.map((step) => `held: ${step}`).join("\n"));
  console.log(
    `Unread audio journey passed. ${path.join(artifact, "result.json")}`
  );
} finally {
  await writeFile(path.join(artifact, "group.log"), groupLog.join("\n"));
  await runtime.dispose();
}
