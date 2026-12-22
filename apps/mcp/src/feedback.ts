// The `feedback` tool (PAL-4205): one report about orbis-mcp, sent to the shared client
// `agent-feedback submit --json -`, which delivers it to the sink on Vanta or spools it. Nothing
// here fails the caller: each path ends in a one-line status.
// @effect-diagnostics unstableApiUsage:off -- PAL-4205: Effect has no stable process API, and `feedback` must run agent-feedback
import { Effect, Schema, Stream } from "effect";
import { ChildProcess, ChildProcessSpawner } from "effect/process";

export const FeedbackKind = Schema.Literals([
  "bug",
  "friction",
  "missing",
  "praise",
]);

/** What `submitFeedback` needs: a way to start `agent-feedback`. */
export type FeedbackServices = ChildProcessSpawner.ChildProcessSpawner;

export interface FeedbackReport {
  readonly input?: string | undefined;
  readonly kind: typeof FeedbackKind.Type;
  readonly text: string;
}

/** The object `agent-feedback submit --json -` reads; JSON drops absent keys. */
const ClientReport = Schema.Struct({
  input: Schema.optional(Schema.String),
  kind: FeedbackKind,
  text: Schema.String,
  tool: Schema.Literal("orbis-mcp"),
  via: Schema.Literal("mcp"),
});

const encodeReport = Schema.encodeEffect(Schema.fromJsonString(ClientReport));

/** How long the client may run before the report is dropped. */
const clientTimeout = "10 seconds";

const runClient = Effect.fnUntraced(function* runClient(stdin: string) {
  const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;

  const handle = yield* spawner.spawn(
    ChildProcess.make("agent-feedback", ["submit", "--json", "-"], {
      extendEnv: true,
      forceKillAfter: "2 seconds",
      stderr: "ignore",
      stdin: Stream.encodeText(Stream.make(stdin)),
    })
  );

  const [stdout, exitCode] = yield* Effect.all(
    [Stream.mkString(Stream.decodeText(handle.stdout)), handle.exitCode],
    { concurrency: "unbounded" }
  );

  if (exitCode !== 0) {
    return `dropped (agent-feedback exited ${exitCode})`;
  }

  const status = stdout.trim().split("\n")[0]?.trim() ?? "";

  return status === "" ? "sent" : status;
}, Effect.scoped);

/**
 * Sends one report and returns the status line to show: the client's own line, or why the report
 * was dropped. Never fails.
 */
export const submitFeedback = (report: FeedbackReport) => {
  const text = report.text.trim();
  const input = report.input?.trim() ?? "";

  if (text === "") {
    // The client refuses a report with no text.
    return Effect.succeed("dropped (the text is empty)");
  }

  return encodeReport({
    input: input === "" ? undefined : input,
    kind: report.kind,
    text,
    tool: "orbis-mcp",
    via: "mcp",
  }).pipe(
    Effect.flatMap(runClient),
    Effect.timeoutOrElse({
      duration: clientTimeout,
      orElse: () =>
        Effect.succeed(
          `dropped (agent-feedback gave no reply in ${clientTimeout})`
        ),
    }),
    Effect.orElseSucceed(() => "dropped (agent-feedback did not run)")
  );
};
