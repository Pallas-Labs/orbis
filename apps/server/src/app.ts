import path from "node:path";

import type { Layer } from "effect";
import { HttpServerResponse } from "effect/http";

import type { AlarmSlot } from "./alarm-scheduler.js";
import { createPortableApp } from "./app-core.js";
import { releaseAudio } from "./audio-release.js";
import { Audio } from "./audio.js";
import type { AudioFile, AudioOptions } from "./audio.js";
import {
  buildInfo,
  commitFromEnvironment,
  unknownCommit,
} from "./build-info.js";
import type { Database, DatabaseStartupError } from "./db/database.js";
import { layer as databaseLayer } from "./db/database.js";
import type { ObservedMove } from "./download-state.js";
import { migrateTrustStore } from "./identity.js";
import type { LoggingOptions } from "./logging.js";
import { MediaStore } from "./media-store.js";
import type { Metadata } from "./metadata.js";
import type { PlaybackDiagnosticsOptions } from "./playback-diagnostics.js";
import type { PlaylistImporterOptions } from "./playlist-importer.js";
import type { PresenceJournal } from "./presence-journal.js";
import type { PresenceOptions } from "./presence.js";
import { grantSecret } from "./stream-grant.js";
import type { TagProposer } from "./tag-proposer.js";
import type { TitleReviser } from "./title-reviser.js";
import { useNonblockingTrustStorage } from "./trust-storage-bun.js";
import type { Versos } from "./versos.js";

type AudioRange =
  | { readonly offset: number; readonly length: number }
  | { readonly unsatisfiable: true };

// AVPlayer seeks with byte ranges on every read, so the range grammar is parsed here
// and an unsatisfiable range is a 416, not a silent full response.
const audioRange = (
  header: string | null | undefined,
  size: number
): AudioRange | null => {
  if (header === null || header === undefined || header === "") {
    return null;
  }

  const match = /^bytes=(?<first>[0-9]*)-(?<last>[0-9]*)$/u.exec(header.trim());

  if (!match?.groups) {
    return null;
  }

  const { first = "", last = "" } = match.groups;

  if (first === "" && last === "") {
    return null;
  }

  let start = first === "" ? size - Number(last) : Number(first);

  const end =
    first === "" || last === "" ? size - 1 : Math.min(Number(last), size - 1);

  if (
    !Number.isSafeInteger(start) ||
    !Number.isSafeInteger(end) ||
    end < start
  ) {
    return { unsatisfiable: true };
  }

  start = Math.max(start, 0);

  if (start >= size) {
    return { unsatisfiable: true };
  }

  return { length: Math.min(end, size - 1) - start + 1, offset: start };
};

const audioFileResponse = (file: AudioFile, range: AudioRange | null) => {
  const headers = {
    "accept-ranges": "bytes",
    "content-type": file.contentType,
  };

  if (!range) {
    return HttpServerResponse.raw(Bun.file(file.path), { headers });
  }

  if ("unsatisfiable" in range) {
    return HttpServerResponse.empty({
      headers: { "content-range": `bytes */${file.bytes}` },
      status: 416,
    });
  }

  return HttpServerResponse.raw(
    Bun.file(file.path).slice(range.offset, range.offset + range.length),
    {
      contentLength: range.length,
      headers: {
        ...headers,
        "content-range": `bytes ${range.offset}-${range.offset + range.length - 1}/${file.bytes}`,
      },
      status: 206,
    }
  );
};

// The commit is read once, when the process starts: from the environment, else from git,
// else `unknown`. A health check reads this value and spawns nothing.
const gitCommit = () => {
  try {
    const run = Bun.spawnSync(["git", "rev-parse", "HEAD"], {
      cwd: import.meta.dir,
      stderr: "ignore",
      stdout: "pipe",
    });

    const commit = run.stdout.toString().trim();

    return run.exitCode === 0 && /^[0-9a-f]{40}$/u.test(commit)
      ? commit
      : unknownCommit;
  } catch {
    return unknownCommit;
  }
};

const namedCommit = commitFromEnvironment(process.env);

const hostBuild = buildInfo(
  namedCommit === unknownCommit ? gitCommit() : namedCommit
);

export const createApp = (
  options: {
    audio?: AudioOptions;
    databasePath?: string;
    database?: Layer.Layer<Database, DatabaseStartupError>;
    devicesPath?: string;
    logging?: LoggingOptions;
    playbackDiagnostics?: PlaybackDiagnosticsOptions;
    recordKeyUse?: boolean;
    metadata?: Layer.Layer<Metadata>;
    /** How long after a Playback Position report a Person still counts as listening. */
    presenceWindowMs?: number;
    presence?: PresenceOptions & { journal?: Layer.Layer<PresenceJournal> };
    playlistImports?: Pick<PlaylistImporterOptions, "retry">;
    /** How long a share image may wait for its Artwork; 3 seconds by default. */
    shareArtworkTimeoutMs?: number | undefined;
    /** The clock Sign-in Codes and Approval Requests expire by. Tests move it to prove expiry. */
    signInCodeNow?: () => number;
    /** Hears each wait on an Approval Request as it starts holding, with how long it holds. */
    observeApprovalWait?: (holdMs: number) => void;
    /** How long a wait on an Approval Request stays open; 25 seconds by default. */
    approvalWaitMs?: number;
    /** How long an Approval Request lives; 2 minutes by default. A lane shortens it to show a new code. */
    approvalLifetimeMs?: number | undefined;
    /** Follows short links such as `on.soundcloud.com`. Tests pass a stub to stay offline. */
    shortLinkFetch?: (url: string, signal: AbortSignal) => Promise<Response>;
    tagProposer?: Layer.Layer<TagProposer>;
    titleReviser?: Layer.Layer<TitleReviser>;
    /** Wakes the service to read failed details again. This host has no alarm; tests pass one. */
    detailsAlarm?: AlarmSlot;
    /** Wakes the service for late Tracklists. This host has no alarm of its own; tests pass one. */
    tracklistAlarm?: AlarmSlot;
    versos?: Layer.Layer<Versos>;
    /** Hears each Download move; a test records them as a trace of `SetDownload.tla`. */
    observeDownloadMoves?: (move: ObservedMove) => void;
  } = {}
) => {
  useNonblockingTrustStorage();
  const databasePath = options.databasePath ?? ":memory:";

  const devicesPath =
    options.devicesPath ??
    (databasePath === ":memory:"
      ? undefined
      : path.join(path.dirname(databasePath), "devices.json"));

  const trustPath = databasePath === ":memory:" ? devicesPath : databasePath;

  if (devicesPath !== undefined && devicesPath !== "") {
    migrateTrustStore(
      devicesPath,
      databasePath === ":memory:" ? devicesPath : databasePath
    );
  }

  return createPortableApp({
    ...options,
    audio: Audio.layer({ ...options.audio, logging: options.logging }),
    audioResponse: (file, range) =>
      audioFileResponse(file, audioRange(range, file.bytes)),
    build: hostBuild,
    database:
      options.database ??
      databaseLayer({
        databasePath,
        migrationsFolder: path.resolve(import.meta.dir, "../drizzle"),
      }),
    releaseAudio: (id) =>
      releaseAudio(id, () => MediaStore.removeFiles(id, options.audio)),
    streamSecret: grantSecret(
      databasePath === ":memory:"
        ? undefined
        : path.join(path.dirname(databasePath), "stream-grant.key")
    ),
    trustPath,
  });
};
