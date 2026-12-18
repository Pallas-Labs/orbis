import { OrbisApi } from "@orbis/contracts/http-api";
import { Effect } from "effect";
import { HttpApiBuilder } from "effect/http-api";

import {
  appleMusicSearchAnswer,
  appleMusicSearchRefusal,
} from "../apple-music.js";
import { LibraryError } from "../errors.js";
import { Library } from "../library.js";
import type { RouteDeps } from "./deps.js";
import { withFailureResponse } from "./support.js";

export const appleMusicGroup = ({ metadata }: RouteDeps) =>
  HttpApiBuilder.group(OrbisApi, "appleMusic", (handlers) =>
    handlers.handle("search", ({ query }) =>
      withFailureResponse(
        Effect.gen(function* searchAppleMusic() {
          const words = query.q.trim().replaceAll(/\s+/gu, " ");

          if (words === "") {
            return yield* Effect.fail(
              new LibraryError({
                message: "Type what to find on Apple Music.",
                statusCode: 400,
              })
            );
          }

          const found = yield* metadata
            .searchAppleMusic(words)
            .pipe(
              Effect.catchTag("MetadataError", (error) =>
                Effect.fail(appleMusicSearchRefusal(error))
              )
            );

          const answer = appleMusicSearchAnswer(words, found, {
            creator: query.creator,
            label: query.label,
            series: query.series,
          });

          const personal = yield* Library;

          const saved = yield* personal.savedUrls(
            answer.albums.map((album) => album.url)
          );

          return {
            ...answer,
            albums: answer.albums.map((album) => ({
              ...album,
              inLibrary: saved.has(album.url),
            })),
          };
        })
      )
    )
  );
