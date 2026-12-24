import { appendFile, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import path from "node:path";

import type { SavedSet } from "@orbis/contracts";
import { DateTime, Duration, Effect, Exit, Layer, Schema } from "effect";

import { Cobalt } from "./cobalt.js";
import { DownloadBackends } from "./download-backends.js";
import type { BackendName } from "./download-backends.js";
import { hostCommit } from "./host-commit.js";
import {
  annotateWideEvent,
  configureLogging,
  flushTelemetry,
  loggingLayer,
  otlpFromEnvironment,
  raiseWideEventLevel,
  tracingLayer,
  withWideEvent,
} from "./logging.js";
import { MediaStore } from "./media-store.js";
import { ytDlpMetadata } from "./ytdlp-metadata.js";
import { Ytdlp } from "./ytdlp.js";

// TaggedError is a curried schema factory, not an Error constructor.
const { TaggedError: taggedFailure } = Schema;

/** A source has no working download backend, which users would notice. */
class CanaryFailed extends taggedFailure<CanaryFailed>()("CanaryFailed", {
  message: Schema.String,
}) {}

/**
 * A nightly check that each download backend still fetches whole, readable audio,
 * through the worker's own code, before a user's download finds out it does not.
 * Run by orbis-canary.timer. It records one `download-canary` wide event, writes
 * `canary/last.json` and appends `canary/history.jsonl` under ORBIS_DATA_DIR, and
 * exits 1 when a check fails so the unit shows as failed. The event is an error
 * only when a source has no working backend, which users would notice; a source
 * that lost its safety net but still downloads is a warning. Each check gets a
 * second try at once, and `firstFailure` keeps the reason a retry hid. A failure listed in
 * KNOWN_UNSUPPORTED logs a warning but fails nothing, so a new fault stands out.
 *
 * It also reads the details of one YouTube Set as the node does, in the node's own time limit,
 * and warns when a YouTube check is slow: a download can arrive minutes late and still pass,
 * while every details read runs out of time.
 */

interface Fixture {
  readonly durationSeconds: number;
  readonly name: string;
  readonly source: SavedSet["source"];
  readonly url: string;
}

const SHORT_YOUTUBE_URL = "https://www.youtube.com/watch?v=YE7VzlLtp-4";

// A short and a long Set per source: Cobalt failed only on long YouTube audio.
// The long YouTube one is a lecture on its university's channel: a music claim can block a mix.
const FIXTURES: readonly Fixture[] = [
  {
    durationSeconds: 597,
    name: "youtube-short",
    source: "youtube",
    url: SHORT_YOUTUBE_URL,
  },
  {
    durationSeconds: 7221,
    name: "youtube-long",
    source: "youtube",
    url: "https://www.youtube.com/watch?v=0mcxUD53rrM",
  },
  {
    durationSeconds: 6902,
    name: "soundcloud-long",
    source: "soundcloud",
    url: "https://soundcloud.com/rinsefm/skin-on-skin-07-august-2026",
  },
];

// Backends that cannot fetch a source upstream. Their checks still run, so the
// history shows when one recovers; a failure logs a warning but fails no run.
const KNOWN_UNSUPPORTED: readonly {
  readonly backend: BackendName;
  readonly reason: string;
  readonly source: SavedSet["source"];
}[] = [
  {
    backend: "cobalt",
    // Refused with error.api.fetch.empty on every SoundCloud URL since 2026-10-14.
    reason:
      "Cobalt cannot fetch SoundCloud's AAC-only streams (imputnet/cobalt#1605).",
    source: "soundcloud",
  },
];

const knownUnsupported = (backend: BackendName, fixture: Fixture) =>
  KNOWN_UNSUPPORTED.find(
    (entry) => entry.backend === backend && entry.source === fixture.source
  )?.reason ?? null;

/**
 * How long a YouTube check may take before it counts as slow. In 106 runs up to 2026-12-23 yt-dlp
 * took at most 19 seconds on an ordinary night and at least 202 on a slow one, and Cobalt at most
 * 14. SoundCloud has no limit: its times run from 14 to 319 seconds without such a gap.
 */
const SLOW_YOUTUBE_MS = Number(process.env.ORBIS_CANARY_SLOW_MS ?? 40_000);

// Long Ogg files measured up to 9% short of the source; see docs/research/cobalt-audio-format.md.
const DURATION_TOLERANCE = 0.1;

interface CheckResult {
  readonly attempts: number;
  readonly backend: BackendName;
  readonly bytes: number | null;
  readonly durationSeconds: number | null;
  readonly elapsedMs: number;
  readonly firstFailure: string | null;
  readonly fixture: string;
  readonly knownUnsupported: string | null;
  readonly ok: boolean;
  readonly reason: string | null;
  /** The check passed or failed as `ok` says, but took longer than its source may. */
  readonly slow: boolean;
}

// YouTube refuses a single request now and then (HTTP 403 on 2026-12-10, gone
// by the next run), so a check fails only when a second try fails as well.
const MAX_ATTEMPTS = 2;

const ignoreProgress = () => {
  // The canary reads the stored result, not progress.
};

const attempt = Effect.fn("Canary.attempt")(function* attempt(
  backend: BackendName,
  fixture: Fixture
) {
  const backends = yield* DownloadBackends;
  const media = yield* MediaStore;
  const id = `${fixture.name}-${backend}`;
  const tmpPath = media.partialPath(id);
  const { signal } = new AbortController();

  return yield* backends
    .fetch(backend, fixture.url, tmpPath, ignoreProgress, signal)
    .pipe(
      Effect.andThen(media.storeDownloaded(id, tmpPath)),
      Effect.match({
        onFailure: (error) => ({
          bytes: null,
          durationSeconds: null,
          ok: false,
          reason: error.message,
        }),
        onSuccess: (stored) => {
          const seconds = Math.round(stored.durationSeconds);

          const ok =
            Math.abs(stored.durationSeconds - fixture.durationSeconds) <=
            fixture.durationSeconds * DURATION_TOLERANCE;

          return {
            bytes: stored.bytes,
            durationSeconds: seconds,
            ok,
            reason: ok
              ? null
              : `Stored ${seconds}s, expected ${fixture.durationSeconds}s.`,
          };
        },
      })
    );
});

/** Tries until one passes or `allowed` tries are used, and keeps the reason a retry hid. */
const retried = Effect.fn("Canary.retried")(function* retried<
  Outcome extends { readonly ok: boolean; readonly reason: string | null },
  E,
  R,
>(allowed: number, tryOnce: Effect.Effect<Outcome, E, R>) {
  const [elapsed, outcome] = yield* Effect.gen(function* retry() {
    let firstFailure: string | null = null;

    for (let attempts = 1; ; attempts += 1) {
      const tried = yield* tryOnce;

      if (tried.ok || attempts >= allowed) {
        return { ...tried, attempts, firstFailure };
      }

      firstFailure ??= tried.reason;
    }
  }).pipe(Effect.timed);

  return { ...outcome, elapsedMs: Math.round(Duration.toMillis(elapsed)) };
});

const check = Effect.fn("Canary.check")(function* check(
  backend: BackendName,
  fixture: Fixture
) {
  const known = knownUnsupported(backend, fixture);

  const outcome = yield* retried(
    // A known-unsupported pair fails every run, so a second try only costs time.
    known === null ? MAX_ATTEMPTS : 1,
    attempt(backend, fixture)
  );

  const result: CheckResult = {
    ...outcome,
    backend,
    fixture: fixture.name,
    knownUnsupported: known,
    slow: fixture.source === "youtube" && outcome.elapsedMs > SLOW_YOUTUBE_MS,
  };

  yield* (result.ok && !result.slow ? Effect.logInfo : Effect.logWarning)(
    "canary check"
  ).pipe(Effect.annotateLogs({ ...result }));

  return result;
});

/** Reads one Set's details through the node's own reader, so with the node's time limit too. */
const checkDetails = Effect.fn("Canary.checkDetails")(function* checkDetails(
  binPath: string
) {
  const result = yield* retried(
    MAX_ATTEMPTS,
    ytDlpMetadata({ binPath })
      .read(SHORT_YOUTUBE_URL)
      .pipe(
        Effect.match({
          onFailure: (error) => ({ ok: false, reason: error.message }),
          onSuccess: ({ description }) =>
            description === null
              ? { ok: false, reason: "yt-dlp sent no description." }
              : { ok: true, reason: null },
        })
      )
  );

  yield* (result.ok ? Effect.logInfo : Effect.logWarning)(
    "canary details read"
  ).pipe(Effect.annotateLogs(result));

  return result;
});

const dataDirectory = path.resolve(process.env.ORBIS_DATA_DIR ?? "data");
const canaryDirectory = path.join(dataDirectory, "canary");

await mkdir(canaryDirectory, { recursive: true });

const workDirectory = await mkdtemp(path.join(canaryDirectory, "run-"));
const otlp = otlpFromEnvironment("canary", hostCommit());

configureLogging({
  environment: process.env.NODE_ENV ?? "development",
  otlp,
});

const options = {
  audioDir: workDirectory,
  cobaltApiKey: process.env.ORBIS_COBALT_API_KEY,
  cobaltUrl: process.env.ORBIS_COBALT_URL,
  ytdlpBin: process.env.ORBIS_YTDLP_BIN,
  ytdlpCookies: process.env.ORBIS_YTDLP_COOKIES,
};

const program = Effect.gen(function* runCanary() {
  const downloads = yield* DownloadBackends;
  // Each backend is checked on every fixture, not only where it comes first.
  const backends = downloads.forSource("youtube");

  const results = yield* Effect.forEach(
    FIXTURES.flatMap((fixture) =>
      backends.map((backend) => ({ backend, fixture }))
    ),
    ({ backend, fixture }) => check(backend, fixture),
    { concurrency: 1 }
  );

  // Without yt-dlp there is no details read to check, on the node either.
  const details =
    options.ytdlpBin === undefined || options.ytdlpBin === ""
      ? null
      : yield* checkDetails(options.ytdlpBin);

  const detailsRead = details === null || details.ok;

  const failed = results.filter(
    (result) => !result.ok && result.knownUnsupported === null
  ).length;

  const slow = results
    .filter((result) => result.slow)
    .map((result) => `${result.fixture} with ${result.backend}`);

  // A source is down when some fixture of it passed through no backend at all.
  const sourcesWithoutBackend = [
    ...new Set(
      FIXTURES.flatMap((fixture) =>
        results.some((result) => result.fixture === fixture.name && result.ok)
          ? []
          : [fixture.source]
      )
    ),
  ];

  const record = {
    at: DateTime.formatIso(yield* DateTime.now),
    backends,
    details,
    ok: results.length > 0 && failed === 0 && detailsRead && slow.length === 0,
    results,
    slow,
    sourcesWithoutBackend,
  };

  yield* annotateWideEvent({
    detailsRead,
    failed,
    ok: record.ok,
    slow,
    sourcesWithoutBackend,
  });
  yield* Effect.tryPromise({
    catch: () =>
      new CanaryFailed({ message: "Could not write the canary record." }),
    try: async () => {
      await writeFile(
        path.join(canaryDirectory, "last.json"),
        `${JSON.stringify(record, null, 2)}\n`
      );
      await appendFile(
        path.join(canaryDirectory, "history.jsonl"),
        `${JSON.stringify(record)}\n`
      );
    },
  });

  if (sourcesWithoutBackend.length > 0) {
    return yield* new CanaryFailed({
      message:
        results.length === 0
          ? "No download backend is configured."
          : `No working backend for ${sourcesWithoutBackend.join(", ")}.`,
    });
  }

  if (!record.ok) {
    yield* raiseWideEventLevel("warn");
  }

  return record;
}).pipe(withWideEvent({ job: "download-canary" }));

const exit = await Effect.runPromiseExit(
  program.pipe(
    Effect.provide(
      DownloadBackends.layer.pipe(
        Layer.provideMerge(MediaStore.layer(options)),
        Layer.provide(Cobalt.layer(options)),
        Layer.provide(Ytdlp.layer(options)),
        Layer.provideMerge(loggingLayer),
        Layer.provideMerge(tracingLayer(otlp))
      )
    )
  )
);

await rm(workDirectory, { force: true, recursive: true });

await flushTelemetry();

process.exit(Exit.isSuccess(exit) && exit.value.ok ? 0 : 1);
