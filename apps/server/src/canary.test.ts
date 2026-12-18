import { afterAll, beforeAll, expect, test } from "bun:test";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

import { Schema } from "effect";

const OtlpAttribute = Schema.Struct({
  key: Schema.String,
  value: Schema.Struct({
    boolValue: Schema.optional(Schema.Boolean),
    stringValue: Schema.optional(Schema.String),
  }),
});

const OtlpBody = Schema.Struct({
  resourceLogs: Schema.Array(
    Schema.Struct({
      resource: Schema.Struct({ attributes: Schema.Array(OtlpAttribute) }),
      scopeLogs: Schema.Array(
        Schema.Struct({
          logRecords: Schema.Array(
            Schema.Struct({
              attributes: Schema.Array(OtlpAttribute),
              severityText: Schema.String,
            })
          ),
        })
      ),
    })
  ),
});

const decodeOtlpBody = Schema.decodeUnknownSync(OtlpBody);

const LastRun = Schema.Struct({
  ok: Schema.Boolean,
  results: Schema.Array(
    Schema.Struct({
      attempts: Schema.Number,
      backend: Schema.String,
      firstFailure: Schema.NullOr(Schema.String),
      fixture: Schema.String,
      ok: Schema.Boolean,
    })
  ),
  sourcesWithoutBackend: Schema.Array(Schema.String),
});

const decodeLastRun = Schema.decodeUnknownSync(LastRun);

const CobaltRequest = Schema.Struct({ url: Schema.String });
const decodeCobaltRequest = Schema.decodeUnknownSync(CobaltRequest);

let directory = "";
let cobaltRefusesYoutube = false;

// Requests Cobalt refuses before it answers again, as YouTube did on 2026-12-10.
let cobaltRefusalsLeft = 0;
const bodies: (typeof OtlpBody.Type)[] = [];
let collector: ReturnType<typeof Bun.serve> | undefined;
let cobalt: ReturnType<typeof Bun.serve> | undefined;

const silence = async (seconds: number, file: string) => {
  const generated = Bun.spawn([
    "ffmpeg",
    "-v",
    "error",
    "-f",
    "lavfi",
    "-i",
    "anullsrc=r=8000:cl=mono",
    "-t",
    String(seconds),
    "-b:a",
    "8k",
    file,
  ]);

  expect(await generated.exited).toBe(0);
};

beforeAll(async () => {
  directory = await mkdtemp(path.join(os.tmpdir(), "orbis-canary-"));
  await silence(597, path.join(directory, "short.mp3"));
  await silence(7000, path.join(directory, "long.mp3"));
  await writeFile(
    path.join(directory, "yt-dlp"),
    `#!/usr/bin/env python3
import os, shutil, sys
here = ${JSON.stringify(directory)}
if '--version' in sys.argv:
    print('fixture')
    sys.exit(0)
if any('soundcloud' in arg for arg in sys.argv) and os.path.exists(os.path.join(here, 'fail-soundcloud')):
    sys.exit('ERROR: fixture soundcloud refused')
name = 'short.mp3' if any('YE7VzlLtp-4' in arg for arg in sys.argv) else 'long.mp3'
shutil.copyfile(os.path.join(here, name), sys.argv[sys.argv.index('-o') + 1])
`,
    { mode: 0o755 }
  );
  collector = Bun.serve({
    fetch: () => new Response(null, { status: 404 }),
    hostname: "127.0.0.1",
    port: 0,
    // Only the drain's POST is an event. Other local processes, such as T3's
    // port discovery, can send `GET /` to any new localhost port.
    routes: {
      "/v1/logs": {
        POST: async (request) => {
          bodies.push(decodeOtlpBody(await request.json()));

          return Response.json({});
        },
      },
    },
  });
  // Like ours, this Cobalt cannot fetch SoundCloud's HLS AAC (imputnet/cobalt#1605).
  cobalt = Bun.serve({
    fetch: async (request) => {
      const { pathname } = new URL(request.url);

      if (pathname.startsWith("/tunnel/")) {
        return new Response(
          Bun.file(path.join(directory, pathname.slice("/tunnel/".length)))
        );
      }

      const { url } = decodeCobaltRequest(await request.json());
      const refuseOnce = cobaltRefusalsLeft > 0 && url.includes("YE7VzlLtp-4");

      if (refuseOnce) {
        cobaltRefusalsLeft -= 1;
      }

      if (url.includes("soundcloud") || cobaltRefusesYoutube || refuseOnce) {
        return Response.json(
          { error: { code: "error.api.fetch.empty" }, status: "error" },
          { status: 400 }
        );
      }

      const name = url.includes("YE7VzlLtp-4") ? "short.mp3" : "long.mp3";

      return Response.json({
        status: "tunnel",
        url: `http://127.0.0.1:${cobalt?.port}/tunnel/${name}`,
      });
    },
    hostname: "127.0.0.1",
    port: 0,
  });
  // ffmpeg writes two hours of silence; a CI runner needs longer than Bun's 5 s default.
});

