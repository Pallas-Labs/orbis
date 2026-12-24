#if !os(tvOS)
  import Foundation
  import MetricKit
  import OrbisKit

  /// The reports of iOS 26 and macOS 26. Not on the main actor: MetricKit calls `didReceive` on a
  /// queue of its own.
  final class PayloadMetrics: NSObject, MXMetricManagerSubscriber, Sendable {
    private let outbox: AppMetricsOutbox

    init(outbox: AppMetricsOutbox) {
      self.outbox = outbox
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
      let reports = payloads.compactMap(Self.daily)
      Task { [outbox] in await outbox.add(reports) }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
      let reports = payloads.flatMap(Self.diagnostics)
      Task { [outbox] in await outbox.add(reports) }
    }

    private static func daily(_ payload: MXMetricPayload) -> AppMetricsReport? {
      // With no build to name, the numbers compare with nothing.
      guard let metaData = payload.metaData else { return nil }
      return AppMetricsReport(
        source: source(metaData, version: payload.latestApplicationVersion),
        period: period(payload.timeStampBegin, payload.timeStampEnd),
        multipleVersions: payload.includesMultipleApplicationVersions, day: values(payload))
    }

    private static func diagnostics(_ payload: MXDiagnosticPayload) -> [AppMetricsReport] {
      let period = period(payload.timeStampBegin, payload.timeStampEnd)
      let crashes = (payload.crashDiagnostics ?? []).map { crash in
        AppMetricsReport(
          source: source(crash.metaData, version: crash.applicationVersion), period: period,
          crash: .init(
            signal: crash.signal?.intValue, exceptionType: crash.exceptionType?.intValue))
      }
      let hangs = (payload.hangDiagnostics ?? []).compactMap { hang in
        AppMetricsReport.Hang(ms: hang.hangDuration.inMilliseconds).map {
          AppMetricsReport(
            source: source(hang.metaData, version: hang.applicationVersion), period: period, hang: $0)
        }
      }
      // The outbox keeps the newest few, so a run of hangs must not push out a crash.
      return hangs + crashes
    }

    private static func source(_ metaData: MXMetaData, version: String) -> AppMetricsReport.Source {
      .init(
        version: version, build: metaData.applicationBuildVersion,
        osVersion: AppMetricsReport.Source.osVersion(fromMetaData: metaData.osVersion),
        device: metaData.deviceType)
    }

    /// `DateInterval` traps on an end before its start.
    private static func period(_ begin: Date, _ end: Date) -> DateInterval {
      DateInterval(start: begin, end: max(begin, end))
    }

    private static func values(_ payload: MXMetricPayload) -> AppMetricValues {
      var values = AppMetricValues()
      if let time = payload.applicationTimeMetrics {
        values[.foregroundSeconds] = time.cumulativeForegroundTime.inSeconds
        values[.backgroundSeconds] = time.cumulativeBackgroundTime.inSeconds
        values[.backgroundAudioSeconds] = time.cumulativeBackgroundAudioTime.inSeconds
      }
      values[.cpuSeconds] = payload.cpuMetrics?.cumulativeCPUTime.inSeconds
      values[.gpuSeconds] = payload.gpuMetrics?.cumulativeGPUTime.inSeconds
      if let network = payload.networkTransferMetrics {
        values[.cellularDownBytes] = network.cumulativeCellularDownload.inBytes
        values[.cellularUpBytes] = network.cumulativeCellularUpload.inBytes
        values[.wifiDownBytes] = network.cumulativeWifiDownload.inBytes
        values[.wifiUpBytes] = network.cumulativeWifiUpload.inBytes
      }
      values[.diskWriteBytes] = payload.diskIOMetrics?.cumulativeLogicalWrites.inBytes
      values[.peakMemoryBytes] = payload.memoryMetrics?.peakMemoryUsage.inBytes
      values[.pixelLuminance] = payload.displayMetrics?.averagePixelLuminance?.averageMeasurement.value
      if let launch = payload.applicationLaunchMetrics {
        values.setMedian(
          .launchMs, count: .launchCount, of: buckets(launch.histogrammedTimeToFirstDraw))
        values.setMedian(
          .prewarmedLaunchMs, count: .prewarmedLaunchCount,
          of: buckets(launch.histogrammedOptimizedTimeToFirstDraw))
        values.setMedian(
          .resumeMs, count: .resumeCount, of: buckets(launch.histogrammedApplicationResumeTime))
      }
      if let hangs = payload.applicationResponsivenessMetrics?.histogrammedApplicationHangTime {
        values.setTotal(.hangMs, count: .hangCount, of: buckets(hangs))
      }
      if let animation = payload.animationMetrics {
        values[.hitchMsPerSecond] = hitch(animation.hitchTimeRatio)
        values[.scrollHitchMsPerSecond] = hitch(animation.scrollHitchTimeRatio)
      }
      if let exits = payload.applicationExitMetrics { add(exits, to: &values) }
      return values
    }

    private static func hitch(_ ratio: Measurement<Unit>) -> Double {
      AppMetricValues.hitchMsPerSecond(ratio.value, unit: ratio.unit.symbol)
    }

    private static func add(_ exits: MXAppExitMetric, to values: inout AppMetricValues) {
      let foreground = exits.foregroundExitData
      values[.foregroundMemoryExits] = Double(foreground.cumulativeMemoryResourceLimitExitCount)
      values[.foregroundWatchdogExits] = Double(foreground.cumulativeAppWatchdogExitCount)
      values[.foregroundCrashes] = Double(
        foreground.cumulativeBadAccessExitCount + foreground.cumulativeAbnormalExitCount
          + foreground.cumulativeIllegalInstructionExitCount)
      let background = exits.backgroundExitData
      values[.backgroundMemoryExits] = Double(background.cumulativeMemoryResourceLimitExitCount)
      values[.backgroundCPUExits] = Double(background.cumulativeCPUResourceLimitExitCount)
      values[.backgroundPressureExits] = Double(background.cumulativeMemoryPressureExitCount)
      values[.backgroundWatchdogExits] = Double(background.cumulativeAppWatchdogExitCount)
      values[.backgroundCrashes] = Double(
        background.cumulativeBadAccessExitCount + background.cumulativeAbnormalExitCount
          + background.cumulativeIllegalInstructionExitCount)
    }

    private static func buckets(_ histogram: MXHistogram<UnitDuration>) -> [AppMetricValues.Bucket] {
      histogram.bucketEnumerator.compactMap { $0 as? MXHistogramBucket<UnitDuration> }.map {
        .init(
          start: $0.bucketStart.inMilliseconds, end: $0.bucketEnd.inMilliseconds,
          count: $0.bucketCount)
      }
    }
  }
#endif
