#if !os(tvOS)
  import CryptoKit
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
      Task { await follow(model, with: outbox) }
    }

    /// Tells the outbox who is signed in, for as long as the app runs. While the key cannot be read
    /// it says nothing, so the outbox holds what arrives.
    static func follow(_ model: AppModel, with outbox: AppMetricsOutbox) async {
      // Remembered from its start: a sign-in may have ended before its key is seen here.
      var hasTriedSignIn = false
      let changes = Observations({ @MainActor in
        (client: model.client, isKeyUnreadable: model.isKeyUnreadable, isSigningIn: model.isSigningIn)
      })
      for await now in changes {
        if now.isSigningIn { hasTriedSignIn = true }
        if let client = now.client {
          await outbox.signedIn(client, owner: owner(of: client), isNewSignIn: hasTriedSignIn)
        } else if !now.isKeyUnreadable {
          await outbox.signedOut()
        }
      }
    }

    /// A digest of the service and the key, as for the kept library, so the file never holds the key.
    private static func owner(of client: OrbisClient) -> String {
      let identity = Data("\(client.address.absoluteString)\n\(client.token)".utf8)
      return SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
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
