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
    // A journey whose settings live in memory keeps no library either: nothing it does may outlive
    // the launch.
    let model = AppModel(
      settings: settings, recentStore: .standard,
      copies: settings is MemoryClientSettings
        ? nil : LibraryCopyStore(directory: LibraryCopyStore.deviceDirectory))
    #if canImport(UIKit)
      readKeyAgain(for: model, on: UIApplication.protectedDataDidBecomeAvailableNotification)
    #endif
    followNetwork(for: model)
    startCovers(for: model)
    return model
  }()

  /// Decodes the covers at the top of Home as soon as the kept library is read, so the first frame
  /// can draw them.
  private static func startCovers(for model: AppModel) {
    guard case .loaded(let sets) = model.library else { return }
    let home = HomeSelection(library: sets, visible: sets, heavyRotation: model.heavyRotation)
    let rails = [home.continueRail, home.heavyRotation, home.recentlyFiled].flatMap { $0.prefix(3) }
    ArtworkPrefetch.start(
      [home.lead.flatMap(SetPresentation.pageArtwork)].compactMap(\.self)
        + rails.compactMap { $0.artworkUrl.flatMap(URL.init(string:)) })
  }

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
