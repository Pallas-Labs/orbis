import Foundation
import OrbisKit
import os

private let logger = Logger(subsystem: "app.orbis", category: "spotlight")

/// The device's search, as Orbis uses it. `DeviceSearchIndex` is the real one; a test has its own.
protocol SearchIndex: Sendable {
  /// False on a device that has no search index.
  var isAvailable: Bool { get }
  /// What the last finished write left here, or nil when the index holds none.
  func state() async throws -> Data?
  /// Adds or replaces `items` and removes `ids`, all in one batch that ends with `state`.
  func write(_ items: [SpotlightItem], removing ids: [String], state: Data) async throws
  func removeAll() async throws
}

/// The one owner of what Orbis put in the device's search. It writes only what changed, by a ledger
/// of what it wrote before.
///
/// Each batch leaves a new stamp in the index, and then in the ledger. When the two differ, the index
/// was lost or a write was cut off between them, and everything is written again. The ledger is in
/// Caches: without it the index is emptied and filled again.
///
/// Its calls must not overlap. `Spotlight` runs them one after another.
actor SpotlightIndex {
  /// What a Person's library holds now. A list that has not arrived is nil, and its items stay.
  struct Library: Sendable {
    /// A digest that tells one Person's key from another's.
    let owner: String
    var sets: [SavedSet]?
    var playlists: [Playlist]?
  }

  private struct Ledger: Codable {
    struct Entry: Codable {
      let digest: UInt64
      /// Whether its cover was on this device, even one that is no picture and was left out.
      let hasCover: Bool
    }

    let owner: String
    var stamp = ""
    var entries: [String: Entry] = [:]
  }

  /// How many items one batch writes. A sign-out waits for one batch at most.
  static let batchSize = 100

  private let index: any SearchIndex
  private let file: URL
  /// Whether a cover is on this device already.
  private let isKept: @Sendable (URL) async -> Bool
  /// The small picture of a cover on this device, or nil. It never downloads one.
  private let cover: @Sendable (URL) async -> Data?
  /// Nil until it was compared with the index in this run.
  private var ledger: Ledger?
  /// A cover often arrives after its Set was written, so each run looks once for those.
  private var hasLookedForCovers = false

  init(
    index: any SearchIndex, file: URL, isKept: @escaping @Sendable (URL) async -> Bool,
    cover: @escaping @Sendable (URL) async -> Data?
  ) {
    self.index = index
    self.file = file
    self.isKept = isKept
    self.cover = cover
  }

  /// Makes the index hold what `library` holds. Cancelled or failed, it keeps the batches that
  /// finished, and the next update goes on from there.
  func update(to library: Library) async {
    guard index.isAvailable else { return }
    do {
      try await open(for: library.owner)
      try await writeChanges(library)
    } catch is CancellationError {
      return
    } catch {
      // Compared with the index again before the next write.
      ledger = nil
      log("update", error)
    }
  }

  /// Removes everything, for a sign-out, and answers whether it did. The ledger goes first, so when
  /// this fails or is cut off nothing can be written until the index was emptied.
  func removeAll() async -> Bool {
    do {
      try await empty()
      return true
    } catch {
      log("clear", error)
      return false
    }
  }

  /// The index lost something, so the next update empties it and writes everything again.
  func forget() {
    ledger = nil
    removeFile()
  }

  private func open(for owner: String) async throws {
    if ledger?.owner == owner { return }
    if let kept = readFile(), kept.owner == owner,
      let state = try? await index.state(), state == Data(kept.stamp.utf8)
    {
      ledger = kept
      return
    }
    try await empty()
    ledger = Ledger(owner: owner)
  }

  private func empty() async throws {
    forget()
    if index.isAvailable { try await index.removeAll() }
  }

  private func writeChanges(_ library: Library) async throws {
    guard var ledger else { return }
    var changed: [SpotlightItem] = []
    var kept: Set<String> = []
    for item in Self.items(library) {
      kept.insert(item.id)
      if let entry = ledger.entries[item.id], entry.digest == item.digest {
        guard !hasLookedForCovers, !entry.hasCover, let url = item.coverURL else { continue }
        try Task.checkCancellation()
        guard await isKept(url) else { continue }
      }
      changed.append(item)
    }
    hasLookedForCovers = true
    var gone = ledger.entries.keys.filter { id in
      !kept.contains(id) && Self.answered(library).contains { id.hasPrefix(SpotlightItem.prefix($0)) }
    }

    var rest = changed[...]
    while !rest.isEmpty || !gone.isEmpty {
      try Task.checkCancellation()
      var batch = Array(rest.prefix(Self.batchSize))
      rest = rest.dropFirst(Self.batchSize)
      var covered: Set<String> = []
      for place in batch.indices {
        guard let url = batch[place].coverURL, await isKept(url) else { continue }
        covered.insert(batch[place].id)
        batch[place].cover = await cover(url)
      }
      try Task.checkCancellation()
      ledger.stamp = UUID().uuidString
      try await index.write(batch, removing: gone, state: Data(ledger.stamp.utf8))
      for id in gone { ledger.entries[id] = nil }
      for item in batch {
        ledger.entries[item.id] = .init(digest: item.digest, hasCover: covered.contains(item.id))
      }
      gone = []
      self.ledger = ledger
      writeFile(ledger)
    }
  }

  private static func items(_ library: Library) -> [SpotlightItem] {
    (library.sets ?? []).map { SpotlightItem($0) }
      + (library.playlists ?? []).map { SpotlightItem($0) }
  }

  /// The kinds whose whole list is known, so that what it lacks is gone.
  private static func answered(_ library: Library) -> [SpotlightItem.Kind] {
    (library.sets == nil ? [] : [.sets]) + (library.playlists == nil ? [] : [.playlists])
  }

  // MARK: - The ledger's file

  private func readFile() -> Ledger? {
    (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Ledger.self, from: $0) }
  }

  /// A ledger that could not be kept no longer matches the index, so the next launch starts over.
  private func writeFile(_ ledger: Ledger) {
    try? FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? JSONEncoder().encode(ledger).write(to: file, options: .atomic)
  }

  private func removeFile() { try? FileManager.default.removeItem(at: file) }

  /// The code alone: an error's own words may name an item.
  private func log(_ work: StaticString, _ error: any Error) {
    logger.notice("Index \(work, privacy: .public) failed, code \((error as NSError).code, privacy: .public)")
  }
}
