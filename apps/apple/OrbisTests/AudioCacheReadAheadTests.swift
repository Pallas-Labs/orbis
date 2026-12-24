import AVFoundation
import Foundation
import XCTest

@testable import Orbis
@testable import OrbisKit

/// How far ahead the audio cache reads, and when it asks (PAL-4492): a real AVPlayer, loader and
/// page store, and a record of the pages the loader asked for. AVPlayer stays paused and the test
/// moves the playhead. The Set claims to be longer than its audio, so a minute is few bytes.
///
/// Ways this could go wrong:
/// - Less audio is held than AVPlayer holds by itself, so a long gap in the signal is heard.
/// - The loader asks for a page every few seconds, and the radio never rests.
/// - A seek waits for the burst under way, or for the audio left before the next one.
/// - A link too slow to finish a burst is taken for a finished one.
/// - A short Set is fetched whole, or fetches the same pages again.
/// - The store drops pages ahead of the playhead to make room for the burst.
@MainActor
final class AudioCacheReadAheadTests: XCTestCase {
  private static let audioPages = 950
  /// 12 MB, or 46 pages of the cache.
  private static let audio = AudioCacheTestAudio.longOgg(audioPages: audioPages)
  private static let page = SparseAudioStore.pageBytes

  /// Answers the loader's requests, at once or one by one, and records the page of each.
  private final class AudioService: URLProtocol, @unchecked Sendable {
    private struct State {
      var audio = Data()
      var pages: [Int] = []
      var holds = false
      var held: [AudioService] = []
      var answered: Set<Int> = []
      var onRequest: ([Int]) -> Void = { _ in }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var state = State()

    static func reset(audio: Data, holds: Bool) {
      lock.withLock { state = State(audio: audio, holds: holds) }
    }
    static var pages: [Int] { lock.withLock { state.pages } }
    /// Tells `onRequest` the pages asked for, now and at each request until the next call.
    static func observe(_ onRequest: @escaping ([Int]) -> Void) {
      lock.withLock {
        state.onRequest = onRequest
        onRequest(state.pages)
      }
    }
    /// How many pages have a held request that the loader has not cancelled.
    static var held: Int { lock.withLock { Set(state.held.map(\.page)).count } }
    static func hold() { lock.withLock { state.holds = true } }
    /// Answers every request from now on, and the held ones.
    static func release() {
      let held = lock.withLock {
        state.holds = false
        defer { state.held = [] }
        return state.held
      }
      for request in held { request.answer() }
    }
    /// Answers a page, now and when it is asked for again.
    static func answer(_ page: Int) {
      let held = lock.withLock {
        state.answered.insert(page)
        defer { state.held.removeAll { $0.page == page } }
        return state.held.filter { $0.page == page }
      }
      for request in held { request.answer() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var range: Range<Int> {
      let bounds = (request.value(forHTTPHeaderField: "Range") ?? "").dropFirst("bytes=".count)
        .split(separator: "-").compactMap { Int($0) }
      return bounds[0]..<(bounds[1] + 1)
    }
    private var page: Int { range.lowerBound / SparseAudioStore.pageBytes }

    override func startLoading() {
      let isHeld = Self.lock.withLock {
        let isHeld = Self.state.holds && !Self.state.answered.contains(page)
        Self.state.pages.append(page)
        if isHeld { Self.state.held.append(self) }
        Self.state.onRequest(Self.state.pages)
        return isHeld
      }
      if !isHeld { answer() }
    }

    override func stopLoading() {
      Self.lock.withLock { Self.state.held.removeAll { $0 === self } }
    }

    private func answer() {
      let audio = Self.lock.withLock { Self.state.audio }
      let range = range.clamped(to: 0..<audio.count)
      let response = HTTPURLResponse(
        url: request.url!, statusCode: 206, httpVersion: nil,
        headerFields: [
          "Content-Type": "audio/ogg",
          "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(audio.count)",
        ])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: audio.subdata(in: range))
      client?.urlProtocolDidFinishLoading(self)
    }
  }

  @MainActor private struct Playing {
    let player: AVPlayer
    let loader: AudioResourceLoader
    let store: SparseAudioStore
    let key: SparseAudioStore.Key
    let minutes: Double

    /// The last page that starts before `minute`, at most the Set's last.
    func page(before minute: Double) -> Int {
      let bytes = Double(audio.count) * min(minute, minutes) / minutes
      return Int((bytes - 1) / Double(SparseAudioStore.pageBytes))
    }

