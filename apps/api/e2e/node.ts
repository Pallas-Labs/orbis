import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdir, readdir, rm, writeFile } from "node:fs/promises";
import net from "node:net";
import path from "node:path";

import type { SaveSetInput } from "@orbis/contracts";
import {
  AudioStateSchema,
  SavedSetSchema,
  SetPageSchema,
} from "@orbis/contracts/http-api";
import type { NodeCommand, NodeMessage } from "@orbis/contracts/node";
import { NodeCommandSchema } from "@orbis/contracts/node";
import { Schema } from "effect";
import { Miniflare } from "miniflare";

import { issueStreamGrant } from "../../server/src/stream-grant-core.js";
import { runInOrder, runTimesInOrder } from "../../server/src/test-http.js";
import { workerModules } from "./worker-modules.js";

const decodeDetailsState = Schema.decodeUnknownSync(
  Schema.Struct({ details_state: Schema.String })
);

const decodeAudioState = Schema.decodeUnknownSync(AudioStateSchema);

const decodeRowState = Schema.decodeUnknownSync(
  Schema.Struct({ download_state: Schema.String })
);

const decodeSavedSet = Schema.decodeUnknownSync(SavedSetSchema);

const decodeSetPage = Schema.decodeUnknownSync(SetPageSchema);

const decodeNodeCommand = Schema.decodeUnknownSync(NodeCommandSchema);

const artifact = path.resolve(
  import.meta.dir,
  "../../../.cache/audio-node",
  crypto.randomUUID()
);

await mkdir(artifact, { recursive: true });

const bundle = await Bun.build({
  entrypoints: [path.join(import.meta.dir, "node-worker.ts")],
  external: ["cloudflare:workers", "node:*"],
  target: "browser",
});

assert.equal(bundle.success, true, String(bundle.logs));

const [output] = bundle.outputs;

assert.ok(output !== undefined);

const probe = Bun.serve({ fetch: () => new Response(), port: 0 });
const nodePort = probe.port;

await probe.stop(true);

const groupLog: string[] = [];
const collected: { body: string; accessId: string | null }[] = [];

const collector = Bun.serve({
  fetch: async (incoming) => {
    collected.push({
      accessId: incoming.headers.get("cf-access-client-id"),
      body: await incoming.text(),
    });

    return Response.json({});
  },
  hostname: "127.0.0.1",
  port: 0,
});

const runtimeOptions = {
  bindings: {
    AUDIO_NODE_URL: `http://127.0.0.1:${nodePort}`,
    SIGNOZ_OTLP_ACCESS_CLIENT_ID: "fixture-id",
    SIGNOZ_OTLP_ACCESS_CLIENT_SECRET: "fixture-secret",
    SIGNOZ_OTLP_URL: `http://127.0.0.1:${collector.port}/v1/logs`,
    STREAM_GRANT_SECRET: "11".repeat(32),
  },
  compatibilityDate: "2026-07-30",
  compatibilityFlags: ["nodejs_compat"],
  durableObjects: { GROUP: { className: "Group", useSQLite: true } },
  durableObjectsPersist: path.join(artifact, "storage"),
  handleStructuredLogs: ({ message }: { message: string }) => {
    groupLog.push(message);
  },
  modules: workerModules(await output.text()),
};

let runtime = new Miniflare(runtimeOptions);
const transcript: unknown[] = [];

const request = (
  route: string,
  method = "GET",
  body?: SaveSetInput,
  token = "client-token"
) =>
  runtime.dispatchFetch(`http://orbis/api${route}`, {
    body: body === undefined ? undefined : JSON.stringify(body),
    headers: {
      authorization: `Bearer ${token}`,
      // The Worker closes a connection that idles for 5 s, and a POST that reuses it is not sent again.
      connection: "close",
      "content-type": "application/json",
    },
    method,
  });

const AudioEvent = Schema.Struct({
  audio: Schema.Record(Schema.String, Schema.Unknown),
  ingress: Schema.optional(Schema.String),
  status: Schema.Number,
});

const decodeAudioEvent = Schema.decodeUnknownSync(AudioEvent);

/** The wide events, from captured process output, that record an audio request. */
const audioEvents = (lines: readonly string[]) =>
  lines
    .flatMap((text) => text.split("\n"))
    .flatMap((line) =>
      line.includes('"audio":') ? [decodeAudioEvent(JSON.parse(line))] : []
    );

