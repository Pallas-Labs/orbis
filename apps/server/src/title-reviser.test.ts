import { expect, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { ConfigProvider, Effect, Layer, Stream } from "effect";
import { AiError, LanguageModel } from "effect/ai";

import type { EnrichedMetadata } from "./metadata.js";
import { Metadata } from "./metadata.js";
import { createTestApp as createApp } from "./test-app.js";
import { idIn, pollUntil, request, transcript } from "./test-http.js";
import type { TitleFacts } from "./title-lines.js";
import { TitleReviser } from "./title-reviser.js";

const PROVIDER_RESULT: EnrichedMetadata = {
  artworkLargeUrl: "https://example.test/artwork.jpg",
  artworkUrl: "https://example.test/artwork.jpg",
  creator: "Ada Lovelace",
  durationSeconds: 253,
  releasedAt: "2015-10-28T10:00:00.000Z",
  title: "Analytical Engine live | SoundCloud",
};

const providerResult = () => Effect.succeed(PROVIDER_RESULT);

// The stub answers generateObject through the text parts, the same path the
// default LanguageModel.make uses when the provider answers with JSON text.
const modelAnswering = (content: string, reason: "length" | "stop" = "stop") =>
  Layer.effect(
    LanguageModel.LanguageModel,
    LanguageModel.make({
      generateText: () =>
        Effect.succeed([
          { text: content, type: "text" },
          {
            reason,
            type: "finish",
            usage: { inputTokens: { total: 0 }, outputTokens: { total: 0 } },
          },
        ]),
      streamText: () => Stream.empty,
    })
  );

const modelFailing = () =>
  Layer.effect(
    LanguageModel.LanguageModel,
    LanguageModel.make({
      generateText: () =>
        Effect.fail(
          AiError.make({
            method: "generateText",
            module: "LanguageModel",
            reason: AiError.reasonFromHttpStatus({ body: {}, status: 502 }),
          })
        ),
      streamText: () => Stream.empty,
    })
  );

const startApp = async (options: {
  enrich?: typeof providerResult;
  reviser?: Layer.Layer<TitleReviser>;
}) => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-title-"));

  const createOptions: Parameters<typeof createApp>[0] = {
    databasePath: path.join(directory, "library.sqlite"),
    metadata: Metadata.layerOf({ enrich: options.enrich ?? providerResult }),
  };

  if (options.reviser) {
    createOptions.titleReviser = options.reviser;
  }

  const app = createApp(createOptions);

  return {
    app,
    dispose: async () => {
      await app.dispose();
      await rm(directory, { force: true, recursive: true });
    },
  };
};

const loadReviser = (layer: Layer.Layer<TitleReviser>) =>
  Effect.runPromise(
    Effect.gen(function* readReviser() {
      return yield* TitleReviser;
    }).pipe(Effect.provide(layer))
  );

const saveSet = (app: ReturnType<typeof createApp>, title?: string) =>
  request(app, {
    method: "POST",
    payload:
      title === undefined
        ? { tags: ["mix"], url: "https://www.youtube.com/watch?v=abcdefghijk" }
        : {
            tags: ["mix"],
            title,
            url: "https://www.youtube.com/watch?v=abcdefghijk",
          },
    url: "/sets",
  });

const factsOf = (facts: Partial<TitleFacts>): TitleFacts => ({
  event: null,
  mixName: null,
  month: null,
  numbers: [],
  performers: [{ connector: null, name: "Ada Lovelace" }],
  series: null,
  year: null,
  ...facts,
});

const reading = (facts: Partial<TitleFacts>) =>
  TitleReviser.layerOf({
    readTitle: () => Effect.succeed(factsOf(facts)),
  });

interface TitledSet {
  readonly artistLine?: string | null;
  readonly cleanTitle?: string;
  readonly title: string;
}

/** The three titles of a Set as a client reads them. */
const titles = ({ artistLine, cleanTitle, title }: TitledSet) =>
  `title "${title}", clean "${cleanTitle ?? "absent"}", artist "${artistLine ?? "absent"}"`;

