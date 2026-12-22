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
  #endif

  /// Drops the whole cache, for sign-out.
  static func clear() {
    guard isEnabled, let store else { return }
    Task { try? await store.clear() }
  }

  /// Drops one Set's cached audio, for Set deletion or retained-audio removal.
  static func remove(setId: String) {
    guard isEnabled, let store else { return }
    Task { try? await store.remove(setId: setId) }
  }
}
