import type { SetSource } from "@orbis/contracts";
import { Config, Context, Effect, Layer, Option, Redacted } from "effect";
import type { LanguageModel } from "effect/ai";

import type { TitleFacts } from "./title-lines.js";
import { TitleReviserError } from "./title-reviser-error.js";
import type * as TitleReviserModel from "./title-reviser-model.js";

export interface ReviseTitleInput {
  readonly creator: string | null;
  readonly source: SetSource;
  readonly title: string;
}

export interface TitleReviserService {
  /** False when no title model is set up, so no run starts. */
  readonly configured: boolean;
  /** One Set in each request, so an answer cannot belong to another Set. */
  readonly readTitle: (
    input: ReviseTitleInput
  ) => Effect.Effect<TitleFacts, TitleReviserError>;
}

export interface TitleReviserOptions {
  readonly apiKey?: string | undefined;
  readonly model?: string | undefined;
}

/** The model packages, loaded on first use. */
const loadTitleReviserModel = async () => {
  const model = await import("./title-reviser-model.js");

  return model;
};

const notConfigured = (message: string) =>
  new TitleReviserError({ message, reason: "not-configured" });

export class TitleReviser extends Context.Service<
  TitleReviser,
  TitleReviserService
>()("@orbis/TitleReviser") {
  /**
   * Revision backed by any `LanguageModel`. `layer` uses this with OpenRouter;
   * tests supply a stub instead of reaching the network.
   */
  static layerWithModel<R>(
    model: Layer.Layer<LanguageModel.LanguageModel, never, R>
  ): Layer.Layer<TitleReviser, never, R> {
    return TitleReviser.withModel((loaded) => loaded.layerWithModel(model));
  }

  /**
   * Loads the model packages only when a model is configured, so a process
   * without one, such as the Group, never pays for them at startup (PAL-3527).
   */
  private static withModel<R>(
    build: (
      model: typeof TitleReviserModel
    ) => Layer.Layer<TitleReviser, never, R>
  ): Layer.Layer<TitleReviser, never, R> {
    return Layer.unwrap(
      Effect.tryPromise({
        catch: (cause) =>
          notConfigured(`The title model could not load: ${String(cause)}`),
        try: loadTitleReviserModel,
      }).pipe(
        Effect.map(build),
        Effect.catchTag("TitleReviserError", (failure) =>
          Effect.logWarning(
            "the title model could not load, so automatic title revision is unavailable."
          ).pipe(
            Effect.annotateLogs({ reason: failure.message }),
            Effect.as(TitleReviser.unconfigured())
          )
        )
      )
    );
  }

  static layer(options: TitleReviserOptions = {}): Layer.Layer<TitleReviser> {
    const apiKey = options.apiKey?.trim();
    const model = options.model?.trim();

    if (
      apiKey === undefined ||
      apiKey === "" ||
      model === undefined ||
      model === ""
    ) {
      return TitleReviser.unconfigured();
    }

    return TitleReviser.withModel((loaded) =>
      loaded.openRouterLayer(Redacted.make(apiKey), model)
    );
  }

  /**
   * The provider layer reads its settings from the environment through
   * `Config`, so the key arrives redacted and a missing setting degrades to
   * the unconfigured reviser with one warning instead of a failed startup.
   */
  static layerConfig(): Layer.Layer<TitleReviser> {
    const missingVariable = (name: string) =>
      Effect.logWarning(
        `${name} is not set, so automatic title revision is unavailable.`
      ).pipe(Effect.as(TitleReviser.unconfigured()));

    return Layer.unwrap(
      Effect.gen(function* layerConfig() {
        const settings = yield* Effect.gen(function* readSettings() {
          return {
            apiKey: yield* Config.option(
              Config.Redacted("ORBIS_OPENROUTER_API_KEY")
            ),
            model: yield* Config.option(Config.String("ORBIS_TITLE_MODEL")),
          };
        }).pipe(
          Effect.catchTag("ConfigError", (error) =>
            Effect.logWarning(
              "title revision settings could not be read, so automatic title revision is unavailable."
            ).pipe(
              Effect.annotateLogs({ error: String(error) }),
              Effect.as({
                apiKey: Option.none<Redacted.Redacted>(),
                model: Option.none<string>(),
              })
            )
          )
        );

        if (Option.isNone(settings.apiKey)) {
          return yield* missingVariable("ORBIS_OPENROUTER_API_KEY");
        }

        if (Option.isNone(settings.model)) {
          return yield* missingVariable("ORBIS_TITLE_MODEL");
        }

        const apiKey = settings.apiKey.value;
        const model = settings.model.value.trim();

        return TitleReviser.withModel((loaded) =>
          loaded.openRouterLayer(apiKey, model)
        );
      })
    );
  }

  /**
   * No title model is configured. This is the default, so no run reaches the
   * network unless a caller asks for the provider, which keeps tests offline
   * by construction.
   */
  static unconfigured(): Layer.Layer<TitleReviser> {
    return Layer.succeed(
      TitleReviser,
      TitleReviser.of({
        configured: false,
        readTitle: (input) =>
          Effect.fail(
            notConfigured(
              `${input.source} title revision is not configured on this server.`
            )
          ),
      })
    );
  }

  static layerOf(
    reviser: Pick<TitleReviserService, "readTitle">
  ): Layer.Layer<TitleReviser> {
    return Layer.succeed(TitleReviser, { ...reviser, configured: true });
  }
}
