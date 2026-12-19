// The `orbis-mcp` server (PAL-4205) over stdio, in process. It fails when:
// - a served protocol version does not answer `tools/list`, `tools/call` or `resources/read`;
// - the tool list is not exactly `execute`, `feedback` and `search`;
// - the served skill differs from `.agents/skills/orbis-codemode/` by one byte;
// - `feedback` sends a report other than `tool: "orbis-mcp"`, `via: "mcp"`, or fails a call.
// @effect-diagnostics unstableApiUsage:off -- PAL-4205: `Stdio.layerTest` drives the stdio server in process and has no stable form
import { afterEach, expect, test } from "bun:test";
import { chmod, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import nodePath from "node:path";

import {
  BunChildProcessSpawner,
  BunFileSystem,
  BunPath,
} from "@effect/platform-bun";
import {
  Effect,
  Layer,
  Queue,
  Redacted,
  Schema,
  Sink,
  Stdio,
  Stream,
} from "effect";
import { McpServer, McpTest } from "effect/ai";
import { HttpClient } from "effect/http";

import { OrbisClient } from "./client.js";
import { protocols, registrations } from "./mcp.js";
import { declarations } from "./search.js";
import { skillFiles, skillUri } from "./skills.js";

const repoSkill = nodePath.resolve(
  import.meta.dirname,
  "../../../.agents/skills/orbis-codemode"
);

const encoder = new TextEncoder();
const decoder = new TextDecoder();

// Neither `search`, `feedback` nor a resource read calls Orbis, so a client that never answers is enough.
const services = Layer.mergeAll(
  OrbisClient.make({
    baseUrl: "http://orbis.test",
    token: Redacted.make("unused"),
  }).pipe(
    Layer.provide(
      Layer.succeed(
        HttpClient.HttpClient,
        HttpClient.make(() => Effect.die("Orbis is not called"))
      )
    )
  ),
  BunChildProcessSpawner.layer.pipe(
    Layer.provide(Layer.mergeAll(BunFileSystem.layer, BunPath.layer))
  )
);

type Json = Schema.Json;

/** One JSON-RPC frame: a request with an `id`, or a notification without one. */
interface Frame {
  readonly id?: number;
  readonly jsonrpc: "2.0";
  readonly method: string;
  readonly params?: Json;
}

const isString = Schema.is(Schema.String);

const Reply = Schema.Struct({ id: Schema.optionalKey(Schema.Finite) });
const parseFrame = Schema.decodeUnknownSync(Schema.fromJsonString(Reply));

/**
 * Starts the server on a test stdio, sends each frame, and returns the reply to each request
 * (a frame with an `id`), in order. It reads replies as they come, so it waits on no clock.
 */
const exchange = (frames: readonly Frame[]) =>
  Effect.gen(function* exchangeFrames() {
    const inbound = yield* Queue.unbounded<Uint8Array>();
    const outbound = yield* Queue.unbounded<string>();

    const stdio = Stdio.layerTest({
      stdin: Stream.fromQueue(inbound),
      stdout: () =>
        // oxlint-disable-next-line unicorn/no-array-for-each -- Sink.forEach consumes Sink chunks, not an Array.
        Sink.forEach((chunk: string | Uint8Array) =>
          Queue.offer(
            outbound,
            isString(chunk) ? chunk : decoder.decode(chunk)
          ).pipe(Effect.asVoid)
        ),
    });

    yield* Layer.launch(
      McpServer.layerStdio({
        name: "orbis-codemode",
        onStdinEnd: "interrupt",
        protocols,
        registrations,
        version: "0.1.0",
      }).pipe(Layer.provide(Layer.mergeAll(stdio, services)))
    ).pipe(Effect.forkScoped);

    const replies: unknown[] = [];
    let buffered = "";

    for (const frame of frames) {
      yield* Queue.offer(inbound, encoder.encode(`${JSON.stringify(frame)}\n`));

      if (frame.id === undefined) {
        continue;
      }

      let reply: unknown;

      while (reply === undefined) {
        const newline = buffered.indexOf("\n");

        if (newline === -1) {
          buffered += yield* Queue.take(outbound);
          continue;
        }

        const line = buffered.slice(0, newline);
        buffered = buffered.slice(newline + 1);

        if (line.trim() !== "" && parseFrame(line).id === frame.id) {
          reply = JSON.parse(line);
        }
      }

      replies.push(reply);
    }

    return replies;
  }).pipe(Effect.scoped, Effect.runPromise);

const methods = (meta: Json, from: number): Frame[] => [
  { id: from, jsonrpc: "2.0", method: "tools/list", params: { _meta: meta } },
  {
    id: from + 1,
    jsonrpc: "2.0",
    method: "tools/call",
    params: { _meta: meta, arguments: { namespace: "queue" }, name: "search" },
  },
  {
    id: from + 2,
    jsonrpc: "2.0",
    method: "resources/read",
    params: { _meta: meta, uri: skillUri },
  },
  {
    id: from + 3,
    jsonrpc: "2.0",
    method: "skills/list",
    params: { _meta: meta },
  },
  {
    id: from + 4,
    jsonrpc: "2.0",
    method: "skills/get",
    params: { _meta: meta, uri: skillUri },
  },
  {
    id: from + 5,
    jsonrpc: "2.0",
    method: "resources/directory/read",
    params: { _meta: meta, uri: "skill://orbis/orbis-codemode/references" },
  },
];

const expectServed = (replies: readonly unknown[], from: number) => {
  expect(replies).toMatchObject([
    {
      id: from,
      result: {
        tools: expect.arrayContaining([
          expect.objectContaining({ name: "search" }),
        ]),
      },
    },
    {
      id: from + 1,
      result: {
        content: [
          {
            text: expect.stringContaining('"path":"queue.read"'),
            type: "text",
          },
        ],
        isError: false,
      },
    },
    {
      id: from + 2,
      result: { contents: [{ text: skillFiles()["SKILL.md"], uri: skillUri }] },
    },
    { id: from + 3, result: { skills: [{ uri: skillUri }] } },
    {
      id: from + 4,
      result: {
        skill: { frontmatter: { name: "orbis-codemode" }, uri: skillUri },
      },
    },
    {
      id: from + 5,
      result: {
        resources: [
          { uri: "skill://orbis/orbis-codemode/references/declarations.md" },
          { uri: "skill://orbis/orbis-codemode/references/recipes.md" },
        ],
      },
    },
  ]);
};

test("2026-07-28 answers server/discover and every served method", async () => {
  const meta = {
    "io.modelcontextprotocol/clientCapabilities": {},
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
  };

  const replies = await exchange([
    {
      id: 1,
      jsonrpc: "2.0",
      method: "server/discover",
      params: { _meta: meta },
    },
    ...methods(meta, 2),
  ]);

  expect(replies[0]).toMatchObject({
    id: 1,
    result: {
      _meta: {
        "io.modelcontextprotocol/serverInfo": { name: "orbis-codemode" },
      },
      capabilities: {
        extensions: { "io.modelcontextprotocol/skills": expect.anything() },
      },
      resultType: "complete",
      supportedVersions: [
        "2026-07-28",
        "2025-11-25",
        "2025-06-18",
        "2025-03-26",
      ],
    },
  });
  expectServed(replies.slice(1), 2);
});

test.each(["2025-11-25", "2025-06-18", "2025-03-26"])(
  "a %s initialize gets that version and every served method answers",
  async (version) => {
    const replies = await exchange([
      {
        id: 1,
        jsonrpc: "2.0",
        method: "initialize",
        params: {
          capabilities: {},
          clientInfo: { name: "orbis-mcp-test", version: "1.0.0" },
          protocolVersion: version,
        },
      },
      { jsonrpc: "2.0", method: "notifications/initialized" },
      ...methods({}, 2),
    ]);

    expect(replies[0]).toMatchObject({
      id: 1,
      result: {
        protocolVersion: version,
        serverInfo: { name: "orbis-codemode" },
      },
    });
    expectServed(replies.slice(1), 2);
  }
);

test("an unknown 2026-era version gets -32022 with the supported list, and an unknown initialize gets the latest", async () => {
  const replies = await exchange([
    {
      id: 1,
      jsonrpc: "2.0",
      method: "tools/list",
      params: {
        _meta: {
          "io.modelcontextprotocol/clientCapabilities": {},
          "io.modelcontextprotocol/protocolVersion": "2099-01-01",
        },
      },
    },
  ]);

  expect(replies[0]).toMatchObject({
    error: {
      code: -32_022,
      data: { supported: expect.arrayContaining(["2026-07-28"]) },
    },
    id: 1,
  });

  const legacy = await exchange([
    {
      id: 1,
      jsonrpc: "2.0",
      method: "initialize",
      params: {
        capabilities: {},
        clientInfo: { name: "orbis-mcp-test", version: "1.0.0" },
        protocolVersion: "2024-11-05",
      },
    },
  ]);

  expect(legacy[0]).toMatchObject({
    id: 1,
    result: { protocolVersion: "2025-11-25" },
  });
});

const withClient = <A, E>(
  use: (client: McpTest.Client) => Effect.Effect<A, E>
) =>
  Effect.gen(function* withTestClient() {
    const client = yield* McpTest.makeClient(registrations, { protocols });

    return yield* use(client);
  }).pipe(Effect.scoped, Effect.provide(services), Effect.runPromise);

test("the server lists exactly execute, feedback and search", async () => {
  const names = await withClient((client) =>
    client
      .listTools()
      .pipe(
        Effect.map(({ tools }) => tools.map((tool) => tool.name).toSorted())
      )
  );

  expect(names).toEqual(["execute", "feedback", "search"]);
});

test("the served skill matches .agents/skills/orbis-codemode byte for byte", async () => {
  const files = Object.keys(skillFiles()).toSorted();

  expect(files).toEqual([
    "SKILL.md",
    "references/declarations.md",
    "references/recipes.md",
  ]);

  const served = await withClient((client) =>
    Effect.gen(function* readSkill() {
      const texts: string[] = [];

      for (const file of files) {
        const { contents } = yield* client.readResource({
          uri: `skill://orbis/orbis-codemode/${file}`,
        });

        texts.push(
          contents.map((each) => ("text" in each ? each.text : "")).join("")
        );
      }

      return texts;
    })
  );

  const repo = await Promise.all(
    files.map(async (file) => await readFile(nodePath.join(repoSkill, file)))
  );

  // `bun run --filter @orbis/mcp skill` rewrites the repository copy when this fails.
  expect(
    served.map((text, index) =>
      Buffer.compare(
        Buffer.from(encoder.encode(text)),
        repo[index] ?? Buffer.alloc(0)
      )
    )
  ).toEqual([0, 0, 0]);

  expect(served[1]).toBe(`${declarations()}\n`);
});

const savedPath = process.env.PATH;

afterEach(() => {
  process.env.PATH = savedPath;
});

/** A folder with an `agent-feedback` stub that writes its stdin to `report.json` and exits `exit`. */
const stubClient = async (exit: number, reply: string) => {
  const folder = await mkdtemp(nodePath.join(tmpdir(), "orbis-mcp-feedback-"));
  const stub = nodePath.join(folder, "agent-feedback");

  await writeFile(
    stub,
    `#!/bin/sh\necho "$@" > "${folder}/args"\ncat > "${folder}/report.json"\necho "${reply}"\nexit ${exit}\n`
  );
  await chmod(stub, 0o755);

  return folder;
};

const sendFeedback = (args: Record<string, string>) =>
  withClient((client) =>
    client
      .callTool({ arguments: args, name: "feedback" })
      .pipe(Effect.map((result) => result.structuredContent))
  );

test("feedback sends one orbis-mcp report to agent-feedback submit --json - and returns its line", async () => {
  const folder = await stubClient(0, "sent fb_TEST");

  try {
    process.env.PATH = `${folder}:${savedPath ?? ""}`;

    const result = await sendFeedback({
      input: "  sets.lsit()  ",
      kind: "friction",
      text: " The suggestion named sets.list. ",
    });

    expect(result).toEqual({ status: "sent fb_TEST" });
    expect(await readFile(nodePath.join(folder, "args"), "utf-8")).toBe(
      "submit --json -\n"
    );
    expect(
      JSON.parse(await readFile(nodePath.join(folder, "report.json"), "utf-8"))
    ).toEqual({
      input: "sets.lsit()",
      kind: "friction",
      text: "The suggestion named sets.list.",
      tool: "orbis-mcp",
      via: "mcp",
    });
  } finally {
    await rm(folder, { force: true, recursive: true });
  }
});

test("feedback never fails: a failing client, a missing client and empty text each give a status", async () => {
  const folder = await stubClient(3, "");

  try {
    process.env.PATH = `${folder}:${savedPath ?? ""}`;
    expect(await sendFeedback({ kind: "bug", text: "broken" })).toEqual({
      status: "dropped (agent-feedback exited 3)",
    });

    process.env.PATH = nodePath.join(folder, "missing");
    expect(await sendFeedback({ kind: "bug", text: "broken" })).toEqual({
      status: "dropped (agent-feedback did not run)",
    });

    expect(await sendFeedback({ kind: "praise", text: "   " })).toEqual({
      status: "dropped (the text is empty)",
    });
  } finally {
    await rm(folder, { force: true, recursive: true });
  }
});
