import {
  OrbisApi,
  PresenceActionPayload,
  SetCaller,
} from "@orbis/contracts/http-api";
import { Effect } from "effect";
import { HttpServerRequest, HttpServerResponse } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { LibraryError } from "../errors.js";
import { Library } from "../library.js";
import type { RouteDeps } from "./deps.js";
import { withFailureResponse } from "./support.js";

export const presenceGroup = ({ presence }: RouteDeps) =>
  HttpApiBuilder.group(OrbisApi, "presence", (handlers) =>
    handlers.handleRaw("act", () =>
      withFailureResponse(
        Effect.gen(function* actOnPresence() {
          const caller = yield* SetCaller;
          const { keyId } = caller;

          if (keyId === null) {
            return yield* new LibraryError({
              message: "Sign in with a device key.",
              statusCode: 403,
            });
          }

          const input = yield* HttpServerRequest.schemaBodyJson(
            PresenceActionPayload
          );

          if (input.kind === "play") {
            const personal = yield* Library;
            const [set] = yield* personal.byIds([input.setId]);

            if (!set) {
              return yield* new LibraryError({
                message: "Set not found.",
                statusCode: 404,
              });
            }
          }

          return yield* presence
            .act({ keyId, personId: caller.person.id }, input)
            .pipe(
              Effect.catchTag("PresenceConflict", (refusal) =>
                Effect.succeed(
                  HttpServerResponse.jsonUnsafe(
                    { message: refusal.message, reason: refusal.reason },
                    { status: 409 }
                  )
                )
              )
            );
        })
      )
    )
  );
