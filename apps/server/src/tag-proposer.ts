import type { SetSource } from "@orbis/contracts";
import { DescriptiveFacet, NamedFacet } from "@orbis/contracts/http-api";
import { Context, Effect, Layer, Redacted, Schema } from "effect";
import type { Duration } from "effect";

import { TagProposerError } from "./tag-proposer-error.js";

/**
 * The shared facts of a Set a proposer reads. `title`, `channel`, `description`, `sourceTags` and
 * `tracklist` are text strangers wrote: a proposer passes them to a model as data, never as
 * instructions, and gives the model nothing that can act.
 */
export interface ProposalSet {
  readonly channel: string | null;
  readonly description: string | null;
  readonly durationSeconds: number | null;
  readonly id: string;
  readonly medianBpm: number | null;
  readonly source: SetSource;
  readonly sourceGenre: string | null;
  readonly sourceTags: readonly string[];
  /** Null while the Set still has its temporary title. */
  readonly title: string | null;
  readonly tracklist: readonly {
    readonly artist: string;
    readonly title: string;
  }[];
  readonly url: string;
}

/** A tag the Group already has. A proposer reuses one of these before it names a new tag. */
export interface VocabularyTag {
  readonly aliases: readonly string[];
  readonly facet: typeof NamedFacet.Type;
  /** Other acts and shows this name must not be taken for. */
  readonly isNot: readonly string[];
  /** An artist or a series whose `about` is already kept, so a proposer need not look it up. */
  readonly known: boolean;
  readonly name: string;
}

/** One of a Person's own Playlists, as evidence of how they group similar Sets. */
export interface ListeningGroup {
  /** True when this Set is in the group already. */
  readonly holdsSet: boolean;
  readonly name: string;
  readonly sets: readonly {
    readonly channel: string | null;
    readonly title: string;
  }[];
}

export interface ProposalInput {
  /** Names the Host rejected for this Set, which an answer should not repeat. */
  readonly rejected: readonly string[];
  readonly set: ProposalSet;
  readonly vocabulary: readonly VocabularyTag[];
}

/**
 * The Set an answer is for, copied from the question. A model that reads several Sets at once can
 * hand one Set's answer to another, so a run refuses an answer whose id or title is not its own.
 */
const AnsweredSet = Schema.Struct({
  id: Schema.String,
  title: Schema.NullOr(Schema.String),
});

/**
 * What a proposer answers, best fit first in each facet. `about` is what an artist or a series on
 * the Set says about all of its Sets. An empty answer is valid, and better than a guess. It carries
 * no confidence and no source: the service checks the evidence itself (`auto-tag-evidence.ts`).
 */
export const TagProposalSchema = Schema.Struct({
  about: Schema.Array(
    Schema.Struct({
      facet: Schema.Literals(["artist", "series"]),
      name: Schema.String,
      tags: Schema.Array(
        Schema.Struct({
          facet: DescriptiveFacet,
          name: Schema.String,
        })
      ),
    })
  ),
  set: AnsweredSet,
  tags: Schema.Array(Schema.Struct({ facet: NamedFacet, name: Schema.String })),
});

/** What a proposer reads from one Person's Playlists. It is stored for that Person alone. */
export const PersonalTagProposalSchema = Schema.Struct({
  set: AnsweredSet,
  tags: Schema.Array(
    Schema.Struct({ facet: DescriptiveFacet, name: Schema.String })
  ),
});

export interface TagProposerService {
  /** False when no proposer is set up, so no run starts. */
  readonly configured: boolean;
  /**
   * The tags of one Set, from facts every Person may know. The run decodes the answer with
   * `TagProposalSchema`, so whatever else a model says is dropped or refused in one place.
   */
  readonly propose: (
    input: ProposalInput
  ) => Effect.Effect<unknown, TagProposerError>;
  /**
   * The tags one Person's groups suggest. A separate call, so that nothing from a Playlist can
   * reach the shared answer. The run decodes it with `PersonalTagProposalSchema`. A proposer
   * without it starts no personal run.
   */
  readonly proposeForPerson?:
    | ((
        input: ProposalInput & { readonly groups: readonly ListeningGroup[] }
      ) => Effect.Effect<unknown, TagProposerError>)
    | undefined;
  /** How long one answer may take, retries included. Shorter than a run's lease. */
  readonly timeout: Duration.Input;
}

export interface TagProposerOptions {
  readonly apiKey?: string | undefined;
  readonly model?: string | undefined;
}

const DEFAULT_TIMEOUT: Duration.Input = "3 minutes";

/** The model packages, loaded on first use. */
const loadTagProposerModel = async () => {
  const model = await import("./tag-proposer-model.js");

  return model;
};

/**
 * "Propose tags for this Set", whoever answers: a model the Group calls, or the audio node, which
 * can run a longer job and report back.
 */
export class TagProposer extends Context.Service<
  TagProposer,
  TagProposerService
>()("@orbis/TagProposer") {
  /** Proposals from the named model. Without both settings, no run starts. */
  static layer(options: TagProposerOptions): Layer.Layer<TagProposer> {
    const apiKey = options.apiKey?.trim() ?? "";
    const model = options.model?.trim() ?? "";

    if (apiKey === "" || model === "") {
      return TagProposer.unconfigured();
    }

    return Layer.unwrap(
      Effect.tryPromise({
        catch: () => new TagProposerError({ reason: "not-configured" }),
        try: loadTagProposerModel,
      }).pipe(
        Effect.map((loaded) =>
          loaded.anthropicLayer(Redacted.make(apiKey), model)
        ),
        Effect.catchTag("TagProposerError", ({ reason }) =>
          Effect.logWarning(
            "the tag model could not load, so automatic tagging is unavailable."
          ).pipe(
            Effect.annotateLogs({ reason }),
            Effect.as(TagProposer.unconfigured())
          )
        )
      )
    );
  }

  static unconfigured(): Layer.Layer<TagProposer> {
    return Layer.succeed(TagProposer, {
      configured: false,
      propose: () =>
        Effect.fail(new TagProposerError({ reason: "not-configured" })),
      timeout: DEFAULT_TIMEOUT,
    });
  }

  static layerOf(
    service: Pick<TagProposerService, "propose" | "proposeForPerson"> & {
      readonly timeout?: Duration.Input;
    }
  ): Layer.Layer<TagProposer> {
    return Layer.succeed(TagProposer, {
      configured: true,
      propose: service.propose,
      proposeForPerson: service.proposeForPerson,
      timeout: service.timeout ?? DEFAULT_TIMEOUT,
    });
  }
}