test("a run stores the clean title beside the source's own, and a Person's title wins", async () => {
  const server = await startApp({
    reviser: reading({ mixName: "Analytical Engine" }),
  });

  const steps = transcript();

  try {
    const saved = await saveSet(server.app);
    const url = `/sets/${idIn(saved)}`;

    const read = async () => {
      const response = await request(server.app, { method: "GET", url });

      return response.json();
    };

    steps.step("save, before the run", `title "${saved.json().title}"`);

    steps.step(
      "read, after the run",
      titles(
        await pollUntil(async () => {
          const set = await read();

          return set.cleanTitle === undefined ? null : set;
        })
      )
    );

    await request(server.app, {
      method: "PATCH",
      payload: { title: "Mine" },
      url: `${url}/title`,
    });
    steps.step("give the Set my own title", titles(await read()));
  } finally {
    await server.dispose();
  }

  expect(steps.text()).toMatchInlineSnapshot(`
    "
    save, before the run  -> title "Analytical Engine live | SoundCloud"
    read, after the run  -> title "Analytical Engine live | SoundCloud", clean "Analytical Engine", artist "Ada Lovelace"
    give the Set my own title  -> title "Mine", clean "absent", artist "absent"
    "
  `);
});

test("a fact with a word its source lacks is refused", async () => {
  const server = await startApp({
    reviser: reading({ mixName: "Difference Engine" }),
  });

  try {
    const saved = await saveSet(server.app);

    const run = await request(server.app, {
      method: "POST",
      payload: { dryRun: true },
      url: `/sets/${idIn(saved)}/auto-tags/run`,
    });

    expect(run.json()).toMatchObject({ cleanTitle: null, title: "failed" });
  } finally {
    await server.dispose();
  }
});

test("the model layer returns the facts it was given", async () => {
  const reviser = await loadReviser(
    TitleReviser.layerWithModel(
      modelAnswering(JSON.stringify(factsOf({ mixName: "Analytical Engine" })))
    )
  );

  const facts = await Effect.runPromise(
    reviser.readTitle({
      creator: "Ada Lovelace",
      source: "youtube",
      title: "Analytical Engine live | SoundCloud",
    })
  );

  expect(facts).toEqual(factsOf({ mixName: "Analytical Engine" }));
});

test("the model layer reports an answer outside the schema as unexpected", async () => {
  const reviser = await loadReviser(
    TitleReviser.layerWithModel(
      modelAnswering('{"title": "Analytical Engine"}')
    )
  );

  const error = await Effect.runPromise(
    reviser
      .readTitle({
        creator: null,
        source: "youtube",
        title: "Analytical Engine live",
      })
      .pipe(Effect.flip)
  );

  expect(error.reason).toBe("unexpected-response");
});

test("the model layer reports a length finish as unexpected", async () => {
  const reviser = await loadReviser(
    TitleReviser.layerWithModel(
      modelAnswering(
        JSON.stringify(factsOf({ mixName: "Analytical Engine" })),
        "length"
      )
    )
  );

  const error = await Effect.runPromise(
    reviser
      .readTitle({
        creator: null,
        source: "youtube",
        title: "Analytical Engine live",
      })
      .pipe(Effect.flip)
  );

  expect(error.reason).toBe("unexpected-response");
});

test("the model layer reports a model failure as unavailable", async () => {
  const reviser = await loadReviser(
    TitleReviser.layerWithModel(modelFailing())
  );

  const error = await Effect.runPromise(
    reviser
      .readTitle({
        creator: null,
        source: "youtube",
        title: "Analytical Engine live",
      })
      .pipe(Effect.flip)
  );

  expect(error.reason).toBe("model-unavailable");
});

test("layer without a key or model stays unconfigured", async () => {
  const reviser = await loadReviser(
    TitleReviser.layer({ apiKey: "  ", model: undefined })
  );

  const error = await Effect.runPromise(
    reviser
      .readTitle({ creator: null, source: "youtube", title: "Any" })
      .pipe(Effect.flip)
  );

  expect(error.reason).toBe("not-configured");
});

test("the config layer needs both the key and the model", async () => {
  const reviser = await loadReviser(
    TitleReviser.layerConfig().pipe(
      Layer.provide(
        ConfigProvider.layer(
          ConfigProvider.fromUnknown({
            ORBIS_ANTHROPIC_API_KEY: "test-key",
          })
        )
      )
    )
  );

  const error = await Effect.runPromise(
    reviser
      .readTitle({ creator: null, source: "youtube", title: "Any" })
      .pipe(Effect.flip)
  );

  expect(error.reason).toBe("not-configured");
});
