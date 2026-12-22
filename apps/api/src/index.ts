export { Group } from "./group.js";

export interface Environment {
  readonly STREAM_GRANT_SECRET: string;
  readonly AUDIO_NODE_URL: string;
  readonly SIGNOZ_OTLP_URL?: string;
  readonly SIGNOZ_OTLP_ACCESS_CLIENT_ID?: string;
  readonly SIGNOZ_OTLP_ACCESS_CLIENT_SECRET?: string;
  readonly YOUTUBE_API_KEY?: string;
  readonly APPLE_MUSIC_TEAM_ID?: string;
  readonly APPLE_MUSIC_KEY_ID?: string;
  readonly APPLE_MUSIC_PRIVATE_KEY?: string;
  readonly ANTHROPIC_API_KEY?: string;
  /** The model that proposes Automatic Tags; unset leaves them off. */
  readonly ORBIS_TAG_MODEL?: string;
  /** The model that finds title facts; unset leaves title revision off. */
  readonly ORBIS_TITLE_MODEL?: string;
  readonly VERSOS_URL?: string;
  readonly VERSOS_API_KEY?: string;
  readonly IMPORT_NODE_KEY_DIGEST?: string;
  /** The commit `GET /api/health` reports; `unknown` when the deploy names none. */
  readonly ORBIS_COMMIT?: string;
  readonly GROUP: DurableObjectNamespace;
}

const SHARE_IMAGE = /^\/api\/+share\/+sets\/+(?<id>[^/]+)\/+image\.png\/?$/iu;

/**
 * The cache key of a versioned Orbis Link preview image, built from the Set ID and version
 * alone so that other query strings and spellings of the ID share one entry, or null.
 */
const shareImageKey = (request: Request, url: URL): string | null => {
  const version = url.searchParams.get("v");

  if (request.method !== "GET" || version === null || version === "") {
    return null;
  }

  let path: string;

  try {
    path = decodeURIComponent(url.pathname);
  } catch {
    return null;
  }

  const id = SHARE_IMAGE.exec(path)?.groups?.id;

  return id === undefined
    ? null
    : `https://${url.host}/api/share/sets/${encodeURIComponent(id)}/image.png?v=${encodeURIComponent(version)}`;
};

export default {
  async fetch(
    request: Request,
    env: Environment,
    ctx: ExecutionContext
  ): Promise<Response> {
    const url = new URL(request.url);

    if (!url.pathname.startsWith("/api/")) {
      return new Response("Not found", { status: 404 });
    }

    const key = shareImageKey(request, url);

    if (key !== null) {
      const cached = await caches.default.match(key);

      if (cached) {
        return cached;
      }
    }

    url.pathname = url.pathname.slice(4);
    const forwarded = performance.now();

    const response = await env.GROUP.getByName("group").fetch(
      new Request(url, request)
    );

    if (request.method === "GET" && url.pathname === "/health") {
      // The clock moves across I/O, so this is the Group's share of the
      // request, start included; `scripts/group-cold-start.ts` prints it.
      const timed = new Response(response.body, response);
      timed.headers.set(
        "Server-Timing",
        `group;dur=${Math.round(performance.now() - forwarded)}`
      );

      return timed;
    }

    if (
      key !== null &&
      response.status === 200 &&
      response.headers.get("content-type") === "image/png"
    ) {
      ctx.waitUntil(caches.default.put(key, response.clone()));
    }

    return response;
  },
};
