import {
  decodePlaybackDiagnosticsBatch,
  OrbisApi,
  SetCaller,
} from "@orbis/contracts/http-api";
import { Effect } from "effect";
import { HttpServerRequest, HttpServerResponse } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { LibraryError } from "../errors.js";
import { annotateWideEvent } from "../logging.js";
import {
  readBoundedBody,
  PlaybackBodyLimitError,
} from "../playback-diagnostics.js";
import type { RouteDeps } from "./deps.js";
import { withFailureResponse } from "./support.js";

export const diagnosticsGroup = ({ relayPlayback }: RouteDeps) =>
  HttpApiBuilder.group(OrbisApi, "diagnostics", (handlers) =>
    handlers.handleRaw("playback", ({ request }) =>
      withFailureResponse(
        Effect.gen(function* playbackDiagnostics() {
          const caller = yield* SetCaller;

          if (caller.keyId === null) {
            return HttpServerResponse.jsonUnsafe(
              { message: "A device key is required." },
              { status: 403 }
            );
          }

          const web = yield* HttpServerRequest.toWeb(request);

          const body = yield* Effect.tryPromise({
            catch: (error) =>
              new LibraryError({
                message:
                  error instanceof PlaybackBodyLimitError
                    ? "Playback batch exceeds 64 KiB."
                    : "Invalid playback batch.",
                statusCode: error instanceof PlaybackBodyLimitError ? 413 : 400,
              }),
            try: async (signal) =>
              await readBoundedBody(web.body, 65_536, signal),
          });

          const batch = yield* Effect.try({
            catch: () =>
              new LibraryError({
                message: "Check your request fields and send valid JSON.",
                statusCode: 400,
              }),
            try: () => decodePlaybackDiagnosticsBatch(JSON.parse(body)),
          });

          const { failure, response } = yield* Effect.tryPromise({
            catch: () =>
              new LibraryError({
                message: "Playback diagnostics are unavailable.",
                statusCode: 503,
              }),
            try: async (signal) => await relayPlayback(batch, signal),
          });

          if (failure !== undefined) {
            yield* annotateWideEvent({ playback: failure });
          }

          return HttpServerResponse.fromWeb(response);
        })
      )
    )
  );
