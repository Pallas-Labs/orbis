import Foundation
import OrbisKit

/// The app's one on-device audio page cache. The flag is read here so the off path never
/// creates a store or touches the cache directory.
///
/// `AppModel` clears it on sign-out and when a Set is deleted or its retained audio is removed
/// (PAL-4295 follow-up; those hooks are not wired in this slice):
/// - `signOut()`, after `audioPlayer.stop()`: `AudioCache.clear()`
/// - `remove(_:)`, after `deleteSet` succeeds: `AudioCache.remove(setId: removed.id)`
/// Playback faults inside the loader fall back to the direct URL once; store faults are treated
/// as cache misses.
enum AudioCache {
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

  /// Drops the whole cache, for sign-out. Works even while the flag is off.
  static func clear() {
    #if DEBUG
      if let debugStore {
        Task { try? await debugStore.clear() }
        return
      }
    #endif
    if let defaultStore {
      Task { try? await defaultStore.clear() }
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
    #if DEBUG
      if let debugStore {
        Task { try? await debugStore.remove(setId: setId) }
        return
      }
    #endif
    if let defaultStore {
      Task { try? await defaultStore.remove(setId: setId) }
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
