import { Schema } from "effect";

const SafeInteger = Schema.Int;
const Sequence = SafeInteger.check(Schema.isGreaterThanOrEqualTo(0));
const Finite = Schema.NullOr(Schema.Finite);

const HttpStatus = SafeInteger.check(
  Schema.isBetween({ maximum: 599, minimum: 100 })
);

const State = Schema.Literals([
  "idle",
  "loading",
  "playing",
  "paused",
  "interrupted",
  "failed",
]);

const WaitingReason = Schema.Literals([
  "none",
  "minimizingStalls",
  "evaluatingBufferingRate",
  "noItem",
  "interstitial",
  "other",
]);

const ErrorValue = Schema.Struct({
  code: SafeInteger,
  domain: Schema.Literals([
    "url",
    "avFoundation",
    "coreMedia",
    "osStatus",
    "other",
  ]),
});

const Access = Schema.Struct({
  bytesTransferred: SafeInteger,
  downloadedDuration: Finite,
  indicatedBitrate: Finite,
  observedBitrate: Finite,
  stalls: SafeInteger,
  transferDuration: Finite,
});

const NetworkPath = Schema.Literals([
  "wifi",
  "cellular",
  "wired",
  "other",
  "none",
]);

const Network = Schema.Struct({
  constrained: Schema.Boolean,
  expensive: Schema.Boolean,
  path: NetworkPath,
});

const Snapshot = Schema.Struct({
  access: Schema.optionalKey(Access),
  actualTime: Finite,
  bufferEmpty: Schema.Boolean,
  bufferFull: Schema.Boolean,
  bufferRanges: Schema.Array(
    Schema.Struct({ duration: Finite, start: Finite })
  ).check(Schema.isMaxLength(8)),
  carPlay: Schema.optionalKey(Schema.Boolean),
  displayedTime: Finite,
  duration: Finite,
  itemState: Schema.Literals(["none", "unknown", "ready", "failed"]),
  likelyToKeepUp: Schema.Boolean,
  network: Schema.optionalKey(Network),
  pendingSeek: Finite,
  playbackGeneration: Sequence,
  rate: Finite,
  seekID: Sequence,
  seekInFlight: Schema.Boolean,
  sessionReady: Schema.Boolean,
  setId: Schema.optionalKey(Schema.String.check(Schema.isMaxLength(128))),
  state: State,
  waitingReason: WaitingReason,
});

const Empty = Schema.Record(Schema.String, Schema.Never);

