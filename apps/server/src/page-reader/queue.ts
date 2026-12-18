/**
 * The durable side of the experiment: one `PersistedQueue` per reading host in
 * a SQLite file, and a results table the worker writes back to.
 *
 * Routing: Vanta reads first. A challenge on Vanta is not a failure; the job
 * moves to Anvil's queue, where Parth can see the browser. A challenge there
 * ends the job as `needs-human`. Only transient faults fail, so the queue's
 * retries never hit a blocked site again.
 */
import { DateTime, Effect, Schema } from "effect";
import { PersistedQueue } from "effect/persistence";
import { SqlClient } from "effect/sql";

import { Browser } from "./browser.js";
import type { PageJob, PageOutcome, ReaderHost } from "./contract.js";
import { PageJobSchema } from "./contract.js";
import type { ModelUsage } from "./model.js";
import { PageModel } from "./model.js";

/** Attempts for transient faults only (a crash, a timeout, an unreadable answer). */
export const MAX_ATTEMPTS = 3;

/** 1001Tracklists asks crawlers to wait 8 seconds; the worker never reads faster. */
export const PAGE_SPACING = "8 seconds";

const QueuedJob = Schema.Struct({
  ...PageJobSchema.fields,
  jobId: Schema.String,
});

export const jobId = (url: string): string =>
  new Bun.CryptoHasher("sha256").update(url).digest("hex").slice(0, 16);

const queueFor = (host: ReaderHost) =>
  // @effect-diagnostics-next-line unstableApiUsage:off -- PAL-3276 experiment: PersistedQueue and its SQL store have no stable form yet
  PersistedQueue.make({
    maxAttempts: MAX_ATTEMPTS,
    name: `page-read-${host}`,
    schema: QueuedJob,
  });

export const ensureResults = Effect.gen(function* createResults() {
  // @effect-diagnostics-next-line unstableApiUsage:off -- PAL-3276 experiment: PersistedQueue and its SQL store have no stable form yet
  const sql = yield* SqlClient.SqlClient;
  yield* sql`CREATE TABLE IF NOT EXISTS page_read_result (
    job_id TEXT PRIMARY KEY,
    url TEXT NOT NULL,
    kind TEXT NOT NULL,
    state TEXT NOT NULL,
    host TEXT NOT NULL,
    outcome TEXT,
    detail TEXT,
    seconds REAL,
    input_tokens INTEGER,
    output_tokens INTEGER,
    attempts INTEGER NOT NULL,
    updated_at TEXT NOT NULL
  )`;
});

/** At-least-once delivery: every write is an upsert by job id. */
const record = Effect.fn("PageQueue.record")(function* recordResult(row: {
  readonly job: typeof QueuedJob.Type;
  readonly state: PageOutcome["state"] | "pending" | "failed";
  readonly host: ReaderHost;
  readonly attempts: number;
  readonly outcome?: PageOutcome;
  readonly detail?: string;
  readonly seconds?: number;
  readonly usage?: ModelUsage;
}) {
  // @effect-diagnostics-next-line unstableApiUsage:off -- PAL-3276 experiment: PersistedQueue and its SQL store have no stable form yet
  const sql = yield* SqlClient.SqlClient;
  const updatedAt = DateTime.formatIso(yield* DateTime.now);
  yield* sql`INSERT INTO page_read_result
    (job_id, url, kind, state, host, outcome, detail, seconds, input_tokens, output_tokens, attempts, updated_at)
    VALUES (${row.job.jobId}, ${row.job.url}, ${row.job.kind}, ${row.state}, ${row.host},
      ${row.outcome === undefined ? null : JSON.stringify(row.outcome)}, ${row.detail ?? null},
      ${row.seconds ?? null}, ${row.usage?.inputTokens ?? null}, ${row.usage?.outputTokens ?? null},
      ${row.attempts}, ${updatedAt})
    ON CONFLICT(job_id) DO UPDATE SET state = excluded.state, host = excluded.host,
      outcome = excluded.outcome, detail = excluded.detail, seconds = excluded.seconds,
      input_tokens = excluded.input_tokens, output_tokens = excluded.output_tokens,
      attempts = excluded.attempts, updated_at = excluded.updated_at`;
});

export const offer = Effect.fn("PageQueue.offer")(function* offerJob(
  job: PageJob
) {
  const queue = yield* queueFor("vanta");
  const queued = { ...job, jobId: jobId(job.url) };
  yield* record({ attempts: 0, host: "vanta", job: queued, state: "pending" });

  return yield* queue.offer(queued, { id: `vanta:${queued.jobId}` });
});

/** Takes one job from `host`'s queue, reads it, and records the outcome. */
export const workOne = Effect.fn("PageQueue.workOne")(function* workOne(
  host: ReaderHost
) {
  const queue = yield* queueFor(host);
  const anvil = yield* queueFor("anvil");
  const browser = yield* Browser;
  const model = yield* PageModel;

  return yield* queue.take((job, meta) =>
    Effect.gen(function* handle() {
      const started = performance.now();
      const page = yield* browser.load(job.url, job.kind);

      if (page.evidence.challenge) {
        // Vanta hands a challenge to Anvil, where Parth can see it; Anvil stops.
        const outcome: PageOutcome =
          host === "vanta"
            ? { host, state: "handed-off", to: "anvil" }
            : { host, state: "needs-human" };

        if (outcome.state === "handed-off") {
          yield* anvil.offer(job, { id: `anvil:${job.jobId}` });
        }

        yield* record({
          attempts: meta.attempts,
          host,
          job,
          outcome,
          state: outcome.state,
        });

        return outcome;
      }

      const { read, usage } = yield* model.read({
        kind: job.kind,
        text: page.text,
        title: page.title,
      });

      const outcome: PageOutcome = { host, read, state: "read" };
      yield* record({
        attempts: meta.attempts,
        host,
        job,
        outcome,
        seconds: (performance.now() - started) / 1000,
        state: "read",
        usage,
      });

      return outcome;
    }).pipe(
      Effect.tapError((error) =>
        meta.attempts >= MAX_ATTEMPTS
          ? record({
              attempts: meta.attempts,
              detail: `${error._tag}: ${"detail" in error ? error.detail : ""}`,
              host,
              job,
              state: "failed",
            })
          : Effect.logWarning("page read failed; the queue retries it").pipe(
              Effect.annotateLogs({ attempt: meta.attempts, jobId: job.jobId })
            )
      )
    )
  );
});
