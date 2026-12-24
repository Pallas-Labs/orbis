import { expect, test } from "bun:test";

import { Effect, Fiber, Logger, References } from "effect";
import { TestClock } from "effect/testing";

import { ytDlpMetadata } from "./ytdlp-metadata.js";
import type { YtdlpRunner } from "./ytdlp.js";

const read = (run: YtdlpRunner, url = "https://soundcloud.com/a/b") =>
  Effect.runPromise(
    Effect.result(ytDlpMetadata({ binPath: "/opt/yt-dlp", run }).read(url))
  );

const answers =
  (stdout: string): YtdlpRunner =>
  () =>
    Promise.resolve({ code: 0, stdout });

const SOUNDCLOUD = {
  description: " Recorded live. ",
  duration: 3600.4,
  genre: "House",
  tags: ["house", " house ", "live", ""],
  thumbnail: "https://example.test/art.jpg",
  title: " Live at the Warehouse ",
  upload_date: "20260214",
  uploader: "Ada",
  uploader_id: "1234",
  uploader_url: "https://soundcloud.com/ada",
};

test("maps a SoundCloud dump to source details", async () => {
  const result = await read(answers(JSON.stringify(SOUNDCLOUD)));
  expect(result._tag).toBe("Success");

  if (result._tag !== "Success") {
    return;
  }

  expect(result.success).toEqual({
    chapters: [],
    creator: "Ada",
    creatorId: "1234",
    creatorUrl: "https://soundcloud.com/ada",
    description: "Recorded live.",
    durationSeconds: 3600,
    genre: "House",
    releasedAt: "2026-02-14T00:00:00.000Z",
    tags: ["house", "live"],
    thumbnailUrl: "https://example.test/art.jpg",
    title: "Live at the Warehouse",
  });
});

test("prefers the YouTube channel over the uploader and keeps chapters", async () => {
  const result = await read(
    answers(
      JSON.stringify({
        channel: "Boiler Room",
        channel_id: "UC1",
        chapters: [
          { end_time: 60, start_time: 0, title: "Intro" },
          { end_time: 120, start_time: 60, title: " " },
        ],
        timestamp: 1_760_000_000,
        title: "Set",
        uploader: "Someone else",
      })
    )
  );

  expect(result._tag).toBe("Success");

  if (result._tag !== "Success") {
    return;
  }

  expect(result.success.creator).toBe("Boiler Room");
  expect(result.success.creatorId).toBe("UC1");
  expect(result.success.chapters).toEqual([
    { startSeconds: 0, title: "Intro" },
  ]);
  expect(result.success.releasedAt).toBe("2025-10-09T08:53:20.000Z");
});

test("passes the URL after `--` so it cannot be read as a flag", async () => {
  let seen: readonly string[] = [];
  await read((argv) => {
    seen = argv;

    return Promise.resolve({ code: 0, stdout: JSON.stringify(SOUNDCLOUD) });
  }, "--exec=evil");
  expect(seen[0]).toBe("/opt/yt-dlp");
  expect(seen.slice(-2)).toEqual(["--", "--exec=evil"]);
  // An IPv6 route that leads nowhere costs 20 seconds an address, and the read has 15.
  expect(seen.slice(0, -2)).toContain("--force-ipv4");
});

test("fails as provider-unavailable when yt-dlp exits non-zero", async () => {
  const result = await read(() => Promise.resolve({ code: 1, stdout: "" }));
  expect(result._tag).toBe("Failure");

  if (result._tag !== "Failure") {
    return;
  }

  expect(result.failure.reason).toBe("provider-unavailable");
});

test.each([["not json"], [JSON.stringify({ uploader: "Ada" })]])(
  "fails as unexpected-response on %s",
  async (output) => {
    const result = await read(answers(output));
    expect(result._tag).toBe("Failure");

    if (result._tag !== "Failure") {
      return;
    }

    expect(result.failure.reason).toBe("unexpected-response");
  }
);

