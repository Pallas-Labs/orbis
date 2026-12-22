import Foundation
import Synchronization

/// What the service last answered for the screens a launch shows, so the next launch opens on it.
/// A part the service has not answered yet is nil, which is not the same as an empty Library.
public struct LibraryCopy: Codable, Equatable, Sendable {
  public var sets: [SavedSet]?
  public var playlists: [Playlist]?
  public var queue: ListeningQueue?
  public var collections: [ListeningCollection]?
  public var heavyRotation: [SavedSet]?
  /// The ids of each Playlist's Sets, in Playlist order, for the Playlists whose members the
  /// service has sent. The Sets themselves are in `sets`.
  public var playlistMembers: [String: [String]]?
  /// By Set id, the newest places on this device that the service has not confirmed.
  public var unsentPlaces: [String: UnsentPlace]?

  public init() {}

  /// A Playlist's kept Sets, in Playlist order, or nil when its members were never kept. A Set no
  /// longer in the library is left out.
  public func members(ofPlaylist id: String) -> [SavedSet]? {
    guard let sets, let ids = playlistMembers?[id] else { return nil }
    let wanted = Set(ids)
    let byId = Dictionary(
      sets.lazy.filter { wanted.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
    return ids.compactMap { byId[$0] }
  }
}

/// A Playback Position from this device, until the service confirms it.
public struct UnsentPlace: Codable, Equatable, Sendable {
  public var seconds: Int
  /// The places the service may hold from this device: the last one it confirmed, and each one
  /// sent since that got no answer. Any other place there is another device's, and newer.
  public var fromHere: Set<Int>

  public init(seconds: Int, fromHere: Set<Int>) {
    self.seconds = seconds
    self.fromHere = fromHere
  }
}

/// Keeps one `LibraryCopy` on this device, for the one Person signed in at one service address.
///
/// Every touch of the file runs on one queue, so a read never sees half a write, and `erase`
/// returns only once an earlier write has landed and been removed. A file this build cannot use is
/// no copy: the service's next answer replaces it.
public final class LibraryCopyStore: Sendable {
  /// Raise it when the meaning of a stored field changes. A new optional field does not need it.
  static let version = 1

  /// The file: a copy, and whose it is. `owner` is a digest, never the key itself.
  private struct Stored: Codable, Equatable {
    let version: Int
    let owner: String
    let copy: LibraryCopy
  }

  private struct State {
    /// The newest copy asked for and not yet written. A later one replaces it.
    var waiting: Stored?
    /// What the file holds, so the same content is not written again.
    var written: Stored?
  }

  private let directory: URL
  private let file: URL
  private let disk = DispatchQueue(label: "app.orbis.library-copy", qos: .utility)
  private let state = Mutex(State())

  public init(directory: URL) {
    self.directory = directory
    file = directory.appending(path: "library.json")
  }

  /// Where the app keeps its copy. A TV's data other than settings is purgeable (ADR 0012).
  public static var deviceDirectory: URL {
    #if os(tvOS)
      let place = FileManager.SearchPathDirectory.cachesDirectory
    #else
      let place = FileManager.SearchPathDirectory.applicationSupportDirectory
    #endif
    return FileManager.default.urls(for: place, in: .userDomainMask)[0]
      .appending(path: "LibraryCopy", directoryHint: .isDirectory)
  }

  /// The copy kept for `owner`, or nil when there is none this build can use. A copy that belongs
  /// to anyone else is removed.
  public func read(owner: String) -> LibraryCopy? {
    disk.sync {
      guard let data = try? Data(contentsOf: file),
        let stored = try? JSONDecoder().decode(Stored.self, from: data),
        stored.version == Self.version
      else { return nil }
      guard stored.owner == owner else {
        remove()
        return nil
      }
      state.withLock { $0.written = stored }
      return stored.copy
    }
  }

  /// Keeps `copy` for `owner`, off the caller's thread. Copies asked for faster than the disk takes
  /// them become one write of the newest.
  public func write(_ copy: LibraryCopy, owner: String) {
    let isWriteQueued = state.withLock { state in
      defer { state.waiting = Stored(version: Self.version, owner: owner, copy: copy) }
      return state.waiting != nil
    }
    if !isWriteQueued { disk.async { self.writeWaiting() } }
  }

  /// Removes the copy, and drops one still waiting to be written.
  public func erase() {
    state.withLock { $0.waiting = nil }
    disk.sync { remove() }
  }

  private func remove() {
    state.withLock { $0.written = nil }
    try? FileManager.default.removeItem(at: directory)
  }

  private func writeWaiting() {
    let next = state.withLock { state -> Stored? in
      defer { state.waiting = nil }
      return state.waiting == state.written ? nil : state.waiting
    }
    // A write that fails, as on a full disk, leaves the last copy whole, and the next change tries
    // again.
    guard let next, let data = try? JSONEncoder().encode(next), (try? replaceFile(with: data)) != nil
    else { return }
    state.withLock { $0.written = next }
  }

  private func replaceFile(with data: Data) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    #if canImport(Darwin)
      var folder = directory
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try folder.setResourceValues(values)
      // Readable on a locked iPhone once it was unlocked after a restart, as the key is: CarPlay
      // opens Orbis there.
      try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    #else
      try data.write(to: file, options: .atomic)
    #endif
  }
}
