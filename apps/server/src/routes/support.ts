import { Effect } from "effect";

import { AdminError } from "../admin.js";
import { LibraryError } from "../errors.js";

export const ownDevices = (personId: string) => (viewerId: string) =>
  Effect.succeed(viewerId === personId);

export const TOO_MANY_ATTEMPTS = "Too many invalid keys.";
export const tooManyAttemptsFailure = () =>
  new LibraryError({ message: TOO_MANY_ATTEMPTS, statusCode: 429 });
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
