import { SetCaller } from "@orbis/contracts/http-api";
import { Effect } from "effect";
import { HttpServerResponse } from "effect/http";

import { AdminError } from "../admin.js";
import { LibraryError } from "../errors.js";
import { HOST_PERSON_ID } from "../identity.js";

export const ownDevices = (personId: string) => (viewerId: string) =>
  Effect.succeed(viewerId === personId);

/** Fails with 403 unless a key of the Host Person made the request. */
export const requireHost = Effect.gen(function* verifyHost() {
  const caller = yield* SetCaller;

  if (caller.keyId === null || caller.person.id !== HOST_PERSON_ID) {
    return yield* new LibraryError({
      message: "Only the Host can do this.",
      statusCode: 403,
    });
  }
});

export const TOO_MANY_ATTEMPTS = "Too many invalid keys.";

export const tooManyAttemptsFailure = () =>
  new LibraryError({ message: TOO_MANY_ATTEMPTS, statusCode: 429 });

/**
 * A failed library call is the one server-side failure the response status does not
 * explain on its own, so it is logged with the status the client receives. A rejected
 * request body is not logged: its 400 already appears on the request event.
 */
export const logLibraryFailure = <E>(error: E) => {
  if (!(error instanceof LibraryError)) {
    return Effect.void;
  }

  const logFailure =
    error.statusCode >= 500 ? Effect.logError : Effect.logWarning;

  return logFailure("library request failed").pipe(
    Effect.annotateLogs({ errorTag: error._tag, status: error.statusCode })
  );
};

export const failureResponse = <E>(error: E) => {
  if (error instanceof LibraryError) {
    return HttpServerResponse.jsonUnsafe(
      { message: error.message },
      { status: error.statusCode }
    );
  }

  return HttpServerResponse.jsonUnsafe(
    { message: "Check your request fields and send valid JSON." },
    { status: 400 }
  );
};

export const fromAdminError = (cause: unknown) =>
  new LibraryError({
    message:
      cause instanceof AdminError
        ? cause.message
        : "The trust store is unavailable.",
    statusCode: cause instanceof AdminError ? cause.statusCode : 500,
  });

export const missingPlaylist = () =>
  new LibraryError({ message: "Playlist not found.", statusCode: 404 });

export const withFailureResponse = <A, E, R>(effect: Effect.Effect<A, E, R>) =>
  Effect.match(effect.pipe(Effect.tapError(logLibraryFailure)), {
    onFailure: failureResponse,
    onSuccess: (body) => body,
  });
