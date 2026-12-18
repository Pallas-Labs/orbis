import type { PlaylistImport } from "@orbis/contracts";
import type { ChangeTopic } from "@orbis/contracts/http-api";
import { OrbisApi, SetCaller } from "@orbis/contracts/http-api";
import { Effect, Stream } from "effect";
import { HttpApiBuilder } from "effect/http-api";

import { readTrustRegistry } from "../identity.js";
import { Queue } from "../queue.js";
import type { RouteDeps } from "./deps.js";

/** What a change becomes on one `/events?changes=1` stream; null when it is not for that stream. */
type ChangeFrame =
  | { readonly kind: "changed"; readonly topic: ChangeTopic }
  | { readonly kind: "playlistImport"; readonly playlistImport: PlaylistImport }
  | null;

export const eventsGroup = ({
  changes,
  presence,
  presenceFor,
  trustPath,
}: RouteDeps) =>
  HttpApiBuilder.group(OrbisApi, "events", (handlers) =>
    handlers.handle("subscribe", ({ query }) =>
      Effect.gen(function* subscribeEvents() {
        const queue = yield* Queue;
        const caller = yield* SetCaller;

        const authorized = () => {
          if (caller.keyId === null) {
            return true;
          }

          const { store } = readTrustRegistry(trustPath);

          return (
            store.keys.some(
              (key) =>
                key.id === caller.keyId && key.personId === caller.person.id
            ) &&
            store.people.some(
              (person) => person.id === caller.person.id && !person.removed
            )
          );
        };

        const snapshots = queue.changes.pipe(
          Stream.mapEffect(() => queue.read),
          Stream.map((snapshot) => ({
            kind: "queue" as const,
            queue: snapshot,
          }))
        );

        const presenceFrames = Stream.merge(
          Stream.tick("2 seconds"),
          presence.changes
        ).pipe(
          Stream.mapEffect(() => presenceFor(caller.person.id)),
          Stream.changesWith(
            (left, right) => JSON.stringify(left) === JSON.stringify(right)
          ),
          Stream.map((found) => ({
            kind: "presence" as const,
            presence: found,
          }))
        );

        const heartbeats = Stream.tick("30 seconds").pipe(
          Stream.drop(1),
          Stream.map(() => ({ kind: "heartbeat" as const }))
        );

        // A null entry only makes `authorized` run, so a revoked key closes at once.
        const changeFrames = Stream.fromPubSub(changes).pipe(
          Stream.mapEffect((change): Effect.Effect<ChangeFrame> => {
            if (query.changes !== "1") {
              return Effect.succeed(null);
            }

            if (change.kind === "changed") {
              return Effect.map(change.reaches(caller.person.id), (reached) =>
                reached
                  ? { kind: "changed" as const, topic: change.topic }
                  : null
              );
            }

            return Effect.succeed(
              change.kind === "playlistImport" &&
                change.personId === caller.person.id
                ? {
                    kind: "playlistImport" as const,
                    playlistImport: change.playlistImport,
                  }
                : null
            );
          })
        );

        return Stream.merge(
          Stream.merge(snapshots, presenceFrames),
          Stream.merge(heartbeats, changeFrames)
        ).pipe(
          Stream.takeWhile(authorized),
          Stream.filter((frame) => frame !== null),
          Stream.orDie
        );
      })
    )
  );
