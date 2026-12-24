import type { AutoTagRun } from "@orbis/contracts";
import { and, asc, eq, exists } from "drizzle-orm";
import {
  Array as Arr,
  Cause,
  Data,
  Effect,
  Exit,
  Schedule,
  Schema,
  Scope,
  Semaphore,
} from "effect";

import type { SetText } from "./auto-tag-evidence.js";
import { storePersonalTags, storeProposal } from "./auto-tag-store.js";
import type { SetTags } from "./auto-tags.js";
import { readRejected, readSetTags, readVocabulary } from "./auto-tags.js";
import {
  libraryEntries,
  playlistSets,
  playlists,
  setAnalysis,
  setCues,
  setJobs,
  sets,
} from "./db/schema.js";
import { Database } from "./db/service.js";
import { asLibraryError, LibraryError } from "./errors.js";
import { HOST_PERSON_ID } from "./identity.js";
import type { LoggingOptions } from "./logging.js";
import { withWideEvent } from "./logging.js";
import { claimJob, releaseJob, settleJob } from "./set-jobs.js";
import type { JobClaim, SetJob } from "./set-jobs.js";
import { TagProposerError } from "./tag-proposer-error.js";
import {
  PersonalTagProposalSchema,
  TagProposalSchema,
  TagProposer,
} from "./tag-proposer.js";
import type { ListeningGroup, ProposalSet } from "./tag-proposer.js";
import { acceptTitleFacts } from "./title-lines.js";
import type { CleanTitle, TitleFacts } from "./title-lines.js";
import { TitleReviserError } from "./title-reviser-error.js";
import { TitleReviser } from "./title-reviser.js";
import { previewTitle, storeCleanTitles } from "./title-store.js";
import { isBeingAsked } from "./tracklists.js";
import { Versos } from "./versos.js";

/** How many Sets the service reads at once in the background. */
const CONCURRENT_RUNS = 2;

/** A service that did not answer is asked twice more, 200 ms and 400 ms later. */
const retryUnavailable = Schedule.exponential("200 millis").pipe(
  Schedule.upTo({ times: 2 })
);

/** The most members of one Playlist a proposer reads. */
const GROUP_SETS = 30;

const StoredStrings = Schema.fromJsonString(Schema.Array(Schema.String));
const decodeStoredStrings = Schema.decodeUnknownOption(StoredStrings);

/** Carries a dry run's answer out of the transaction that it rolls back. */
class DryRun extends Data.TaggedError("DryRun")<{
  readonly newTags: readonly string[];
  readonly preview: SetTags | undefined;
}> {}

type RunOutcome = AutoTagRun["tags"];

/** What the Host asked of a run: to repeat a finished one, or to store nothing. */
interface AskedRun {
  readonly again?: boolean;
  readonly dryRun?: boolean;
}

interface TagsNow {
  readonly newTags?: readonly string[];
  readonly outcome: RunOutcome;
  readonly preview?: SetTags | undefined;
}

interface TitleNow {
  readonly clean?: CleanTitle | null;
  readonly outcome: RunOutcome;
}

type AnsweredSet = Pick<ProposalSet, "id" | "title">;

const OUTCOMES = {
  dropped: "not-ready",
  running: "running",
  settled: "already-stored",
  stored: "stored",
  waiting: "not-ready",
} as const satisfies Record<string, RunOutcome>;

const textOf = ({ channel, title, tracklist }: ProposalSet): SetText => ({
  channel,
  title,
  tracklist: tracklist.map((cue) => `${cue.artist} ${cue.title}`).join("\n"),
});

const hasTitle = (
  facts: ProposalSet
): facts is ProposalSet & { readonly title: string } => facts.title !== null;

