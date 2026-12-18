import {
  AdminKeyPayload,
  AdminPersonPayload,
  OrbisApi,
  SetCaller,
} from "@orbis/contracts/http-api";
import { sql } from "drizzle-orm";
import { Effect } from "effect";
import { HttpServerRequest, HttpServerResponse } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import {
  addKey,
  addPerson,
  listKeys,
  listPeople,
  closeJoining,
  newPasscode,
  readPasscode,
  removePerson,
  revokeKey,
} from "../admin.js";
import { sets as setRows } from "../db/schema.js";
import { DownloadMoves, moveDownload } from "../download-state.js";
import { asLibraryError, LibraryError } from "../errors.js";
import { HOST_PERSON_ID } from "../identity.js";
import type { RouteDeps } from "./deps.js";
import { withFailureResponse } from "./support.js";

export const adminGroup = ({
  clearRevokedPresence,
  db,
  issueCodeFor,
  library,
  presence,
  recheckAccess,
  trustCall,
}: RouteDeps) => {
  const requireHost = Effect.gen(function* verifyHost() {
    const caller = yield* SetCaller;

    if (caller.keyId === null || caller.person.id !== HOST_PERSON_ID) {
      return yield* new LibraryError({
        message: "Only the Host can do this.",
        statusCode: 403,
      });
    }
  });

  const adminCall = <A>(action: (storePath: string) => A) =>
    Effect.andThen(requireHost, trustCall(action));

  return HttpApiBuilder.group(OrbisApi, "admin", (handlers) =>
    handlers
      .handleRaw("people", () =>
        withFailureResponse(
          Effect.map(adminCall(listPeople), (people) => ({ people }))
        )
      )
      .handleRaw("addPerson", () =>
        withFailureResponse(
          Effect.gen(function* addAdminPerson() {
            yield* requireHost;

            const input =
              yield* HttpServerRequest.schemaBodyJson(AdminPersonPayload);

            const person = yield* adminCall((storePath) =>
              addPerson(storePath, input.username)
            );

            return HttpServerResponse.jsonUnsafe(person, { status: 201 });
          })
        )
      )
      .handleRaw("removePerson", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* removeAdminPerson() {
            const person = yield* adminCall((storePath) =>
              removePerson(storePath, params.id)
            );

            const released = yield* (
              db
                // bounded-read: removing a Person releases every Set it kept.
                .all<{ readonly id: string }>(sql`
                  SELECT set_id AS id FROM library_entries WHERE person_id = ${params.id}
                  UNION SELECT set_id AS id FROM queue_entries WHERE person_id = ${params.id}
                  UNION SELECT set_id AS id FROM playlist_sets INNER JOIN playlists ON playlists.id = playlist_sets.playlist_id WHERE creator_id = ${params.id}
                `)
                .pipe(asLibraryError("Could not remove the Person's data."))
            );

            yield* db
              .transaction((tx) =>
                Effect.gen(function* deleteAdminPersonRows() {
                  yield* tx.run(
                    sql`DELETE FROM playlist_sets WHERE playlist_id IN (SELECT id FROM playlists WHERE creator_id = ${params.id})`
                  );
                  yield* tx.run(
                    sql`DELETE FROM playlists WHERE creator_id = ${params.id}`
                  );
                  yield* tx.run(
                    sql`DELETE FROM queue_entries WHERE person_id = ${params.id}`
                  );
                  yield* tx.run(
                    sql`DELETE FROM playback_positions WHERE person_id = ${params.id}`
                  );
                  yield* tx.run(
                    sql`DELETE FROM listens WHERE person_id = ${params.id}`
                  );
                  yield* tx.run(
                    sql`DELETE FROM listening_time WHERE person_id = ${params.id}`
                  );
                  yield* tx.run(
                    sql`DELETE FROM collections WHERE person_id = ${params.id}`
                  );
                  yield* tx.run(
                    sql`DELETE FROM library_entries WHERE person_id = ${params.id}`
                  );
                  yield* moveDownload(
                    tx,
                    DownloadMoves.drop,
                    sql`${setRows.id} IN (SELECT set_id FROM download_jobs WHERE person_id = ${params.id})`
                  );
                  yield* tx.run(
                    sql`DELETE FROM download_jobs WHERE person_id = ${params.id}`
                  );
                  yield* tx.run(
                    sql`DELETE FROM download_requesters WHERE person_id = ${params.id}`
                  );
                  yield* presence.removePerson(tx, params.id);
                })
              )
              .pipe(
                Effect.mapError(
                  () =>
                    new LibraryError({
                      message: "Could not remove the Person's data.",
                      statusCode: 500,
                    })
                )
              );
            yield* presence.afterCommit;
            yield* recheckAccess();
            yield* Effect.forEach(
              released,
              (set: { readonly id: string }) => library.release(set.id),
              { concurrency: 1 }
            );

            return person;
          })
        )
      )
      .handleRaw("keys", () =>
        withFailureResponse(
          Effect.map(
            adminCall((storePath) => listKeys(storePath)),
            (keys) => ({ keys })
          )
        )
      )
      .handleRaw("personKeys", ({ params }) =>
        withFailureResponse(
          Effect.map(
            adminCall((storePath) => listKeys(storePath, params.id)),
            (keys) => ({ keys })
          )
        )
      )
      .handleRaw("addKey", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* addAdminKey() {
            yield* requireHost;

            const input =
              yield* HttpServerRequest.schemaBodyJson(AdminKeyPayload);

            const key = yield* adminCall((storePath) =>
              addKey(storePath, params.id, input)
            );

            return HttpServerResponse.jsonUnsafe(key, { status: 201 });
          })
        )
      )
      .handleRaw("revokeKey", ({ params }) =>
        withFailureResponse(
          adminCall((storePath) => revokeKey(storePath, params.id)).pipe(
            Effect.tap(() => clearRevokedPresence(params.id))
          )
        )
      )
      .handleRaw("signInCodeFor", ({ params }) =>
        withFailureResponse(
          Effect.andThen(requireHost, issueCodeFor(params.id))
        )
      )
      .handleRaw("passcode", () => withFailureResponse(adminCall(readPasscode)))
      .handleRaw("newPasscode", () =>
        withFailureResponse(adminCall(newPasscode))
      )
      .handleRaw("closeJoining", () =>
        withFailureResponse(adminCall(closeJoining))
      )
  );
};
