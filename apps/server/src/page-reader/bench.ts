/**
 * PAL-3276: reads each URL in a frozen list through the same reader twice,
 * once from Vanta's profile and once through a Browserbase session, so only
 * the egress differs. Each read is graded against fixed-selector evidence from
 * the same loaded page. Prints one JSON line per read.
 *
 *   BROWSERBASE_API_KEY=… bun src/page-reader/bench.ts <urls.json> [vanta,browserbase]
 *
 * Pacing: at least 8 s between any two page loads. Vanta stops reading a site
 * after two challenges in a row, so the home address is not pushed further.
 */
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import path from "node:path";

import { Console, DateTime, Effect, Ref, Result, Schema } from "effect";

import { BrowserError } from "./browser-error.js";
import type { Egress, LoadedPage } from "./browser.js";
import { makeBrowser } from "./browser.js";
import type { PageJob, PageRead } from "./contract.js";
import { PageJobSchema } from "./contract.js";
import { DEFAULT_MODEL, PageModel } from "./model.js";

const PathSchema = Schema.Literals(["vanta", "browserbase"]);

type Path = typeof PathSchema.Type;

const decodeRoutes = Schema.decodeUnknownSync(Schema.Array(PathSchema));

const dir =
  process.env.ORBIS_READER_DIR ??
  path.join(homedir(), ".local", "share", "orbis-reader");

const bbKey = process.env.BROWSERBASE_API_KEY ?? "";

// Headless Chrome draws 1001Tracklists' captcha; Xvfb gives Vanta a display.
const forceHeadless = process.env.ORBIS_READER_HEADLESS === "1";

const normal = (text: string | null | undefined) =>
  (text ?? "").toLowerCase().replaceAll(/\s+/gu, " ").trim();

const gradeTracklist = (
  evidence: LoadedPage["evidence"],
  cues: Extract<PageRead, { kind: "tracklist" }>["cues"]
) => {
  if (evidence.trackRows === 0) {
    return "the page showed no track rows";
  }

  if (
    Math.abs(cues.length - evidence.trackRows) >
    Math.max(1, evidence.trackRows * 0.1)
  ) {
    return `cues ${cues.length} vs rows ${evidence.trackRows}`;
  }

  const named = cues.map((cue) => normal(`${cue.artist} - ${cue.title}`));

  const found = (track: string | null) =>
    named.some((cue) => cue.includes(normal(track).slice(0, 25)));

  if (!(found(evidence.firstTrack) && found(evidence.lastTrack))) {
    return "first or last track missing";
  }

  const timed = cues.filter((cue) => cue.startSeconds !== null).length;

  return timed < Math.floor(evidence.timedRows * 0.9)
    ? `cue times ${timed} of ${evidence.timedRows}`
    : null;
};

/** Same page, two readers: does the model agree with the fixed selectors? */
const grade = (page: LoadedPage, read: PageRead): string | null => {
  const { evidence } = page;

  if (read.kind === "tracklist") {
    return gradeTracklist(evidence, read.cues);
  }

  if (evidence.description === null) {
    return "the page had no track data";
  }

  if (
    !normal(read.description).startsWith(
      normal(evidence.description).slice(0, 80)
    )
  ) {
    return "description differs";
  }

  return read.comments.length < Math.ceil(evidence.commentCount * 0.8)
    ? `comments ${read.comments.length} of ${evidence.commentCount}`
    : null;
};

const decodeSession = Schema.decodeOption(
  Schema.fromJsonString(
    Schema.Struct({ connectUrl: Schema.String, id: Schema.String })
  )
);

const decodeJobs = Schema.decodeSync(
  Schema.fromJsonString(Schema.Array(PageJobSchema))
);

type BrowserbaseBody =
  | { readonly timeout: number }
  | { readonly status: "REQUEST_RELEASE" };

const browserbase = async (route: string, body: BrowserbaseBody) =>
  await fetch(`https://api.browserbase.com/v1/sessions${route}`, {
    body: JSON.stringify(body),
    headers: { "content-type": "application/json", "x-bb-api-key": bbKey },
    method: "POST",
    signal: AbortSignal.timeout(15_000),
  });

