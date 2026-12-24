import { Schema } from "effect";

/** The largest body the route reads. The app keeps and sends at most this much. */
export const APP_METRICS_MAX_BYTES = 32_768;

const Amount = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Count = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));
const amount = Schema.optionalKey(Amount);
const count = Schema.optionalKey(Count);
const Text = Schema.String.check(Schema.isMaxLength(64));

const EpochMillis = Schema.Finite.check(
  Schema.isBetween({ maximum: 18_446_744_073_709, minimum: 0 })
);

/** What the app was doing. Fixed names only: never an id or a title. */
const State = Schema.Literals([
  "playingInBackground",
  "playingOnScreen",
  "browsing",
]);

const RunTime = {
  backgroundAudioSeconds: amount,
  backgroundSeconds: amount,
  foregroundSeconds: amount,
};

const UsageExits = {
  backgroundCPUExits: count,
  backgroundMemoryExits: count,
  backgroundPressureExits: count,
  foregroundMemoryExits: count,
};

const SpeedExits = {
  backgroundCrashes: count,
  backgroundWatchdogExits: count,
  foregroundCrashes: count,
  foregroundWatchdogExits: count,
};

const Smoothness = {
  hangCount: count,
  hangMs: amount,
  hitchMsPerSecond: amount,
};

const Usage = Schema.Struct({
  ...RunTime,
  ...UsageExits,
  cellularDownBytes: amount,
  cellularUpBytes: amount,
  cpuSeconds: amount,
  diskWriteBytes: amount,
  gpuSeconds: amount,
  peakMemoryBytes: amount,
  pixelLuminance: amount,
  wifiDownBytes: amount,
  wifiUpBytes: amount,
});

const Speed = Schema.Struct({
  ...Smoothness,
  ...SpeedExits,
  launchCount: count,
  launchMs: amount,
  prewarmedLaunchCount: count,
  prewarmedLaunchMs: amount,
  resumeCount: count,
  resumeMs: amount,
  scrollHitchMsPerSecond: amount,
});

/** The metrics MetricKit splits by state. CPU, memory and network are not among them. */
const StateValues = Schema.Struct({
  ...RunTime,
  ...Smoothness,
  ...SpeedExits,
  ...UsageExits,
});

const Report = Schema.Struct({
  begin: EpochMillis,
  crash: Schema.optionalKey(
    Schema.Struct({
      category: Schema.optionalKey(
        Schema.Literals([
          "badAccess",
          "abnormal",
          "illegalInstruction",
          "watchdog",
          "taskTimeout",
          "fileLock",
        ])
      ),
      exceptionType: Schema.optionalKey(Schema.Int),
      signal: Schema.optionalKey(Schema.Int),
      state: Schema.optionalKey(State),
    })
  ),
  end: EpochMillis,
  hang: Schema.optionalKey(
    Schema.Struct({ ms: Amount, state: Schema.optionalKey(State) })
  ),
  id: Schema.String.check(
    Schema.isPattern(
      /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu
    )
  ),
  /** The period covers more than one version of the app. */
  multipleVersions: Schema.Boolean,
  /** What the report measured. The build that sends it can be newer. */
  source: Schema.Struct({
    appBuild: Text,
    appVersion: Text,
    device: Text,
    osName: Text,
    osVersion: Text,
  }),
  speed: Schema.optionalKey(Speed),
  /** The app used more states than MetricKit counts, so `states` is not the whole day. */
  stateLimitExceeded: Schema.optionalKey(Schema.Boolean),
  states: Schema.optionalKey(
    Schema.Array(
      Schema.Struct({ seconds: Amount, state: State, values: StateValues })
    ).check(Schema.isMaxLength(3))
  ),
  usage: Schema.optionalKey(Usage),
}).check(
  Schema.makeFilter(
    ({ begin, crash, end, hang, speed, states, usage }) =>
      end >= begin &&
      [crash, hang, speed, states, usage].some((part) => part !== undefined)
  )
);

export const AppMetricsBatch = Schema.Struct({
  reports: Schema.Array(Report).check(
    Schema.isMinLength(1),
    Schema.isMaxLength(8)
  ),
  schemaVersion: Schema.Literal(1),
});

export type AppMetricsPayload = typeof AppMetricsBatch.Type;

export const decodeAppMetricsBatch = Schema.decodeUnknownSync(AppMetricsBatch, {
  onExcessProperty: "error",
});
