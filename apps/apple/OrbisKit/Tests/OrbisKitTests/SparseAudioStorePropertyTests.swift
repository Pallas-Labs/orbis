import Foundation
import Testing

@testable import OrbisKit

/// Any order of page writes, reads, contiguous reads, evictions, removes and restarts returns the
/// source's exact bytes or a miss; a hit never invents bytes, and the caps are never exceeded.
@Suite(.serialized)
struct SparseAudioStorePropertyTests {
  struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var mixed = state
      mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
      mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
      return mixed ^ (mixed >> 31)
    }
  }

  static let seeds: ClosedRange<UInt64> = 1...30

  static func source(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })
  }

  @Test func arbitraryOrdersReturnExactSourceBytesOrAMiss() async throws {
    let page = SparseAudioStore.pageBytes
    let pageCount = 8
    let fileSize = Int64(page * pageCount)
    let source = Self.source(page * pageCount)
    let limits = SparseAudioStore.Limits(
      maximumTotalBytes: page * 4, maximumBytesPerSet: page * 2, pinnedHeadPages: 1)

    for seed in Self.seeds {
      var random = SeededGenerator(seed: seed)
      let directory = FileManager.default.temporaryDirectory.appending(
        path: "SparseAudioStoreProperty-\(UUID().uuidString)", directoryHint: .isDirectory)
      defer { try? FileManager.default.removeItem(at: directory) }
      var store = try SparseAudioStore(directory: directory, limits: limits)
      let keys = [
        SparseAudioStore.Key(setId: "set-a", fileSize: fileSize, fingerprint: "fp-a"),
        SparseAudioStore.Key(setId: "set-a", fileSize: fileSize, fingerprint: "fp-b"),
        SparseAudioStore.Key(setId: "set-b", fileSize: fileSize, fingerprint: "fp-a"),
      ]

      for step in 0..<45 {
        let key = keys[Int.random(in: 0..<keys.count, using: &random)]
        let choice = Int.random(in: 0..<10, using: &random)
        if choice <= 4 {
          let index = Int.random(in: 0..<pageCount, using: &random)
          let range = Int64(index * page)..<Int64((index + 1) * page)
          let data = Data(source[Int(range.lowerBound)..<Int(range.upperBound)])
          let stored = try await store.write(page: index, of: key, data: data)
          #expect(stored, "seed \(seed) step \(step): a fitting page must be kept")
          let readBack = try await store.read(key: key, range: range)
          #expect(readBack == data, "seed \(seed) step \(step): last write must read back")
        } else if choice <= 7 {
          let length = Int.random(in: 1...page, using: &random)
          let lower = Int.random(in: 0...(page * pageCount - length), using: &random)
          let range = Int64(lower)..<Int64(lower + length)
          let expected = Data(source[lower..<(lower + length)])
          let got = try await store.read(key: key, range: range)
          if let got {
            #expect(got == expected, "seed \(seed) step \(step): hit must be source bytes")
          }
        } else if choice == 8 {
          let offset = Int64(Int.random(in: 0..<(page * pageCount), using: &random))
          let limit = Int64(Int.random(in: 1...(page * pageCount), using: &random))
          let end = min(fileSize, offset + limit)
          let got = try await store.cachedBytes(key: key, from: offset, upTo: end)
          let expected = Data(source[Int(offset)..<Int(end)])
          let isPrefix = got == expected.prefix(got.count)
          let boundary =
            got.count == expected.count
            || got.isEmpty
            || (offset + Int64(got.count)) % Int64(page) == 0
          #expect(isPrefix && boundary, "seed \(seed) step \(step): cached bytes must stop at a page")
        } else if choice == 9 {
          if Bool.random(using: &random) {
            store = try SparseAudioStore(directory: directory, limits: limits)
          } else if Bool.random(using: &random) {
            try await store.remove(setId: key.setId)
          } else if Int.random(in: 0..<4, using: &random) == 0 {
            try await store.clear()
          }
        }
        #expect(await store.totalBytesStored <= limits.maximumTotalBytes)
        for key in keys {
          #expect(await store.bytes(for: key) <= limits.maximumBytesPerSet)
        }
        if step % 15 == 14 {
          store = try SparseAudioStore(directory: directory, limits: limits)
        }
      }
    }
  }
}
