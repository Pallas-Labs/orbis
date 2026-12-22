#if canImport(UIKit)
  import UIKit

  /// Time in the background while wanted sound is silent. The audio background mode covers an app
  /// that sounds; once the sound stops, iOS suspends it, and nothing could bring the sound back on a
  /// locked phone. This asks for the short time iOS gives any app, about 30 seconds.
  @MainActor
  final class BackgroundTime {
    static let shared = BackgroundTime()

    private var task = UIBackgroundTaskIdentifier.invalid

    /// Asks for the time while `isWanted`, and gives it back once it is not. Asking again changes
    /// nothing.
    func set(_ isWanted: Bool) {
      guard isWanted else { return end() }
      guard task == .invalid else { return }
      // iOS ends an app that still holds the time when it is up.
      task = UIApplication.shared.beginBackgroundTask(withName: "Bring the sound back") {
        MainActor.assumeIsolated { self.end() }
      }
    }

    private func end() {
      guard task != .invalid else { return }
      UIApplication.shared.endBackgroundTask(task)
      task = .invalid
    }
  }
#endif