const Event = Schema.Union([
  Schema.Struct({
    command: Schema.Struct({
      _0: Schema.Struct({
        kind: Schema.Literals([
          "play",
          "pause",
          "toggle",
          "seek",
          "nextCue",
          "previousCue",
          "skipForward",
          "skipBackward",
          "stop",
          "reload",
        ]),
        origin: Schema.Literals([
          "app",
          "systemRemote",
          "internalOperation",
          "automatic",
          "unknown",
        ]),
        target: Finite,
      }),
    }),
  }),
  Schema.Struct({
    state: Schema.Struct({ _0: Schema.Struct({ from: State, to: State }) }),
  }),
  Schema.Struct({
    seekResult: Schema.Struct({
      _0: Schema.Struct({
        actual: Finite,
        duration: Finite,
        finished: Schema.Boolean,
        seekID: Sequence,
        target: Finite,
      }),
    }),
  }),
  Schema.Struct({ sample: Empty }),
  Schema.Struct({
    waiting: Schema.Struct({ _0: Schema.Struct({ reason: WaitingReason }) }),
  }),
  Schema.Struct({ stalled: Empty }),
  Schema.Struct({ stallUnrecovered: Empty }),
  Schema.Struct({
    discontinuity: Schema.Struct({
      _0: Schema.Struct({
        gap: Finite,
        mediaDelta: Finite,
        rate: Finite,
        wallDelta: Finite,
      }),
    }),
  }),
  Schema.Struct({
    timeJumped: Schema.Struct({
      _0: Schema.Struct({
        actual: Finite,
        seekID: Schema.optionalKey(Sequence),
      }),
    }),
  }),
  Schema.Struct({
    buffer: Schema.Struct({
      _0: Schema.Struct({
        reason: Schema.Literals(["ready", "waiting", "stalled"]),
      }),
    }),
  }),
  Schema.Struct({
    access: Schema.Struct({ _0: Schema.Struct({ metrics: Access }) }),
  }),
  Schema.Struct({
    session: Schema.Struct({
      _0: Schema.Struct({
        phase: Schema.Literals([
          "startRequested",
          "ready",
          "failed",
          "endRequested",
          "ended",
        ]),
        playbackGeneration: Sequence,
        requestID: Sequence,
      }),
    }),
  }),
  Schema.Struct({
    item: Schema.Struct({
      _0: Schema.Struct({
        error: Schema.optionalKey(ErrorValue),
        phase: Schema.Literals(["installed", "ready", "failed"]),
      }),
    }),
  }),
  Schema.Struct({
    ended: Schema.Struct({
      _0: Schema.Struct({
        actual: Finite,
        expected: Finite,
        premature: Schema.Boolean,
        reason: Schema.optionalKey(Schema.Literals(["repeated"])),
      }),
    }),
  }),
  Schema.Struct({
    interruption: Schema.Struct({
      _0: Schema.Struct({
        phase: Schema.Literals(["began", "ended"]),
        shouldResume: Schema.Boolean,
      }),
    }),
  }),
  Schema.Struct({
    route: Schema.Struct({
      _0: Schema.Struct({
        reason: Schema.Literals(["oldDeviceUnavailable", "other"]),
      }),
    }),
  }),
  Schema.Struct({ reset: Empty }),
  Schema.Struct({
    activation: Schema.Struct({
      _0: Schema.Struct({
        generation: Sequence,
        phase: Schema.Literals([
          "began",
          "intentChanged",
          "accepted",
          "superseded",
          "failed",
          "cancelled",
        ]),
        requestDuration: Finite,
        target: Finite,
        wantsSound: Schema.Boolean,
      }),
    }),
  }),
  Schema.Struct({ error: Schema.Struct({ _0: ErrorValue }) }),
  Schema.Struct({
    playHeld: Schema.Struct({
      _0: Schema.Struct({
        reason: Schema.Literals([
          "isCheckingResume",
          "pendingSeek",
          "seeking",
          "sessionNotReady",
          "itemNeedsReload",
          "activationPending",
        ]),
      }),
    }),
  }),
  Schema.Struct({
    soundStarted: Schema.Struct({
      _0: Schema.Struct({ msSinceCommand: Finite }),
    }),
  }),
  Schema.Struct({
    download: Schema.Struct({
      _0: Schema.Union([
        Schema.Struct({ phase: Schema.Literal("tapped") }),
        Schema.Struct({
          ms: Finite,
          phase: Schema.Literal("answered"),
          /** Absent when no HTTP response arrived. */
          status: Schema.optionalKey(HttpStatus),
        }),
        Schema.Struct({
          capsule: Schema.Literals(["queued", "downloading", "failed"]),
          phase: Schema.Literal("shown"),
        }),
      ]),
    }),
  }),
  Schema.Struct({
    scrub: Schema.Struct({
      _0: Schema.Union([
        Schema.Struct({ phase: Schema.Literal("began") }),
        Schema.Struct({
          dragMs: Finite,
          phase: Schema.Literal("ended"),
          valueChanges: Sequence,
        }),
      ]),
    }),
  }),
  Schema.Struct({
    api: Schema.Struct({
      _0: Schema.Struct({
        bytes: Schema.optionalKey(Sequence),
        ms: Finite,
        notModified: Schema.optionalKey(Schema.Boolean),
        outcome: Schema.Literals([
          "ok",
          "httpError",
          "transport",
          "timeout",
          "cancelled",
        ]),
        /** The route template only: never an id, token or address. */
        route: Schema.Literals([
          "PUT /queue/active",
          "GET /queue",
          "POST /sets/:id/audio/download",
          "GET /sets",
          "GET /playlists",
          "GET /collections",
          "GET /heavy-rotation",
        ]),
        /** Absent when no HTTP response arrived. */
        status: Schema.optionalKey(HttpStatus),
      }),
    }),
  }),
  Schema.Struct({
    appOpened: Schema.Struct({
      _0: Schema.Struct({
        /** The result of reading the sign-in key. */
        key: Schema.Literals(["found", "none", "unavailable"]),
        librarySource: Schema.Literals(["disk", "network", "none"]),
        msToLibrary: Schema.optionalKey(Finite),
        start: Schema.Literals(["cold", "warm"]),
      }),
    }),
  }),
  Schema.Struct({
    audioCache: Schema.Struct({
      _0: Schema.Struct({
        bytes: Sequence,
        result: Schema.Literals([
          "hit",
          "partial",
          "miss",
          "prefetched",
          "evicted",
        ]),
        secondsAhead: Schema.optionalKey(Finite),
      }),
    }),
  }),
  Schema.Struct({
    filter: Schema.Struct({
      _0: Schema.Struct({
        results: Sequence,
        tags: Schema.Struct({
          artist: Sequence,
          kind: Sequence,
          scene: Sequence,
          series: Sequence,
          sound: Sequence,
          tempo: Sequence,
          vibe: Sequence,
        }),
      }),
    }),
  }),
  Schema.Struct({
    network: Schema.Struct({
      _0: Network,
    }),
  }),
  Schema.Struct({
    opened: Schema.Struct({
      _0: Schema.Struct({
        from: Schema.Literals([
          "home",
          "library",
          "playlist",
          "collection",
          "search",
          "queue",
          "tag",
          "creator",
          "carPlay",
        ]),
      }),
    }),
  }),
  Schema.Struct({
    setLeft: Schema.Struct({
      _0: Schema.Struct({
        reason: Schema.Literals(["finished", "skipped", "replaced", "stopped"]),
        secondsHeard: Finite,
      }),
    }),
  }),
  Schema.Struct({
    surface: Schema.Struct({
      _0: Schema.Struct({
        phase: Schema.Literals(["connected", "disconnected"]),
        surface: Schema.Literals(["carPlay", "phone", "tv", "mac", "desktop"]),
      }),
    }),
  }),
]);

