import type { PlaylistImport, SetAnalysis } from "@orbis/contracts";
import type { ChangeTopic } from "@orbis/contracts/http-api";
import { SetCaller } from "@orbis/contracts/http-api";
import { and, eq } from "drizzle-orm";
import { Context, Effect, Layer, Option, PubSub, Scope } from "effect";
import { HttpServerResponse } from "effect/http";

import { AdminError, issueSignInCode } from "../admin.js";
import type { AlarmSlot } from "../alarm-scheduler.js";
import type { makeAppMetricsRelay } from "../app-metrics.js";
import type { makeApprovalRequests } from "../approval-requests.js";
import type { makeAttemptLimiter } from "../attempt-limiter.js";
import { Audio } from "../audio-service.js";
import type { AudioFile } from "../audio-service.js";
import { readSetTags } from "../auto-tags.js";
import type { BuildInfo } from "../build-info.js";
import type { DatabaseStartupError } from "../db/database.js";
import { playlistEditors, playlists } from "../db/schema.js";
import { Database } from "../db/service.js";
import type { ObservedMove } from "../download-state.js";
import { asLibraryError, LibraryError } from "../errors.js";
import { readTrustRegistry } from "../identity.js";
import { Library } from "../library.js";
import type { LoggingOptions } from "../logging.js";
import { Metadata } from "../metadata.js";
import type { PlaylistTrack } from "../metadata.js";
import type {
  PlaybackDiagnosticsOptions,
  makePlaybackDiagnosticsRelay,
} from "../playback-diagnostics.js";
import { PlaylistImporter } from "../playlist-importer.js";
import type { PlaylistImporterOptions } from "../playlist-importer.js";
import type { PresenceJournal } from "../presence-journal.js";
import { Presence } from "../presence.js";
import type { PresenceOptions } from "../presence.js";
import { QueueSignals } from "../queue-signals.js";
import { readSetAnalysis, storeSetAnalysis } from "../set-analysis.js";
import { makeSetRuns } from "../set-runs.js";
import type { TagProposer } from "../tag-proposer.js";
import type { TitleReviser } from "../title-reviser.js";
import { trustOperation } from "../trust-storage.js";
import type { Versos } from "../versos.js";
import { resolveVisiblePerson, resolveVisibleSet } from "../visibility.js";
import { makeSaveSet } from "./save-set.js";
import {
  ownDevices,
  tooManyAttemptsFailure,
  fromAdminError,
  missingPlaylist,
} from "./support.js";

export interface PortableAppOptions {
  audio: Layer.Layer<Audio, LibraryError, Library>;
  audioResponse: (
    file: AudioFile,
    range: string | undefined,
    setId: string,
    personId: string,
    query: URLSearchParams
  ) => HttpServerResponse.HttpServerResponse;
  releaseAudio: (id: string) => Effect.Effect<void, LibraryError, Database>;
  streamSecret: Buffer;
  database: Layer.Layer<Database, DatabaseStartupError>;
  trustPath?: string | undefined;
  logging?: LoggingOptions;
  playbackDiagnostics?: PlaybackDiagnosticsOptions;
  recordKeyUse?: boolean;
  metadata?: Layer.Layer<Metadata>;
  /** How long after a Playback Position report a Person still counts as listening. */
  presenceWindowMs?: number;
  presence?: PresenceOptions & { journal?: Layer.Layer<PresenceJournal> };
  playlistImports?: Pick<PlaylistImporterOptions, "heartbeat" | "retry">;
  /**
   * The path the public API answers under, such as `/api` behind the Worker, which strips
   * it before the Group sees a request. A share page puts it in its absolute image address.
   */
  publicApiPath?: string;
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
  /** Answers "propose tags for this Set". Without one, Sets stay untagged. */
  tagProposer?: Layer.Layer<TagProposer>;
  titleReviser?: Layer.Layer<TitleReviser>;
  /** Wakes the service to read a Set's details again after a read failed. */
  detailsAlarm?: AlarmSlot;
  /** Wakes the service for a Tracklist that Versos has not answered yet. */
  tracklistAlarm?: AlarmSlot;
  versos?: Layer.Layer<Versos>;
  /** Hears each Download move; a test records them as a trace of `SetDownload.tla`. */
  observeDownloadMoves?: (move: ObservedMove) => void;
  /** The build `GET /health` reports; the package version and an `unknown` commit by default. */
  build?: BuildInfo;
}

