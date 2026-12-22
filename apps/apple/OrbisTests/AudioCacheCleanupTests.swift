import Foundation
import Observation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// Sign-out and Set deletion drop the on-device audio page cache, even while a loader is still
/// writing pages, and deleting a Set never interrupts the sound of another one playing.
@MainActor
final class AudioCacheCleanupTests: XCTestCase {
  private static let pageBytes = Int(SparseAudioStore.pageBytes)
  private var directory = URL.temporaryDirectory
  private var store: SparseAudioStore!

  override func setUp() async throws {
    directory = URL.temporaryDirectory.appending(
      path: "orbis-audio-cache-cleanup-\(UUID().uuidString)", directoryHint: .isDirectory)
    store = try SparseAudioStore(directory: directory)
    AudioCache.debugDirectory = directory
    AudioCache.debugStore = store
    AudioCache.debugOverrideEnabled = false
  }

  override func tearDown() async throws {
    AudioCache.debugDirectory = nil
    AudioCache.debugStore = nil
    AudioCache.debugOverrideEnabled = nil
    try? FileManager.default.removeItem(at: directory)
  }

  private func cacheKey(_ setId: String, pages: Int = 2) -> SparseAudioStore.Key {
    SparseAudioStore.Key(
      setId: setId, fileSize: Int64(Self.pageBytes * pages), fingerprint: "duration:60")
  }

  private func pageData(_ fill: UInt8) -> Data {
    Data(repeating: fill, count: Self.pageBytes)
  }

