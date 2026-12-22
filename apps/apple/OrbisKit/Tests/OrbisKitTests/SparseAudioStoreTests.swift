import Foundation
import Testing

@testable import OrbisKit

private enum StoreTestFixtures {
  static func source(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })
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
  @Test func defaultDirectoryIsInCaches() {
    let directory = SparseAudioStore.defaultDirectory()
    #expect(directory.lastPathComponent == "OrbisAudio")
  }

  @Test func writesExactRangesAndMissesAnyUnwrittenByte() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let store = try SparseAudioStore(directory: directory)
    let source = StoreTestFixtures.source(4096)
    let key = SparseAudioStore.Key(setId: "set-a", fileSize: 4096, fingerprint: "fp-a")

    let first = Data(source[0..<100])
    #expect(try await store.write(key: key, range: 0..<100, data: first))
    #expect(try await store.read(key: key, range: 0..<100) == first)
    #expect(try await store.read(key: key, range: 0..<0) == Data())
    #expect(try await store.read(key: key, range: 0..<101) == nil)
    #expect(try await store.read(key: key, range: 100..<200) == nil)

    let tail = Data(source[3000..<3500])
    #expect(try await store.write(key: key, range: 3000..<3500, data: tail))
    #expect(try await store.read(key: key, range: 3000..<3500) == tail)
    #expect(try await store.read(key: key, range: 2900..<3100) == nil)
    #expect(try await store.read(key: key, range: 0..<3500) == nil)

    // A second segment fills the gap, and a read spanning both is assembled.
    let middle = Data(source[100..<3000])
    #expect(try await store.write(key: key, range: 100..<3000, data: middle))
    #expect(try await store.read(key: key, range: 0..<3500) == source[0..<3500])
    #expect(try await store.read(key: key, range: 50..<3299) == source[50..<3299])
  }

  @Test func keysIncludeSizeAndFingerprintAndNeverAURL() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let store = try SparseAudioStore(directory: directory)
    let source = StoreTestFixtures.source(1024)
    let base = SparseAudioStore.Key(setId: "set-a", fileSize: 1024, fingerprint: "fp-a")
    let otherSize = SparseAudioStore.Key(setId: "set-a", fileSize: 2048, fingerprint: "fp-a")
    let otherFingerprint = SparseAudioStore.Key(
      setId: "set-a", fileSize: 1024, fingerprint: "fp-b")

    let data = Data(source[0..<200])
    #expect(try await store.write(key: base, range: 0..<200, data: data))
    #expect(try await store.read(key: base, range: 0..<200) == data)
    #expect(try await store.read(key: otherSize, range: 0..<200) == nil)
    #expect(try await store.read(key: otherFingerprint, range: 0..<200) == nil)
    #expect(await store.keys == [base])
    #expect(await store.bytes(for: base) == 200)
    #expect(await store.totalBytesStored == 200)
  }

  @Test func rejectsBadRangesAndOversizedWrites() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let store = try SparseAudioStore(
      directory: directory,
      limits: .init(maximumTotalBytes: 1000, maximumBytesPerSet: 100))
    let source = StoreTestFixtures.source(1000)
    let key = SparseAudioStore.Key(setId: "set-a", fileSize: 500, fingerprint: "fp")

    #expect(try await store.write(key: key, range: 0..<500, data: Data(source[0..<500])) == false)
    #expect(try await store.write(key: key, range: 0..<200, data: Data(source[0..<200])) == false)
    #expect(await store.totalBytesStored == 0)

    do {
      _ = try await store.write(key: key, range: 0..<10, data: Data(source[0..<9]))
      Issue.record("mismatched data count must throw")
    } catch let error as SparseAudioStore.StoreError {
      #expect(error == .dataCountMismatch)
    }

    do {
      _ = try await store.read(key: key, range: 600..<700)
      Issue.record("a range past fileSize must throw")
    } catch let error as SparseAudioStore.StoreError {
      #expect(error == .invalidRange)
    }
  }

  @Test func evictsLeastRecentlyUsedFirstAcrossSets() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let store = try SparseAudioStore(
      directory: directory,
      limits: .init(maximumTotalBytes: 250, maximumBytesPerSet: 250))
    let source = StoreTestFixtures.source(100)
    let keys = ["a", "b", "c"].map {
      SparseAudioStore.Key(setId: $0, fileSize: 100, fingerprint: "fp")
    }
    let data = Data(source[0..<100])

    #expect(try await store.write(key: keys[0], range: 0..<100, data: data))
    #expect(try await store.write(key: keys[1], range: 0..<100, data: data))
    // Touch A so B is the least recently used.
    #expect(try await store.read(key: keys[0], range: 0..<100) == data)
    #expect(try await store.write(key: keys[2], range: 0..<100, data: data))

    #expect(try await store.read(key: keys[0], range: 0..<100) == data)
    #expect(try await store.read(key: keys[1], range: 0..<100) == nil)
    #expect(try await store.read(key: keys[2], range: 0..<100) == data)
    #expect(await store.totalBytesStored == 200)
  }

  @Test func perSetCapEvictsOldestWithinTheSet() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let store = try SparseAudioStore(
      directory: directory,
      limits: .init(maximumTotalBytes: 1000, maximumBytesPerSet: 200))
    let source = StoreTestFixtures.source(400)
    let key = SparseAudioStore.Key(setId: "set-a", fileSize: 400, fingerprint: "fp")

    #expect(try await store.write(key: key, range: 0..<150, data: Data(source[0..<150])))
    #expect(try await store.write(key: key, range: 150..<300, data: Data(source[150..<300])))
    #expect(await store.bytes(for: key) == 150)
    #expect(try await store.read(key: key, range: 0..<150) == nil)
    #expect(try await store.read(key: key, range: 150..<300) == source[150..<300])
  }

  @Test func survivesRestartAndIgnoresCrashedTemporaryOrInvalidFiles() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let source = StoreTestFixtures.source(1024)
    let key = SparseAudioStore.Key(setId: "set-a", fileSize: 1024, fingerprint: "fp")

    let first = try SparseAudioStore(directory: directory)
    let data = Data(source[0..<300])
    #expect(try await first.write(key: key, range: 0..<300, data: data))

    let keyDirectory = try #require(
      try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil
      ).first)
    // A crash before rename leaves a .tmp; a torn or unknown .seg is also ignored.
    try Data([0x4F, 0x52, 0x42, 0x31, 0x00]).write(
      to: keyDirectory.appending(path: "00000000000000000099.tmp"))
    try Data([0x01, 0x02, 0x03]).write(
      to: keyDirectory.appending(path: "00000000000000000098.seg"))
    var bogus = Data([0x4F, 0x52, 0x42, 0x31])
    bogus.append(contentsOf: [UInt8](repeating: 0, count: 20))
    try bogus.write(to: keyDirectory.appending(path: "00000000000000000100.seg"))

    let second = try SparseAudioStore(directory: directory)
    #expect(try await second.read(key: key, range: 0..<300) == data)
    #expect(try await second.read(key: key, range: 0..<301) == nil)
    #expect(await second.totalBytesStored == 300)
    let remaining = try FileManager.default.contentsOfDirectory(
      at: keyDirectory, includingPropertiesForKeys: nil)
    #expect(!remaining.contains { $0.lastPathComponent.hasSuffix(".tmp") })

    // Truncating a committed segment makes it a miss, never partial garbage.
    let segment = try #require(
      remaining.first { $0.lastPathComponent.hasSuffix(".seg") })
    try Data([0x4F]).write(to: segment)
    let third = try SparseAudioStore(directory: directory)
    #expect(try await third.read(key: key, range: 0..<300) == nil)
    #expect(await third.totalBytesStored == 0)
  }

  @Test func removeSetIdAndClearDropOnlyTheirEntries() async throws {
    let directory = StoreTestFixtures.temporaryDirectory()
    defer { StoreTestFixtures.cleanup(directory) }
    let store = try SparseAudioStore(directory: directory)
    let source = StoreTestFixtures.source(100)
    let a1 = SparseAudioStore.Key(setId: "a", fileSize: 100, fingerprint: "1")
    let a2 = SparseAudioStore.Key(setId: "a", fileSize: 100, fingerprint: "2")
    let b = SparseAudioStore.Key(setId: "b", fileSize: 100, fingerprint: "1")
    let data = Data(source[0..<100])
    for key in [a1, a2, b] {
      #expect(try await store.write(key: key, range: 0..<100, data: data))
    }
    try await store.remove(setId: "a")
    #expect(try await store.read(key: a1, range: 0..<100) == nil)
    #expect(try await store.read(key: a2, range: 0..<100) == nil)
    #expect(try await store.read(key: b, range: 0..<100) == data)
    try await store.clear()
    #expect(try await store.read(key: b, range: 0..<100) == nil)
    #expect(await store.totalBytesStored == 0)
    #expect(await store.keys.isEmpty)
  }
}
