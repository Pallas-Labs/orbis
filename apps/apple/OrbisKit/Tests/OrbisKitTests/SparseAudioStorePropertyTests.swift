import Foundation
import Testing

@testable import OrbisKit

/// Property tests for the sparse audio cache: any order of writes, reads, evictions, removes and
/// restarts must return the source's exact bytes for a requested range or a miss. A hit can never
/// return a byte that was not committed for that key, and the caps can never be exceeded.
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

  static let seeds: ClosedRange<UInt64> = 1...50

  static func source(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })
  }

  @Test func arbitraryOrdersReturnExactSourceBytesOrAMiss() async throws {
    let source = Self.source(4096)
    let limits = SparseAudioStore.Limits(
      maximumTotalBytes: 1024, maximumBytesPerSet: 512)

    for seed in Self.seeds {
      var random = SeededGenerator(seed: seed)
      let directory = FileManager.default.temporaryDirectory.appending(
        path: "SparseAudioStoreProperty-\(UUID().uuidString)", directoryHint: .isDirectory)
      defer { try? FileManager.default.removeItem(at: directory) }
      var store = try SparseAudioStore(directory: directory, limits: limits)

      let keys = [
        SparseAudioStore.Key(setId: "set-a", fileSize: 4096, fingerprint: "fp-a"),
        SparseAudioStore.Key(setId: "set-a", fileSize: 4096, fingerprint: "fp-b"),
        SparseAudioStore.Key(setId: "set-b", fileSize: 4096, fingerprint: "fp-a"),
      ]

      for step in 0..<60 {
        let key = keys[Int.random(in: 0..<keys.count, using: &random)]
        let choice = Int.random(in: 0..<10, using: &random)

        if choice <= 4 {
          let length = Int.random(in: 1...300, using: &random)
          let lower = Int.random(in: 0...(4096 - length), using: &random)
          let range = Int64(lower)..<Int64(lower + length)
          let data = source[lower..<(lower + length)]
          let stored = try await store.write(key: key, range: range, data: data)
          #expect(stored, "seed \(seed) step \(step): a fitting write must be kept")
          let readBack = try await store.read(key: key, range: range)
          #expect(readBack == data, "seed \(seed) step \(step): last write must read back")
        } else if choice <= 7 {
          let length = Int.random(in: 1...512, using: &random)
          let lower = Int.random(in: 0...(4096 - length), using: &random)
          let range = Int64(lower)..<Int64(lower + length)
          let expected = source[lower..<(lower + length)]
          let got = try await store.read(key: key, range: range)
          if let got {
            #expect(got == expected, "seed \(seed) step \(step): hit must be source bytes")
          }
        } else if choice == 8 {
          store = try SparseAudioStore(directory: directory, limits: limits)
        } else if Int.random(in: 0..<4, using: &random) == 0 {
          try await store.remove(key)
        } else if Int.random(in: 0..<4, using: &random) == 0 {
          try await store.remove(setId: key.setId)
        } else if Int.random(in: 0..<10, using: &random) == 0 {
          try await store.clear()
        }

        #expect(await store.totalBytesStored <= limits.maximumTotalBytes)
        for k in keys {
          #expect(await store.bytes(for: k) <= limits.maximumBytesPerSet)
        }
        if step % 17 == 0 {
          store = try SparseAudioStore(directory: directory, limits: limits)
        }
      }

      // One final restart, then random reads still give source bytes or a miss.
      store = try SparseAudioStore(directory: directory, limits: limits)
      for _ in 0..<20 {
        let key = keys[Int.random(in: 0..<keys.count, using: &random)]
        let length = Int.random(in: 1...400, using: &random)
        let lower = Int.random(in: 0...(4096 - length), using: &random)
        let range = Int64(lower)..<Int64(lower + length)
        let expected = source[lower..<(lower + length)]
        let got = try await store.read(key: key, range: range)
        if let got {
          #expect(got == expected, "seed \(seed): post-restart hit must be source bytes")
        }
      }
      #expect(await store.totalBytesStored <= limits.maximumTotalBytes)
      for k in keys {
        #expect(await store.bytes(for: k) <= limits.maximumBytesPerSet)
      }
    }
  }
}
