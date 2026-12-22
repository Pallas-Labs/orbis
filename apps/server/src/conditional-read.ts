/**
 * The five JSON GET routes the Apple app reads at launch and when it returns
 * to the foreground. Their bodies are a Person's Library, Playlists, Queue,
 * Collections, and Heavy Rotation.
 */
const LIBRARY_READ_PATHS: ReadonlySet<string> = new Set([
  "/collections",
  "/heavy-rotation",
  "/playlists",
  "/queue",
  "/sets",
]);

/**
 * The router matches a path with repeated or trailing slashes, other casing,
 * or percent-encoding, so lookups use the same spelling the router does.
 */
export const routePath = (url: string): string => {
  const raw = new URL(url).pathname;
  let decoded: string;

  try {
    decoded = decodeURIComponent(raw);
  } catch {
    decoded = raw;
  }

  return decoded
    .toLowerCase()
    .replaceAll(/\/+/gu, "/")
    .replace(/(?<=.)\/$/u, "");
};

const digestHex = (buffer: ArrayBuffer): string =>
  Array.from(new Uint8Array(buffer), (byte) =>
    byte.toString(16).padStart(2, "0")
  ).join("");

const etagOf = async (body: ArrayBuffer): Promise<string> =>
  `"${digestHex(await crypto.subtle.digest("SHA-256", body))}"`;

/** Weak comparison for If-None-Match: an opaque tag ignores a prepended W/. */
const matchesIfNoneMatch = (header: string | null, etag: string): boolean => {
  if (header === null) {
    return false;
  }

  const wanted = etag.replace(/^W\//u, "");

  return header.split(",").some((candidate) => {
    const value = candidate.trim();

    return value === "*" || value.replace(/^W\//u, "") === wanted;
  });
};

/** Adds `name` to Vary once, keeping any origin a CORS adapter already named. */
export const varyOn = (headers: Headers, name: string): void => {
  const existing = headers.get("vary");

  if (existing === null || existing.trim() === "") {
    headers.set("vary", name);

    return;
  }

  if (
    existing
      .split(",")
      .some((token) => token.trim().toLowerCase() === name.toLowerCase())
  ) {
    return;
  }

  headers.append("vary", name);
};

/**
 * Gives a successful library read a body-derived ETag and private revalidation.
 * A matching If-None-Match answers 304 with no body. Every other response is
 * returned untouched.
 */
export const withConditionalLibraryRead = async (
  request: Request,
  response: Response
): Promise<Response> => {
  if (
    request.method !== "GET" ||
    response.status !== 200 ||
    !LIBRARY_READ_PATHS.has(routePath(request.url))
  ) {
    return response;
  }

  const body = await response.arrayBuffer();
  const etag = await etagOf(body);
  const headers = new Headers(response.headers);

  headers.delete("content-length");
  headers.set("cache-control", "private, no-cache");
  headers.set("etag", etag);
  varyOn(headers, "Authorization");

  if (matchesIfNoneMatch(request.headers.get("if-none-match"), etag)) {
    headers.delete("content-type");

    return new Response(null, { headers, status: 304 });
  }

  return new Response(body, {
    headers,
    status: 200,
    statusText: response.statusText,
  });
};
