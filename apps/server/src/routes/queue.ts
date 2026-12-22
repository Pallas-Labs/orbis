import type { PlayTurnSchema } from "@orbis/contracts/http-api";
import {
  OrbisApi,
  PlaySetPayload,
  QueueEntryPayload,
  QueueHeavyRotationPayload,
  QueuePlaylistPayload,
  QueueSetPayload,
  SetCaller,
} from "@orbis/contracts/http-api";
import { Effect } from "effect";
import { HttpServerRequest, HttpServerResponse } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { Queue } from "../queue.js";
import type { PlayTurn } from "../queue.js";
import type { RouteDeps } from "./deps.js";
import { withFailureResponse } from "./support.js";

/** The turn a play carries, or none from an app that does not number its plays. */
const turnOf = Effect.fn("App.turnOf")(function* turnOf(
  play: typeof PlayTurnSchema.Type | undefined
) {
  const { keyId } = yield* SetCaller;

  if (play === undefined || keyId === null) {
    return;
  }

  const turn: PlayTurn = { ...play, keyId };

  return turn;
});

export const queueGroup = ({
  announceForCaller,
  editablePlaylistOwner,
  seesPerson,
}: RouteDeps) =>
  HttpApiBuilder.group(OrbisApi, "queue", (handlers) =>
    handlers
      .handle("read", () =>
        withFailureResponse(
          Effect.gen(function* readPersonalQueue() {
            const queue = yield* Queue;

            return { queue: yield* queue.read };
          })
        )
      )
      .handleRaw("play", () =>
        withFailureResponse(
          Effect.gen(function* setActiveQueueEntry() {
            const input =
              yield* HttpServerRequest.schemaBodyJson(PlaySetPayload);

            const queue = yield* Queue;

            return {
              queue: yield* queue.play(input.setId, yield* turnOf(input.play)),
            };
          }).pipe(
            Effect.tap(() => announceForCaller("listen-history", seesPerson))
          )
        )
      )
      .handleRaw("insert", () =>
        Effect.map(
          withFailureResponse(
            Effect.gen(function* addQueueEntry() {
              const input =
                yield* HttpServerRequest.schemaBodyJson(QueueEntryPayload);

              const queue = yield* Queue;

              return {
                queue: yield* queue.insert(input.setId, input.placement),
              };
            })
          ),
          (result) =>
            HttpServerResponse.isHttpServerResponse(result)
              ? result
              : HttpServerResponse.jsonUnsafe(result, { status: 201 })
        )
      )
      .handleRaw("replaceWithPlaylist", () =>
        withFailureResponse(
          Effect.gen(function* replaceQueueFromPlaylist() {
            const input =
              yield* HttpServerRequest.schemaBodyJson(QueuePlaylistPayload);

            const caller = yield* SetCaller;

            const creatorId = yield* editablePlaylistOwner(
              input.playlistId,
              caller.person.id
            );

            const queue = yield* Queue;

            return {
              queue: yield* queue.replaceWithPlaylist(
                input.playlistId,
                creatorId,
                input.order,
                yield* turnOf(input.play)
              ),
            };
          }).pipe(
            Effect.tap(() => announceForCaller("listen-history", seesPerson))
          )
        )
      )
      .handle("replaceWithCollection", ({ payload }) =>
        withFailureResponse(
          Effect.gen(function* replaceQueueFromCollection() {
            const queue = yield* Queue;

            return {
              queue: yield* queue.replaceWithCollection(
                payload.collectionId,
                payload.order,
                yield* turnOf(payload.play)
              ),
            };
          }).pipe(
            Effect.tap(() => announceForCaller("listen-history", seesPerson))
          )
        )
      )
      .handle("replaceWithSets", ({ payload }) =>
        withFailureResponse(
          Effect.gen(function* replaceQueueFromSets() {
            const queue = yield* Queue;

            return {
              queue: yield* queue.replaceWithSets(
                payload.setIds,
                payload.order,
                yield* turnOf(payload.play)
              ),
            };
          }).pipe(
            Effect.tap(() => announceForCaller("listen-history", seesPerson))
          )
        )
      )
      .handleRaw("replaceWithHeavyRotation", () =>
        withFailureResponse(
          Effect.gen(function* replaceQueueFromHeavyRotation() {
            const input = yield* HttpServerRequest.schemaBodyJson(
              QueueHeavyRotationPayload
            );

            const queue = yield* Queue;

            return {
              queue: yield* queue.replaceWithHeavyRotation(
                input.range,
                input.order,
                yield* turnOf(input.play)
              ),
            };
          }).pipe(
            Effect.tap(() => announceForCaller("listen-history", seesPerson))
          )
        )
      )
      .handleRaw("complete", () =>
        withFailureResponse(
          Effect.gen(function* completeQueueEntry() {
            const input =
              yield* HttpServerRequest.schemaBodyJson(QueueSetPayload);

            const queue = yield* Queue;

            return { queue: yield* queue.complete(input.setId) };
          }).pipe(
            Effect.tap(() => announceForCaller("listen-history", seesPerson))
          )
        )
      )
  );
