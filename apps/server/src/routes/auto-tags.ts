import { OrbisApi, SetCaller } from "@orbis/contracts/http-api";
import { Effect } from "effect";
import { HttpApiBuilder } from "effect/http-api";

import { decideTags, defineTag, readTag } from "../auto-tag-edits.js";
import { checkFact, listFacts } from "../auto-tag-facts.js";
import { countAutoTags } from "../auto-tag-rules.js";
import { currentTags, readAliases } from "../auto-tags.js";
import { Database } from "../db/service.js";
import { asLibraryError } from "../errors.js";
import { HOST_PERSON_ID } from "../identity.js";
import { Library } from "../library.js";
import { suggestPlaylists } from "../playlist-suggestions.js";
import type { RouteDeps } from "./deps.js";
import { readSetFilters } from "./set-filters.js";
import { requireHost, withFailureResponse } from "./support.js";

const stored = asLibraryError("Could not complete the tag request.");

export const autoTagsGroup = ({
  announce,
  db,
  readsSet,
  runNow,
  setPage,
}: RouteDeps) => {
  // A tag is on Sets in many Libraries, so every open client reads its own again.
  const announceTag = announce("library", () => Effect.succeed(true));

  return HttpApiBuilder.group(OrbisApi, "autoTags", (handlers) =>
    handlers
      .handle("list", ({ query, request }) =>
        withFailureResponse(
          Effect.gen(function* listAutoTags() {
            const caller = yield* SetCaller;
            const library = yield* Library;
            const filters = yield* readSetFilters(request, query);
            const { autoTags, maxBpm, minBpm, ...others } = filters;
            const all = yield* library.list({});
            const aliasesOf = yield* readAliases();

            const counts = countAutoTags(all, yield* library.list(others), {
              maxBpm,
              minBpm,
              tags: yield* currentTags(autoTags ?? [], caller.person.id),
            });

            return {
              ...counts,
              autoTags: counts.autoTags
                .filter(({ setCount }) => setCount >= (query.minSets ?? 1))
                .map((tag) => ({ ...tag, aliases: aliasesOf(tag.id) })),
              librarySetCount: all.length,
            };
          }).pipe(Effect.provideService(Database, db))
        )
      )
      .handle("suggestPlaylists", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* suggestSetPlaylists() {
            const caller = yield* SetCaller;

            return yield* suggestPlaylists(caller.person.id, params.id);
          }).pipe(Effect.provideService(Database, db), stored)
        )
      )
      .handle("read", ({ params }) =>
        withFailureResponse(
          requireHost.pipe(
            Effect.andThen(readTag(params.id)),
            Effect.provideService(Database, db),
            stored
          )
        )
      )
      .handle("define", ({ params, payload }) =>
        withFailureResponse(
          requireHost.pipe(
            Effect.andThen(defineTag(params.id, payload)),
            Effect.provideService(Database, db),
            stored,
            Effect.tap(() => announceTag)
          )
        )
      )
      .handle("facts", ({ query }) =>
        withFailureResponse(
          Effect.gen(function* listTagFacts() {
            yield* requireHost;
            const sets = yield* (yield* Library).list({});
            const { autoTags } = countAutoTags(sets, sets, { tags: [] });

            return yield* listFacts(
              new Map(autoTags.map(({ id, setCount }) => [id, setCount])),
              { known: query.known ?? "unverified", limit: query.limit ?? 50 }
            );
          }).pipe(Effect.provideService(Database, db), stored)
        )
      )
      .handle("checkFact", ({ params, payload }) =>
        withFailureResponse(
          requireHost.pipe(
            Effect.andThen(checkFact(params.id, payload)),
            Effect.andThen(readTag(params.id)),
            Effect.provideService(Database, db),
            stored,
            Effect.tap(() => announceTag)
          )
        )
      )
      .handle("decide", ({ params, payload }) =>
        withFailureResponse(
          Effect.gen(function* decideSetTags() {
            const caller = yield* SetCaller;
            yield* (yield* Library).find(params.id);
            yield* decideTags(
              {
                isHost:
                  caller.keyId !== null && caller.person.id === HOST_PERSON_ID,
                personId: caller.person.id,
              },
              params.id,
              payload.decisions
            );

            return yield* setPage(params.id);
          }).pipe(
            Effect.provideService(Database, db),
            stored,
            Effect.tap(() => announce("set", readsSet(params.id)))
          )
        )
      )
      .handle("run", ({ params, payload }) =>
        withFailureResponse(
          Effect.gen(function* runSetTags() {
            yield* requireHost;
            yield* (yield* Library).find(params.id);

            return yield* runNow(params.id, payload);
          })
        )
      )
  );
};
