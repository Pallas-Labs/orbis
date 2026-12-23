import type { AppMetricsPayload } from "@orbis/contracts/http-api";

import {
  bool,
  double,
  integer,
  makeCollectorRelay,
  nanoTime,
  text,
} from "./playback-diagnostics.js";
import type {
  Attribute,
  PlaybackDiagnosticsOptions,
} from "./playback-diagnostics.js";

type Report = AppMetricsPayload["reports"][number];

type StateEntry = NonNullable<Report["states"]>[number];

type Values = NonNullable<Report["usage"]> & NonNullable<Report["speed"]>;

const attributeNames: Record<keyof Values, string> = {
  backgroundAudioSeconds: "app.background_audio_s",
  backgroundCPUExits: "app.exit.background_cpu",
  backgroundCrashes: "app.exit.background_crash",
  backgroundMemoryExits: "app.exit.background_memory",
  backgroundPressureExits: "app.exit.background_pressure",
  backgroundSeconds: "app.background_s",
  backgroundWatchdogExits: "app.exit.background_watchdog",
  cellularDownBytes: "app.cellular_down_bytes",
  cellularUpBytes: "app.cellular_up_bytes",
  cpuSeconds: "app.cpu_s",
  diskWriteBytes: "app.disk_write_bytes",
  foregroundCrashes: "app.exit.foreground_crash",
  foregroundMemoryExits: "app.exit.foreground_memory",
  foregroundSeconds: "app.foreground_s",
  foregroundWatchdogExits: "app.exit.foreground_watchdog",
  gpuSeconds: "app.gpu_s",
  hangCount: "app.hang_count",
  hangMs: "app.hang_ms",
  hitchMsPerSecond: "app.hitch_ms_per_s",
  launchCount: "app.launch_count",
  launchMs: "app.launch_ms",
  peakMemoryBytes: "app.peak_memory_bytes",
  pixelLuminance: "app.pixel_luminance_apl",
  prewarmedLaunchCount: "app.launch_prewarmed_count",
  prewarmedLaunchMs: "app.launch_prewarmed_ms",
  resumeCount: "app.resume_count",
  resumeMs: "app.resume_ms",
  scrollHitchMsPerSecond: "app.scroll_hitch_ms_per_s",
  wifiDownBytes: "app.wifi_down_bytes",
  wifiUpBytes: "app.wifi_up_bytes",
};

const metricNames = Object.entries(attributeNames);

/** A value the report lacks gets no attribute: a 0 in SigNoz is a measured 0. */
const valueAttributes = (values: Partial<Values>): Attribute[] => {
  const present = new Map(Object.entries(values));

  return metricNames.flatMap(([key, name]) => {
    const value = present.get(key);

    return value === undefined ? [] : [double(name, value)];
  });
};

const stateAttribute = (state: StateEntry["state"] | undefined) =>
  state === undefined ? [] : [text("app.state", state)];

const severities = {
  ERROR: 17,
  INFO: 9,
  WARN: 13,
};

const recordsFor = (report: Report) => {
  const record = (
    name: string,
    attributes: readonly Attribute[],
    severity: keyof typeof severities = "INFO"
  ) => ({
    attributes: [
      text("event.name", name),
      text("orbis.report_id", report.id),
      integer("app.period_begin", Math.floor(report.begin / 1000)),
      integer("app.period_end", Math.floor(report.end / 1000)),
      bool("app.multiple_versions", report.multipleVersions),
      ...attributes,
    ],
    body: { stringValue: name },
    severityNumber: severities[severity],
    severityText: severity,
    timeUnixNano: nanoTime(report.end),
  });

  const { crash, hang, speed, usage } = report;

  return [
    ...(usage ? [record("app.daily_usage", valueAttributes(usage))] : []),
    ...(speed ? [record("app.daily_speed", valueAttributes(speed))] : []),
    ...(report.states ?? []).map(({ seconds, state, values }) =>
      record("app.daily_state", [
        ...stateAttribute(state),
        double("app.state_s", seconds),
        bool("app.state_limit_exceeded", report.stateLimitExceeded ?? false),
        ...valueAttributes(values),
      ])
    ),
    ...(crash
      ? [
          record(
            "app.crash",
            [
              ...stateAttribute(crash.state),
              ...(crash.signal === undefined
                ? []
                : [integer("app.crash.signal", crash.signal)]),
              ...(crash.exceptionType === undefined
                ? []
                : [integer("app.crash.exception_type", crash.exceptionType)]),
              ...(crash.category === undefined
                ? []
                : [text("app.crash.category", crash.category)]),
            ],
            "ERROR"
          ),
        ]
      : []),
    ...(hang
      ? [
          record(
            "app.hang",
            [...stateAttribute(hang.state), double("app.hang_ms", hang.ms)],
            "WARN"
          ),
        ]
      : []),
  ];
};

/** One resource per report, because each names the build, system and device it measured. */
const logsFor = (batch: AppMetricsPayload, environment: string) => ({
  resourceLogs: batch.reports.map((report) => ({
    resource: {
      attributes: [
        text("service.namespace", "orbis"),
        text("service.name", "orbis-apple"),
        text("service.version", report.source.appVersion),
        text("app.build_id", report.source.appBuild),
        text("os.name", report.source.osName),
        text("os.version", report.source.osVersion),
        text("device.model.identifier", report.source.device),
        text("deployment.environment.name", environment),
      ],
    },
    scopeLogs: [
      {
        logRecords: recordsFor(report),
        scope: { name: "orbis.metrics", version: "1" },
      },
    ],
  })),
});

/** The daily MetricKit numbers, apart from playback diagnostics so neither fills the other. */
export const makeAppMetricsRelay = (options?: PlaybackDiagnosticsOptions) =>
  makeCollectorRelay(options, { logsFor, name: "Metrics" });
