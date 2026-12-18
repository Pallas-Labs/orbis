/**
 * Reads page text into a `PageRead` with a model run through Pi (`pi -p`), so
 * the reader uses Pi's provider logins (OpenCode Go by default) and no API key
 * of its own. Pi reports each turn's tokens and its list-price cost.
 */
import { Context, Duration, Effect, Layer, Option, Schema } from "effect";

import type { PageKind, PageRead } from "./contract.js";
import { SoundCloudReadSchema } from "./contract.js";
import { ModelError } from "./model-error.js";

export { ModelError } from "./model-error.js";

/** Fast and cheap on OpenCode Go; PAL-3276 compared it with six others. */
export const DEFAULT_MODEL = "opencode-go/glm-5.3-flash";

export interface ModelUsage {
  readonly costUsd: number;
  readonly inputTokens: number;
  readonly outputTokens: number;
}

export interface PageModelService {
  readonly model: string;
  readonly read: (input: {
    readonly kind: PageKind;
    readonly text: string;
    readonly title: string;
  }) => Effect.Effect<
    { readonly read: PageRead; readonly usage: ModelUsage },
    ModelError
  >;
}

const instructions: Record<PageKind, string> = {
  soundcloud: `You read the text of a SoundCloud track page for a DJ set. Return JSON only:
{"kind":"soundcloud","title":string|null,"description":string|null,"comments":[{"author":string,"atSeconds":number|null,"body":string}]}
"description" is the uploader's description exactly as written (the DESCRIPTION section when present), or null when the page has none.
Each comment block reads "<author> at <m:ss or h:mm:ss> · Posted ..." then the body; convert the time to seconds. Leave out "Reply" and "Posted" lines. Keep comments in page order.`,
  // A short array per cue: output tokens set most of the model's time.
  tracklist: `You read the text of a 1001Tracklists tracklist page. Return JSON only:
{"title":string|null,"cues":[[startSeconds|null,artist,title],...]}
One cue array per numbered primary track, in page order. Skip rows that are only "ID - ID".
Each row starts "cue=<seconds>" (or "cue=none"): use that number as startSeconds, or null for none. Rows starting "w/" are mashup components: skip them. Split "Artist - Title" at the first " - ". Keep remix text in the title. Leave out the record label that follows the title.`,
};

const TracklistAnswerSchema = Schema.Struct({
  cues: Schema.Array(
    Schema.Tuple([Schema.NullOr(Schema.Finite), Schema.String, Schema.String])
  ),
  title: Schema.NullOr(Schema.String),
});

/** `pi --mode json` prints one event per line; `turn_end` holds the answer. */
const TurnEndSchema = Schema.Struct({
  message: Schema.Struct({
    content: Schema.Array(
      Schema.Struct({
        text: Schema.optional(Schema.String),
        type: Schema.String,
      })
    ),
    errorMessage: Schema.optional(Schema.String),
    usage: Schema.Struct({
      cost: Schema.Struct({ total: Schema.Finite }),
      input: Schema.Finite,
      output: Schema.Finite,
    }),
  }),
  type: Schema.Literal("turn_end"),
});

const decodeTurnEnd = Schema.decodeUnknownOption(
  Schema.fromJsonString(TurnEndSchema)
);

const decodeTracklist = Schema.decodeUnknownOption(
  Schema.fromJsonString(TracklistAnswerSchema)
);

const decodeSoundCloud = Schema.decodeUnknownOption(
  Schema.fromJsonString(SoundCloudReadSchema)
);

const stripFence = (content: string) =>
  content
    .trim()
    .replace(/^```(?:json)?\s*/u, "")
    .replace(/```$/u, "")
    .trim();

const toRead = (kind: PageKind, content: string): Option.Option<PageRead> =>
  kind === "tracklist"
    ? Option.map(decodeTracklist(content), (answer) => ({
        // Versos numbers cues from 0 in page order.
        cues: answer.cues.map(([startSeconds, artist, title], position) => ({
          appleMusicId: null,
          artist,
          artworkUrl: null,
          position,
          startSeconds,
          title,
        })),
        kind: "tracklist" as const,
        title: answer.title,
      }))
    : decodeSoundCloud(content);

const piArgs = (model: string, kind: PageKind) => [
  "pi",
  "-p",
  "--mode",
  "json",
  // A bare model call: no tools, skills, extensions, MCP or saved session.
  "--no-tools",
  "--no-context-files",
  "--no-skills",
  "--no-extensions",
  "--no-mcp",
  "--no-prompt-templates",
  "--no-themes",
  "--no-session",
  "--thinking",
  "off",
  "--model",
  model,
  "--system-prompt",
  instructions[kind],
];

const make = (options: { readonly model: string }): PageModelService => ({
  model: options.model,
  read: Effect.fn("PageModel.read")(function* readPage(input) {
    const out = yield* Effect.tryPromise({
      catch: (cause) => new ModelError({ detail: String(cause) }),
      try: async (signal) => {
        const proc = Bun.spawn(piArgs(options.model, input.kind), {
          signal,
          stderr: "pipe",
          // The page goes on stdin; argv shows in the process list.
          stdin: new Blob([`Page title: ${input.title}\n\n${input.text}`]),
          stdout: "pipe",
        });

        const [stdout] = await Promise.all([
          new Response(proc.stdout).text(),
          new Response(proc.stderr).text(),
          proc.exited,
        ]);

        return stdout;
      },
    }).pipe(
      Effect.timeoutOrElse({
        duration: Duration.minutes(2),
        orElse: () => Effect.fail(new ModelError({ detail: "timed out" })),
      })
    );

    const turn = out
      .split("\n")
      .filter((line) => line.includes('"turn_end"'))
      .flatMap((line) => Option.toArray(decodeTurnEnd(line)))
      .at(-1);

    if (turn === undefined) {
      return yield* new ModelError({ detail: "pi printed no turn" });
    }

    const { message } = turn;

    if (message.errorMessage !== undefined) {
      return yield* new ModelError({
        detail: message.errorMessage.slice(0, 200),
      });
    }

    const content = message.content.map((part) => part.text ?? "").join("");
    const read = toRead(input.kind, stripFence(content));

    if (Option.isNone(read)) {
      return yield* new ModelError({ detail: "the answer is not a PageRead" });
    }

    return {
      read: read.value,
      usage: {
        costUsd: message.usage.cost.total,
        inputTokens: message.usage.input,
        outputTokens: message.usage.output,
      },
    };
  }),
});

export class PageModel extends Context.Service<PageModel, PageModelService>()(
  "@orbis/page-reader/PageModel"
) {
  static layer(options: { readonly model: string }): Layer.Layer<PageModel> {
    return Layer.succeed(PageModel, make(options));
  }
}