  nonisolated private static func cachedFiles(in directory: URL) -> [URL] {
    guard
      let enumerator = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: [.isRegularFileKey])
    else { return [] }
    var files: [URL] = []
    for case let url as URL in enumerator {
      if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
        files.append(url)
      }
    }
    return files
  }

  private func cachedFiles() -> [URL] {
    Self.cachedFiles(in: directory)
  }

  /// Waits on the cache directory having `count` files, then reports when it does not.
  private func waitForCachedFiles(_ count: Int, _ message: String) async {
    let directory = directory
    let expectation = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        Self.cachedFiles(in: directory).count == count
      }, object: nil)
    await fulfillment(of: [expectation], timeout: 5)
    XCTAssertEqual(cachedFiles().count, count, message)
  }

  /// Waits until an observed model condition holds, waking on each change.
  private func whenObserved(_ condition: @MainActor () -> Bool) async {
    while !condition() {
      await withCheckedContinuation { continuation in
        withObservationTracking {
          _ = condition()
        } onChange: {
          continuation.resume()
        }
      }
    }
  }

  private func client(
    _ responder: @escaping @Sendable (URLRequest) -> (Int, String)
  ) throws -> OrbisClient {
    OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
      session: StubProtocol.session(responder: responder))
  }

  private func json(_ set: SavedSet) throws -> String {
    String(data: try JSONEncoder().encode(set), encoding: .utf8)!
  }

  private func set(id: String) -> SavedSet {
    SavedSet(
      id: id,
      url: "https://www.youtube.com/watch?v=\(id)abcdefg",
      title: "Set \(id)",
      source: .youtube,
      tags: [],
      createdAt: "2026-01-01T00:00:00.000Z",
      releasedAt: nil,
      creator: nil,
      artworkUrl: nil,
      artworkLargeUrl: nil,
      durationSeconds: 5400,
      metadataState: "enriched",
      downloadState: "ready",
      playlistIds: [],
      playbackPositionSeconds: 0,
      listenCount: 0,
      finishCount: 0,
      lastListenedAt: nil
    )
  }

  /// A download writes one page before sign-out, then its in-flight page write is accepted or
  /// rejected while sign-out clears the cache. Nothing of either may remain, and a page write
  /// that starts after sign-out under the old epoch must not recreate a directory.
  func testSigningOutLeavesNothingFromADownloadStillWriting() async throws {
    let key = cacheKey("1")
    let page = pageData(7)
    let epoch = await store.epoch(for: "1")
    let first = try await store.write(page: 0, of: key, data: page, epoch: epoch)
    XCTAssertTrue(first, "the download wrote its first page")

    let model = AppModel(
      client: try client { _ in (200, "{}") }, settings: MemoryClientSettings())
    let cache = store!
    let inFlight = Task {
      try? await cache.write(page: 1, of: key, data: page, epoch: epoch)
    }
    model.signOut()
    _ = await inFlight.value
    await waitForCachedFiles(0, "sign-out clears all cached audio")
    let afterSignOut = try await store.write(page: 1, of: key, data: page, epoch: epoch)
    XCTAssertFalse(afterSignOut, "a page write from before sign-out must be dropped")

    let remaining = await store.totalBytesStored
    XCTAssertEqual(remaining, 0)
    let cachedKey = await store.cachedKey(setId: "1", fingerprint: key.fingerprint)
    XCTAssertNil(cachedKey)
    XCTAssertEqual(cachedFiles(), [], "no cached page files remain after sign-out")
  }

  func testDeletingASetDropsOnlyItsCachedAudio() async throws {
    let a = cacheKey("a", pages: 1)
    let b = cacheKey("b", pages: 1)
    let page = pageData(9)
    _ = try await store.write(page: 0, of: a, data: page)
    _ = try await store.write(page: 0, of: b, data: page)
    let epochB = await store.epoch(for: "b")
    let setA = set(id: "a")
    let setB = set(id: "b")
    let bBody = try json(setB)
    let model = AppModel(
      client: try client { request in
        switch (request.httpMethod, request.url?.path()) {
        case ("DELETE", "/sets/b"):
          return (200, bBody)
        case ("GET", "/queue"):
          return (200, #"{"queue":{"activeSetId":null,"entries":[]}}"#)
        default:
          return (200, "{}")
        }
      }, settings: MemoryClientSettings())
    model.library = .loaded([setA, setB])

    await model.remove("b")

    await waitForCachedFiles(1, "the removed Set's cached audio is dropped")
    let dropped = await store.cachedKey(setId: "b", fingerprint: b.fingerprint)
    XCTAssertNil(dropped)
    let late = try await store.write(page: 0, of: b, data: page, epoch: epochB)
    XCTAssertFalse(late, "a late write for the removed Set must be dropped")
    let stillThere = try await store.read(key: a, range: 0..<Int64(Self.pageBytes))
    XCTAssertEqual(stillThere, page, "another Set's cached audio stays")
  }

  /// The service deleted the Set, but the caller stopped caring before its answer landed. Its
  /// cached audio must still go.
  func testACancelledDeletionStillDropsItsCachedAudio() async throws {
    let b = cacheKey("b", pages: 1)
    let page = pageData(5)
    _ = try await store.write(page: 0, of: b, data: page)
    let setB = set(id: "b")
    let bBody = try json(setB)
    let requested = expectation(description: "the delete reached the service")
    let session = StubProtocol.session(
      responder: { request in
        switch (request.httpMethod, request.url?.path()) {
        case ("DELETE", "/sets/b"):
          requested.fulfill()
          return (200, bBody)
        case ("GET", "/queue"):
          return (200, #"{"queue":{"activeSetId":null,"entries":[]}}"#)
        default:
          return (200, "{}")
        }
      },
      holding: { request in
        request.httpMethod == "DELETE" && request.url?.path() == "/sets/b" ? 0.2 : 0
      })
    let client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
      session: session)
    let model = AppModel(client: client, settings: MemoryClientSettings())
    model.library = .loaded([setB])

    let remove = Task { await model.remove("b") }
    await fulfillment(of: [requested], timeout: 3)
    remove.cancel()
    await remove.value

    await waitForCachedFiles(0, "the deleted Set's audio is dropped after cancellation")
    let dropped = await store.cachedKey(setId: "b", fingerprint: b.fingerprint)
    XCTAssertNil(dropped)
  }

  private func playingModel(
    sets: [SavedSet]
  ) throws -> (AppModel, () -> [FakeEngine], XCTestExpectation) {
    var made: [FakeEngine] = []
    let engineMade = expectation(description: "the player installs its engine")
    let player = AudioPlayer(
      session: OwnSession().session,
      engines: { set in
        let engine = FakeEngine(source: set.source)
        made.append(engine)
        engineMade.fulfill()
        return engine
      })
    let bodies = try Dictionary(uniqueKeysWithValues: sets.map { ($0.id, try json($0)) })
    let entries = try sets.map { try json($0) }.joined(separator: ",")
    let queue = "{\"queue\":{\"activeSetId\":\"a\",\"entries\":[\(entries)]}}"
    let emptyQueue = #"{"queue":{"activeSetId":null,"entries":[]}}"#
    let client = try client { request in
      switch (request.httpMethod, request.url?.path()) {
      case ("PUT", "/queue/active"):
        return (200, queue)
      case ("GET", "/queue"):
        return (200, emptyQueue)
      case ("PUT", let path?) where path.hasSuffix("/position"):
        let id = path.replacingOccurrences(of: "/sets/", with: "")
          .replacingOccurrences(of: "/position", with: "")
        return (200, bodies[id] ?? "{}")
      case ("DELETE", let path?) where path.hasPrefix("/sets/"):
        let id = String(path.dropFirst("/sets/".count))
        return (200, bodies[id] ?? "{}")
      default:
        return (200, "{}")
      }
    }
    let model = AppModel(
      client: client, settings: MemoryClientSettings(), player: player)
    model.library = .loaded(sets)
    return (model, { made }, engineMade)
  }

  private func startPlaying(
    _ id: String, in model: AppModel, engines: () -> [FakeEngine], engineMade: XCTestExpectation
  ) async throws -> FakeEngine {
    let play = Task { await model.playSet(id) }
    await fulfillment(of: [engineMade], timeout: 3)
    let engine = try XCTUnwrap(engines().last)
    engine.ready(duration: 5400)
    await play.value
    await whenObserved { model.audioPlayer.state == .playing }
    XCTAssertEqual(model.audioPlayer.state, .playing)
    return engine
  }

  /// Deleting a Set while another is playing leaves that sound and its cached audio untouched.
  func testDeletingASetWhileAnotherPlaysLeavesTheSoundAndItsCache() async throws {
    let a = cacheKey("a", pages: 1)
    let b = cacheKey("b", pages: 1)
    let page = pageData(4)
    _ = try await store.write(page: 0, of: a, data: page)
    _ = try await store.write(page: 0, of: b, data: page)
    let setA = set(id: "a")
    let setB = set(id: "b")
    let (model, engines, engineMade) = try playingModel(sets: [setA, setB])
    let engine = try await startPlaying(
      "a", in: model, engines: engines, engineMade: engineMade)

    await model.remove("b")

    XCTAssertFalse(engine.invalidated)
    XCTAssertTrue(engine.playing)
    XCTAssertEqual(model.audioPlayer.currentSetId, "a")
    XCTAssertEqual(model.audioPlayer.state, .playing)
    await waitForCachedFiles(1, "the deleted Set's audio is gone")
    let playingCache = try await store.read(key: a, range: 0..<Int64(Self.pageBytes))
    XCTAssertEqual(playingCache, page)
    model.audioPlayer.stop()
  }

  /// Deleting the Set that is playing stops it cleanly and drops its audio without touching
  /// another Set's cache.
  func testDeletingThePlayingSetStopsItAndDropsItsCache() async throws {
    let a = cacheKey("a", pages: 1)
    let b = cacheKey("b", pages: 1)
    let page = pageData(6)
    _ = try await store.write(page: 0, of: a, data: page)
    _ = try await store.write(page: 0, of: b, data: page)
    let setA = set(id: "a")
    let setB = set(id: "b")
    let (model, engines, engineMade) = try playingModel(sets: [setA, setB])
    let engine = try await startPlaying(
      "a", in: model, engines: engines, engineMade: engineMade)

    await model.remove("a")

    XCTAssertTrue(engine.invalidated)
    XCTAssertFalse(engine.playing)
    XCTAssertNil(model.audioPlayer.currentSetId)
    XCTAssertEqual(model.audioPlayer.state, .idle)
    await waitForCachedFiles(1, "the playing Set's audio is gone")
    let dropped = await store.cachedKey(setId: "a", fingerprint: a.fingerprint)
    XCTAssertNil(dropped)
    let other = try await store.read(key: b, range: 0..<Int64(Self.pageBytes))
    XCTAssertEqual(other, page)
  }
}
