import type { createApp } from "./app.js";
import { varyOn } from "./conditional-read.js";

interface FixtureServerOptions {
  readonly allowedOrigin?: string;
  readonly app: ReturnType<typeof createApp>;
  readonly port?: number;
  readonly token: string;
}

interface FixtureServer {
  readonly adminToken: string;
  readonly stop: () => Promise<void>;
  readonly url: URL;
}

const corsHeaders = (origin: string) => ({
  "access-control-allow-headers": "authorization,content-type,if-none-match",
  "access-control-allow-methods": "GET,HEAD,POST,PUT,PATCH,DELETE,OPTIONS",
  "access-control-allow-origin": origin,
});

const addCorsHeaders = (headers: Headers, origin: string) => {
  for (const [name, value] of Object.entries(corsHeaders(origin))) {
    headers.set(name, value);
  }

  varyOn(headers, "origin");
};

export const startFixtureServer = (
  options: FixtureServerOptions
): FixtureServer => {
  const adminToken = options.token;

  const server = Bun.serve({
    fetch: async (request, listener) => {
      const origin = request.headers.get("origin");

      if (
        origin !== null &&
        origin !== "" &&
        origin !== options.allowedOrigin
      ) {
        return Response.json(
          { message: "This browser Origin is not allowed." },
          { status: 403 }
        );
      }

      if (request.method === "OPTIONS" && origin === options.allowedOrigin) {
        const headers = new Headers();

        addCorsHeaders(headers, origin);

        return new Response(null, { headers, status: 204 });
      }

      const response = await options.app.handler(
        request,
        "device",
        listener.requestIP(request)?.address
      );

      if (origin === options.allowedOrigin) {
        addCorsHeaders(response.headers, origin);
      }

      return response;
    },
    hostname: "127.0.0.1",
    idleTimeout: 60,
    maxRequestBodySize: 65_536,
    port: options.port ?? 0,
  });

  let stopping: Promise<void> | undefined;

  return {
    adminToken,
    stop: async () => {
      stopping ??= (async () => {
        await Promise.all([server.stop(), options.app.dispose()]);
      })();
      await stopping;
    },
    url: server.url,
  };
};