    func seek(to minute: Double) {
      loader.updatePlayhead(minute * 60)
      let seconds = 0.22 * Double(audioPages) * minute / minutes
      player.seek(
        to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero,
        toleranceAfter: .zero)
    }
  }

  private func withSet(
    ofMinutes minutes: Int, holds: Bool = false, _ test: (Playing) async throws -> Void
  ) async throws {
    AudioService.reset(audio: Self.audio, holds: holds)
    let set = SavedSet(
      id: "ahead", url: "https://www.youtube.com/watch?v=ahead123456", title: "Ahead",
      source: .youtube, tags: [], createdAt: "2026-01-01T00:00:00.000Z", releasedAt: nil,
      creator: nil, artworkUrl: nil, artworkLargeUrl: nil, durationSeconds: minutes * 60,
      metadataState: "enriched", downloadState: "ready", playlistIds: [],
      playbackPositionSeconds: 0, listenCount: 0, finishCount: 0, lastListenedAt: nil)
    let directory = URL.temporaryDirectory.appending(
      path: "orbis-audio-ahead-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SparseAudioStore(directory: directory)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AudioService.self]
    let loader = AudioResourceLoader(
      set: set, baseURL: URL(string: "http://127.0.0.1")!, token: "token", store: store,
      configuration: configuration, requestTimeout: 30, onStarved: { _ in },
      onFailure: { XCTFail("The loader gave up") })
    defer { loader.invalidate() }
    let asset = AVURLAsset(url: AudioResourceLoader.assetURL(setID: set.id))
    asset.resourceLoader.setDelegate(loader, queue: loader.queue)
    let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    player.isMuted = true
    try await test(
      Playing(
        player: player, loader: loader, store: store,
        key: SparseAudioStore.Key(
          setId: set.id, fileSize: Int64(Self.audio.count),
          fingerprint: AudioResourceLoader.fingerprint(for: set)),
        minutes: Double(minutes)))
  }

  /// Waits for a request that makes `condition` true of the pages asked for.
  private func wait(_ description: String, until condition: @escaping ([Int]) -> Bool) async {
    let met = expectation(description: description)
    met.assertForOverFulfill = false
    AudioService.observe { if condition($0) { met.fulfill() } }
    await fulfillment(of: [met], timeout: 20)
  }

  /// Whether the loader asks for another page. It asks within a few milliseconds of wanting one.
  private func asksForMore() async -> Bool {
    let another = XCTestExpectation(description: "another request")
    another.assertForOverFulfill = false
    let count = AudioService.pages.count
    AudioService.observe { if $0.count > count { another.fulfill() } }
    return await XCTWaiter().fulfillment(of: [another], timeout: 0.3) == .completed
  }

  /// Checks that the loader asked for each page up to `last`, in order, and for none past it. AVPlayer
  /// can drop a request and make another, and the page under way is then asked for a second time.
  private func assertAsked(upTo last: Int, _ message: String = "") {
    var asks: [Int: Int] = [:]
    let new = AudioService.pages.filter { page in
      asks[page, default: 0] += 1
      return asks[page] == 1
    }
    XCTAssertEqual(new, Array(0...last), message)
    XCTAssertEqual(asks.filter { $0.value > 2 }, [:], "asked for more than twice \(message)")
  }

  func testReadsHalfAnHourAheadAndKeepsAtLeastTwentyMinutes() async throws {
    try await withSet(ofMinutes: 120) { set in
      // The file is small for its 120 minutes, under 2 KB a second: the rule holds there too.
      // Paused at the start, then at each minute: no page until less than 20 minutes are left.
      for (burst, rests) in [(30.0, 1...9), (41.0, 12...20), (52.0, 23...31)] {
        let last = set.page(before: burst)
        await wait("audio up to minute \(burst)") { $0.last == last }
        for minute in rests { set.loader.updatePlayhead(Double(minute) * 60) }
        let asksOn = await asksForMore()
        XCTAssertFalse(asksOn)
        assertAsked(upTo: last)
        set.loader.updatePlayhead((burst - 19) * 60)
      }
    }
  }

  func testKnowsWhatItHandedOver() async throws {
    try await withSet(ofMinutes: 120) { set in
      let loader = set.loader
      let handed: @Sendable () -> [[Int]] = {
        loader.handedRanges(duration: 7200).map {
          [Int(($0.start / 60).rounded()), Int((($0.start + $0.duration) / 60).rounded())]
        }
      }
      for (minute, ranges) in [(0.0, [[0, 30]]), (11, [[0, 41]]), (120, [[0, 120]])] {
        loader.updatePlayhead(minute * 60)
        let met = XCTNSPredicateExpectation(
          predicate: NSPredicate { _, _ in handed() == ranges }, object: nil)
        await fulfillment(of: [met], timeout: 20)
        XCTAssertEqual(handed(), ranges)
      }
    }
  }

  func testASeekPastTheAudioHeldAsksThereAtOnce() async throws {
    try await withSet(ofMinutes: 120) { set in
      let held = set.page(before: 30)
      await wait("the first burst") { $0.last == held }
      let ready = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "status == %d", AVPlayerItem.Status.readyToPlay.rawValue),
        object: set.player.currentItem)
      await fulfillment(of: [ready], timeout: 20)
      AudioService.hold()
      set.loader.updatePlayhead(16 * 60)
      await wait("the second burst") { $0.last == held + 1 }
      var asked = 0
      for minute in [90.0, 45] {
        asked = AudioService.pages.count
        let place = set.page(before: minute)
        set.seek(to: minute)
        // The page of the burst under way is never answered. AVPlayer looks for its place in an Ogg
        // file from a few pages before it.
        await wait("a page near minute \(minute)") { [asked] in
          $0.count > asked && abs($0[$0.count - 1] - place) <= 4
        }
        XCTAssertEqual(AudioService.held, 1)
      }
      AudioService.release()
      let end = set.page(before: 75)
      await wait("the burst there") { [asked] in $0.dropFirst(asked).contains(end) }
      let asksOn = await asksForMore()
      XCTAssertFalse(asksOn)
      XCTAssertEqual(AudioService.pages.dropFirst(asked).max(), end)
    }
  }