/** One Browserbase session per page, as Versos opens one per import, released after. */
const browserbaseSession = Effect.acquireRelease(
  Effect.tryPromise({
    catch: (cause) =>
      new BrowserError({ detail: String(cause), step: "browserbase-start" }),
    try: async () => {
      // The same options Versos sends: no proxy, no stealth, no cookie.
      const response = await browserbase("", { timeout: 120 });

      return await response.text();
    },
  }).pipe(Effect.flatMap((text) => Effect.fromOption(decodeSession(text)))),
  (session) =>
    Effect.tryPromise({
      catch: (cause) =>
        new BrowserError({
          detail: String(cause),
          step: "browserbase-release",
        }),
      try: async () => {
        await browserbase(`/${session.id}`, { status: "REQUEST_RELEASE" });
      },
    }).pipe(Effect.ignore)
);

const readOnce = Effect.fn("Bench.readOnce")(function* readOnce(
  job: PageJob,
  route: Path
) {
  const started = performance.now();

  const egress: Egress =
    route === "vanta"
      ? { kind: "local", profile: path.join(dir, "profiles", "vanta") }
      : { connectUrl: (yield* browserbaseSession).connectUrl, kind: "cdp" };

  const browser = yield* makeBrowser({
    egress,
    headed: route === "vanta" && !forceHeadless,
    session: `orbis-bench-${route}`,
  });

  const page = yield* browser.load(job.url, job.kind);
  const loadSeconds = (performance.now() - started) / 1000;

  if (page.evidence.challenge) {
    return { challenge: true, loadSeconds, ok: false, reason: "challenge" };
  }

  const model = yield* PageModel;

  const answer = yield* model.read({
    kind: job.kind,
    text: page.text,
    title: page.title,
  });

  const reason = grade(page, answer.read);

  return {
    challenge: false,
    costUsd: answer.usage.costUsd,
    evidence: page.evidence,
    inputTokens: answer.usage.inputTokens,
    loadSeconds,
    ok: reason === null,
    outputTokens: answer.usage.outputTokens,
    read:
      answer.read.kind === "tracklist"
        ? answer.read.cues.length
        : answer.read.comments.length,
    reason,
    seconds: (performance.now() - started) / 1000,
    // The loaded text, so other models can be graded on it without a reload.
    text: page.text,
  };
});

const program = Effect.fn("Bench.run")(function* bench(
  jobs: readonly PageJob[],
  routes: readonly Path[]
) {
  const streaks = yield* Ref.make(new Map<string, number>());

  const one = Effect.fn("Bench.one")(function* one(job: PageJob, route: Path) {
    const key = `${route}:${new URL(job.url).hostname}`;
    const streak = (yield* Ref.get(streaks)).get(key) ?? 0;

    if (route === "vanta" && streak >= 2) {
      yield* Console.log(
        JSON.stringify({
          egress: route,
          kind: job.kind,
          skipped: "two challenges in a row",
          url: job.url,
        })
      );

      return;
    }

    const outcome = yield* Effect.result(Effect.scoped(readOnce(job, route)));

    const result = Result.isSuccess(outcome)
      ? outcome.success
      : {
          challenge: false,
          ok: false,
          reason:
            `${outcome.failure._tag}: ${"detail" in outcome.failure ? outcome.failure.detail : ""}`.slice(
              0,
              200
            ),
        };

    yield* Ref.update(streaks, (map) =>
      new Map(map).set(key, result.challenge ? streak + 1 : 0)
    );
    const at = DateTime.formatIso(yield* DateTime.now);
    yield* Console.log(
      JSON.stringify({
        at,
        egress: route,
        kind: job.kind,
        url: job.url,
        ...result,
      })
    );
    yield* Effect.sleep("8 seconds");
  });

  yield* Effect.forEach(
    jobs,
    (job) =>
      Effect.forEach(routes, (route) => one(job, route), {
        concurrency: 1,
        discard: true,
      }),
    { concurrency: 1, discard: true }
  );
});

const main = async () => {
  const routes = decodeRoutes(
    (process.argv[3] ?? "vanta,browserbase").split(",")
  );

  const jobs = decodeJobs(
    readFileSync(process.argv[2] ?? "urls.json", "utf-8")
  );

  await Effect.runPromise(
    program(jobs, routes).pipe(
      Effect.provide(
        PageModel.layer({
          model: process.env.ORBIS_READER_MODEL ?? DEFAULT_MODEL,
        })
      )
    )
  );

  return 0;
};

if (import.meta.main) {
  process.exitCode = await main();
}
