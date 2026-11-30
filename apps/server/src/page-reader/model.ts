/**
 * Reads page text into a `PageRead` with a model behind an OpenAI-compatible
 * endpoint. The experiment used the local proxy, so no API key is billed.
 */
import { Context, Duration, Effect, Layer, Option, Schema } from "effect";

import type { PageKind, PageRead } from "./contract.js";
import { PageReadSchema } from "./contract.js";
import { ModelError } from "./model-error.js";

export { ModelError } from "./model-error.js";

export interface ModelUsage {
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
  tracklist: `You read the text of a 1001Tracklists tracklist page. Return JSON only:
{"kind":"tracklist","title":string|null,"cues":[{"position":number,"startSeconds":number|null,"artist":string,"title":string,"appleMusicId":null,"artworkUrl":null}]}
One cue per numbered primary track, in order, position from 0. Skip mashup component rows (indented "w/" rows) and rows that are only "ID - ID".
Each row starts "cue=<seconds>" (or "cue=none"): use that number as "startSeconds", or null for none. Rows starting "w/" are mashup components: skip them. Split "Artist - Title" at the first " - ". Keep remix text in the title.`,
};

const ChatResponse = Schema.Struct({
  choices: Schema.NonEmptyArray(
    Schema.Struct({ message: Schema.Struct({ content: Schema.String }) })
  ),
  usage: Schema.optional(
    Schema.Struct({
      completion_tokens: Schema.Finite,
      prompt_tokens: Schema.Finite,
    })
  ),
});

const decodeRead = Schema.decodeUnknownOption(
  Schema.fromJsonString(PageReadSchema)
);
const decodeChat = Schema.decodeUnknownOption(
  Schema.fromJsonString(ChatResponse)
);

const stripFence = (content: string) =>
  content
    .trim()
    .replace(/^```(?:json)?\s*/u, "")
    .replace(/```$/u, "")
    .trim();

const make = (options: {
  readonly baseUrl: string;
  readonly key: string;
  readonly model: string;
}): PageModelService => ({
  model: options.model,
  read: Effect.fn("PageModel.read")(function* readPage(input) {
    const body = yield* Effect.tryPromise({
      catch: (cause) => new ModelError({ detail: String(cause) }),
      try: async (signal) => {
        const response = await fetch(
          new URL("/v1/chat/completions", options.baseUrl),
          {
            body: JSON.stringify({
              messages: [
                { content: instructions[input.kind], role: "system" },
                {
                  content: `Page title: ${input.title}\n\n${input.text}`,
                  role: "user",
                },
              ],
              model: options.model,
              temperature: 0,
            }),
            headers: {
              authorization: `Bearer ${options.key}`,
              "content-type": "application/json",
            },
            method: "POST",
            signal: AbortSignal.any([signal, AbortSignal.timeout(120_000)]),
          }
        );
        if (!response.ok) {
          throw new Error(`HTTP ${response.status}`);
        }
        return await response.text();
      },
    }).pipe(
      Effect.timeoutOrElse({
        duration: Duration.minutes(2),
        orElse: () => Effect.fail(new ModelError({ detail: "timed out" })),
      })
    );
    const chat = decodeChat(body);
    if (Option.isNone(chat)) {
      return yield* new ModelError({ detail: "unexpected response" });
    }
    const read = decodeRead(stripFence(chat.value.choices[0].message.content));
    if (Option.isNone(read) || read.value.kind !== input.kind) {
      return yield* new ModelError({ detail: "the answer is not a PageRead" });
    }
    return {
      // Versos numbers cues from 0 in page order; the model's own count may not.
      read:
        read.value.kind === "tracklist"
          ? {
              ...read.value,
              cues: read.value.cues.map((cue, position) => ({
                ...cue,
                position,
              })),
            }
          : read.value,
      usage: {
        inputTokens: chat.value.usage?.prompt_tokens ?? 0,
        outputTokens: chat.value.usage?.completion_tokens ?? 0,
      },
    };
  }),
});

export class PageModel extends Context.Service<PageModel, PageModelService>()(
  "@orbis/page-reader/PageModel"
) {
  static layer(options: {
    readonly baseUrl: string;
    readonly key: string;
    readonly model: string;
  }): Layer.Layer<PageModel> {
    return Layer.succeed(PageModel, make(options));
  }
}
