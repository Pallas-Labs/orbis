import { randomBytes } from "node:crypto";
import { mkdir, rm, writeFile } from "node:fs/promises";
import path from "node:path";

import { Schedule } from "effect";

import { createApp } from "../apps/server/src/app.js";
import { appleMusicReplay } from "../apps/server/src/apple-music-recordings.js";
import { startFixtureServer } from "../apps/server/src/fixture-server.js";
import { hashToken } from "../apps/server/src/identity.js";
import { Metadata } from "../apps/server/src/metadata.js";

const required = (name: string): string => {
  const value = process.env[name];

  if (value === undefined || value === "") {
    throw new Error(`${name} is required.`);
  }

  return value;
};

const dataDirectory = required("ORBIS_FIXTURE_DATA_DIR");

const token =
  process.env.ORBIS_FIXTURE_TOKEN ?? randomBytes(32).toString("base64url");

const settingsToken =
  process.env.ORBIS_FIXTURE_SETTINGS_TOKEN ??
  randomBytes(32).toString("base64url");

const devicesPath = path.join(dataDirectory, "devices.json");
const databasePath = path.join(dataDirectory, "library.sqlite");

await mkdir(dataDirectory, { recursive: true });

if ((await Bun.file(devicesPath).exists()) === true) {
  throw new Error("ORBIS_FIXTURE_DATA_DIR must not contain devices.json.");
}

const addedAt = new Date().toISOString();

await writeFile(
  devicesPath,
  JSON.stringify({
    keys: [
      {
        addedAt,
        id: "fixture-key",
        label: "Fixture",
        lastUsedAt: null,
        personId: "host",
        scope: "daily",
        tokenHash: hashToken(token),
      },
      {
        addedAt,
        id: "fixture-settings-key",
        label: "Fixture settings",
        lastUsedAt: null,
        personId: "fixture-settings",
        scope: "daily",
        tokenHash: hashToken(settingsToken),
      },
    ],
    people: [
      { autoDownload: false, id: "host", removed: false, username: "host" },
      {
        autoDownload: false,
        id: "fixture-settings",
        removed: false,
        username: "lane-settings",
      },
    ],
    version: 2,
  })
);

const audioFile = process.env.ORBIS_FIXTURE_AUDIO_FILE;
const fixtureAudioFile = audioFile !== undefined && audioFile !== "";

const cobaltUrl = fixtureAudioFile
  ? "http://cobalt.fixture.test/"
  : process.env.ORBIS_COBALT_URL;

const fixtureAudio = fixtureAudioFile ? Bun.file(audioFile) : undefined;

/**
 * The Data API as the lane sees it: one public playlist, answered from memory the way Google
 * would, so an import journey needs no network and no key. It has 60 entries, more than one
 * page, so the import shows progress between pages. Every other read is refused, which leaves a
 * single save without provider metadata, as it was before this fake.
 */
const LANE_PAGE = 50;

/**
 * A journey that must act while an import runs holds the playlist's second page. A read of that
 * page waits until the journey lets go, or until the service gives up on it and asks again, so
 * the import stays part-way for as long as the journey needs and no longer. Without a hold it
 * runs straight through. `heldReads` counts the reads that waited.
 */
const LANE_HOLD = "/lane/playlist-hold";

interface PageHold {
  held: boolean;
  heldReads: number;
  release: PromiseWithResolvers<boolean>;
}

const pageHold: PageHold = {
  held: false,
  heldReads: 0,
  release: Promise.withResolvers<boolean>(),
};

/** Ends when the hold is let go, or when the service abandons the read. */
const heldPage = async (signal: AbortSignal) => {
  pageHold.heldReads += 1;
  const abandoned = Promise.withResolvers<boolean>();
  signal.addEventListener("abort", () => {
    abandoned.resolve(true);
  });
  await Promise.race([pageHold.release.promise, abandoned.promise]);
  signal.throwIfAborted();
};

const LANE_PLAYLIST = {
  entries: [
    ["laneMix0001", "Sunrise on the Pier", "Avery Coast"],
    ["laneMix0002", "Low Tide Dub", "Harbour Unit"],
    ["laneMixGone", "", ""],
    ["laneMix0003", "Night Ferry", "Avery Coast"],
    ["laneMix0004", "Salt and Static", "Mira Holt"],
    ["laneMix0005", "Last Light Session", "Harbour Unit"],
    ...Array.from({ length: 54 }, (_, index) => {
      const n = String(index + 6).padStart(4, "0");

      return [`laneMix${n}`, `Lane Track ${n}`, "Lane Artist"] as const;
    }),
  ],
  id: "PLorbisLaneMix",
  title: "Lane Mix",
} as const;

