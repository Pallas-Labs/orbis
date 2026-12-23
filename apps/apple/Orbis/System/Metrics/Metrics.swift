#if !os(tvOS)
  import Foundation
  import MetricKit
  import Observation
  import OrbisKit

  /// Apple's own daily numbers for battery, speed and crashes, sent to Orbis's telemetry
  /// (PAL-4560). MetricKit has no tvOS version, so the TV has none of this.
  @MainActor
  enum Metrics {
    /// The one source of reports in this process: two would split them at random. Held for as long
    /// as the app runs, because MetricKit delivers nothing to one that is gone.
    private static var source: AnyObject?

    static func start(for model: AppModel) {
      guard source == nil else { return }
      let outbox = AppMetricsOutbox(directory: AppMetricsOutbox.deviceDirectory)
      if #available(iOS 27, macOS 27, *) {
        source = StateMetrics(model: model, outbox: outbox)
      } else {
        let payloads = PayloadMetrics(outbox: outbox)
        MXMetricManager.shared.add(payloads)
        source = payloads
      }
      Task {
        for await client in Observations({ @MainActor in model.client }) {
          await outbox.use(client)
        }
      }
    }
  }

  extension AppMetricsReport.Source {
    init(version: String, build: String, osVersion: String, device: String) {
      #if os(iOS)
        let osName = "iOS"
      #else
        let osName = "macOS"
      #endif
      self.init(
        appVersion: version, appBuild: build, osName: osName, osVersion: osVersion, device: device)
    }
  }

  extension Measurement where UnitType == UnitDuration {
    var inSeconds: Double { converted(to: .seconds).value }
    var inMilliseconds: Double { converted(to: .milliseconds).value }
  }

  extension Measurement where UnitType == UnitInformationStorage {
    var inBytes: Double { converted(to: .bytes).value }
  }
#endif