const GroupEvent = Schema.Struct({
  ageMs: Schema.optional(Schema.Number),
  code: Schema.optional(Schema.Number),
  current: Schema.optional(Schema.Boolean),
  event: Schema.String,
  level: Schema.String,
  node: Schema.optional(Schema.String),
  oldestQueuedMs: Schema.optional(Schema.NullOr(Schema.Number)),
  outcome: Schema.optional(Schema.String),
  queued: Schema.optional(Schema.Number),
  requestId: Schema.optional(Schema.String),
  set: Schema.optional(Schema.String),
});

const decodeGroupEvent = Schema.decodeUnknownSync(GroupEvent);

/** The Group's standalone events with this name, from its captured output. */
const groupEvents = (name: string) =>
  groupLog
    .flatMap((text) => text.split("\n"))
    .flatMap((line) =>
      line.includes(`"event":"${name}"`)
        ? [decodeGroupEvent(JSON.parse(line))]
        : []
    );

const until = <T>(
  read: () => Promise<T> | T,
  matches: (value: T) => boolean
): Promise<T> => {
  // The Group holds its replies until a write is on disk, and one commit has taken 9 s on a busy
  // host. A read that arrives ends the wait at once, so only a failure takes this long.
  const deadline = Date.now() + 30_000;

  const attempt = async (): Promise<T> => {
    const value = await read();

    if (matches(value)) {
      return value;
    }

    if (Date.now() > deadline) {
      throw new Error(`Timed out: ${JSON.stringify(value)}`);
    }

    await Bun.sleep(20);

    return await attempt();
  };

  return attempt();
};

/** A node link whose inventory has no `unread` list, as a node older than PAL-4585 sends it. */
const connect = async (
  files: Extract<NodeMessage, { kind: "inventory" }>["files"] = []
) => {
  const response = await runtime.dispatchFetch("http://orbis/api/node", {
    headers: { Upgrade: "websocket", authorization: "Bearer node-token" },
  });

  assert.equal(response.status, 101, await response.text());
  const socket = response.webSocket;
  assert.ok(socket);
  const commands: NodeCommand[] = [];
  let pongs = 0;
  socket.accept();
  socket.addEventListener("message", (event) => {
    if (event.data === "pong") {
      pongs += 1;

      return;
    }

    const command = decodeNodeCommand(
      JSON.parse(
        event.data instanceof ArrayBuffer
          ? new TextDecoder().decode(event.data)
          : event.data
      )
    );

    commands.push(command);
    transcript.push(command);
  });

  const send = (message: NodeMessage) => {
    transcript.push(message);
    socket.send(JSON.stringify(message));
  };

  send({ files, kind: "inventory" });

  return { commands, pongs: () => pongs, send, socket };
};

/**
 * A node link over raw TCP that never answers the Group's close frame, like a
 * socket whose network path died. Only `end` ends it, and the Group then sees 1006.
 */
const connectSilent = async () => {
  const url = await runtime.ready;
  const tcp = net.connect(Number(url.port), url.hostname);
  await once(tcp, "connect");
  let received = "";
  // The Group may reset the connection it is closing; only `end` decides when it ends.
  tcp.on("error", () => {
    tcp.destroy();
  });
  tcp.on("data", (chunk: Buffer) => {
    received += chunk.toString("latin1");
  });
  tcp.write(
    [
      "GET /api/node HTTP/1.1",
      `Host: ${url.host}`,
      "Upgrade: websocket",
      "Connection: Upgrade",
      `Sec-WebSocket-Key: ${Buffer.from(crypto.getRandomValues(new Uint8Array(16))).toString("base64")}`,
      "Sec-WebSocket-Version: 13",
      "Authorization: Bearer node-token",
      "",
      "",
    ].join("\r\n")
  );
  await until(
    () => received,
    (text) => text.includes("\r\n\r\n")
  );
  assert.match(received, /^HTTP\/1\.1 101 /u);

  const inventory = Buffer.from(
    JSON.stringify({ files: [], kind: "inventory" })
  );

  assert.ok(inventory.length < 126, "a one-byte frame length");
  // One masked text frame; an all-zero mask leaves the payload as it is.
  tcp.write(
    Buffer.concat([
      Buffer.from([0x81, 0x80 + inventory.length, 0, 0, 0, 0]),
      inventory,
    ])
  );

  return { end: () => tcp.destroy(), received: () => received };
};

const save = async (suffix: string, token = "client-token") => {
  const response = await request(
    "/sets",
    "POST",
    {
      tags: [],
      title: suffix,
      url: `https://soundcloud.com/fixture/${suffix}`,
    },
    token
  );

  assert.equal(response.status, 201, await response.clone().text());

  return decodeSavedSet(await response.json());
};

