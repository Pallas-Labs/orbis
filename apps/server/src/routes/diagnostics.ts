import {
  APP_METRICS_MAX_BYTES,
  decodeAppMetricsBatch,
  decodePlaybackDiagnosticsBatch,
  OrbisApi,
  SetCaller,
} from "@orbis/contracts/http-api";
import { Effect } from "effect";
import { HttpServerRequest, HttpServerResponse } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { LibraryError } from "../errors.js";
import { annotateWideEvent } from "../logging.js";
import type { LoggedRecord } from "../logging.js";
import {
  readBoundedBody,
  PlaybackBodyLimitError,
} from "../playback-diagnostics.js";
import type { PlaybackRelayResult } from "../playback-diagnostics.js";
import type { RouteDeps } from "./deps.js";
import { withFailureResponse } from "./support.js";

/** Reads a bounded, strictly decoded body from a signed-in device and hands it to its relay. */
const relayUpload = <Batch>(
  request: HttpServerRequest.HttpServerRequest,
  upload: {
    readonly name: string;
    readonly maxBytes: number;
    readonly decode: (json: string) => Batch;
    readonly relay: (
      batch: Batch,
      signal: AbortSignal
    ) => Promise<PlaybackRelayResult>;
    readonly logged: (
      failure: NonNullable<PlaybackRelayResult["failure"]>
    ) => LoggedRecord;
  }
) =>
  withFailureResponse(
    Effect.gen(function* relayDiagnostics() {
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
                ? `${upload.name} batch exceeds ${upload.maxBytes / 1024} KiB.`
                : `Invalid ${upload.name.toLowerCase()} batch.`,
            statusCode: error instanceof PlaybackBodyLimitError ? 413 : 400,
          }),
        try: async (signal) =>
          await readBoundedBody(web.body, upload.maxBytes, signal),
      });

      const batch = yield* Effect.try({
        catch: () =>
          new LibraryError({
            message: "Check your request fields and send valid JSON.",
            statusCode: 400,
          }),
        try: () => upload.decode(body),
      });

      const { failure, response } = yield* Effect.tryPromise({
        catch: () =>
          new LibraryError({
            message: `${upload.name} diagnostics are unavailable.`,
            statusCode: 503,
          }),
        try: async (signal) => await upload.relay(batch, signal),
      });

      if (failure !== undefined) {
        yield* annotateWideEvent(upload.logged(failure));
      }

      return HttpServerResponse.fromWeb(response);
    })
  );

export const diagnosticsGroup = ({ relayMetrics, relayPlayback }: RouteDeps) =>
  HttpApiBuilder.group(OrbisApi, "diagnostics", (handlers) =>
    handlers
      .handleRaw("playback", ({ request }) =>
        relayUpload(request, {
          decode: (json) => decodePlaybackDiagnosticsBatch(JSON.parse(json)),
          logged: (playback) => ({ playback }),
          maxBytes: 65_536,
          name: "Playback",
          relay: relayPlayback,
        })
      )
      .handleRaw("metrics", ({ request }) =>
        relayUpload(request, {
          decode: (json) => decodeAppMetricsBatch(JSON.parse(json)),
          logged: (metrics) => ({ metrics }),
          maxBytes: APP_METRICS_MAX_BYTES,
          name: "Metrics",
          relay: relayMetrics,
        })
      )
  );
