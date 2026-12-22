import { OrbisApi } from "@orbis/contracts/http-api";
import { Config, Effect, Redacted } from "effect";
import { FetchHttpClient, HttpClient, HttpClientRequest } from "effect/http";
import { HttpApiClient } from "effect/http-api";

/** One run waits for its proposer, which the service itself bounds. */
const RUN_TIMEOUT = "5 minutes";

const names = (tags: readonly { readonly name: string }[]) =>
  tags.map(({ name }) => name).join(", ");

/**
 * Tags every Set in the Host's Library that has no Automatic Tags or clean title yet, one Set at a
 * time. The library lives in the Group, so this asks the service over HTTP. The service skips a Set
 * it has finished, so a second run goes on where the first one stopped.
 */
export const backfillAutoTags = Effect.fn("backfillAutoTags")(
  function* backfillAutoTags(options: {
    readonly baseUrl: string;
    readonly dryRun: boolean;
    readonly report: (line: string) => void;
    readonly token: Redacted.Redacted;
  }) {
    const client = yield* HttpApiClient.make(OrbisApi, {
      baseUrl: options.baseUrl,
      transformClient: (http) =>
        http.pipe(
          HttpClient.mapRequest(
            HttpClientRequest.bearerToken(Redacted.value(options.token))
          ),
          HttpClient.timeout(RUN_TIMEOUT)
        ),
    });

    const { sets } = yield* client.sets.list({ query: {} });
    const counts = new Map<string, number>();

    for (const [index, set] of sets.entries()) {
      const run = yield* client.autoTags
        .run({ params: { id: set.id }, payload: { dryRun: options.dryRun } })
        .pipe(
          Effect.catch((error) =>
            Effect.succeed({
              autoTags: [],
              cleanTitle: null,
              newTags: [],
              suggestedAutoTags: [],
              tags: "failed" as const,
              title: `failed: ${error.message}`,
            })
          )
        );

      counts.set(run.tags, (counts.get(run.tags) ?? 0) + 1);

      options.report(
        [
          `${index + 1}/${sets.length} ${set.title}`,
          `  tags ${run.tags}, title ${run.title}`,
          `  applied: ${names(run.autoTags)}`,
          `  suggested: ${names(run.suggestedAutoTags)}`,
          `  new: ${run.newTags.join(", ")}`,
          `  clean title: ${run.cleanTitle ?? "none"}`,
        ].join("\n")
      );
    }

    return counts;
  }
);

/**
 * Usage: ORBIS_URL=<service> ORBIS_DEVICE_TOKEN=<a Host key> bun run backfill:auto-tags [--dry-run]
 *
 * `--dry-run` asks the proposer and prints what each Set would get, and stores nothing. It still
 * costs what a run costs. Exits 1 when a Set failed; a second run tries those again.
 */
const main = Effect.gen(function* main() {
  const counts = yield* backfillAutoTags({
    baseUrl: yield* Config.NonEmptyString("ORBIS_URL"),
    dryRun: process.argv.includes("--dry-run"),
    report: (line) => {
      console.log(line);
    },
    token: yield* Config.Redacted("ORBIS_DEVICE_TOKEN"),
  });

  console.log(
    [...counts].map(([outcome, count]) => `${outcome}: ${count}`).join(", ")
  );

  return counts.has("failed") ? 1 : 0;
}).pipe(
  Effect.catch(({ message }) =>
    Effect.sync(() => {
      console.error(`The backfill stopped: ${message}`);

      return 1;
    })
  ),
  Effect.provide(FetchHttpClient.layer)
);

if (import.meta.main) {
  process.exitCode = await Effect.runPromise(main);
}