const MetadataString = Schema.String.check(Schema.isMaxLength(64));

/** A sequence range `(afterSequence, throughSequence]` that a run will never deliver. */
const LostRange = Schema.Struct({
  afterSequence: Sequence,
  throughSequence: Sequence,
}).check(
  Schema.makeFilter((range) => range.throughSequence > range.afterSequence)
);

export const PlaybackDiagnosticsBatch = Schema.Struct({
  afterSequence: Sequence,
  entries: Schema.Array(
    Schema.Struct({
      event: Event,
      sequence: Sequence.check(Schema.isGreaterThan(0)),
      snapshot: Snapshot,
      uptime: Finite,
      wallTime: Schema.Finite.check(
        Schema.isBetween({ maximum: 18_446_744_073_709, minimum: 0 })
      ),
    })
  ).check(Schema.isMaxLength(32)),
  lost: Schema.optionalKey(
    Schema.Array(LostRange).check(Schema.isMaxLength(32))
  ),
  metadata: Schema.Struct({
    appBuild: MetadataString,
    appVersion: MetadataString,
    /** The app that sent the batch: absent for the Apple app, `rune` for the Rune desktop app. */
    client: Schema.optionalKey(Schema.Literal("rune")),
    osName: MetadataString,
    osVersion: MetadataString,
  }),
  runId: Schema.String.check(
    Schema.isPattern(
      /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu
    )
  ),
  schemaVersion: Schema.Literal(1),
  throughSequence: Sequence,
}).check(
  Schema.makeFilter((batch) => {
    if (
      batch.throughSequence < batch.afterSequence ||
      (batch.entries.length === 0 && (batch.lost ?? []).length === 0)
    ) {
      return false;
    }

    let previous = batch.afterSequence;

    for (const entry of batch.entries) {
      if (
        entry.sequence <= previous ||
        entry.sequence > batch.throughSequence
      ) {
        return false;
      }

      previous = entry.sequence;
    }

    return true;
  })
);

export type PlaybackDiagnosticsPayload = typeof PlaybackDiagnosticsBatch.Type;

export type PlaybackLoss = typeof LostRange.Type;

/**
 * The ranges the relay writes as `playback.loss`: only those the client declares, because only
 * the client knows what it evicted or what the Group refused. A gap between batches is not a
 * loss, since a batch the collector stored can still lack its acknowledgement.
 */
export const playbackLosses = (
  batch: PlaybackDiagnosticsPayload
): readonly PlaybackLoss[] => batch.lost ?? [];

export const PlaybackDiagnosticsReceipt = Schema.Struct({
  accepted: Sequence,
  rejected: Sequence,
});

export const decodePlaybackDiagnosticsBatch = Schema.decodeUnknownSync(
  PlaybackDiagnosticsBatch,
  { onExcessProperty: "error" }
);
