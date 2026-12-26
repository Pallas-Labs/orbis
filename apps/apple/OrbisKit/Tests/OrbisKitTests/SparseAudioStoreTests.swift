import Foundation
import Testing

@testable import OrbisKit

private enum StoreTestFixtures {
  static let page = SparseAudioStore.pageBytes

  static func source(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })
  }

  static func slice(_ source: Data, _ range: Range<Int64>) -> Data {
    Data(source[Int(range.lowerBound)..<Int(range.upperBound)])
  }

  static func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(
      path: "SparseAudioStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
  }

  static func cleanup(_ directory: URL) {
    try? FileManager.default.removeItem(at: directory)
  }
}

@Suite(.serialized)
struct SparseAudioStoreTests {
  /// Sign-out removes this folder, so it must never be Caches itself.
  @Test func defaultDirectoryIsInCaches() throws {
    let directory = SparseAudioStore.defaultDirectory()
    let caches = try #require(
      FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
    #expect(directory.lastPathComponent == "OrbisAudio")
    #expect(directory.deletingLastPathComponent().path == caches.path)
  }

  /// A Set read from its start to its end, as far ahead as the store has room for: the page the
  /// playhead is in and every page ahead of it stay.
  @Test func keepsEveryPageWithinItsReadAheadRoom() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let page = StoreTestFixtures.page
    let source = StoreTestFixtures.source(page * 24)
    let key = SparseAudioStore.Key(setId: "set-a", fileSize: Int64(page * 24), fingerprint: "fp")
    let store = try SparseAudioStore(
      directory: directory,
      limits: .init(
        maximumTotalBytes: page * 20, maximumBytesPerSet: page * 10 + page / 2, pinnedHeadPages: 2))
    #expect(store.readAheadRoom(for: key) == Int64(page * 7))

