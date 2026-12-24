#if canImport(UIKit)
  import UIKit

  /// Time in the background while no sound plays. The audio background mode covers an app that
  /// sounds; once the sound stops, iOS suspends it. This asks for the short time iOS gives any app,
  /// about 30 seconds.
  @MainActor
  final class BackgroundTime {
    /// While wanted sound is silent: nothing else could bring it back on a locked phone.
    static let sound = BackgroundTime("Bring the sound back")
    /// While a Playback Position is on its way to the service.
    static let place = BackgroundTime("Save the place")
    /// While a sign-out empties the device's search.
    static let search = BackgroundTime("Empty the search")

    private let name: String
    private init(_ name: String) { self.name = name }

    private var task = UIBackgroundTaskIdentifier.invalid

    /// Asks for the time while `isWanted`, and gives it back once it is not. Asking again changes
    /// nothing.
    func set(_ isWanted: Bool) {
      guard isWanted else { return end() }
      guard task == .invalid else { return }
      // iOS ends an app that still holds the time when it is up.
      task = UIApplication.shared.beginBackgroundTask(withName: name) {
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
