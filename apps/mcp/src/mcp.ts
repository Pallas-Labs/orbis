// The Orbis Code Mode MCP server (PAL-3053), on stdio, with three tools. `search` finds
// capabilities and their TypeScript declarations; `execute` runs a program against them on the
// engine; `feedback` reports on orbis-mcp through `agent-feedback` (PAL-4205). It also serves the
// `orbis-codemode` skill (SEP-2640).
import {
  BunChildProcessSpawner,
  BunFileSystem,
  BunPath,
  BunStdio,
} from "@effect/platform-bun";
import { Effect, Layer, Schema } from "effect";
import { McpProtocol, McpServer, Tool, Toolkit } from "effect/ai";

import { plain as json } from "./catalog.js";
import { OrbisClient } from "./client.js";
import { defaultTimeoutMs, execute } from "./engine.js";
import { FeedbackKind, submitFeedback } from "./feedback.js";
import type { FeedbackReport, FeedbackServices } from "./feedback.js";
import { search } from "./search.js";
import type { SearchQuery } from "./search.js";
import { skillRegistrations } from "./skills.js";

const instructions = [
  "The caller's Orbis library for one-call joins and batch curation.",
  "Call `search` to find functions and their TypeScript declarations, then `execute` a JavaScript program that awaits them, such as",
  "`const { sets } = await sets.list({ tag: ['techno'] }); return sets.length`.",
  "Namespaces: sets, playlists, library, queue, people read; curate makes reversible changes to the caller's own Sets, Playlists and Collections.",
  "Call `feedback` to report a bug, confusing step, missing feature or praise about orbis-mcp.",
  "Advertised skill: orbis-codemode (with references/declarations.md and references/recipes.md).",
].join(" ");

const SearchTool = Tool.make("search", {
  description:
    "Find Orbis Code Mode functions by words in their name or description, optionally in one namespace, a page at a time. Each hit carries its TypeScript declaration.",
  parameters: Schema.Struct({
    limit: Schema.optionalKey(Schema.Int),
    namespace: Schema.optionalKey(Schema.String),
    offset: Schema.optionalKey(Schema.Int),
    query: Schema.optionalKey(Schema.String),
  }),
  success: Schema.Json,
});

const ExecuteTool = Tool.make("execute", {
  description: `Run a JavaScript program (async, top-level await and return) against the Orbis namespaces. Returns { ok, value | error, logs, warnings, toolCalls }. No file system, network, process or timers; times out after timeoutMs (default ${defaultTimeoutMs}, at most 60000).`,
  parameters: Schema.Struct({
    code: Schema.String,
    timeoutMs: Schema.optionalKey(Schema.Int),
  }),
  success: Schema.Json,
});

const FeedbackTool = Tool.make("feedback", {
  description:
    "Report a bug, a confusing step, a missing feature or praise about orbis-mcp, through agent-feedback, to the feedback sink for triage. Never put a secret in text or input. Returns { status }, one line that says where the report went; it never fails.",
  parameters: Schema.Struct({
    input: Schema.optionalKey(Schema.String),
    kind: FeedbackKind,
    text: Schema.String,
  }),
  success: Schema.Struct({ status: Schema.String }),
});

const CodemodeTools = Toolkit.make(SearchTool, ExecuteTool, FeedbackTool);

export const handlers = CodemodeTools.toLayer(
  Effect.gen(function* makeHandlers() {
    const client = yield* OrbisClient;
    const feedbackServices = yield* Effect.context<FeedbackServices>();

    return {
      execute: ({
        code,
        timeoutMs,
      }: {
        readonly code: string;
        readonly timeoutMs?: number;
      }) =>
        execute(code, { timeoutMs }).pipe(
          Effect.map(json),
          Effect.provideService(OrbisClient, client)
        ),
      feedback: (report: FeedbackReport) =>
        submitFeedback(report).pipe(
          Effect.map((status) => ({ status })),
          Effect.provideContext(feedbackServices)
        ),
      search: (query: SearchQuery) => Effect.succeed(json(search(query))),
    };
  })
);

/** The protocol versions served, newest first; every served method accepts each one. */
export const protocols = [
  McpProtocol.v2026_07_28,
  McpProtocol.v2025_11_25,
  McpProtocol.v2025_06_18,
  McpProtocol.v2025_03_26,
] as const;

/** The toolkit with its handlers and the skill, as `McpServer.layerStdio` and `McpTest.makeClient` take them. */
export const registrations = Layer.mergeAll(
  McpServer.toolkit(CodemodeTools).pipe(Layer.provide(handlers)),
  skillRegistrations
);

const spawnerLayer = BunChildProcessSpawner.layer.pipe(
  Layer.provide(Layer.mergeAll(BunFileSystem.layer, BunPath.layer))
);

/** The server on stdin and stdout. Nothing else may write to stdout. */
export const stdioServer = McpServer.layerStdio({
  instructions,
  name: "orbis-codemode",
  protocols,
  registrations,
  version: "0.1.0",
}).pipe(Layer.provide(Layer.mergeAll(BunStdio.layer, spawnerLayer)));