/** Logs why a run failed, by reason alone: its text could hold a title or a Playlist's name. */
const logged =
  (job: string) =>
  <A, E, R>(run: Effect.Effect<A, E, R>) =>
    run.pipe(
      Effect.catchCause((cause) => {
        if (Cause.hasInterruptsOnly(cause)) {
          return Effect.interrupt;
        }

        const failure = Cause.squash(cause);

        return Effect.logWarning("set run failed").pipe(
          Effect.annotateLogs({
            reason:
              failure instanceof TagProposerError ||
              failure instanceof TitleReviserError
                ? failure.reason
                : "internal",
            run: job,
          }),
          Effect.as({ outcome: "failed" as const })
        );
      })
    );

/**
 * The runs that work out a Set's Automatic Tags and clean title (ADR 0025). They start in the
 * background once the Set's facts are read, and never inside the request that saved it. A run that
 * fails leaves the Set as it was.
 */
export const makeSetRuns = Effect.fn("App.setRuns")(
  function* buildSetRuns(options: {
    /** Tells the People who read a Set, or one Person alone, that it changed. */
    readonly announce: (
      setId: string,
      personId?: string
    ) => Effect.Effect<unknown>;
    readonly logging?: LoggingOptions | undefined;
  }) {
    const db = yield* Database;
    const proposer = yield* TagProposer;
    const reviser = yield* TitleReviser;
    const versos = yield* Versos;
    const scope = yield* Scope.Scope;
    const permits = yield* Semaphore.make(CONCURRENT_RUNS);

    const readFacts = Effect.fn("SetRuns.readFacts")(function* readFacts(
      id: string
    ) {
      const [row] = yield* db
        .select({ medianBpm: setAnalysis.medianBpm, set: sets })
        .from(sets)
        .leftJoin(setAnalysis, eq(setAnalysis.setId, sets.id))
        .where(eq(sets.id, id))
        .limit(1);

      if (!row) {
        return null;
      }

      const { set } = row;

      // bounded-read: one row for each cue of one Set (primary key Set and position).
      const tracklist = yield* db
        .select({ artist: setCues.artist, title: setCues.title })
        .from(setCues)
        .where(eq(setCues.setId, id))
        .orderBy(asc(setCues.position));

      const tags = decodeStoredStrings(set.sourceTags);
      const titled = set.metadataState === "enriched";

      const facts: ProposalSet = {
        channel: set.creator,
        description: set.description,
        durationSeconds: set.durationSeconds,
        id,
        medianBpm: row.medianBpm,
        source: set.source,
        sourceGenre: set.genre,
        sourceTags: tags._tag === "Some" ? tags.value : [],
        title: titled ? set.title : null,
        tracklist,
        url: set.url,
      };

      return {
        facts,
        ready: titled || set.detailsState === "filled",
      };
    });

    /**
     * One proposer answer, checked: asked again when nothing answered, bounded in time, held to the
     * schema, and refused when it names another Set.
     */
    const checkedAnswer = <Answer extends { readonly set: AnsweredSet }>(
      facts: ProposalSet,
      ask: Effect.Effect<unknown, TagProposerError>,
      schema: Schema.Codec<Answer, unknown>
    ) =>
      ask.pipe(
        Effect.retry({
          schedule: retryUnavailable,
          while: ({ reason }) => reason === "unavailable",
        }),
        Effect.timeoutOrElse({
          duration: proposer.timeout,
          orElse: () =>
            Effect.fail(new TagProposerError({ reason: "timed-out" })),
        }),
        Effect.flatMap((raw) =>
          Schema.decodeUnknownEffect(schema)(raw).pipe(
            Effect.mapError(
              () => new TagProposerError({ reason: "unexpected-response" })
            )
          )
        ),
        Effect.filterOrFail(
          ({ set }) => set.id === facts.id && set.title === facts.title,
          () => new TagProposerError({ reason: "wrong-set" })
        )
      );

    const proposalInput = Effect.fn("SetRuns.proposalInput")(
      function* proposalInput(facts: ProposalSet) {
        const vocabulary = yield* readVocabulary();
        const rejected = yield* readRejected(facts.id);

        return {
          rejected: rejected.map(({ name }) => name),
          set: facts,
          vocabulary,
        };
      },
      Effect.provideService(Database, db)
    );

    const proposeTags = Effect.fn("SetRuns.proposeTags")(function* proposeTags(
      facts: ProposalSet
    ) {
      return yield* checkedAnswer(
        facts,
        proposer.propose(yield* proposalInput(facts)),
        TagProposalSchema
      );
    });

    const readTitle = Effect.fn("SetRuns.readTitle")(function* readTitle(
      facts: ProposalSet & { readonly title: string }
    ) {
      const source = {
        creator: facts.channel,
        source: facts.source,
        title: facts.title,
      };

      // Apple names its albums and their artists cleanly, so no model reads them.
      const answer: TitleFacts =
        facts.source === "apple-music"
          ? {
              event: null,
              mixName: facts.title,
              month: null,
              numbers: [],
              performers:
                facts.channel === null
                  ? []
                  : [{ connector: null, name: facts.channel }],
              series: null,
              year: null,
            }
          : yield* reviser.readTitle(source).pipe(
              Effect.retry({
                schedule: retryUnavailable,
                while: ({ reason }) => reason === "model-unavailable",
              })
            );

      return (
        acceptTitleFacts(answer, source) ??
        (yield* new TitleReviserError({
          message: "The title's facts have a word its source does not.",
          reason: "unexpected-response",
        }))
      );
    });

    /** Claims a job, runs it, and gives the job back unless the run settled it. */
    const runJob = <A, E>(
      setId: string,
      job: SetJob,
      claiming: Parameters<typeof claimJob>[2],
      run: (claim: JobClaim) => Effect.Effect<A | null, E>
    ) =>
      Effect.uninterruptibleMask((restore) =>
        Effect.gen(function* runClaimedJob() {
          const result = yield* claimJob(setId, job, claiming);

          if (result.kind !== "claimed") {
            return { outcome: OUTCOMES[result.kind], stored: null };
          }

          const stored = yield* restore(run(result.claim)).pipe(
            Effect.onExit((exit) =>
              Exit.isSuccess(exit)
                ? Effect.void
                : releaseJob(
                    result.claim,
                    Cause.hasInterruptsOnly(exit.cause)
                      ? "interrupted"
                      : "failed"
                  ).pipe(Effect.ignore({ log: "Warn" }))
            )
          );

          return {
            outcome: OUTCOMES[stored === null ? "dropped" : "stored"],
            stored,
          };
        })
      ).pipe(Effect.provideService(Database, db));

    const runTags = (
      facts: ProposalSet,
      claiming?: Parameters<typeof claimJob>[2]
    ) =>
      runJob(facts.id, "tags", claiming, (claim) =>
        Effect.flatMap(proposeTags(facts), (answer) =>
          db.transaction((tx) =>
            Effect.gen(function* storeTags() {
              return (yield* settleJob(tx, claim))
                ? yield* storeProposal(tx, facts.id, answer, textOf(facts))
                : null;
            })
          )
        )
      );

    const runTitle = (
      facts: ProposalSet & { readonly title: string },
      claiming?: Parameters<typeof claimJob>[2]
    ) =>
      runJob(facts.id, "title", claiming, (claim) =>
        Effect.flatMap(readTitle(facts), (titleFacts) =>
          db.transaction((tx) =>
            Effect.gen(function* storeTitle() {
              if (!(yield* settleJob(tx, claim))) {
                return null;
              }

              yield* tx
                .update(sets)
                .set({ titleFacts: JSON.stringify(titleFacts) })
                .where(eq(sets.id, facts.id));

              yield* storeCleanTitles(tx);

              return titleFacts;
            })
          )
        )
      );

    /**
     * Whose Playlists a run reads: the Host's alone, when they saved the Set and have a Playlist. The
     * names go to whoever proposes tags, which no other Person has agreed to.
     */
    const listeners = (id: string) => {
      // bounded-read: EXISTS stops at the first Playlist.
      const ownPlaylists = db
        .select({ id: playlists.id })
        .from(playlists)
        .where(eq(playlists.creatorId, libraryEntries.personId));

      // bounded-read: the Host's one Library entry for the Set (primary key).
      return db
        .select({ personId: libraryEntries.personId })
        .from(libraryEntries)
        .where(
          and(
            eq(libraryEntries.setId, id),
            eq(libraryEntries.personId, HOST_PERSON_ID),
            exists(ownPlaylists)
          )
        );
    };

    const readGroups = Effect.fn("SetRuns.readGroups")(function* readGroups(
      personId: string,
      setId: string
    ) {
      // bounded-read: one Person's own Playlists, each capped by MAX_SETS_PER_PLAYLIST.
      const rows = yield* db
        .select({
          channel: sets.creator,
          name: playlists.name,
          playlistId: playlists.id,
          setId: sets.id,
          title: sets.title,
        })
        .from(playlists)
        .innerJoin(playlistSets, eq(playlistSets.playlistId, playlists.id))
        .innerJoin(sets, eq(sets.id, playlistSets.setId))
        .where(eq(playlists.creatorId, personId))
        .orderBy(asc(playlists.id), asc(playlistSets.position));

      return Object.values(
        Arr.groupBy(rows, ({ playlistId }) => playlistId)
      ).map((members): ListeningGroup => ({
        holdsSet: members.some((member) => member.setId === setId),
        name: members[0].name,
        sets: members
          .filter((member) => member.setId !== setId)
          .slice(0, GROUP_SETS)
          .map(({ channel, title }) => ({ channel, title })),
      }));
    });

    // A Playlist's name is its Person's own words, so this answer is asked for apart from the
    // shared one, stored under the Person alone, and logged without its content.
    const runPersonal = Effect.fn("SetRuns.personal")(function* runPersonalTags(
      facts: ProposalSet,
      personId: string
    ) {
      const { proposeForPerson } = proposer;

      if (!proposeForPerson) {
        return;
      }

      const { stored } = yield* runJob(
        facts.id,
        `tags:${personId}`,
        undefined,
        (claim) =>
          Effect.gen(function* proposePersonalTags() {
            const groups = yield* readGroups(personId, facts.id);
            const input = yield* proposalInput(facts);

            const answer = yield* checkedAnswer(
              facts,
              proposeForPerson({ ...input, groups }),
              PersonalTagProposalSchema
            );

            return yield* db.transaction((tx) =>
              Effect.gen(function* storePersonal() {
                if (!(yield* settleJob(tx, claim))) {
                  return null;
                }

                yield* storePersonalTags(tx, {
                  personId,
                  setId: facts.id,
                  tags: answer.tags,
                });

                return true;
              })
            );
          })
      );

      if (stored !== null) {
        yield* options.announce(facts.id, personId);
      }
    });

    const runAllTags = Effect.fn("SetRuns.allTags")(function* runAllTags(
      facts: ProposalSet
    ) {
      const result = yield* runTags(facts).pipe(logged("tags"));

      if (result.outcome === "stored") {
        yield* options.announce(facts.id);
      }

      if (
        proposer.proposeForPerson &&
        (result.outcome === "stored" || result.outcome === "already-stored")
      ) {
        for (const { personId } of yield* listeners(facts.id)) {
          yield* runPersonal(facts, personId).pipe(logged("personal-tags"));
        }
      }
    });

    const runOwnTitle = Effect.fn("SetRuns.ownTitle")(function* runOwnTitle(
      facts: ProposalSet
    ) {
      if (!hasTitle(facts)) {
        return;
      }

      const result = yield* runTitle(facts).pipe(logged("title"));

      if (result.outcome === "stored") {
        yield* options.announce(facts.id);
      }
    });

    /** Which runs of a Set are still to do, so a read of a finished Set starts nothing. */
    const dueRuns = Effect.fn("SetRuns.dueRuns")(function* dueRuns(id: string) {
      // bounded-read: a Set has two jobs, and one more for the Host's Playlists.
      const jobs = yield* db
        .select({ job: setJobs.job, settledAt: setJobs.settledAt })
        .from(setJobs)
        .where(eq(setJobs.setId, id));

      const settled = new Set(
        jobs.filter(({ settledAt }) => settledAt !== null).map(({ job }) => job)
      );

      const tags =
        proposer.configured &&
        (!settled.has("tags") ||
          (proposer.proposeForPerson !== undefined &&
            (yield* listeners(id)).some(
              ({ personId }) => !settled.has(`tags:${personId}`)
            )));

      return { tags, title: reviser.configured && !settled.has("title") };
    });

    /** The runs that are out, and whether somebody asked for the same one again meanwhile. */
    const running = new Map<string, { askedAgain: boolean }>();

    /** Starts one run of a Set in the background, or has the one that is out start it again. */
    const startRun = <E>(
      id: string,
      run: "tags" | "title",
      work: (facts: ProposalSet) => Effect.Effect<void, E>
    ) =>
      Effect.suspend(() => {
        const key = `${run}:${id}`;
        const current = running.get(key);

        if (current) {
          current.askedAgain = true;

          return Effect.void;
        }

        const started = { askedAgain: false };
        running.set(key, started);

        return permits
          .withPermits(1)(
            Effect.flatMap(readFacts(id), (read) =>
              read ? work(read.facts) : Effect.void
            )
          )
          .pipe(
            withWideEvent({ job: "set-runs", run, set: id }, options.logging),
            Effect.interruptible,
            Effect.ensuring(Effect.sync(() => running.delete(key))),
            Effect.andThen(
              Effect.suspend(() =>
                started.askedAgain ? startRuns(id) : Effect.void
              )
            ),
            Effect.ignore({ log: "Warn", message: "set runs failed" }),
            Effect.forkIn(scope)
          );
      }).pipe(Effect.uninterruptible);

    /**
     * Starts a Set's unfinished runs after the answer that called it. A read calls it too, so a run
     * a restart stopped starts again. The title needs only the source's words. Tags wait while
     * Versos is being asked, since the Tracklist is evidence, and else use what is known.
     */
    const startRuns: (id: string) => Effect.Effect<void> = Effect.fn(
      "SetRuns.start"
    )(
      function* startRuns(id: string) {
        if (!proposer.configured && !reviser.configured) {
          return;
        }

        const due = yield* dueRuns(id);

        if (!due.tags && !due.title) {
          return;
        }

        const read = yield* readFacts(id);

        if (read?.ready !== true) {
          return;
        }

        if (due.title) {
          yield* startRun(id, "title", runOwnTitle);
        }

        if (due.tags && !(versos.configured && (yield* isBeingAsked(id)))) {
          yield* startRun(id, "tags", runAllTags);
        }
      },
      Effect.provideService(Database, db),
      // The Set is saved and readable whether or not its runs start.
      Effect.ignore({ log: "Warn", message: "set runs did not start" })
    );

    const isSettled = Effect.fn("SetRuns.isSettled")(function* isSettled(
      setId: string,
      job: SetJob
    ) {
      const [row] = yield* db
        .select({ settledAt: setJobs.settledAt })
        .from(setJobs)
        .where(and(eq(setJobs.setId, setId), eq(setJobs.job, job)))
        .limit(1);

      return row !== undefined && row.settledAt !== null;
    });

    /** Asks for a Set's tags and stores them in a transaction that it then takes back. */
    const previewTags = Effect.fn("SetRuns.previewTags")(function* previewTags(
      facts: ProposalSet
    ) {
      const answer = yield* proposeTags(facts);

      return yield* db
        .transaction((tx) =>
          Effect.gen(function* previewProposal() {
            const newTags = yield* storeProposal(
              tx,
              facts.id,
              answer,
              textOf(facts)
            );

            const tags = (yield* readSetTags([facts.id]).pipe(
              Effect.provideService(Database, tx)
            )).get(facts.id);

            return yield* new DryRun({
              newTags,
              preview: tags,
            });
          })
        )
        .pipe(
          Effect.catchTag("DryRun", ({ newTags, preview }) =>
            Effect.succeed({ newTags, preview })
          )
        );
    });

    const tagsNow = Effect.fn("SetRuns.tagsNow")(function* tagsNow(
      { facts, ready }: { facts: ProposalSet; ready: boolean },
      { again = false, dryRun = false }: AskedRun
    ) {
      if (!proposer.configured || !ready) {
        return {
          outcome: proposer.configured
            ? ("not-ready" as const)
            : ("not-configured" as const),
        };
      }

      if (!dryRun) {
        const { outcome, stored } = yield* runTags(facts, {
          again,
          asked: true,
        });

        return { newTags: stored ?? [], outcome };
      }

      if (!again && (yield* isSettled(facts.id, "tags"))) {
        return { outcome: "already-stored" as const };
      }

      return { outcome: "planned" as const, ...(yield* previewTags(facts)) };
    }, logged("tags"));

    const titleNow = Effect.fn("SetRuns.titleNow")(function* titleNow(
      facts: ProposalSet,
      { again = false, dryRun = false }: AskedRun
    ) {
      if (!reviser.configured || !hasTitle(facts)) {
        return {
          outcome: reviser.configured
            ? ("not-ready" as const)
            : ("not-configured" as const),
        };
      }

      if (!dryRun) {
        const { outcome } = yield* runTitle(facts, { again, asked: true });

        return { outcome };
      }

      if (!again && (yield* isSettled(facts.id, "title"))) {
        return { outcome: "already-stored" as const };
      }

      return {
        clean: yield* previewTitle(db, facts.id, yield* readTitle(facts)),
        outcome: "planned" as const,
      };
    }, logged("title"));

    /**
     * The Host's own run of one Set, which answers once it is done. It ignores the attempt limit;
     * `again` runs a finished job once more. The Host's decisions and corrections stay either way.
     */
    const runNow = Effect.fn("SetRuns.now")(
      function* runNow(id: string, asked: AskedRun) {
        const read = yield* readFacts(id);

        if (!read) {
          return yield* new LibraryError({
            message: "Set not found.",
            statusCode: 404,
          });
        }

        const tags: TagsNow = yield* tagsNow(read, asked);
        const title: TitleNow = yield* titleNow(read.facts, asked);

        if (tags.outcome === "stored" || title.outcome === "stored") {
          yield* options.announce(id);
        }

        if (tags.outcome === "stored") {
          yield* startRuns(id);
        }

        const stored = tags.preview ?? (yield* readSetTags([id])).get(id);

        const [row] = yield* db
          .select({ artist: sets.artistLine, title: sets.cleanTitle })
          .from(sets)
          .where(eq(sets.id, id))
          .limit(1);

        const clean = title.clean === undefined ? row : title.clean;

        return {
          artistLine: clean?.artist ?? null,
          autoTags: stored?.autoTags ?? [],
          cleanTitle: clean?.title ?? null,
          newTags: tags.newTags ?? [],
          suggestedAutoTags: stored?.suggestedAutoTags ?? [],
          tags: tags.outcome,
          title: title.outcome,
        } satisfies AutoTagRun;
      },
      Effect.provideService(Database, db),
      asLibraryError("Could not work out this Set's tags.")
    );

    return { runNow, startRuns };
  }
);

export type SetRuns = Effect.Success<ReturnType<typeof makeSetRuns>>;