test("decodes HTML entities in the description and turns nbsp into a space", async () => {
  const result = await read(
    answers(
      JSON.stringify({
        ...SOUNDCLOUD,
        description:
          "Ada&nbsp;&amp;&#32;Bob&#39;s &quot;set&quot; &#x41; &amp;lt; &bogus; &#0;\u00A0live",
      })
    )
  );

  expect(result._tag).toBe("Success");

  if (result._tag !== "Success") {
    return;
  }

  expect(result.success.description).toBe(
    `Ada & Bob's "set" A &lt; &bogus; &#0; live`
  );
});

test("never runs more yt-dlp processes than maxConcurrent", async () => {
  let active = 0;
  let peak = 0;
  // Every run holds until the limit is full, so a third run the limit let through would
  // overlap the first two.
  const full = Promise.withResolvers<true>();

  const run: YtdlpRunner = async () => {
    active += 1;
    peak = Math.max(peak, active);

    if (active >= 2) {
      full.resolve(true);
    }

    await full.promise;
    active -= 1;

    return { code: 0, stdout: JSON.stringify(SOUNDCLOUD) };
  };

  const service = ytDlpMetadata({
    binPath: "/opt/yt-dlp",
    maxConcurrent: 2,
    run,
  });

  const results = await Effect.runPromise(
    Effect.all(
      Array.from({ length: 5 }, () =>
        Effect.result(service.read("https://soundcloud.com/a/b"))
      ),
      { concurrency: "unbounded" }
    )
  );

  expect(results.every((result) => result._tag === "Success")).toBe(true);
  expect(peak).toBe(2);
});

/** Reads with `run`, lets `seconds` pass on a test clock, and returns the failure and the warnings. */
const failedRead = async (run: YtdlpRunner, seconds: number) => {
  const warnings: { annotations: object; message: unknown }[] = [];

  const capture = Logger.make((options) => {
    if (options.logLevel === "Warn") {
      warnings.push({
        annotations: options.fiber.getRef(References.CurrentLogAnnotations),
        message: options.message,
      });
    }
  });

  const error = await Effect.runPromise(
    Effect.gen(function* readOnTestClock() {
      const reading = yield* ytDlpMetadata({ binPath: "/opt/yt-dlp", run })
        .read("https://soundcloud.com/a/b")
        .pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));

      yield* TestClock.adjust(`${seconds} seconds`);

      return yield* Fiber.join(reading);
    }).pipe(Effect.provide([TestClock.layer(), Logger.layer([capture])]))
  );

  return { message: error.message, warnings };
};

test("a refused read logs the exit code and the end of yt-dlp's error text", async () => {
  const refused = await failedRead(
    () =>
      Promise.resolve({
        code: 1,
        stderr: `${"noise ".repeat(2000)}ERROR: Sign in to confirm\n`,
        stdout: "",
      }),
    0
  );

  expect(refused.message).toBe("yt-dlp could not read this link.");
  expect(refused.warnings).toEqual([
    {
      annotations: {
        exitCode: 1,
        stderr: expect.stringMatching(/^….*ERROR: Sign in to confirm$/u),
      },
      message: ["yt-dlp details read failed"],
    },
  ]);
});

test("a read that is still running after 15 seconds is stopped and logged as a timeout", async () => {
  let stopped = false;

  const stuck = await failedRead(async (_argv, signal) => {
    const { promise, resolve } = Promise.withResolvers<undefined>();
    signal.addEventListener("abort", () => {
      stopped = true;
      resolve(undefined);
    });
    await promise;

    return { code: 143, stdout: "" };
  }, 15);

  expect(stuck.message).toBe("yt-dlp did not answer in time.");
  expect(stopped).toBe(true);
  expect(stuck.warnings).toEqual([
    {
      annotations: { timedOut: true },
      message: ["yt-dlp details read failed"],
    },
  ]);
});
