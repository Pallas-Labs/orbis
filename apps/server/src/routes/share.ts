import type { SharedSet } from "@orbis/contracts";
import { OrbisApi } from "@orbis/contracts/http-api";
import { Effect } from "effect";
import type { HttpServerRequest } from "effect/http";
import { HttpServerResponse } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { Database } from "../db/service.js";
import { LibraryError } from "../errors.js";
import { annotateWideEvent } from "../logging.js";
import { loadArtwork } from "../share-image/artwork.js";
import { renderShareImage } from "../share-image/render.js";
import { renderSharePage, sharePagePolicy } from "../share-page.js";
import { sharedSet } from "../share.js";
import type { RouteDeps } from "./deps.js";
import { withFailureResponse } from "./support.js";

export const shareGroup = ({ db, options }: RouteDeps) => {
  const readShared = (id: string) =>
    sharedSet(id).pipe(Effect.provideService(Database, db));

  /**
   * The Orbis Link and the absolute address of the image's current version, as a client
   * outside the Group sees them.
   */
  const shareLinks = (
    request: HttpServerRequest.HttpServerRequest,
    id: string,
    version: string
  ) => {
    const { origin } = new URL(request.originalUrl);
    const path = encodeURIComponent(id);

    return {
      image: `${origin}${options.publicApiPath ?? ""}/share/sets/${path}/image.png?v=${version}`,
      orbisLink: `${origin}/s/${path}`,
    };
  };

  const shareCache = { "cache-control": "public, max-age=3600" };

  /**
   * Recent preview images by `id:version`. A request that arrives during or after a draw
   * gets that draw's bytes, so one version draws once however many requests miss the
   * Worker's cache at the same time or in other data centers.
   */
  const shareImages = new Map<
    string,
    Promise<{ readonly artwork: boolean; readonly png: Uint8Array }>
  >();

  const drawShareImage = (
    key: string,
    artwork: readonly (string | null)[],
    set: SharedSet
  ) => {
    const known = shareImages.get(key);

    if (known) {
      return { drawn: known, image: "reused" as const };
    }

    const drawn = (async () => {
      const picture = await loadArtwork(artwork, options.shareArtworkTimeoutMs);

      const png = await renderShareImage({
        artwork: picture,
        creator: set.creator,
        source: set.source,
        title: set.title,
      });

      return { artwork: picture !== null, png };
    })();

    shareImages.set(key, drawn);
    // A draw that failed, or that lacks Artwork the Set has, may come from a passing
    // fault, so a request after it settles draws again.
    void (async () => {
      try {
        const preview = await drawn;

        if (preview.artwork || artwork.every((url) => url === null)) {
          return;
        }
      } catch {
        // The request that waits on the draw answers the failure.
      }

      if (shareImages.get(key) === drawn) {
        shareImages.delete(key);
      }
    })();

    for (const oldest of shareImages.keys()) {
      if (shareImages.size <= 16) {
        break;
      }

      shareImages.delete(oldest);
    }

    return { drawn, image: "rendered" as const };
  };

  return HttpApiBuilder.group(OrbisApi, "share", (handlers) =>
    handlers
      .handleRaw("set", ({ params }) =>
        withFailureResponse(
          Effect.map(readShared(params.id), ({ set }) =>
            HttpServerResponse.jsonUnsafe(set)
          )
        )
      )
      .handleRaw("page", ({ params, request }) =>
        withFailureResponse(
          Effect.gen(function* sharePage() {
            const { set, version } = yield* readShared(params.id);

            const policy = yield* Effect.tryPromise({
              catch: () =>
                new LibraryError({
                  message: "Could not build the share page.",
                  statusCode: 500,
                }),
              try: sharePagePolicy,
            });

            return HttpServerResponse.text(
              renderSharePage(set, shareLinks(request, set.id, version)),
              {
                contentType: "text/html; charset=utf-8",
                headers: {
                  ...shareCache,
                  "content-security-policy": policy,
                },
              }
            );
          })
        )
      )
      .handleRaw("image", ({ params, request }) =>
        withFailureResponse(
          Effect.gen(function* shareImage() {
            const { artwork, set, version } = yield* readShared(params.id);
            const asked = new URL(request.originalUrl).searchParams.get("v");

            if (asked !== version) {
              yield* annotateWideEvent({ share: { image: "redirected" } });

              return HttpServerResponse.redirect(
                shareLinks(request, set.id, version).image,
                { headers: { "cache-control": "no-store" } }
              );
            }

            const { drawn, image } = drawShareImage(
              `${set.id}:${version}`,
              artwork,
              set
            );

            const preview = yield* Effect.tryPromise({
              catch: () =>
                new LibraryError({
                  message: "Could not draw the preview image.",
                  statusCode: 500,
                }),
              try: async () => await drawn,
            });

            yield* annotateWideEvent({
              share: { artwork: preview.artwork, image },
            });

            // An image drawn without its Artwork may come from a provider's passing
            // failure, so caches keep it only as long as a share page.
            const kept =
              preview.artwork || artwork.every((url) => url === null)
                ? { "cache-control": "public, max-age=31536000, immutable" }
                : shareCache;

            return HttpServerResponse.uint8Array(preview.png, {
              contentType: "image/png",
              headers: kept,
            });
          })
        )
      )
  );
};