const readDetailsFor = (
  commands: NodeCommand[],
  setId: string,
  after?: string
) =>
  until(
    () =>
      commands.find(
        (command) =>
          command.kind === "read-details" &&
          command.setId === setId &&
          command.requestId !== after
      ),
    (value) => value !== undefined
  );

const detailsFilled = (setId: string) =>
  until(
    async () => {
      const response = await request(`/__node-set?id=${setId}`);

      return decodeDetailsState(await response.json());
    },
    (value) => value.details_state === "filled"
  );

/**
 * Refuses each details read the link carries until none of these Sets waits for one. The Group
 * runs three reads at a time, and an open one holds its place for 15 s, so a read left open here
 * keeps a later link's read waiting.
 */
const refuseDetails = async (
  link: Awaited<ReturnType<typeof connect>>,
  ids: readonly string[]
) => {
  const refused = new Set<string>();

  await runInOrder(ids, async (id) => {
    await until(
      async () => {
        for (const command of link.commands) {
          if (
            command.kind === "read-details" &&
            !refused.has(command.requestId)
          ) {
            refused.add(command.requestId);
            link.send({
              kind: "failed",
              reason: "fixture refusal",
              requestId: command.requestId,
              setId: command.setId,
            });
          }
        }

        const response = await request(`/__node-set?id=${id}`);

        return decodeDetailsState(await response.json()).details_state;
      },
      (details) => details !== "pending"
    );
  });
};

/** The row's state, for a Set no Person keeps any more. */
const rowState = async (id: string) => {
  const response = await request(`/__node-set?id=${id}`);

  return decodeRowState(await response.json()).download_state;
};

const state = async (id: string) => {
  const response = await request(`/sets/${id}/audio/state`);

  return decodeAudioState(await response.json());
};

