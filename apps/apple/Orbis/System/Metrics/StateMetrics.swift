#if !os(tvOS)
  import Foundation
  import MetricKit
  import Observation
  import OrbisKit
  import StateReporting

  #if canImport(UIKit)
    import UIKit
  #else
    import AppKit
  #endif

  /// The reports of iOS 27 and macOS 27, which also split some metrics by what the app was doing.
  @available(iOS 27, macOS 27, *)
  @MainActor
  final class StateMetrics {
    /// Never rename it or an `AppActivity`: a new name starts a new series. Never give it metadata:
    /// a domain reused with another metadata type crashes.
    private static let domain: StateReportingDomain = "app.orbis.activity"

    private let manager = MetricManager(enabledStateReportingDomains: [StateMetrics.domain])
    private let reporter = StateReporter.reporter(for: StateMetrics.domain.rawValue)
    private let model: AppModel

    init(model: AppModel, outbox: AppMetricsOutbox) {
      self.model = model
      Task {
        for await report in manager.metricReports {
          await outbox.add([Self.daily(report)].compactMap(\.self))
        }
      }
      Task {
        for await report in manager.diagnosticReports {
          await outbox.add([Self.diagnostic(report)].compactMap(\.self))
        }
      }
      followActivity()
    }

    // MARK: What the app is doing

    /// Follows the player and the screen as they change, with no timer. The first look waits for a
    /// task, because the session starts before `UIApplication` exists.
    private func followActivity() {
      Task {
        for await _ in Observations({ @MainActor [model] in model.audioPlayer.state.wantsSound }) {
          reportActivity()
        }
      }
      for name in Self.screenChanges {
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.reportActivity() }
        }
      }
    }

    /// Reporting the state the app is already in changes nothing.
    private func reportActivity() {
      let activity = AppActivity(
        wantsSound: model.audioPlayer.state.wantsSound, isOnScreen: Self.isOnScreen)
      reporter.reportTransition(to: activity?.rawValue)
    }

    #if canImport(UIKit)
      private static let screenChanges = [
        UIScene.didActivateNotification, UIScene.didEnterBackgroundNotification,
        UIScene.didDisconnectNotification,
      ]

      /// Whether the phone shows Orbis. CarPlay's own scene does not count: the phone can be locked.
      private static var isOnScreen: Bool {
        UIApplication.shared.connectedScenes.contains { scene in
          scene.session.role == .windowApplication
            && [.foregroundActive, .foregroundInactive].contains(scene.activationState)
        }
      }
    #else
      private static let screenChanges = [NSApplication.didChangeOcclusionStateNotification]

      /// Whether any part of a window can be seen.
      private static var isOnScreen: Bool {
        NSApplication.shared.occlusionState.contains(.visible)
      }
    #endif

    // MARK: Reports

    private static func daily(_ report: MetricReport) -> AppMetricsReport? {
      // With no build to name, the numbers compare with nothing.
      guard let environment = report.environment, !report.intervalEntries.isEmpty else { return nil }
      return AppMetricsReport(
        source: .init(
          version: environment.latestApplicationVersion, build: environment.applicationBuildVersion,
          osVersion: osVersion(environment.osVersion), device: environment.deviceType),
        period: report.timeRange,
        multipleVersions: environment.includesMultipleApplicationVersions,
        day: values(report.intervalEntries.fullDayEntry.values),
        states: report.stateEntries.compactMap { entry in
          activity(in: [entry.state]).flatMap {
            .init(state: $0, seconds: entry.state.duration.inSeconds, values: values(entry.values))
          }
        },
        stateLimitExceeded: environment.hasExceededStateLimit)
    }

    private static func diagnostic(_ report: DiagnosticReport) -> AppMetricsReport? {
      let environment = report.environment
      let source = AppMetricsReport.Source(
        version: environment.applicationVersion, build: environment.applicationBuildVersion,
        osVersion: osVersion(environment.osVersion), device: environment.deviceType)
      let state = activity(in: environment.states)
      switch report.result {
      case .crash(let crash):
        return AppMetricsReport(
          source: source, period: report.timeRange,
          crash: .init(
            signal: crash.signal, exceptionType: crash.exceptionType,
            category: crash.terminationCategory.flatMap(category), state: state))
      case .hang(let hang):
        return AppMetricsReport.Hang(ms: hang.hangDuration.inMilliseconds, state: state).map {
          AppMetricsReport(source: source, period: report.timeRange, hang: $0)
        }
      default:
        return nil
      }
    }

    private static func osVersion(_ version: OSVersion) -> String {
      AppMetricsReport.Source.osVersion(number: version.number, build: version.buildNumber)
    }

    private static func activity(in states: [MetricManager.ReportedState]) -> AppActivity? {
      states.first { $0.domain == domain.rawValue }.flatMap { AppActivity(rawValue: $0.label) }
    }

    private static func category(
      _ category: CrashDiagnostic.TerminationCategory
    ) -> AppMetricsReport.Crash.Category? {
      switch category {
      case .badAccess: .badAccess
      case .abnormal: .abnormal
      case .illegalInstruction: .illegalInstruction
      case .watchdog: .watchdog
      case .taskTimeout: .taskTimeout
      case .fileLock: .fileLock
      default: nil
      }
    }

    private static func values(_ results: [MetricResult]) -> AppMetricValues {
      var values = AppMetricValues()
      for result in results { add(result, to: &values) }
      return values
    }

    private static func add(_ result: MetricResult, to values: inout AppMetricValues) {
      switch result {
      case .cpuTime(let metric): values[.cpuSeconds] = metric.value.inSeconds
      case .gpuTime(let metric): values[.gpuSeconds] = metric.value.inSeconds
      case .totalWiFiDownload(let metric): values[.wifiDownBytes] = metric.value.inBytes
      case .totalWiFiUpload(let metric): values[.wifiUpBytes] = metric.value.inBytes
      case .logicalDiskWrites(let metric): values[.diskWriteBytes] = metric.value.inBytes
      case .timeToFirstDraw(let metric):
        values.setMedian(.launchMs, count: .launchCount, of: buckets(metric.histogram))
      case .optimizedTimeToFirstDraw(let metric):
        values.setMedian(
          .prewarmedLaunchMs, count: .prewarmedLaunchCount, of: buckets(metric.histogram))
      case .applicationResumeTime(let metric):
        values.setMedian(.resumeMs, count: .resumeCount, of: buckets(metric.histogram))
      case .hangTime(let metric):
        values.setTotal(.hangMs, count: .hangCount, of: buckets(metric.histogram))
      case .hitchTime(let metric):
        values[.hitchMsPerSecond] = metric.ratio.value
      case .foregroundTermination(let exits):
        values[.foregroundMemoryExits] = Double(exits.memoryLimitTerminationCount)
        values[.foregroundWatchdogExits] = Double(exits.watchdogTerminationCount)
        values[.foregroundCrashes] = Double(
          exits.badAccessTerminationCount + exits.abnormalTerminationCount
            + exits.illegalInstructionTerminationCount)
      case .backgroundTermination(let exits):
        values[.backgroundMemoryExits] = Double(exits.memoryLimitTerminationCount)
        values[.backgroundCPUExits] = Double(exits.highCPUTerminationCount)
        values[.backgroundPressureExits] = Double(exits.systemPressureTerminationCount)
        values[.backgroundWatchdogExits] = Double(exits.watchdogTerminationCount)
        values[.backgroundCrashes] = Double(
          exits.badAccessTerminationCount + exits.abnormalTerminationCount
            + exits.illegalInstructionTerminationCount)
      #if os(iOS)
        // The Mac has none of these.
        case .totalForegroundTime(let metric): values[.foregroundSeconds] = metric.value.inSeconds
        case .totalBackgroundTime(let metric): values[.backgroundSeconds] = metric.value.inSeconds
        case .totalBackgroundAudioTime(let metric):
          values[.backgroundAudioSeconds] = metric.value.inSeconds
        case .totalCellularDownload(let metric): values[.cellularDownBytes] = metric.value.inBytes
        case .totalCellularUpload(let metric): values[.cellularUpBytes] = metric.value.inBytes
        case .peakMemory(let metric): values[.peakMemoryBytes] = metric.value.inBytes
        case .pixelLuminance(let metric): values[.pixelLuminance] = metric.value.average.value
      #endif
      default: break
      }
    }

    private static func buckets(_ histogram: Histogram<UnitDuration>) -> [AppMetricValues.Bucket] {
      histogram.buckets.map {
        .init(
          start: $0.lowerBound.inMilliseconds, end: $0.upperBound.inMilliseconds, count: $0.count)
      }
    }
  }
#endif
