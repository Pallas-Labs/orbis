import Foundation
import Network
import OrbisDesign
import OrbisKit

#if canImport(UIKit)
  import UIKit
#endif

@MainActor
enum OrbisSession {
  static let model: AppModel = {
    let settings = ClientSettings.forCurrentProcess()
    // A journey whose settings live in memory keeps no library, no signed-out key and no covers
    // either: nothing it does may outlive the launch.
    if settings is MemoryClientSettings {
      ArtworkStore.folder = URL.temporaryDirectory.appending(
        path: "OrbisArtwork-\(UUID())", directoryHint: .isDirectory)
    }
    let model = AppModel(
      settings: settings, recentStore: .standard,
      copies: settings is MemoryClientSettings
        ? nil : LibraryCopyStore(directory: LibraryCopyStore.deviceDirectory),
      signedOutKeys: settings is MemoryClientSettings ? SignedOutMemory() : SignedOutKeychain())
    #if canImport(UIKit)
      readKeyAgain(for: model, on: UIApplication.protectedDataDidBecomeAvailableNotification)
    #endif
    followNetwork(for: model)
    #if !os(tvOS)
      if !(settings is MemoryClientSettings) { Metrics.start(for: model) }
    #endif
    return model
  }()

  /// Held for as long as the app runs: a monitor that is let go stops reporting.
  private static let network = NWPathMonitor()

  private static func followNetwork(for model: AppModel) {
    network.pathUpdateHandler = { path in
      let state = PlaybackDiagnostics.NetworkState(path)
      Task { await model.networkChanged(to: state) }
    }
    network.start(queue: .main)
  }

  /// Reads a key that was not readable each time `name` is posted, for as long as the app runs.
  static func readKeyAgain(for model: AppModel, on name: Notification.Name) {
    NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
      Task { await model.readKeyAgain() }
    }
  }
}
