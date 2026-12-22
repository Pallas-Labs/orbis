import Foundation
import OrbisKit

/// The app's one on-device audio page cache. The flag is read here so the off path never
/// creates a store or touches the cache directory.
///
/// `AppModel` clears it on sign-out and when a Set is deleted or its retained audio is removed:
/// - `signOut()`: `AudioCache.clear()`
/// - `remove(_:)`, after `deleteSet` succeeds: `AudioCache.remove(setId:)`
/// Writes from a loader carry the epoch it started under; a clear or removal moves that epoch on,
/// so a page a stalled stream asks to store afterwards is dropped rather than left behind.
/// Playback faults inside the loader fall back to the direct URL once; store faults are treated
/// as cache misses.
enum AudioCache {
  /// The cache and Set generations a loader writes under. A page write is accepted only while
  /// both still match, so it cannot undo a clear or a removal that happened after the loader
  /// started.
  struct WriteEpoch: Sendable, Equatable {
    fileprivate let cache: UInt64
    fileprivate let set: UInt64
  }

  private actor Coordinator {
    private var cacheEpoch: UInt64 = 0
    private var setEpochs: [String: UInt64] = [:]

    func epoch(for setId: String) -> WriteEpoch {
      WriteEpoch(cache: cacheEpoch, set: setEpochs[setId] ?? 0)
    }

    func write(
      page: Int, of key: SparseAudioStore.Key, data: Data, store: SparseAudioStore,
      epoch: WriteEpoch
    ) async -> Bool {
      guard epoch.cache == cacheEpoch, epoch.set == (setEpochs[key.setId] ?? 0) else {
        return false
      }
      return (try? await store.write(page: page, of: key, data: data)) ?? false
    }

    func clear(_ store: SparseAudioStore) async {
      cacheEpoch &+= 1
      try? await store.clear()
    }

    func remove(setId: String, from store: SparseAudioStore) async {
      setEpochs[setId, default: 0] &+= 1
      try? await store.remove(setId: setId)
    }
  }

  private static let coordinator = Coordinator()

  static var isEnabled: Bool {
    #if DEBUG
      if let override = debugOverrideEnabled { return override }
    #endif
    return Flags.client.getBooleanValue(.audioCache)
  }

  static var store: SparseAudioStore? {
    #if DEBUG
      if let debugStore { return debugStore }
    #endif
    return defaultStore
  }

  private static let defaultStore: SparseAudioStore? = {
    guard isEnabled else { return nil }
    do {
      return try SparseAudioStore()
    } catch {
      return nil
    }
  }()

  #if DEBUG
    nonisolated(unsafe) static var debugOverrideEnabled: Bool?
    nonisolated(unsafe) static var debugStore: SparseAudioStore?
    nonisolated(unsafe) static var debugDirectory: URL?
  #endif

  private static var cacheDirectory: URL {
    #if DEBUG
      if let debugDirectory { return debugDirectory }
    #endif
    return SparseAudioStore.defaultDirectory()
  }

  /// Removes a cache folder left by a build where the flag was on. Runs at launch before any
  /// playback, and only while the flag is off.
  static func prepare() {
    guard !isEnabled else { return }
    let directory = cacheDirectory
    Task.detached(priority: .utility) {
      if FileManager.default.fileExists(atPath: directory.path) {
        try? FileManager.default.removeItem(at: directory)
      }
    }
  }

  /// The epoch a loader writes under for one Set.
  static func writeEpoch(for setId: String) async -> WriteEpoch {
    await coordinator.epoch(for: setId)
  }

  /// Stores one fetched page unless a clear or that Set's removal happened since `epoch`.
  static func write(
    page: Int, of key: SparseAudioStore.Key, data: Data, store: SparseAudioStore,
    epoch: WriteEpoch
  ) async -> Bool {
    await coordinator.write(page: page, of: key, data: data, store: store, epoch: epoch)
  }

  /// Drops the whole cache, for sign-out. Works even while the flag is off.
  static func clear() {
    if let store {
      Task { await coordinator.clear(store) }
      return
    }
    let directory = cacheDirectory
    Task.detached(priority: .utility) {
      if FileManager.default.fileExists(atPath: directory.path) {
        try? FileManager.default.removeItem(at: directory)
      }
    }
  }

  /// Drops one Set's cached audio, for Set deletion or retained-audio removal. Works even while
  /// the flag is off.
  static func remove(setId: String) {
    if let store {
      Task { await coordinator.remove(setId: setId, from: store) }
      return
    }
    let directory = cacheDirectory
    Task.detached(priority: .utility) {
      guard FileManager.default.fileExists(atPath: directory.path),
        let store = try? SparseAudioStore(directory: directory)
      else { return }
      try? await store.remove(setId: setId)
    }
  }
}