/**
 * Videos the Data API knows that no lane playlist holds, so a journey can save a Set with a
 * creator without colliding with an import. The Set page journey (PAL-2060) saves the first two,
 * by one creator, and the third, whose creator has one Set. The first has landscape artwork, as
 * most Sets do, and the third portrait artwork (PAL-2293); the fixture serves both. The Find
 * Tracklist journey (PAL-3282) saves the fourth, and the journey for a Tracklist found after none
 * (PAL-3292) the fifth. The Playlist screens' journey (PAL-4367) saves the next five, whose strong
 * colours, and one square picture, show what the pages do with them. The journey from Set to Set
 * (PAL-4391) saves the last three, by one creator.
 */
const LANE_VIDEOS = [
  ["laneSetPg01", "Sunrise Session", "Kai Moreno", "landscape.png"],
  ["laneSetPg02", "Night Drive", "Kai Moreno"],
  ["laneSetPg03", "Solo Hour", "Lone Creator", "portrait.png"],
  ["laneSetPg04", "Found Hour", "Quiet Creator"],
  ["laneSetPg05", "Late Find", "Second Look"],
  ["laneColor01", "Red Room", "Kai Moreno", "red.png"],
  ["laneColor02", "Yellow Hour", "Second Look", "yellow.png"],
  ["laneColor03", "Green House", "Lone Creator", "green.png"],
  ["laneColor04", "Blue Square", "Quiet Creator", "square.png"],
  ["laneColor05", "White Morning", "Kai Moreno", "white.png"],
  ["laneSetPg06", "First Crossing", "Rosa Quill", "landscape.png"],
  ["laneSetPg07", "Second Crossing", "Rosa Quill"],
  ["laneSetPg08", "Third Crossing", "Rosa Quill"],
] as const;

const LANE_ART = "/lane-art/";

/** The fixture's own address, known once it listens; it serves the lane's artwork. */
interface LaneArt {
  base?: URL;
}

const laneArt: LaneArt = {};

const laneArtwork = (name: string | undefined) => {
  if (name === undefined || laneArt.base === undefined) {
    return {};
  }

  const image = { url: new URL(LANE_ART + name, laneArt.base).toString() };

  return { high: image, maxres: image };
};

interface DataApiAnswer {
  readonly items: readonly unknown[];
  readonly nextPageToken?: string | undefined;
}

const answer = (body: DataApiAnswer) => Response.json(body);

const laneYouTube = async (url: string, signal: AbortSignal) => {
  const parsed = new URL(url);
  const resource = parsed.pathname.split("/").at(-1);

  if (resource === "playlists") {
    return answer({
      items:
        parsed.searchParams.get("id") === LANE_PLAYLIST.id
          ? [
              {
                contentDetails: { itemCount: LANE_PLAYLIST.entries.length },
                snippet: { title: LANE_PLAYLIST.title },
              },
            ]
          : [],
    });
  }

  if (resource === "playlistItems") {
    const start = Number(parsed.searchParams.get("pageToken") ?? "0");

    if (start > 0 && pageHold.held) {
      await heldPage(signal);
    }

    const next = start + LANE_PAGE;

    return answer({
      items: LANE_PLAYLIST.entries
        .slice(start, next)
        .map(([videoId]) => ({ contentDetails: { videoId } })),
      nextPageToken:
        next < LANE_PLAYLIST.entries.length ? String(next) : undefined,
    });
  }

  if (resource === "videos") {
    const ids = new Set(parsed.searchParams.get("id")?.split(","));

    return answer({
      items: [...LANE_PLAYLIST.entries, ...LANE_VIDEOS].flatMap(
        ([id, title, channelTitle, artwork]) =>
          ids.has(id) && title !== ""
            ? [
                {
                  contentDetails: { duration: "PT58M12S" },
                  id,
                  snippet: {
                    channelTitle,
                    publishedAt: "2026-06-01T00:00:00Z",
                    thumbnails: laneArtwork(artwork),
                    title,
                  },
                },
              ]
            : []
      ),
    });
  }

  return new Response("not found", { status: 404 });
};

