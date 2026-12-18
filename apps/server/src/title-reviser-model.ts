import {
  OpenRouterClient,
  OpenRouterLanguageModel,
} from "@effect/ai-openrouter";
import { Effect, Layer, Schema } from "effect";
import type { Redacted } from "effect";
import { LanguageModel } from "effect/ai";
import { FetchHttpClient } from "effect/http";

import { TitleReviserError } from "./title-reviser-error.js";
import type { ReviseTitleInput } from "./title-reviser.js";
import { TitleReviser } from "./title-reviser.js";

// `title-reviser.ts` imports this module only when a model is configured, so a
// process without one never loads the model packages (PAL-3527).

const RevisedTitle = Schema.Struct({
  title: Schema.String,
});

const REVISE_TIMEOUT = "5 seconds";

const PROMPT = `Rewrite the title of a music set so every entry in the library scans the same way.

Format: "Artist - Event" or "Artist - Track name".

- Keep every artist, event, and track name exactly as given. Never invent names, venues, or dates.
- Remove platform noise: suffixes such as "| SoundCloud", "Free Download", "OUT NOW", "Preview", bracketed marketing text, and emojis.
- The artist is the creator when one is given, otherwise the leading artist in the title.
- If the title already matches the format, return it unchanged.
- Keep the title under 60 characters.
- Answer with the revised title only.`;

const revisePrompt = (input: ReviseTitleInput) =>
  [
    PROMPT,
    `Creator: ${input.creator ?? "not given"}`,
    `Source: ${input.source}`,
    `Title: ${input.title}`,
  ].join("\n\n");

const unavailable = (message: string) =>
  new TitleReviserError({ message, reason: "model-unavailable" });

const unexpected = (message: string) =>
  new TitleReviserError({ message, reason: "unexpected-response" });

/** Revision backed by any `LanguageModel`. */
export const layerWithModel = <R>(
  model: Layer.Layer<LanguageModel.LanguageModel, never, R>
): Layer.Layer<TitleReviser, never, R> =>
  Layer.effect(
    TitleReviser,
    Effect.gen(function* layer() {
      const languageModel = yield* LanguageModel.LanguageModel;

      const revise = Effect.fn("TitleReviser.revise")(function* reviseTitle(
        input: ReviseTitleInput
      ) {
        const response = yield* languageModel
          .generateObject({
            objectName: "revised_title",
            prompt: revisePrompt(input),
            schema: RevisedTitle,
          })
          .pipe(
            Effect.timeoutOrElse({
              duration: REVISE_TIMEOUT,
              orElse: () =>
                unavailable("The title model did not answer in time."),
            }),
            Effect.catchTag("AiError", (error) =>
              Effect.logWarning("title model request failed").pipe(
                Effect.annotateLogs({ reason: error.message }),
                Effect.andThen(unavailable("The title model did not answer."))
              )
            )
          );

        const title = response.value.title.trim();

        if (title === "") {
          return yield* Effect.fail(
            unexpected("The title model returned an empty title.")
          );
        }

        return title;
      });

      return TitleReviser.of({ revise });
    })
  ).pipe(Layer.provide(model));

/** Revision through OpenRouter with the given key and model. */
export const openRouterLayer = (
  apiKey: Redacted.Redacted,
  model: string
): Layer.Layer<TitleReviser> =>
  layerWithModel(
    OpenRouterLanguageModel.layer({
      config: { strictJsonSchema: true },
      model,
    })
  ).pipe(
    Layer.provide(OpenRouterClient.layer({ apiKey, siteTitle: "Orbis" })),
    Layer.provide(FetchHttpClient.layer)
  );
