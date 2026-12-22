import Network
import os

/// Whether the device has a network now, as the system tells it.
final class NetworkPath: Sendable {
  static let shared = NetworkPath()

  private let monitor = NWPathMonitor()
  /// True until the system says otherwise, so a slow first answer holds nothing up.
  private let online = OSAllocatedUnfairLock(initialState: true)

  private init() {
    monitor.pathUpdateHandler = { [online] path in
      online.withLock { $0 = path.status != .unsatisfied }
    }
    monitor.start(queue: DispatchQueue(label: "orbis.network-path"))
  }

  func isOnline() -> Bool { online.withLock { $0 } }
}