const appleMusic = await appleMusicReplay();

// The tvOS lane shortens an Approval Request's life, so its journey sees the TV replace a code.
const approvalLifetime = process.env.ORBIS_FIXTURE_APPROVAL_LIFETIME_MS;

const app = createApp({
  approvalLifetimeMs:
    approvalLifetime === undefined || approvalLifetime === ""
      ? undefined
      : Number(approvalLifetime),
  audio: {
    audioDir: path.join(dataDirectory, "audio"),
    cobaltApiKey: process.env.ORBIS_COBALT_API_KEY,
    cobaltUrl,
    fetch: fixtureAudioFile
      ? async (url) =>
          url.startsWith(cobaltUrl ?? "")
            ? Response.json({
                status: "tunnel",
                url: "http://cdn.fixture.test/ready-set.m4a",
              })
            : new Response(await fixtureAudio.arrayBuffer(), {
                headers: { "content-type": "audio/mp4" },
              })
      : undefined,
    startWorker: true,
    ytdlpBin: process.env.ORBIS_YTDLP_BIN,
    ytdlpCookies: process.env.ORBIS_YTDLP_COOKIES,
  },
  databasePath,
  devicesPath,
  logging: { silent: true },
  metadata: Metadata.layer({
    appleMusic: appleMusic.credentials,
    fetch: async (url, signal) =>
      appleMusic.isAppleMusic(url)
        ? appleMusic.answer(url)
        : await laneYouTube(url, signal),
    youTubeApiKey: "lane",
  }),
  playbackDiagnostics: {
    accessClientId:
      process.env.ORBIS_FIXTURE_SIGNOZ_OTLP_ACCESS_CLIENT_ID ?? "",
    accessClientSecret:
      process.env.ORBIS_FIXTURE_SIGNOZ_OTLP_ACCESS_CLIENT_SECRET ?? "",
    environment: "development",
    url:
      process.env.ORBIS_FIXTURE_SIGNOZ_OTLP_URL ??
      "https://otlp.parthm.me/v1/logs",
  },
  // The service gives up on a held read after five seconds; the import asks again until the
  // journey lets the page go.
  playlistImports: { retry: Schedule.spaced("200 millis") },
});

/** POST holds the second page, DELETE lets it go; both answer the hold as it now stands. */
const holdLanePage = (request: Request) => {
  if (request.headers.get("authorization") !== `Bearer ${token}`) {
    return new Response("unauthorized", { status: 401 });
  }

  if (request.method === "POST") {
    pageHold.held = true;
    pageHold.heldReads = 0;
    pageHold.release = Promise.withResolvers<boolean>();
  } else if (request.method === "DELETE") {
    pageHold.held = false;
    pageHold.release.resolve(true);
  } else if (request.method !== "GET") {
    return new Response("method not allowed", { status: 405 });
  }

  return Response.json({ held: pageHold.held, heldReads: pageHold.heldReads });
};

const artworkDirectory = path.join(import.meta.dir, "fixtures", "artwork");

const fixture = startFixtureServer({
  allowedOrigin: process.env.ORBIS_FIXTURE_ORIGIN,
  app: {
    ...app,
    handler: async (request, ...rest) => {
      const { pathname } = new URL(request.url);

      if (pathname === LANE_HOLD) {
        return holdLanePage(request);
      }

      if (pathname.startsWith(LANE_ART)) {
        const file = Bun.file(
          path.join(artworkDirectory, path.basename(pathname))
        );

        return (await file.exists()) === true
          ? new Response(file)
          : new Response("not found", { status: 404 });
      }

      return await app.handler(request, ...rest);
    },
  },
  port: Number(process.env.ORBIS_FIXTURE_PORT ?? 0),
  token,
});

laneArt.base = fixture.url;

process.stdout.write(
  `${JSON.stringify({
    address: fixture.url.toString().replace(/\/$/u, ""),
    settingsToken,
    token,
  })}\n`
);

const close = async () => {
  await fixture.stop();

  if (process.env.ORBIS_FIXTURE_REMOVE_DATA === "true") {
    await rm(dataDirectory, { force: true, recursive: true });
  }

  process.exit(0);
};

process.once("SIGINT", () => {
  void close();
});

process.once("SIGTERM", () => {
  void close();
});