afterAll(async () => {
  await collector?.stop(true);
  await cobalt?.stop(true);
  await rm(directory, { force: true, recursive: true });
});

const runCanary = async () => {
  bodies.length = 0;

  const child = Bun.spawn([process.execPath, "src/canary.ts"], {
    cwd: path.resolve(import.meta.dir, ".."),
    env: {
      ...process.env,
      NODE_ENV: "production",
      ORBIS_COBALT_API_KEY: "fixture",
      ORBIS_COBALT_URL: `http://127.0.0.1:${cobalt?.port}/`,
      ORBIS_DATA_DIR: directory,
      ORBIS_OTLP_LOGS_URL: `http://127.0.0.1:${collector?.port}/v1/logs`,
      ORBIS_YTDLP_BIN: path.join(directory, "yt-dlp"),
    },
    stderr: "pipe",
    stdout: "pipe",
  });

  const exitCode = await child.exited;

  const last = decodeLastRun(
    JSON.parse(
      await readFile(path.join(directory, "canary", "last.json"), "utf-8")
    )
  );

  const canaryEvents = bodies
    .flatMap((body) => body.resourceLogs)
    .flatMap((resource) =>
      resource.scopeLogs.flatMap((scope) =>
        scope.logRecords.map((record) => ({
          record,
          resource: resource.resource,
        }))
      )
    )
    .filter(({ record }) =>
      record.attributes.some(
        (entry) =>
          entry.key === "job" && entry.value.stringValue === "download-canary"
      )
    );

  return { canaryEvents, exitCode, last };
};

const severity = (run: Awaited<ReturnType<typeof runCanary>>) => {
  expect(run.canaryEvents).toHaveLength(1);

  return run.canaryEvents[0]?.record.severityText;
};

test("a known-unsupported backend passes, a lost safety net warns, and a dead source errors", async () => {
  const healthy = await runCanary();
  expect(healthy.exitCode).toBe(0);
  expect(healthy.last).toMatchObject({ ok: true, sourcesWithoutBackend: [] });
  expect(severity(healthy)).toBe("INFO");
  expect(healthy.canaryEvents[0]?.resource.attributes).toContainEqual({
    key: "orbis.component",
    value: { stringValue: "canary" },
  });

  // One refusal, then success: the retry passes the check and keeps the reason.
  cobaltRefusalsLeft = 1;
  const flaky = await runCanary();
  expect(flaky.exitCode).toBe(0);
  expect(flaky.last.ok).toBe(true);
  expect(flaky.last.results).toContainEqual({
    attempts: 2,
    backend: "cobalt",
    firstFailure: expect.any(String),
    fixture: "youtube-short",
    ok: true,
  });
  // The known-unsupported pair gets no second try.
  expect(flaky.last.results).toContainEqual(
    expect.objectContaining({
      attempts: 1,
      backend: "cobalt",
      fixture: "soundcloud-long",
    })
  );

  cobaltRefusesYoutube = true;
  const degraded = await runCanary();
  expect(degraded.exitCode).toBe(1);
  expect(degraded.last).toMatchObject({ ok: false, sourcesWithoutBackend: [] });
  // A backend that fails both tries still fails the check.
  expect(degraded.last.results).toContainEqual(
    expect.objectContaining({
      attempts: 2,
      backend: "cobalt",
      fixture: "youtube-short",
      ok: false,
    })
  );
  expect(severity(degraded)).toBe("WARN");
  expect(degraded.canaryEvents[0]?.record.attributes).toContainEqual({
    key: "ok",
    value: { boolValue: false },
  });

  cobaltRefusesYoutube = false;
  // yt-dlp fails too, so SoundCloud has no backend, known-unsupported or not.
  await writeFile(path.join(directory, "fail-soundcloud"), "");
  const broken = await runCanary();
  expect(broken.exitCode).toBe(1);
  expect(broken.last).toMatchObject({
    ok: false,
    sourcesWithoutBackend: ["soundcloud"],
  });
  expect(severity(broken)).toBe("ERROR");
  expect(JSON.stringify(broken.canaryEvents[0]?.record.attributes)).toContain(
    "soundcloud"
  );
});