/** What `createPortableApp` reads from its options before any service is built. */
export interface RouteConfig {
  readonly approvalWaitMs: number;
  readonly approvals: ReturnType<typeof makeApprovalRequests>;
  readonly attempts: ReturnType<typeof makeAttemptLimiter>;
  readonly build: BuildInfo;
  readonly libraryOptions: NonNullable<Parameters<typeof Library.forPerson>[1]>;
  readonly options: PortableAppOptions;
  readonly presenceNow: () => number;
  readonly relayMetrics: ReturnType<typeof makeAppMetricsRelay>;
  readonly relayPlayback: ReturnType<typeof makePlaybackDiagnosticsRelay>;
  readonly signInCodeNow: () => number;
  readonly streamSecret: Buffer;
  readonly trustPath: string | undefined;
}

/** The services and helpers every route group shares, built once with the routes. */
export const makeRouteDeps = Effect.fn("App.routeDeps")(
  function* buildRouteDeps(config: RouteConfig) {
    const {
      attempts,
      libraryOptions,
      options,
      presenceNow,
      signInCodeNow,
      trustPath,
    } = config;

    const seesPerson = (personId: string) => (viewerId: string) =>
      Effect.sync(() => {
        if (viewerId === personId) {
          return true;
        }

        try {
          resolveVisiblePerson(
            readTrustRegistry(trustPath).store.people,
            viewerId,
            personId
          );

          return true;
        } catch {
          return false;
        }
      });

    const personSummary = (id: string) => {
      const { people } = readTrustRegistry(trustPath).store;
      const person = people.find((candidate) => candidate.id === id);

      return { id, username: person?.username ?? id };
    };

    const trustCall = <A>(action: (storePath: string) => A) =>
      trustOperation(() => {
        if (trustPath === undefined || trustPath === "") {
          throw new AdminError(500, "The trust store is unavailable.");
        }

        return action(trustPath);
      }).pipe(Effect.mapError(({ cause }) => fromAdminError(cause)));

    const issueCodeFor = (personId: string) =>
      Effect.map(
        trustCall((storePath) =>
          issueSignInCode(storePath, personId, signInCodeNow())
        ),
        (issued) => HttpServerResponse.jsonUnsafe(issued, { status: 201 })
      );

    // An unknown code or secret counts as a failed sign-in attempt, and the
    // attempt that takes a client over the limit already answers 429.
    const failedApproval = (client: string, message: string) =>
      attempts.signInAttempt(client)
        ? tooManyAttemptsFailure()
        : new LibraryError({ message, statusCode: 404 });

    const library = yield* Library;
    const db = yield* Database;
    const presence = yield* Presence;
    const audio = yield* Audio;
    const metadata = yield* Metadata;
    const scope = yield* Scope.Scope;
    const signals = yield* QueueSignals;

    // Every open `/events` stream reads this hub. A `changed` entry decides its own
    // recipients when delivered; `access` makes each stream recheck its key.
    const changes = yield* PubSub.unbounded<
      | {
          readonly kind: "changed";
          readonly topic: ChangeTopic;
          readonly reaches: (viewerId: string) => Effect.Effect<boolean>;
        }
      | {
          readonly kind: "playlistImport";
          readonly personId: string;
          readonly playlistImport: PlaylistImport;
        }
      | { readonly kind: "access" }
    >();

    const announce = (
      topic: ChangeTopic,
      reaches: (viewerId: string) => Effect.Effect<boolean>
    ) => PubSub.publish(changes, { kind: "changed", reaches, topic });

    const recheckAccess = () => PubSub.publish(changes, { kind: "access" });

    const readsSet = (setId: string) => (viewerId: string) =>
      resolveVisibleSet({
        id: setId,
        people: readTrustRegistry(trustPath).store.people,
        personId: viewerId,
      }).pipe(
        Effect.provideService(Database, db),
        Effect.as(true),
        Effect.orElseSucceed(() => false)
      );

    const recordAnalysis = (setId: string, analysis: SetAnalysis) =>
      storeSetAnalysis(setId, analysis).pipe(
        Effect.provideService(Database, db),
        Effect.tap((outcome) =>
          outcome === "stored" ? announce("set", readsSet(setId)) : Effect.void
        ),
        Effect.orDie
      );

    const announceForCaller = Effect.fn("App.announceForCaller")(
      function* announceCallerChange(
        topic: ChangeTopic,
        reaches: (
          personId: string
        ) => (viewerId: string) => Effect.Effect<boolean>
      ) {
        const caller = yield* SetCaller;
        yield* announce(topic, reaches(caller.person.id));
      }
    );

    const setRuns = yield* makeSetRuns({
      announce: (setId, personId) =>
        announce(
          "set",
          personId === undefined ? readsSet(setId) : ownDevices(personId)
        ),
      logging: options.logging,
    });

    const saveSet = yield* makeSaveSet({
      detailsAlarm: options.detailsAlarm,
      logging: options.logging,
      startRuns: setRuns.startRuns,
      tracklistAlarm: options.tracklistAlarm,
    });

    const { recordMetadata, autoDownloadSaved } = saveSet;

    /** One Set as its page shows it to the caller. */
    const setPage = Effect.fn("App.setPage")(function* readSetPage(id: string) {
      const caller = yield* SetCaller;
      const set = yield* (yield* Library).find(id);

      const [analysis, setTags] = yield* Effect.all(
        [readSetAnalysis(id), readSetTags([id], caller.person.id)],
        { concurrency: 1 }
      ).pipe(Effect.provideService(Database, db));

      const tags = setTags.get(id);

      return {
        ...set,
        analysis,
        rejectedAutoTags: tags?.rejectedAutoTags ?? [],
        suggestedAutoTags: tags?.suggestedAutoTags ?? [],
      };
    });

    // A request that reads a Person's Library builds that Person's service for itself.
    const libraryOf = (personId: string, settings?: typeof libraryOptions) =>
      Library.forPerson(personId, settings).pipe(
        Effect.provideService(Database, db)
      );

    const withLibraryOf =
      (personId: string, settings?: typeof libraryOptions) =>
      <A, E, R>(effect: Effect.Effect<A, E, R>) =>
        Effect.flatMap(libraryOf(personId, settings), (personal) =>
          Effect.provideService(effect, Library, personal)
        );

    const importTrack = Effect.fn("PlaylistImport.saveTrack")(
      function* importTrack(personId: string, track: PlaylistTrack) {
        const person = readTrustRegistry(trustPath).store.people.find(
          (candidate) => candidate.id === personId && !candidate.removed
        );

        if (!person) {
          return yield* Effect.fail(
            new LibraryError({
              message: "The Person who started this import was removed.",
              statusCode: 404,
            })
          );
        }

        const personal = yield* Library;

        const saved = yield* personal
          .save({ tags: [], title: "", url: track.url })
          .pipe(
            Effect.catchIf(
              (error) => error.statusCode === 409,
              () => personal.findByUrl(track.url)
            )
          );

        const known =
          saved.titleEditedByUser || saved.metadataState === "enriched";

        // A long playlist must not ask Versos about all its Sets at once, so each waits its turn.
        return yield* autoDownloadSaved(
          known
            ? saved
            : yield* recordMetadata(saved, personal, track.metadata, "in-turn"),
          person
        );
      },
      (effect, personId) =>
        effect.pipe(
          withLibraryOf(personId, libraryOptions),
          asLibraryError("Could not save a track of the playlist.")
        )
    );

    const importer = Context.get(
      yield* Layer.buildWithScope(
        PlaylistImporter.layer({
          ...options.playlistImports,
          publish: (personId, playlistImport) =>
            PubSub.publish(changes, {
              kind: "playlistImport",
              personId,
              playlistImport,
            }).pipe(
              Effect.andThen(announce("library", ownDevices(personId))),
              Effect.andThen(announce("playlist", seesPerson(personId))),
              Effect.asVoid
            ),
          saveTrack: importTrack,
        }),
        scope
      ),
      PlaylistImporter
    );

    const visibleFriend = Effect.fn("App.visibleFriend")(
      function* resolveFriend(id: string) {
        const caller = yield* SetCaller;
        const { people } = readTrustRegistry(trustPath).store;

        return yield* Effect.try({
          catch: (error) =>
            error instanceof LibraryError
              ? error
              : new LibraryError({
                  message: "Could not read People.",
                  statusCode: 500,
                }),
          try: () => resolveVisiblePerson(people, caller.person.id, id),
        });
      }
    );

    const mutuallyVisibleFriend = Effect.fn("App.mutuallyVisibleFriend")(
      function* resolveMutualVisibility(id: string) {
        const caller = yield* SetCaller;
        const target = yield* visibleFriend(id);
        const { people } = readTrustRegistry(trustPath).store;
        yield* Effect.try({
          catch: (error) =>
            error instanceof LibraryError ? error : missingPlaylist(),
          try: () => resolveVisiblePerson(people, target.id, caller.person.id),
        });

        return target;
      }
    );

    const editablePlaylistOwner = Effect.fn("App.editablePlaylistOwner")(
      function* resolveEditablePlaylist(id: string, personId: string) {
        const [owned] = yield* db
          .select({ id: playlists.id })
          .from(playlists)
          .where(and(eq(playlists.id, id), eq(playlists.creatorId, personId)))
          .limit(1);

        if (owned) {
          return personId;
        }

        const [editor] = yield* db
          .select({ creatorId: playlistEditors.creatorId })
          .from(playlistEditors)
          .where(
            and(
              eq(playlistEditors.playlistId, id),
              eq(playlistEditors.editorId, personId)
            )
          )
          .limit(1);

        if (!editor) {
          return yield* Effect.fail(missingPlaylist());
        }

        yield* mutuallyVisibleFriend(editor.creatorId);

        const [playlist] = yield* db
          .select({ collaborative: playlists.collaborative })
          .from(playlists)
          .where(
            and(eq(playlists.id, id), eq(playlists.creatorId, editor.creatorId))
          )
          .limit(1);

        if (playlist?.collaborative !== true) {
          return yield* Effect.fail(missingPlaylist());
        }

        return editor.creatorId;
      }
    );

    const presenceFor = Effect.fn("App.presenceFor")(function* readPresence(
      viewerId: string
    ) {
      const { people } = readTrustRegistry(trustPath).store;
      const now = presenceNow();
      const found = [];

      for (const person of people) {
        const target = Option.getOrUndefined(
          Option.liftThrowable(resolveVisiblePerson)(
            people,
            viewerId,
            person.id
          )
        );

        if (target === undefined) {
          continue;
        }

        const setId = yield* presence
          .currentSetFor(target.id, now)
          .pipe(Effect.orElseSucceed(() => null));

        if (setId === null) {
          continue;
        }

        const [set] = yield* Effect.gen(function* hydratePresence() {
          const personal = yield* Library;

          return yield* personal.byIds([setId]);
        }).pipe(
          withLibraryOf(target.id),
          Effect.orElseSucceed(() => [])
        );

        if (set) {
          found.push({
            personId: target.id,
            set,
            username: target.username,
          });
        }
      }

      return found;
    });

    // The key is already gone, so a failed clear is logged: the next settle sweeps the
    // rows and the lease bounds how long the stale Presence can show.
    const clearRevokedPresence = (keyId: string) =>
      presence.revokeKey(keyId).pipe(
        Effect.catchTag("LibraryError", (failure) =>
          Effect.logWarning("revoked key presence not cleared").pipe(
            Effect.annotateLogs({ cause: failure.message })
          )
        ),
        Effect.andThen(recheckAccess())
      );

    return {
      ...config,
      ...saveSet,
      ...setRuns,
      announce,
      announceForCaller,
      audio,
      changes,
      clearRevokedPresence,
      db,
      editablePlaylistOwner,
      failedApproval,
      importer,
      issueCodeFor,
      library,
      libraryOf,
      metadata,
      mutuallyVisibleFriend,
      personSummary,
      presence,
      presenceFor,
      readsSet,
      recheckAccess,
      recordAnalysis,
      scope,
      seesPerson,
      setPage,
      signals,
      trustCall,
      visibleFriend,
      withLibraryOf,
    };
  }
);

export type RouteDeps = Effect.Success<ReturnType<typeof makeRouteDeps>>;
