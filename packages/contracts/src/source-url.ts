import { Data } from "effect";

import type { SavedSet } from "./index.js";

/**
 * The one message a caller shows when a value is not a supported Source Link. It names
 * both supported sources, so a client never has to guess what to offer instead.
 */
export const SOURCE_URL_MESSAGE =
  "Use a direct YouTube video, SoundCloud track, or Apple Music album URL.";

/**
 * A value that is not a supported Source Link. It is still an Error, so a client
 * without the server's Effect error types can tell a rejection from a bug.
 */
export class UnsupportedSourceUrlError extends Data.TaggedError(
  "UnsupportedSourceUrlError"
)<{ readonly message: string }> {
  readonly statusCode = 400;

  constructor() {
    super({ message: SOURCE_URL_MESSAGE });
  }
}

const invalid = () => new UnsupportedSourceUrlError();

const videoIdFrom = (url: URL): string | null => {
  if (url.hostname === "youtu.be") {
    const id = url.pathname.slice(1);

    return id === "" ? null : id;
  }

  if (url.pathname === "/watch") {
    return url.searchParams.get("v");
  }

  return (
    /^\/(?:shorts|live|embed)\/(?<id>[\w-]{11})\/?$/u.exec(url.pathname)?.groups
      ?.id ?? null
  );
};

/** The canonical Source Link for a YouTube video. */
export const youTubeWatchUrl = (id: string) =>
  `https://www.youtube.com/watch?v=${id}`;

/** The canonical Source Link for an Apple Music album, in no storefront. */
export const appleMusicAlbumUrl = (id: string) =>
  `https://music.apple.com/album/${id}`;

/**
 * The album identifier in an Apple Music album link, with or without a storefront and a slug.
 * A song link inside an album (`?i=`) names the album too: the album is what Orbis saves.
 */
const appleMusicAlbumId = (url: URL): string | null =>
  /^\/(?:[a-z]{2}\/)?album\/(?:[^/]+\/)?(?<id>\d{1,20})\/?$/u.exec(url.pathname)
    ?.groups?.id ?? null;

/**
 * The video identifier in any YouTube URL form, or null. YouTube reading shares this rule so
 * the reader and the validator cannot disagree about what names a video.
 */
export const youTubeVideoId = (value: string): string | null => {
  let url: URL;

  try {
    url = new URL(value);
  } catch {
    return null;
  }

  const id = videoIdFrom(url);

  return id !== null && /^[\w-]{11}$/u.test(id) ? id : null;
};

const YOUTUBE_HOSTS = new Set([
  "youtube.com",
  "www.youtube.com",
  "m.youtube.com",
  "music.youtube.com",
  "youtu.be",
]);

/**
 * The playlist identifier in a YouTube or YouTube Music link, or null. A `/playlist` page and a
 * `/watch` link played from a playlist both name one in `list`, so either form can be imported.
 */
export const youTubePlaylistId = (value: string): string | null => {
  let url: URL;

  try {
    url = new URL(value);
  } catch {
    return null;
  }

  const id = url.searchParams.get("list");

  if (
    !["http:", "https:"].includes(url.protocol) ||
    !YOUTUBE_HOSTS.has(url.hostname)
  ) {
    return null;
  }

  return id !== null && /^[\w-]{2,64}$/u.test(id) ? id : null;
};

/**
 * The canonical Source Link and source for any supported YouTube, SoundCloud, or Apple Music
 * URL form.
 * Every client shares this rule, so a saved link is the same Set whichever client sent it.
 */
export const normalizeSourceUrl = (
  value: string
): Pick<SavedSet, "url" | "source"> => {
  let url: URL;

  try {
    url = new URL(value);
  } catch {
    throw invalid();
  }

  if (
    !["http:", "https:"].includes(url.protocol) ||
    url.username !== "" ||
    url.password !== "" ||
    url.port !== ""
  ) {
    throw invalid();
  }

  const host = url.hostname;

  if (YOUTUBE_HOSTS.has(host)) {
    const id = youTubeVideoId(value);

    if (id === null) {
      throw invalid();
    }

    return { source: "youtube", url: youTubeWatchUrl(id) };
  }

  if (
    ["soundcloud.com", "www.soundcloud.com", "m.soundcloud.com"].includes(host)
  ) {
    const match = /^\/(?<artist>[\w-]+)\/(?<track>[\w-]+)\/?$/u.exec(
      url.pathname
    )?.groups;

    if (
      match?.artist === undefined ||
      match.track === undefined ||
      ["sets", "tracks", "albums", "likes", "reposts"].includes(match.track)
    ) {
      throw invalid();
    }

    return {
      source: "soundcloud",
      url: `https://soundcloud.com/${match.artist}/${match.track}`,
    };
  }

  if (host === "music.apple.com") {
    const id = appleMusicAlbumId(url);

    if (id === null) {
      throw invalid();
    }

    return {
      source: "apple-music",
      url: appleMusicAlbumUrl(id),
    };
  }

  throw invalid();
};
