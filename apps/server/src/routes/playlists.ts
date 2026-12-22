import { youTubePlaylistId } from "@orbis/contracts";
import {
  CollaborationPayload,
  ImportPlaylistPayload,
  OrbisApi,
  PlaylistMembersPayload,
  PlaylistEditorsPayload,
  PlaylistNamePayload,
  SetCaller,
  SetPlaylistsPayload,
} from "@orbis/contracts/http-api";
import { and, asc, eq, sql } from "drizzle-orm";
import { Effect, Option } from "effect";
import { HttpServerRequest } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { insertBatches } from "../db/batches.js";
import { playlistEditors, playlistSets, playlists } from "../db/schema.js";
import { LibraryError } from "../errors.js";
import { MAX_SETS_PER_PLAYLIST } from "../library-limits.js";
import { Library } from "../library.js";
import { playlistImportRefusal } from "../playlist-importer.js";
import type { RouteDeps } from "./deps.js";
import { missingPlaylist, withFailureResponse } from "./support.js";

export const playlistGroup = ({
  announce,
  announceForCaller,
  db,
  editablePlaylistOwner,
  importer,
  libraryOptions,
  mutuallyVisibleFriend,
  personSummary,
  seesPerson,
  withLibraryOf,
}: RouteDeps) => {
  const ownedPlaylist = Effect.fn("App.ownedPlaylist")(
    function* findOwnedPlaylist(id: string, personId: string) {
      const [row] = yield* db
        .select({
          collaborative: playlists.collaborative,
          id: playlists.id,
        })
        .from(playlists)
        .where(and(eq(playlists.id, id), eq(playlists.creatorId, personId)))
        .limit(1);

      if (!row) {
        return yield* Effect.fail(missingPlaylist());
      }

      return row;
    }
  );

  const collaborationFor = Effect.fn("App.collaborationFor")(
    function* readCollaboration(id: string, personId: string) {
      const playlist = yield* ownedPlaylist(id, personId);

      // bounded-read: one row for each editor, and editors are People of the one Group.
      const editors = yield* db
        .select({ editorId: playlistEditors.editorId })
        .from(playlistEditors)
        .where(eq(playlistEditors.playlistId, id));

      return {
        collaborative: playlist.collaborative,
        editorIds: editors.map((row) => row.editorId),
      };
    }
  );

  return HttpApiBuilder.group(OrbisApi, "playlists", (handlers) =>
    handlers
      .handle("list", () =>
        withFailureResponse(
          Effect.gen(function* listPersonalPlaylists() {
            const personal = yield* Library;

            return { playlists: yield* personal.playlists };
          })
        )
      )
      .handle("shared", () =>
        withFailureResponse(
          Effect.gen(function* listSharedPlaylists() {
            const caller = yield* SetCaller;

            // bounded-read: the shared list shows every Playlist the caller may edit, one row each.
            const rows = yield* db
              .select({
                createdAt: playlists.createdAt,
                creatorId: playlists.creatorId,
                id: playlists.id,
                name: playlists.name,
                setCount: sql<number>`(
                        SELECT COUNT(*)
                        FROM ${playlistSets}
                        WHERE ${playlistSets.playlistId} = ${playlists.id}
                      )`,
              })
              .from(playlistEditors)
              .innerJoin(
                playlists,
                eq(playlists.id, playlistEditors.playlistId)
              )
              .where(
                and(
                  eq(playlistEditors.editorId, caller.person.id),
                  eq(playlists.creatorId, playlistEditors.creatorId),
                  eq(playlists.collaborative, true)
                )
              )
              .orderBy(asc(sql`${playlists.name} COLLATE NOCASE`));

            const shared = [];

            for (const { creatorId, ...playlist } of rows) {
              const open = yield* Effect.option(
                mutuallyVisibleFriend(creatorId)
              );

              if (Option.isSome(open)) {
                shared.push({
                  ...playlist,
                  creator: personSummary(creatorId),
                });
              }
            }

            return { playlists: shared };
          })
        )
      )
      .handle("read", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* readPlaylist() {
            const caller = yield* SetCaller;

            const ownerId = yield* editablePlaylistOwner(
              params.id,
              caller.person.id
            );

            const [playlist] = yield* db
              .select({
                createdAt: playlists.createdAt,
                id: playlists.id,
                name: playlists.name,
              })
              .from(playlists)
              .where(eq(playlists.id, params.id))
              .limit(1);

            if (!playlist) {
              return yield* Effect.fail(missingPlaylist());
            }

            const members = yield* Effect.gen(function* listPlaylistMembers() {
              const ownerLibrary = yield* Library;

              return yield* ownerLibrary.list({
                playlistId: params.id,
              });
            }).pipe(
              withLibraryOf(ownerId, {
                ...libraryOptions,
                viewerId: caller.person.id,
              })
            );

            const role: "creator" | "editor" =
              ownerId === caller.person.id ? "creator" : "editor";

            return {
              ...playlist,
              creator: personSummary(ownerId),
              role,
              setCount: members.length,
              sets: members,
            };
          })
        )
      )
      .handleRaw("create", () =>
        withFailureResponse(
          Effect.gen(function* createPlaylist() {
            const input =
              yield* HttpServerRequest.schemaBodyJson(PlaylistNamePayload);

            const personal = yield* Library;

            return yield* personal.createPlaylist(input.name);
          }).pipe(Effect.tap(() => announceForCaller("playlist", seesPerson)))
        )
      )
      .handleRaw("import", () =>
        withFailureResponse(
          Effect.gen(function* importPlaylist() {
            const input = yield* HttpServerRequest.schemaBodyJson(
              ImportPlaylistPayload
            );

            const sourcePlaylistId = youTubePlaylistId(input.url);

            if (sourcePlaylistId === null) {
              return yield* Effect.fail(
                new LibraryError({
                  message: "Use a YouTube or YouTube Music playlist link.",
                  statusCode: 400,
                })
              );
            }

            const caller = yield* SetCaller;

            return yield* importer
              .start({
                personId: caller.person.id,
                sourcePlaylistId,
                url: input.url,
              })
              .pipe(
                Effect.catchTag("MetadataError", (error) =>
                  Effect.fail(playlistImportRefusal(error))
                )
              );
          }).pipe(Effect.tap(() => announceForCaller("playlist", seesPerson)))
        )
      )
      .handleRaw("importStatus", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* readPlaylistImport() {
            const caller = yield* SetCaller;

            return yield* importer.read(caller.person.id, params.id);
          })
        )
      )
      .handleRaw("rename", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* renamePlaylist() {
            const input =
              yield* HttpServerRequest.schemaBodyJson(PlaylistNamePayload);

            const personal = yield* Library;

            return yield* personal.renamePlaylist(params.id, input.name);
          }).pipe(Effect.tap(() => announceForCaller("playlist", seesPerson)))
        )
      )
      .handle("remove", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* removePersonalPlaylist() {
            const personal = yield* Library;

            return yield* personal.deletePlaylist(params.id);
          }).pipe(Effect.tap(() => announceForCaller("playlist", seesPerson)))
        )
      )
      .handleRaw("replaceMembers", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* replacePlaylistMembers() {
            const input = yield* HttpServerRequest.schemaBodyJson(
              PlaylistMembersPayload
            );

            const caller = yield* SetCaller;

            const ownerId = yield* editablePlaylistOwner(
              params.id,
              caller.person.id
            );

            const personal = yield* Library;

            if (ownerId !== caller.person.id) {
              // A Set already in the Playlist may stay, even one its owner has since removed from
              // their Library. An editor adds only what they can see.
              const members = yield* db
                .select({ setId: playlistSets.setId })
                .from(playlistSets)
                .where(eq(playlistSets.playlistId, params.id))
                .limit(MAX_SETS_PER_PLAYLIST);

              const current = new Set(members.map(({ setId }) => setId));
              const added = input.setIds.filter((id) => !current.has(id));
              const visible = yield* personal.byIds(added);

              if (visible.length !== added.length) {
                return yield* Effect.fail(
                  new LibraryError({
                    message: "Set not found.",
                    statusCode: 404,
                  })
                );
              }

              const sets = yield* Effect.gen(function* updateSharedPlaylist() {
                const ownerLibrary = yield* Library;

                return yield* ownerLibrary.setPlaylistMembers(
                  params.id,
                  input.setIds
                );
              }).pipe(
                withLibraryOf(ownerId, {
                  ...libraryOptions,
                  viewerId: caller.person.id,
                })
              );

              yield* announce("playlist", seesPerson(ownerId));

              return { sets };
            }

            const sets = yield* personal.setPlaylistMembers(
              params.id,
              input.setIds
            );

            yield* announce("playlist", seesPerson(ownerId));

            return { sets };
          })
        )
      )
      .handle("collaboration", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* readPlaylistCollaboration() {
            const caller = yield* SetCaller;

            return yield* collaborationFor(params.id, caller.person.id);
          })
        )
      )
      .handleRaw("setCollaboration", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* changePlaylistCollaboration() {
            const caller = yield* SetCaller;

            const input =
              yield* HttpServerRequest.schemaBodyJson(CollaborationPayload);

            yield* ownedPlaylist(params.id, caller.person.id);
            yield* db
              .update(playlists)
              .set({ collaborative: input.collaborative })
              .where(
                and(
                  eq(playlists.id, params.id),
                  eq(playlists.creatorId, caller.person.id)
                )
              );

            return yield* collaborationFor(params.id, caller.person.id);
          }).pipe(Effect.tap(() => announceForCaller("playlist", seesPerson)))
        )
      )
      .handleRaw("setEditors", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* setPlaylistEditors() {
            const caller = yield* SetCaller;

            const input = yield* HttpServerRequest.schemaBodyJson(
              PlaylistEditorsPayload
            );

            yield* ownedPlaylist(params.id, caller.person.id);

            if (new Set(input.editorIds).size !== input.editorIds.length) {
              return yield* Effect.fail(
                new LibraryError({
                  message: "An editor can only appear once.",
                  statusCode: 400,
                })
              );
            }

            for (const editorId of input.editorIds) {
              yield* mutuallyVisibleFriend(editorId);
            }

            yield* db.transaction((tx) =>
              Effect.gen(function* replaceEditors() {
                yield* tx
                  .delete(playlistEditors)
                  .where(eq(playlistEditors.playlistId, params.id));

                const rows = input.editorIds.map((editorId) => ({
                  creatorId: caller.person.id,
                  editorId,
                  playlistId: params.id,
                }));

                for (const batch of insertBatches(playlistEditors, rows)) {
                  yield* tx.insert(playlistEditors).values(batch);
                }
              })
            );

            return yield* collaborationFor(params.id, caller.person.id);
          }).pipe(Effect.tap(() => announceForCaller("playlist", seesPerson)))
        )
      )
      .handleRaw("replaceSetPlaylists", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* replaceSetPlaylists() {
            const input =
              yield* HttpServerRequest.schemaBodyJson(SetPlaylistsPayload);

            const personal = yield* Library;

            return yield* personal.setPlaylistMemberships(
              params.id,
              input.playlistIds
            );
          }).pipe(Effect.tap(() => announceForCaller("playlist", seesPerson)))
        )
      )
  );
};
