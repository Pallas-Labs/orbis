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

/// A Set that played to its end here, until the service confirms it.
public struct UnsentEnd: Codable, Equatable, Sendable {
  public let setId: String
  /// Its last place, and the ones the service may hold from this device.
  public var place: UnsentPlace

  public init(setId: String, place: UnsentPlace) {
    self.setId = setId
    self.place = place
  }
}

/// Keeps one `LibraryCopy` on this device, for the one Person signed in at one service address, and
/// beside it the places and the ends the service has not confirmed. Those have small files of their
/// own: with no network a Set that plays changes its place every 5 s, and the copy is hundreds of
/// kilobytes.
///
/// Every touch of the files runs on one queue, so a read never sees half a write, and `erase`
/// returns only once an earlier write has landed and been removed. A file this build cannot use is
/// no copy: the service's next answer replaces it.
public final class LibraryCopyStore: Sendable {
  /// Raise it when the meaning of a stored field changes. A new optional field does not need it.
  static let version = 1

  private let directory: URL
  private let disk = DispatchQueue(label: "app.orbis.library-copy", qos: .utility)
  private let library: KeptFile<LibraryCopy>
  private let places: KeptFile<[String: UnsentPlace]>
  private let ends: KeptFile<[UnsentEnd]>

  public init(directory: URL) {
    self.directory = directory
    library = KeptFile(directory.appending(path: "library.json"), disk: disk)
    places = KeptFile(directory.appending(path: "unsent-places.json"), disk: disk)
    ends = KeptFile(directory.appending(path: "unsent-ends.json"), disk: disk)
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
  public func read(owner: String) -> LibraryCopy? { library.read(owner: owner) }

  /// Keeps `copy` for `owner`, off the caller's thread. Copies asked for faster than the disk takes
  /// them become one write of the newest.
  public func write(_ copy: LibraryCopy, owner: String) { library.write(copy, owner: owner) }

  /// By Set id, the newest places on this device that the service has not confirmed.
  public func readUnsentPlaces(owner: String) -> [String: UnsentPlace] {
    places.read(owner: owner) ?? [:]
  }

  public func writeUnsentPlaces(_ unsent: [String: UnsentPlace], owner: String) {
    places.write(unsent, owner: owner)
  }

  /// The Sets that ended on this device and that the service has not confirmed, the oldest first.
  public func readUnsentEnds(owner: String) -> [UnsentEnd] { ends.read(owner: owner) ?? [] }

  public func writeUnsentEnds(_ unsent: [UnsentEnd], owner: String) {
    ends.write(unsent, owner: owner)
  }

  /// Removes the files, and drops what still waits to be written.
  public func erase() {
    library.dropWaiting()
    places.dropWaiting()
    ends.dropWaiting()
    disk.sync {
      library.remove()
      places.remove()
      ends.remove()
      try? FileManager.default.removeItem(at: directory)
    }
  }
}

/// One file of a `LibraryCopyStore`, and whose it is.
private final class KeptFile<Content: Codable & Equatable & Sendable>: Sendable {
  /// `owner` is a digest, never the key itself.
  private struct Stored: Codable, Equatable {
    let version: Int
    let owner: String
    let copy: Content
  }

  private struct State {
    /// The newest content asked for and not yet written. A later one replaces it.
    var waiting: Stored?
    /// What the file holds, so the same content is not written again.
    var written: Stored?
  }

  private let file: URL
  private let disk: DispatchQueue
  private let state = Mutex(State())

  init(_ file: URL, disk: DispatchQueue) {
    self.file = file
    self.disk = disk
  }

  func read(owner: String) -> Content? {
    disk.sync {
      guard let data = try? Data(contentsOf: file),
        let stored = try? JSONDecoder().decode(Stored.self, from: data),
        stored.version == LibraryCopyStore.version
      else { return nil }
      guard stored.owner == owner else {
        remove()
        return nil
      }
      state.withLock { $0.written = stored }
      return stored.copy
    }
  }

  func write(_ copy: Content, owner: String) {
    let isWriteQueued = state.withLock { state in
      defer {
        state.waiting = Stored(version: LibraryCopyStore.version, owner: owner, copy: copy)
      }
      return state.waiting != nil
    }
    if !isWriteQueued { disk.async { self.writeWaiting() } }
  }

  func dropWaiting() { state.withLock { $0.waiting = nil } }

  /// Only on `disk`.
  func remove() {
    state.withLock { $0.written = nil }
    try? FileManager.default.removeItem(at: file)
  }

  private func writeWaiting() {
    let next = state.withLock { state -> Stored? in
      defer { state.waiting = nil }
      return state.waiting == state.written ? nil : state.waiting
    }
    // A write that fails, as on a full disk, leaves the last copy whole, and the next change tries
    // again.
    guard let next, let data = try? JSONEncoder().encode(next), (try? data.writeOutsideBackups(to: file)) != nil
    else { return }
    state.withLock { $0.written = next }
  }
}

extension Data {
  /// Replaces `file`, creating its folder, and keeps the folder out of backups.
  func writeOutsideBackups(to file: URL) throws {
    let directory = file.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    #if canImport(Darwin)
      var folder = directory
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try folder.setResourceValues(values)
      // Readable on a locked iPhone once it was unlocked after a restart, as the key is: CarPlay
      // opens Orbis there.
      try write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    #else
      try write(to: file, options: .atomic)
    #endif
  }
}
