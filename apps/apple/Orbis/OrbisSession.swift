import Foundation

#if canImport(UIKit)
  import UIKit
#endif

@MainActor
enum OrbisSession {
  static let model: AppModel = {
    let model = AppModel(recentStore: .standard)
    #if canImport(UIKit)
      readKeyAgain(for: model, on: UIApplication.protectedDataDidBecomeAvailableNotification)
    #endif
    return model
  }()

  /// Reads a key that was not readable each time `name` is posted, for as long as the app runs.
  static func readKeyAgain(for model: AppModel, on name: Notification.Name) {
    NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
      Task { await model.readKeyAgain() }
    }
  }
}
