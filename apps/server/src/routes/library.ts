import {
  OrbisApi,
  PositionPayload,
  SetCaller,
  TagsPayload,
} from "@orbis/contracts/http-api";
import { Effect } from "effect";
import { HttpServerRequest } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { Library } from "../library.js";
import type { RouteDeps } from "./deps.js";
import { ownDevices, withFailureResponse } from "./support.js";

export const libraryGroup = ({ announceForCaller, presence }: RouteDeps) =>
  HttpApiBuilder.group(OrbisApi, "library", (handlers) =>
    handlers
      .handleRaw("setPosition", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* setPlaybackPosition() {
            const input =
              yield* HttpServerRequest.schemaBodyJson(PositionPayload);

            const caller = yield* SetCaller;
            const personal = yield* Library;

            const saved = yield* personal.setPlaybackPosition(
              params.id,
              input.seconds,
              input
            );

            // A place the service left out says nothing about what this Person hears now.
            const isLeftOut =
              input.savedAt !== undefined &&
              (saved.playbackPositionSavedAt ?? 0) > input.savedAt;

            if (caller.keyId !== null && !isLeftOut) {
              yield* presence.recordLegacyReport(
                { keyId: caller.keyId, personId: caller.person.id },
                params.id
              );
            }

            return saved;
          })
        )
      )
      .handle("tags", () =>
        withFailureResponse(
          Effect.gen(function* listPersonalTags() {
            const personal = yield* Library;

            return { tags: yield* personal.tags };
          })
        )
      )
      .handle("heavyRotation", ({ query }) =>
        withFailureResponse(
          Effect.gen(function* listHeavyRotation() {
            const personal = yield* Library;

            return {
              sets: yield* personal.heavyRotation(query.range ?? "month"),
            };
          })
        )
      )
      .handle("collections", () =>
        withFailureResponse(
          Effect.gen(function* listCollections() {
            const personal = yield* Library;

            return { collections: yield* personal.collections };
          })
        )
      )
      .handle("createCollection", ({ payload }) =>
        withFailureResponse(
          Effect.gen(function* createCollection() {
            const personal = yield* Library;

            return yield* personal.createCollection(payload);
          })
        )
      )
      .handle("updateCollection", ({ params, payload }) =>
        withFailureResponse(
          Effect.gen(function* updateCollection() {
            const personal = yield* Library;

            return yield* personal.updateCollection(params.id, payload);
          })
        )
      )
      .handle("removeCollection", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* removeCollection() {
            const personal = yield* Library;

            return yield* personal.removeCollection(params.id);
          })
        )
      )
      .handle("collectionSets", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* listCollectionSets() {
            const personal = yield* Library;

            return { sets: yield* personal.collectionSets(params.id) };
          })
        )
      )
      .handleRaw("updateTags", ({ params }) =>
        withFailureResponse(
          Effect.gen(function* updateTags() {
            const input = yield* HttpServerRequest.schemaBodyJson(TagsPayload);
            const personal = yield* Library;

            return yield* personal.updateTags(params.id, input.tags);
          }).pipe(Effect.tap(() => announceForCaller("library", ownDevices)))
        )
      )
  );