    for index in 0..<24 {
      let range = Int64(index * page)..<Int64((index + 1) * page)
      _ = try await store.write(page: index, of: key, data: StoreTestFixtures.slice(source, range))
      let ahead = Int64(max(0, index - 7) * page)..<range.upperBound
      #expect(try await store.read(key: key, range: ahead) == StoreTestFixtures.slice(source, ahead))
    }
  }

  @Test func writesPagesAndCachedBytesStopsAtFirstMissingPage() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let page = StoreTestFixtures.page
    let source = StoreTestFixtures.source(page * 10)
    let key = SparseAudioStore.Key(setId: "set-a", fileSize: Int64(page * 10), fingerprint: "fp")
    let store = try SparseAudioStore(
      directory: directory,
      limits: .init(maximumTotalBytes: page * 8, maximumBytesPerSet: page * 4, pinnedHeadPages: 2))

    let first = StoreTestFixtures.slice(source, 0..<Int64(page))
    let second = StoreTestFixtures.slice(source, Int64(page)..<Int64(page * 2))
    let third = StoreTestFixtures.slice(source, Int64(page * 2)..<Int64(page * 3))

    #expect(try await store.write(page: 0, of: key, data: first))
    #expect(try await store.write(page: 2, of: key, data: third))
    #expect(try await store.read(key: key, range: 0..<Int64(page * 3)) == nil)
    #expect(try await store.read(key: key, range: 0..<Int64(page)) == first)
    #expect(try await store.cachedBytes(key: key, from: 0) == first)
    #expect(
      try await store.cachedBytes(key: key, from: 100) == StoreTestFixtures.slice(source, 100..<Int64(page)))
    #expect(try await store.cachedBytes(key: key, from: Int64(page)).isEmpty)

    #expect(try await store.write(page: 1, of: key, data: second))
    #expect(try await store.read(key: key, range: 0..<Int64(page * 2)) == source[0..<(page * 2)])
    #expect(
      try await store.cachedBytes(key: key, from: 0, upTo: Int64(page * 2))
        == source[0..<(page * 2)])
    #expect(
      try await store.cachedBytes(key: key, from: 100, upTo: Int64(page * 2))
        == StoreTestFixtures.slice(source, 100..<Int64(page * 2)))
  }

  @Test func shorterLastPageWrongLengthHalfFileCapAndTinySet() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let page = StoreTestFixtures.page
    let fileSize = Int64(page * 2 + 100)
    let source = StoreTestFixtures.source(page * 2 + 100)
    let key = SparseAudioStore.Key(setId: "set-a", fileSize: fileSize, fingerprint: "fp")
    let store = try SparseAudioStore(
      directory: directory,
      limits: .init(maximumTotalBytes: page * 8, maximumBytesPerSet: page * 8, pinnedHeadPages: 0))

    let last = StoreTestFixtures.slice(source, Int64(page * 2)..<fileSize)
    #expect(last.count == 100)
    #expect(try await store.write(page: 2, of: key, data: last))
    #expect(try await store.read(key: key, range: Int64(page * 2)..<fileSize) == last)
    #expect(try await store.cachedBytes(key: key, from: Int64(page * 2)) == last)

    do {
      _ = try await store.write(page: 2, of: key, data: last + Data([1]))
      Issue.record("a wrong page length must throw")
    } catch let error as SparseAudioStore.StoreError {
      #expect(error == .dataCountMismatch)
    }
    do {
      _ = try await store.write(page: 3, of: key, data: last)
      Issue.record("a page index past the file must throw")
    } catch let error as SparseAudioStore.StoreError {
      #expect(error == .invalidRange)
    }

    // Half the file is the per-Set cap: two 256 KiB pages cannot both stay in a 512 KiB+ file.
    #expect(try await store.write(page: 0, of: key, data: StoreTestFixtures.slice(source, 0..<Int64(page))))
    #expect(
      try await store.write(
        page: 1, of: key, data: StoreTestFixtures.slice(source, Int64(page)..<Int64(page * 2))))
    #expect(await store.bytes(for: key) <= page + 50)

    let tiny = SparseAudioStore.Key(setId: "tiny", fileSize: 4096, fingerprint: "fp")
    #expect(try await store.write(page: 0, of: tiny, data: Data(source[0..<4096])) == false)
    #expect(await store.bytes(for: tiny) == 0)
  }

  /// This fails on 6ca425ba (global oldest segment evicted when only Set A is over its cap).
  @Test func perSetCapOverflowNeverEvictsAnotherSetWhileTotalFits() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let page = StoreTestFixtures.page
    let fileSize = Int64(page * 8)
    let source = StoreTestFixtures.source(page * 8)
    let store = try SparseAudioStore(
      directory: directory,
      limits: .init(maximumTotalBytes: page * 4, maximumBytesPerSet: page * 2, pinnedHeadPages: 0))
    let setA = SparseAudioStore.Key(setId: "set-a", fileSize: fileSize, fingerprint: "fp")
    let setB = SparseAudioStore.Key(setId: "set-b", fileSize: fileSize, fingerprint: "fp")
    func data(_ index: Int) -> Data {
      StoreTestFixtures.slice(source, Int64(index * page)..<Int64((index + 1) * page))
    }

    #expect(try await store.write(page: 0, of: setB, data: data(0)))
    #expect(try await store.write(page: 0, of: setA, data: data(0)))
    #expect(try await store.write(page: 1, of: setA, data: data(1)))
    #expect(try await store.write(page: 2, of: setA, data: data(2)))
    #expect(
      try await store.read(key: setB, range: 0..<Int64(page)) == data(0),
      "Set A's overflow must not evict Set B while total <= global cap")
    #expect(try await store.read(key: setA, range: 0..<Int64(page)) == nil)
    #expect(
      try await store.read(key: setA, range: Int64(page)..<Int64(page * 3)) == source[page..<(page * 3)])
    #expect(await store.totalBytesStored == page * 3)
  }

  @Test func headPagesGoLastWithinASet() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let page = StoreTestFixtures.page
    let source = StoreTestFixtures.source(page * 10)
    let key = SparseAudioStore.Key(setId: "set-a", fileSize: Int64(page * 10), fingerprint: "fp")
    // Cap 4 pages; quarter of the cap pins one page (index 0). Half the 10-page file is 5 pages.
    let store = try SparseAudioStore(
      directory: directory,
      limits: .init(maximumTotalBytes: page * 10, maximumBytesPerSet: page * 4, pinnedHeadPages: 1))
    func data(_ index: Int) -> Data {
      StoreTestFixtures.slice(source, Int64(index * page)..<Int64((index + 1) * page))
    }

    for index in 0...3 {
      #expect(try await store.write(page: index, of: key, data: data(index)))
    }
    #expect(try await store.write(page: 4, of: key, data: data(4)))
    #expect(try await store.read(key: key, range: 0..<Int64(page)) == data(0))
    #expect(try await store.read(key: key, range: Int64(page)..<Int64(page * 2)) == nil)
    #expect(try await store.read(key: key, range: Int64(page * 4)..<Int64(page * 5)) == data(4))
    #expect(await store.bytes(for: key) == page * 4)

    #expect(try await store.write(page: 5, of: key, data: data(5)))
    #expect(try await store.read(key: key, range: 0..<Int64(page)) == data(0))
    #expect(try await store.read(key: key, range: Int64(page * 2)..<Int64(page * 3)) == nil)
    #expect(try await store.read(key: key, range: Int64(page * 5)..<Int64(page * 6)) == data(5))
  }

  @Test func globalCapReleasesHalfFullHeadsAndKeepsQuarterPinPerSet() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let page = StoreTestFixtures.page
    let source = StoreTestFixtures.source(page * 10)
    let fileSize = Int64(page * 10)
    let store = try SparseAudioStore(
      directory: directory,
      limits: .init(maximumTotalBytes: page * 4, maximumBytesPerSet: page * 4, pinnedHeadPages: 1))
    let setA = SparseAudioStore.Key(setId: "a", fileSize: fileSize, fingerprint: "fp")
    let setB = SparseAudioStore.Key(setId: "b", fileSize: fileSize, fingerprint: "fp")
    func data(_ index: Int) -> Data {
      StoreTestFixtures.slice(source, Int64(index * page)..<Int64((index + 1) * page))
    }

    // Two Sets: one pinned head page each (2 of 4 pages = half the global cap) and one middle page.
    for (key, index) in [(setA, 0), (setA, 1), (setB, 0), (setB, 1)] {
      #expect(try await store.write(page: index, of: key, data: data(index)))
    }
    // Adding a middle page now evicts the oldest head (Set A page 0), not the new page.
    #expect(try await store.write(page: 2, of: setA, data: data(2)))
    #expect(try await store.read(key: setA, range: 0..<Int64(page)) == nil)
    #expect(try await store.read(key: setA, range: Int64(page * 2)..<Int64(page * 3)) == data(2))
    #expect(await store.totalBytesStored <= page * 4)
  }

  @Test func survivesRestartAndIgnoresCrashedTemporaryOrInvalidPages() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let page = StoreTestFixtures.page
    let source = StoreTestFixtures.source(page * 6)
    let key = SparseAudioStore.Key(setId: "set-a", fileSize: Int64(page * 6), fingerprint: "fp")
    let limits = SparseAudioStore.Limits(
      maximumTotalBytes: page * 6, maximumBytesPerSet: page * 4, pinnedHeadPages: 2)
    let first = try SparseAudioStore(directory: directory, limits: limits)
    let page0 = StoreTestFixtures.slice(source, 0..<Int64(page))
    let page2 = StoreTestFixtures.slice(source, Int64(page * 2)..<Int64(page * 3))
    #expect(try await first.write(page: 0, of: key, data: page0))
    #expect(try await first.write(page: 2, of: key, data: page2))

    let keyDirectory = try #require(
      try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .first)
    try Data([1, 2, 3]).write(to: keyDirectory.appending(path: "1.page.tmp"))
    try Data([1, 2, 3]).write(to: keyDirectory.appending(path: "1.page"))
    try Data([1, 2, 3]).write(to: keyDirectory.appending(path: "3.page"))

    let second = try SparseAudioStore(directory: directory, limits: limits)
    #expect(try await second.read(key: key, range: 0..<Int64(page)) == page0)
    #expect(try await second.read(key: key, range: Int64(page * 2)..<Int64(page * 3)) == page2)
    #expect(try await second.cachedBytes(key: key, from: 0) == page0)
    #expect(await second.totalBytesStored == page * 2)
    let names = try FileManager.default.contentsOfDirectory(atPath: keyDirectory.path)
    #expect(!names.contains { $0.hasSuffix(".tmp") })
    #expect(!names.contains("1.page") && !names.contains("3.page"))

    // Truncating a committed page makes it a miss, never partial garbage.
    try Data([0x4F]).write(to: keyDirectory.appending(path: "0.page"))
    let third = try SparseAudioStore(directory: directory, limits: limits)
    #expect(try await third.read(key: key, range: 0..<Int64(page)) == nil)
    #expect(try await third.cachedBytes(key: key, from: 0).isEmpty)
    #expect(await third.totalBytesStored == page)
  }

  @Test func cachedKeyFindsOnlySetAndFingerprintWithPages() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let page = StoreTestFixtures.page
    let store = try SparseAudioStore(directory: directory)
    let key = SparseAudioStore.Key(setId: "set-a", fileSize: Int64(page * 8), fingerprint: "dur-60")
    #expect(try await store.cachedKey(setId: "set-a", fingerprint: "dur-60") == nil)
    #expect(try await store.write(page: 0, of: key, data: StoreTestFixtures.source(page)))
    #expect(try await store.cachedKey(setId: "set-a", fingerprint: "dur-60") == key)
    #expect(try await store.cachedKey(setId: "set-a", fingerprint: "dur-61") == nil)
    #expect(try await store.cachedKey(setId: "set-b", fingerprint: "dur-60") == nil)
  }

  @Test func writeCarryingAnEpochIsDroppedAfterClear() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let page = StoreTestFixtures.page
    let key = SparseAudioStore.Key(setId: "set-a", fileSize: Int64(page * 2), fingerprint: "fp")
    let data = StoreTestFixtures.source(page)
    let store = try SparseAudioStore(directory: directory)
    let epoch = await store.epoch(for: "set-a")

    try await store.clear()
    let stored = try await store.write(page: 0, of: key, data: data, epoch: epoch)

    #expect(!stored)
    #expect(await store.bytes(for: key) == 0)
    #expect(try await store.read(key: key, range: 0..<Int64(page)) == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
  }

  @Test func writeCarryingAnEpochIsDroppedAfterRemoveButAnotherSetStillLands() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let page = StoreTestFixtures.page
    let keyA = SparseAudioStore.Key(setId: "set-a", fileSize: Int64(page * 2), fingerprint: "fp")
    let keyB = SparseAudioStore.Key(setId: "set-b", fileSize: Int64(page * 2), fingerprint: "fp")
    let data = StoreTestFixtures.source(page)
    let store = try SparseAudioStore(directory: directory)
    let epochA = await store.epoch(for: "set-a")
    let epochB = await store.epoch(for: "set-b")
    #expect(try await store.write(page: 0, of: keyA, data: data, epoch: epochA))
    #expect(try await store.write(page: 0, of: keyB, data: data, epoch: epochB))

    try await store.remove(setId: "set-a")
    let late = try await store.write(page: 0, of: keyA, data: data, epoch: epochA)
    #expect(!late)
    #expect(try await store.read(key: keyA, range: 0..<Int64(page)) == nil)
    #expect(try await store.write(page: 0, of: keyB, data: data, epoch: epochB))

    #expect(await store.bytes(for: keyA) == 0)
    #expect(try await store.read(key: keyB, range: 0..<Int64(page)) == data)
  }

  @Test func removeSetIdAndClearDropOnlyTheirEntries() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let page = StoreTestFixtures.page
    let source = StoreTestFixtures.source(page * 4)
    let store = try SparseAudioStore(directory: directory)
    let a1 = SparseAudioStore.Key(setId: "a", fileSize: Int64(page * 4), fingerprint: "1")
    let a2 = SparseAudioStore.Key(setId: "a", fileSize: Int64(page * 4), fingerprint: "2")
    let b = SparseAudioStore.Key(setId: "b", fileSize: Int64(page * 4), fingerprint: "1")
    let data = StoreTestFixtures.slice(source, 0..<Int64(page))
    for key in [a1, a2, b] {
      #expect(try await store.write(page: 0, of: key, data: data))
    }
    try await store.remove(setId: "a")
    #expect(try await store.read(key: a1, range: 0..<Int64(page)) == nil)
    #expect(try await store.read(key: a2, range: 0..<Int64(page)) == nil)
    #expect(try await store.read(key: b, range: 0..<Int64(page)) == data)
    try await store.clear()
    #expect(try await store.read(key: b, range: 0..<Int64(page)) == nil)
    #expect(await store.totalBytesStored == 0)
  }
}
