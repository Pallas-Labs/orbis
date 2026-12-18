import type { SavedSet } from "@orbis/contracts";
import {
  MAX_FRIEND_LISTENS,
  OrbisApi,
  SetCaller,
  SocialFiltersPayload,
  UpdateMePayload,
} from "@orbis/contracts/http-api";
import { and, desc, eq, lt, or } from "drizzle-orm";
import { Effect } from "effect";
import { HttpServerRequest, HttpServerResponse } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { listens } from "../db/schema.js";
import { LibraryError } from "../errors.js";
import type { PersonRecord } from "../identity.js";
import {
  HOST_PERSON_ID,
  readTrustRegistry,
  updatePerson,
  updatePersonFilters,
} from "../identity.js";
import { Library } from "../library.js";
import { decodeListensCursor, encodeListensCursor } from "../listens-cursor.js";
import { trustOperation } from "../trust-storage.js";
import { listFilterablePeople, resolveVisiblePerson } from "../visibility.js";
import type { RouteDeps } from "./deps.js";
import { withFailureResponse } from "./support.js";

const meBody = (person: PersonRecord) => ({
  autoDownload: person.autoDownload ?? true,
  host: person.id === HOST_PERSON_ID,
  id: person.id,
  social: person.social ?? false,
  username: person.username,
});

const trustUnavailable = () =>
  new LibraryError({
    message: "The trust store is unavailable.",
    statusCode: 500,
  });

export const peopleGroup = ({
  db,
  trustPath,
  visibleFriend,
  withLibraryOf,
}: RouteDeps) =>
  HttpApiBuilder.group(OrbisApi, "people", (handlers) =>
    handlers
      .handle("me", () =>
        Effect.gen(function* readMe() {
          const { person } = yield* SetCaller;

          return meBody(person);
        })
      )
      .handleRaw("updateMe", () =>
        withFailureResponse(
          Effect.gen(function* updateMe() {
            const caller = yield* SetCaller;

            const input =
              yield* HttpServerRequest.schemaBodyJson(UpdateMePayload);

            const result = yield* trustOperation(() =>
              updatePerson(trustPath, caller.person.id, input)
            ).pipe(Effect.mapError(trustUnavailable));

            if (result.kind === "updated") {
              return HttpServerResponse.jsonUnsafe(meBody(result.person));
            }

            let statusCode = 500;
            let message = "The trust store is unavailable.";

            if (result.kind === "invalid") {
              statusCode = 400;
              message = "Choose a username with 1 to 40 characters.";
            } else if (result.kind === "conflict") {
              statusCode = 409;
              message = "That username is already in use.";
            }

            return yield* new LibraryError({ message, statusCode });
          })
        )
      )
      .handleRaw("list", () =>
        withFailureResponse(
          Effect.gen(function* listVisiblePeople() {
            const caller = yield* SetCaller;
            const { people } = readTrustRegistry(trustPath).store;

            return {
              people: people.flatMap((person) => {
                try {
                  const visible = resolveVisiblePerson(
                    people,
                    caller.person.id,
                    person.id
                  );

                  return [{ id: visible.id, username: visible.username }];
                } catch {
                  return [];
                }
              }),
            };
          })
        )
      )
      .handleRaw("socialFilters", () =>
        withFailureResponse(
          Effect.gen(function* listSocialFilters() {
            const caller = yield* SetCaller;
            const { people } = readTrustRegistry(trustPath).store;

            return {
              people: listFilterablePeople(people, caller.person.id),
            };
          })
        )
      )
      .handleRaw("filters", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* setSocialFilters() {
            const caller = yield* SetCaller;

            const input =
              yield* HttpServerRequest.schemaBodyJson(SocialFiltersPayload);

            const result = yield* trustOperation(() =>
              updatePersonFilters(trustPath, caller.person.id, params.id, input)
            ).pipe(Effect.mapError(trustUnavailable));

            if (result.kind === "updated") {
              return { appear: result.appear, see: result.see };
            }

            return yield* new LibraryError({
              message:
                result.kind === "invalid"
                  ? "Choose at least one filter."
                  : "Person not found.",
              statusCode: { invalid: 400, missing: 404, unavailable: 500 }[
                result.kind
              ],
            });
          })
        )
      )
      .handleRaw("sets", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* readFriendLibrary() {
            const target = yield* visibleFriend(params.id);

            const sets = yield* Effect.gen(function* listFriendSets() {
              const personal = yield* Library;

              return yield* personal.list({});
            }).pipe(withLibraryOf(target.id));

            return { sets };
          })
        )
      )
      .handleRaw("friendPlaylists", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* readFriendPlaylists() {
            const target = yield* visibleFriend(params.id);

            const friendPlaylists = yield* Effect.gen(
              function* listFriendPlaylists() {
                const personal = yield* Library;
                const owned = yield* personal.playlists;

                return yield* Effect.forEach(
                  owned,
                  (playlist) =>
                    Effect.map(
                      personal.list({ playlistId: playlist.id }),
                      (sets) => ({
                        ...playlist,
                        sets,
                      })
                    ),
                  { concurrency: 1 }
                );
              }
            ).pipe(withLibraryOf(target.id));

            return { playlists: friendPlaylists };
          })
        )
      )
      .handleRaw("friendListens", ({ params, query }) =>
        withFailureResponse(
          Effect.gen(function* readFriendListens() {
            const target = yield* visibleFriend(params.id);
            const limit = query.limit ?? MAX_FRIEND_LISTENS;

            const before =
              query.before === undefined
                ? undefined
                : yield* Effect.fromOption(
                    decodeListensCursor(query.before)
                  ).pipe(
                    Effect.mapError(
                      () =>
                        new LibraryError({
                          message: "This page of Listens does not exist.",
                          statusCode: 400,
                        })
                    )
                  );

            // One row past the page tells whether an older page exists.
            const fetched = yield* db
              .select({
                finishedAt: listens.finishedAt,
                id: listens.id,
                setId: listens.setId,
                startedAt: listens.startedAt,
              })
              .from(listens)
              .where(
                and(
                  eq(listens.personId, target.id),
                  before === undefined
                    ? undefined
                    : or(
                        lt(listens.startedAt, before.startedAt),
                        and(
                          eq(listens.startedAt, before.startedAt),
                          lt(listens.id, before.id)
                        )
                      )
                )
              )
              .orderBy(desc(listens.startedAt), desc(listens.id))
              .limit(limit + 1);

            const rows = fetched.slice(0, limit);
            const last = rows.at(-1);

            const nextCursor =
              fetched.length > limit && last !== undefined
                ? encodeListensCursor(last)
                : null;

            const history = yield* Effect.gen(function* hydrateFriendListens() {
              const personal = yield* Library;

              // A friend replays the same Sets, so build each one once.
              const sets = yield* personal.byIds([
                ...new Set(rows.map((row) => row.setId)),
              ]);

              const byId = new Map<string, SavedSet>(
                sets.map((set) => [set.id, set])
              );

              return rows.flatMap((row) => {
                const set = byId.get(row.setId);

                return set
                  ? [
                      {
                        finishedAt: row.finishedAt,
                        set,
                        startedAt: row.startedAt,
                      },
                    ]
                  : [];
              });
            }).pipe(withLibraryOf(target.id));

            return { listens: history, nextCursor };
          })
        )
      )
  );