try {
  const seeded = await request("/__seed-node");
  assert.equal(seeded.status, 200);

  const unauthenticatedSets = await request(
    "/sets",
    "GET",
    undefined,
    "node-token"
  );

  assert.equal(unauthenticatedSets.status, 403);
  const unauthenticatedNode = await request("/node");
  assert.equal(unauthenticatedNode.status, 403);
  const node = await connect();
  node.socket.send("ping");
  await until(node.pongs, (count) => count === 1);
  const set = await save("first");

  const start = await until(
    () =>
      node.commands.find(
        (command) => command.kind === "start" && command.setId === set.id
      ),
    (value) => value !== undefined
  );

  assert.ok(start);
  await until(
    () => groupEvents("group-node-accepted"),
    (events) => events.length === 1
  );
  assert.deepEqual(
    groupEvents("group-download-started").map((event) => [
      event.level,
      event.set,
      event.requestId,
    ]),
    [["info", set.id, start.requestId]],
    "the Group logs the start with the request id the node logs"
  );
  node.send({
    kind: "progress",
    received: 125,
    requestId: start.requestId,
    setId: set.id,
    total: 500,
  });
  await until(
    () => state(set.id),
    (value) => value.bytesReceived === 125
  );

  const finished = {
    bytes: 500,
    durationSeconds: 2,
    format: "mp3",
    kind: "finished",
    requestId: start.requestId,
    setId: set.id,
  } as const;

  node.send(finished);
  node.send(finished);
  const failedRead = await readDetailsFor(node.commands, set.id);
  assert.ok(failedRead);
  node.send({
    kind: "failed",
    reason: "fixture could not read the source",
    requestId: failedRead.requestId,
    setId: set.id,
  });

  // Nobody asks for this read. The Group's own alarm starts it.
  const read = await readDetailsFor(
    node.commands,
    set.id,
    failedRead.requestId
  );

  assert.ok(read, "the Group reads failed details again by itself");

  const details = {
    chapters: [],
    creator: "fixture",
    creatorId: null,
    creatorUrl: null,
    description: "details fixture",
    durationSeconds: 2,
    genre: null,
    releasedAt: null,
    tags: ["fixture"],
    thumbnailUrl: null,
    title: "Fixture details",
  };

  node.send({
    details,
    kind: "details",
    requestId: read.requestId,
    setId: set.id,
  });
  node.send({
    details,
    kind: "details",
    requestId: read.requestId,
    setId: set.id,
  });
  await detailsFilled(set.id);
  await until(
    () => state(set.id),
    (value) => value.state === "ready"
  );
  const second = await save("second");

  const failed = await until(
    () =>
      node.commands.find(
        (command) => command.kind === "start" && command.setId === second.id
      ),
    (value) => value !== undefined
  );

  assert.ok(failed);
  node.send({
    kind: "failed",
    reason: "fixture failure",
    requestId: failed.requestId,
    setId: second.id,
  });
  await until(
    () => state(second.id),
    (value) => value.state === "failed"
  );
  assert.deepEqual(
    groupEvents("group-download-settled").map((event) => [
      event.level,
      event.outcome,
      event.requestId,
    ]),
    [
      ["info", "finished", start.requestId],
      ["warn", "failed", failed.requestId],
    ]
  );
  await request(`/sets/${second.id}/audio/download`, "POST");

  const retry = await until(
    () =>
      node.commands.find(
        (command) =>
          command.kind === "start" &&
          command.setId === second.id &&
          command.requestId !== failed.requestId
      ),
    (value) => value !== undefined
  );

  assert.ok(retry);

  const deletedDownload = await request(
    `/sets/${second.id}/audio/download`,
    "DELETE"
  );

  assert.equal(deletedDownload.status, 200);
  await until(
    () =>
      node.commands.some(
        (command) => command.kind === "cancel" && command.setId === second.id
      ),
    Boolean
  );
  node.send({ ...finished, requestId: retry.requestId, setId: second.id });
  await Bun.sleep(50);
  const settledState = await state(second.id);
  assert.equal(settledState.state, "none");
  node.socket.close(4001, "fixture link lost");
  await until(
    () => groupEvents("group-node-disconnected"),
    (events) => events.length === 1
  );
  assert.deepEqual(
    groupEvents("group-node-disconnected").map((event) => [
      event.level,
      event.code,
      event.current,
    ]),
    [["warn", 4001, true]]
  );

  const reconnected = await connect([
    { bytes: 25, durationSeconds: 1, format: "mp3", setId: "orphan" },
  ]);

  await until(
    () => state(set.id),
    (value) => value.state === "none"
  );
  await until(
    () =>
      reconnected.commands.some(
        (command) => command.kind === "release" && command.setId === "orphan"
      ),
    Boolean
  );
  await request(`/sets/${set.id}/audio/download`, "POST");

  const again = await until(
    () =>
      reconnected.commands.find(
        (command) => command.kind === "start" && command.setId === set.id
      ),
    (value) => value !== undefined
  );

  assert.ok(again);
  reconnected.send({ ...finished, requestId: again.requestId });
  await until(
    () => state(set.id),
    (value) => value.state === "ready"
  );
  await request(`/sets/${set.id}`, "DELETE");

  const release = await until(
    () =>
      reconnected.commands.find(
        (command) => command.kind === "release" && command.setId === set.id
      ),
    (value) => value !== undefined
  );

  assert.ok(release);
  reconnected.send({
    kind: "released",
    requestId: release.requestId,
    setId: set.id,
  });
  reconnected.send({
    kind: "released",
    requestId: release.requestId,
    setId: set.id,
  });
  reconnected.socket.close();
  await Bun.sleep(30);
  const queued: { id: string }[] = [];
  await runTimesInOrder(21, async (index) => {
    queued.push(await save(`limit-${index}`));
  });
  assert.ok(
    await until(
      () => groupLog.some((text) => text.includes('"reason":"reader-offline"')),
      (isLogged) => isLogged
    ),
    "a details read with no node says nothing about the Set"
  );
  const overflow = queued.at(20);
  assert.ok(overflow);

  const refusedOverflow = await request(
    `/sets/${overflow.id}/audio/download`,
    "POST"
  );

  assert.equal(refusedOverflow.status, 429);
  const peerSet = await save("peer-job", "peer-token");
  const fair = await connect();

  const first = await until(
    () => fair.commands.find((command) => command.kind === "start"),
    (value) => value !== undefined
  );

  assert.ok(first);
  assert.equal(first.setId, peerSet.id);
  const waiting = groupEvents("group-downloads-waiting");
  assert.ok(
    waiting.length > 0 && waiting.length <= queued.length + 2,
    "queued work with no node warns once per wake at most"
  );
  assert.ok(
    waiting.every(
      (event) =>
        event.level === "warn" &&
        event.node === "missing" &&
        (event.queued ?? 0) > 0 &&
        (event.oldestQueuedMs ?? -1) >= 0
    ),
    JSON.stringify(waiting)
  );
  assert.equal(
    Math.max(...waiting.map((event) => event.queued ?? 0)),
    21,
    "the client's 20 waiting Downloads and the peer's one"
  );
  fair.send({ ...finished, requestId: first.requestId, setId: first.setId });

  const following = await until(
    () => fair.commands.filter((command) => command.kind === "start")[1],
    (value) => value !== undefined
  );

  assert.ok(following !== undefined);
  assert.equal(following.setId, queued[0]?.id);
  await runInOrder(queued, async (pending) => {
    await request(`/sets/${pending.id}/audio/download`, "DELETE");
  });
  await refuseDetails(
    fair,
    [second, peerSet, ...queued].map((each) => each.id)
  );
  fair.socket.close();
  transcript.push({
    nextPerson: following.setId,
    queuedLimit: 20,
    roundRobinFirst: first.setId,
  });

  // The link lost above, `reconnected`, and `fair` each closed once.
  const closesFound = await until(
    () => groupEvents("group-node-disconnected"),
    (events) => events.length === 3
  );

  const closesBefore = closesFound.length;

  const closesSince = () =>
    groupEvents("group-node-disconnected").slice(closesBefore);

  const silent = await connectSilent();
  const replacedSet = await save("replaced-link");
  await until(silent.received, (text) =>
    new RegExp(
      `"kind":"read-details","requestId":"[^"]+","setId":"${replacedSet.id}"`,
      "u"
    ).test(text)
  );
  // On Vanta the node sees the link drop first and reconnects before the
  // Group hears of it, as here: the Group still holds the old link open.
  const replacement = await connect();
  const lost = await until(closesSince, (events) => events.length === 1);
  assert.deepEqual(
    lost.map((event) => [event.level, event.code, event.current]),
    [["warn", undefined, true]],
    "a reconnect over a link the Group holds open counts that link lost once"
  );
  const moved = await readDetailsFor(replacement.commands, replacedSet.id);
  assert.ok(moved);
  assert.ok(
    silent.received().includes(moved.requestId),
    "the replacement carries the details read first sent on the replaced link"
  );
  silent.end();

  const lateClose = await until(
    () => groupEvents("group-node-replaced-closed"),
    (events) => events.length === 1
  );

  assert.deepEqual(
    lateClose.map((event) => [event.level, event.code]),
    [["info", 1006]],
    "a replaced link's late close is logged apart from lost links"
  );
  assert.equal(
    closesSince().length,
    1,
    "a replaced link's late close does not count as a lost link again"
  );
  replacement.send({
    details,
    kind: "details",
    requestId: moved.requestId,
    setId: replacedSet.id,
  });
  await detailsFilled(replacedSet.id);
  const lostSet = await save("lost-link");
  const lostRead = await readDetailsFor(replacement.commands, lostSet.id);
  assert.ok(lostRead);
  replacement.socket.close(4001, "fixture link lost");

  const currentClose = await until(
    closesSince,
    (events) => events.length === 2
  );

  assert.deepEqual(
    currentClose.map((event) => [event.code, event.current]),
    [
      [undefined, true],
      [4001, true],
    ]
  );
  const restored = await connect();
  const resent = await readDetailsFor(restored.commands, lostSet.id);
  assert.equal(
    resent?.requestId,
    lostRead.requestId,
    "the reconnected node gets the details read sent before the link loss"
  );
  restored.send({
    details,
    kind: "details",
    requestId: lostRead.requestId,
    setId: lostSet.id,
  });
  await detailsFilled(lostSet.id);

  const resumed = await until(
    () =>
      restored.commands.find(
        (command) =>
          command.kind === "start" && command.setId === replacedSet.id
      ),
    (value) => value !== undefined
  );

  assert.ok(resumed);
  restored.send({
    ...finished,
    requestId: resumed.requestId,
    setId: replacedSet.id,
  });
  await until(
    () => state(replacedSet.id),
    (value) => value.state === "ready"
  );
  await request(`/sets/${lostSet.id}`, "DELETE");
  restored.socket.close();
  transcript.push({
    linkCloses: closesSince(),
    linkReplacedCloses: groupEvents("group-node-replaced-closed"),
    lostLinkDetailsResolvedAfterReconnect: lostRead.requestId,
    replacedLinkDetailsResolvedOnReplacement: moved.requestId,
  });
  // A removal whose release never ran leaves a ready row that nobody keeps. One
  // inventory pass moves the row to `none` and sends `release`, so the row never
  // reads ready while the node drops the file.
  const crashed = await request(`/__crash-before-release?id=${replacedSet.id}`);
  assert.equal(crashed.status, 200);
  assert.equal(await rowState(replacedSet.id), "ready");

  const afterCrash = await connect([
    { bytes: 500, durationSeconds: 2, format: "mp3", setId: replacedSet.id },
  ]);

  await until(
    () =>
      afterCrash.commands.some(
        (command) =>
          command.kind === "release" && command.setId === replacedSet.id
      ),
    Boolean
  );
  assert.equal(
    await rowState(replacedSet.id),
    "none",
    "the first inventory pass moves the unkept ready row before it drops the file"
  );
  afterCrash.socket.close();
  await Bun.sleep(30);
  const fixture = path.join(artifact, "fixture.mp3");

  const generated = Bun.spawn([
    "ffmpeg",
    "-v",
    "error",
    "-f",
    "lavfi",
    "-i",
    "sine=frequency=440:duration=2",
    fixture,
  ]);

  assert.equal(await generated.exited, 0);
  const runner = path.join(artifact, "yt-dlp");
  await writeFile(
    runner,
    `#!/usr/bin/env python3\nimport sys, json, time\nif '--version' in sys.argv: print('fixture')\nelif '--dump-single-json' in sys.argv: print(json.dumps({'title':'Real fixture', 'duration':2}))\nelse:\n data=open(${JSON.stringify(fixture)},'rb').read()\n with open(sys.argv[sys.argv.index('-o')+1],'wb') as f:\n  f.write(data[:len(data)//2]); f.flush(); time.sleep(2); f.write(data[len(data)//2:])\n`,
    { mode: 0o755 }
  );

  // orbis-analyze needs torch and the beat_this checkpoint; this stand-in writes a fixed analysis
  // where the real one would, so the journey follows the node's analysis to the Set page.
  const measured = {
    bpmCurve: [{ bpm: 120, seconds: 0 }],
    durationSeconds: 2,
    integratedLufs: -14,
    loudnessCurve: [{ lufs: -14, seconds: 0 }],
    medianBpm: 120,
    sections: [{ bpm: 120, endSeconds: 2, name: "Locked in", startSeconds: 0 }],
  };

  const analyzer = path.join(artifact, "orbis-analyze");
  // The stand-in marks its start, works while the hold file exists (a minute at most), then
  // writes its analysis and a finished mark, as the real one writes at the end of a long run.
  const analysisHold = path.join(artifact, "analysis-hold");
  const analysisMarks = path.join(artifact, "analysis-marks");
  await mkdir(analysisMarks, { recursive: true });
  await writeFile(
    analyzer,
    `#!/usr/bin/env python3\nimport os, sys, time\nmark=os.path.join(${JSON.stringify(analysisMarks)}, os.path.basename(sys.argv[2]))\nif os.path.exists(${JSON.stringify(analysisHold)}):\n open(mark+'.started','w').close()\n for _ in range(3000):\n  if not os.path.exists(${JSON.stringify(analysisHold)}): break\n  time.sleep(0.02)\nopen(sys.argv[2], 'w').write(${JSON.stringify(JSON.stringify(measured))})\nopen(mark+'.finished','w').close()\n`,
    { mode: 0o755 }
  );
  const audioDir = path.join(artifact, "audio");
  const secret = path.join(artifact, "stream-grant.key");
  await writeFile(secret, Buffer.alloc(32, 17));

  const nodeBuild = await Bun.build({
    entrypoints: [path.resolve(import.meta.dir, "../../server/src/node.ts")],
    outdir: path.resolve(import.meta.dir, "../../server/dist"),
    packages: "external",
    target: "bun",
  });

  assert.equal(nodeBuild.success, true, String(nodeBuild.logs));
  const api = await runtime.ready;
  const realSet = await save("real-node");
  const nodeLog: string[] = [];

  const launch = () => {
    const child = spawn(
      process.execPath,
      [path.resolve(import.meta.dir, "../../server/dist/node.js")],
      {
        detached: true,
        env: {
          ...process.env,
          ORBIS_ANALYZE_BIN: analyzer,
          ORBIS_API_FORWARD_URL: new URL("/api", api).toString(),
          ORBIS_AUDIO_DIR: audioDir,
          ORBIS_GROUP_URL: new URL("/api", api).toString(),
          ORBIS_NODE_KEY: "node-token",
          ORBIS_NODE_PORT: String(nodePort),
          ORBIS_STREAM_SECRET_FILE: secret,
          ORBIS_YTDLP_BIN: runner,
        },
        stdio: ["ignore", "pipe", "pipe"],
      }
    );

    child.stdout.on("data", (data) => {
      nodeLog.push(String(data));
    });
    child.stderr.on("data", (data) => {
      nodeLog.push(String(data));
    });

    return child;
  };

  let child = launch();

  const stop = async () => {
    if (child.pid === undefined || child.exitCode !== null) {
      return;
    }

    const exited = once(child, "exit");
    process.kill(-child.pid, "SIGKILL");
    await exited;
  };

  try {
    await until(
      () => state(realSet.id),
      (value) => value.state === "downloading" && value.bytesReceived > 0
    );
    const jobsBefore = await request("/__node-jobs");

    const beforeJobs = Schema.decodeUnknownSync(
      Schema.Array(
        Schema.Struct({ sequence: Schema.Number, set_id: Schema.String })
      )
    )(await jobsBefore.json());

    const beforeJob = beforeJobs.find((job) => job.set_id === realSet.id);
    assert.ok(beforeJob);
    await stop();
    child = launch();
    await until(
      () => state(realSet.id),
      (value) => value.state === "ready"
    );
    const jobsAfter = await request("/__node-jobs");

    const afterJobs = Schema.decodeUnknownSync(
      Schema.Array(
        Schema.Struct({ sequence: Schema.Number, set_id: Schema.String })
      )
    )(await jobsAfter.json());

    assert.deepEqual(
      afterJobs.filter((job) => job.set_id === realSet.id),
      [beforeJob]
    );
    const audioFiles = await readdir(audioDir);
    assert.ok(audioFiles.includes(`${realSet.id}.mp3`));

    // After the Download, the node analyses the file, keeps the result beside it, and reports it.
    const readPage = async () => {
      const response = await request(`/sets/${realSet.id}`);

      return decodeSetPage(await response.json());
    };

    const page = await until(readPage, (value) => value.analysis !== null);
    assert.deepEqual(page.analysis, measured);
    const analysedFiles = await readdir(audioDir);
    assert.ok(analysedFiles.includes(`${realSet.id}.analysis.json`));
    assert.match(nodeLog.join(""), /"job":"audio-analysis"/u);

    const play = (setId: string) =>
      runtime.dispatchFetch(`http://orbis/api/sets/${setId}/audio`, {
        headers: { authorization: "Bearer client-token" },
        redirect: "manual",
      });

    const redirect = await play(realSet.id);
    assert.equal(redirect.status, 302);
    await redirect.arrayBuffer();
    const location = new URL(redirect.headers.get("location") ?? "");
    assert.equal(location.origin, `http://127.0.0.1:${nodePort}`);
    const ranged = await fetch(location, { headers: { range: "bytes=0-99" } });
    assert.equal(ranged.status, 206);
    const rangedBody = await ranged.arrayBuffer();
    assert.equal(rangedBody.byteLength, 100);
    const forged = new URL(location);
    forged.searchParams.set("grant", "forged");
    const refusedGrant = await fetch(forged);
    assert.equal(refusedGrant.status, 401);
    await refusedGrant.text();
    const absent = await play("absent");
    assert.equal(absent.status, 404);
    await absent.text();

    const missingFile = await fetch(
      `http://127.0.0.1:${nodePort}/api/sets/absent/audio?grant=${issueStreamGrant(Buffer.alloc(32, 17), "absent", "client")}`
    );

    assert.equal(missingFile.status, 404);
    await missingFile.text();
    await request(`/sets/${realSet.id}`, "DELETE");
    await until(
      () => readdir(audioDir),
      (files) =>
        !files.includes(`${realSet.id}.mp3`) &&
        !files.includes(`${realSet.id}.analysis.json`)
    );
    const filesAfterRestart = await readdir(audioDir);
    assert.equal(
      filesAfterRestart.some((file) => /sqlite|devices/u.test(file)),
      false
    );
    const groupRestartSet = await save("group-restart");
    await until(
      () => state(groupRestartSet.id),
      (value) => value.state === "downloading" && value.bytesReceived > 0
    );
    const restartJobsResponse = await request("/__node-jobs");
    const jobsBeforeRestart = await restartJobsResponse.json();
    await runtime.dispose();
    runtime = new Miniflare({ ...runtimeOptions, port: Number(api.port) });
    await until(
      () => state(groupRestartSet.id),
      (value) => value.state === "ready"
    );
    const finalJobsResponse = await request("/__node-jobs");
    assert.deepEqual(await finalJobsResponse.json(), jobsBeforeRestart);
    await request(`/sets/${groupRestartSet.id}`, "DELETE");
    await until(
      () => readdir(audioDir),
      (files) => !files.includes(`${groupRestartSet.id}.mp3`)
    );
    // A release during analysis stops it first: no analysis file or report comes after `released`.
    await writeFile(analysisHold, "");
    const analysingSet = await save("release-during-analysis");
    await until(
      () => readdir(analysisMarks),
      (files) => files.includes(`${analysingSet.id}.analysis.json.started`)
    );
    await request(`/sets/${analysingSet.id}`, "DELETE");
    await until(
      () => readdir(audioDir),
      (files) => !files.includes(`${analysingSet.id}.mp3`)
    );
    // An analyser that the release did not stop finishes now, and its run logs that it did.
    await rm(analysisHold);

    const analysingEvents = await until(
      () =>
        nodeLog
          .join("")
          .split("\n")
          .filter(
            (line) =>
              line.includes('"job":"audio-analysis"') &&
              line.includes(analysingSet.id)
          ),
      (events) => events.length > 0
    );

    const afterAnalysisRelease = await readdir(audioDir);
    assert.equal(
      afterAnalysisRelease.includes(`${analysingSet.id}.analysis.json`),
      false
    );
    const marksAfterRelease = await readdir(analysisMarks);
    assert.equal(
      marksAfterRelease.includes(`${analysingSet.id}.analysis.json.finished`),
      false
    );

    assert.equal(analysingEvents.length, 1, analysingEvents.join("\n"));
    assert.match(analysingEvents[0] ?? "", /"outcome":"cancelled"/u);
    assert.equal(
      groupLog.some(
        (line) =>
          line.includes("group-analysis-received") &&
          line.includes(analysingSet.id)
      ),
      false
    );
    transcript.push(
      { groupRestart: true, resumedSameJob: true },
      {
        analysisCancelledByRelease: true,
        analysisReported: true,
        killedDuringProgress: true,
        realNode: true,
        releasedFile: true,
        resumedSameJob: beforeJob,
      }
    );
  } finally {
    await stop();
    await writeFile(path.join(artifact, "node.log"), nodeLog.join(""));
    await writeFile(path.join(artifact, "group.log"), groupLog.join("\n"));
  }

  const nodeAudio = audioEvents(nodeLog);
  assert.deepEqual(
    nodeAudio.map((event) => [
      event.ingress,
      event.status,
      event.audio.grant,
      event.audio.file,
    ]),
    [
      ["funnel-audio", 206, "valid", "found"],
      ["funnel-audio", 401, "malformed", undefined],
      ["funnel-audio", 404, "valid", "missing"],
    ]
  );
  assert.equal(nodeAudio[0]?.audio.bytes, 100);
  const groupAudio = audioEvents(groupLog);
  assert.deepEqual(
    groupAudio.map((event) => [
      event.status,
      event.audio.result,
      event.audio.reason,
      event.audio.node,
    ]),
    [
      [302, "redirected", undefined, `http://127.0.0.1:${nodePort}`],
      [404, "refused", "set-not-found", undefined],
    ]
  );
  assert.equal(
    [...nodeLog, ...groupLog].some((line) => line.includes("grant=")),
    false
  );
  transcript.push({ groupAudio, nodeAudio });
  await until(
    () => collected,
    (requests) =>
      requests.some((entry) => entry.body.includes("group-node-accepted"))
  );
  assert.ok(
    collected.every((entry) => entry.accessId === "fixture-id"),
    "the Group sends its events through the Access-authenticated endpoint"
  );
  assert.ok(
    collected.some((entry) => entry.body.includes('"orbis.component"')),
    "the Group marks its events as its own"
  );
  await writeFile(
    path.join(artifact, "otlp.json"),
    JSON.stringify(
      collected.map((entry) => JSON.parse(entry.body)),
      null,
      2
    )
  );

  const misconfigured = new Miniflare({
    ...runtimeOptions,
    bindings: { ...runtimeOptions.bindings, AUDIO_NODE_URL: "vanta:10000" },
    durableObjectsPersist: path.join(artifact, "misconfigured"),
  });

  try {
    const refused = await misconfigured.dispatchFetch(
      "http://orbis/api/health"
    );

    assert.equal(refused.status, 500);
    assert.match(
      await refused.text(),
      /AUDIO_NODE_URL must be an absolute http\(s\) URL\./u,
      "a bad AUDIO_NODE_URL fails Group construction, before any audio request"
    );
  } finally {
    await misconfigured.dispose();
  }

  await writeFile(path.join(artifact, "group.log"), groupLog.join("\n"));
  await writeFile(
    path.join(artifact, "result.json"),
    JSON.stringify({ passed: true, transcript }, null, 2)
  );
  console.log(`Audio node E2E passed. ${artifact}/result.json`);
} finally {
  await runtime.dispose();
  await collector.stop(true);
}