  func testASlowLinkGoesOnPageAfterPage() async throws {
    try await withSet(ofMinutes: 120, holds: true) { set in
      // Each page takes as long as it plays, so no burst ever ends.
      for page in 0..<30 {
        await wait("page \(page)") { $0.last == page }
        XCTAssertLessThanOrEqual(AudioService.held, 1)
        assertAsked(upTo: page)
        set.loader.updatePlayhead(Double(max(0, page - 1)) * 120 * 60 / 46)
        AudioService.answer(page)
      }
    }
  }

  func testLowDataModeRestsBetweenItsOwnSmallBursts() async throws {
    // Two minutes are more than the least the loader gives any request.
    try await withSet(ofMinutes: 10, holds: true) { set in
      await wait("the first page") { $0.last == 0 }
      // The Mac's own network must not take the place of the test's.
      set.loader.monitor.cancel()
      set.loader.queue.sync { set.loader.applyPath(satisfied: true, constrained: true) }
      var last = -1
      for (playhead, end) in [(0.0, 2.0), (0.9, 2.0), (1.1, 3.1), (2.0, 3.1), (2.2, 4.2)] {
        set.loader.updatePlayhead(playhead * 60)
        while last < set.page(before: end) {
          last += 1
          await wait("page \(last)") { [last] in $0.last == last }
          AudioService.answer(last)
        }
        let asksOn = await asksForMore()
        XCTAssertFalse(asksOn)
        assertAsked(upTo: last, "at minute \(playhead)")
      }
    }
  }

  func testAShortSetIsNeverFetchedWholeAndKeepsWhatIsAhead() async throws {
    try await withSet(ofMinutes: 20) { set in
      let room = Int(set.store.readAheadRoom(for: set.key)) / Self.page
      let end = set.page(before: 20)
      XCTAssertLessThan(room, end / 2)
      for minute in 0...20 {
        set.loader.updatePlayhead(Double(minute) * 60)
        let playhead = set.page(before: max(Double(minute), 0.01))
        await wait("half the room ahead of minute \(minute)") {
          ($0.last ?? 0) >= min(end, playhead + room / 2)
        }
        while await asksForMore() {}
        let last = try XCTUnwrap(AudioService.pages.last)
        XCTAssertLessThanOrEqual(last, playhead + room + 1)
        // Each page is written after its request; all of them must then be there together.
        let ahead = Int64(playhead * Self.page)..<min(Int64((last + 1) * Self.page), set.key.fileSize)
        let deadline = ContinuousClock.now + .seconds(20)
        while try await set.store.read(key: set.key, range: ahead) == nil {
          guard ContinuousClock.now < deadline else {
            return XCTFail("The store dropped a page from \(playhead) to \(last)")
          }
          await Task.yield()
        }
      }
      assertAsked(upTo: end)
      XCTAssertLessThanOrEqual(AudioService.pages.count, end + 2, "more than one page asked for again")
    }
  }
}
