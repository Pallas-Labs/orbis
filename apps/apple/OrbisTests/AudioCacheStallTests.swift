import Foundation
import Network
import XCTest

@testable import Orbis
@testable import OrbisKit

/// The audio cache on a path that holds the audio (PAL-4463): real AVPlayer, loader and HTTP. The
/// server faults a whole item's requests, so only a Set that loads again gets past the fault.
///
/// Ways this could go wrong:
/// - The Set waits for a held start until AVPlayer fails it for good, minutes later.
/// - The body slows to a trickle, and AVPlayer's clock runs on over silence.
/// - The reload meets the same fault, and the Set stops trying.
/// - Each connection drops within a page, and the Set asks for the same bytes for ever.
/// - The bytes come back in time, and the Set loads again all the same.
/// - The held audio runs out in the middle, and the Set counts as finished (PAL-4515).
/// - The playback records give AVPlayer's guess at what is loaded, not what it was given.
/// - The whole Set was handed over, and its end with no network waits in Loading.
/// - The audio came from the direct URL, so the test says nothing of the cache.
///
/// The player is muted, so "sound" here means that its clock moves. Nothing here listens.
@MainActor
final class AudioCacheStallTests: XCTestCase {
  /// How many bytes of the file an item gets before its body slows to 16 bytes a second, or its
  /// connection closes; nil for the whole file.
  private struct Fault {
    var first: Int?
    var later: Int?
    var closes = false
    /// Sends nothing more, where the body would slow. On the direct URL AVPlayer's clock runs on
    /// over a slow body.
    var stops = false
    /// The most that one connection sends before it closes.
    var eachConnection = Int.max
  }

  /// Enough audio for AVPlayer to start, and about ten seconds until it runs out. It never starts
  /// on 270,000 bytes with no more to come.
  private static let tenSeconds = 340_000

  private final class HoldingServer: @unchecked Sendable {
    private struct State {
      var items: [String] = []
      var ranges: [String] = []
      var held: [NWConnection] = []
      var released = false
    }

    private let data: Data
    private let fault: Fault
    private let queue = DispatchQueue(label: "orbis.audio-cache-stall")
    private let lock = NSLock()
    private var state = State()
    private var listener: NWListener?
    private(set) var port: UInt16 = 0

    init(data: Data, fault: Fault) {
      self.data = data
      self.fault = fault
    }

    /// How many items have asked for audio.
    var items: Int { lock.withLock { state.items.count } }
    var ranges: [String] { lock.withLock { state.ranges } }
    var size: Int { data.count }

    /// Lets every held body go on at full speed.
    func release() { lock.withLock { state.released = true } }

    func start() throws {
      // The same port again after a stop.
      let parameters = NWParameters.tcp
      parameters.allowLocalEndpointReuse = true
      let listener = try NWListener(using: parameters, on: .init(rawValue: port) ?? .any)
      let ready = DispatchSemaphore(value: 0)
      listener.stateUpdateHandler = { state in
        if case .ready = state { ready.signal() }
      }
      listener.newConnectionHandler = { [weak self] connection in
        guard let self else { return }
        connection.start(queue: self.queue)
        self.receive(connection, buffer: Data())
      }
      listener.start(queue: queue)
      guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue
      else {
        listener.cancel()
        throw URLError(.cannotConnectToHost)
      }
      self.listener = listener
      self.port = port
    }

    func stop() {
      listener?.cancel()
      for connection in lock.withLock({ state.held }) { connection.cancel() }
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
        [weak self] data, _, isComplete, error in
        guard let self, error == nil, !isComplete || data != nil else {
          connection.cancel()
          return
        }
        let next = buffer + (data ?? Data())
        if next.range(of: Data("\r\n\r\n".utf8)) != nil {
          self.respond(connection, head: String(decoding: next, as: UTF8.self))
        } else {
          self.receive(connection, buffer: next)
        }
      }
    }

    private func hold(_ connection: NWConnection, from: Int, end: Int, trickle: Int) {
      queue.asyncAfter(deadline: .now() + 1) { [weak self] in
        guard let self, connection.state == .ready else { return }
        if self.lock.withLock({ self.state.released }) {
          connection.send(
            content: self.data.subdata(in: from..<(end + 1)),
            completion: .contentProcessed { _ in connection.cancel() })
          return
        }
        let next = min(from + trickle, end)
        connection.send(
          content: self.data.subdata(in: from..<next), completion: .contentProcessed { _ in })
        self.hold(connection, from: next, end: end, trickle: trickle)
      }
    }

    private func respond(_ connection: NWConnection, head: String) {
      var fields: [String: String] = [:]
      for line in head.components(separatedBy: "\r\n").dropFirst() {
        let parts = line.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { continue }
        fields[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
      }
      let range = fields["range"] ?? "bytes=0-"
      let bounds = range.dropFirst("bytes=".count).split(separator: "-")
      let start = bounds.first.flatMap { Int($0) } ?? 0
      let end = min(bounds.count > 1 ? Int(bounds[1]) ?? .max : .max, data.count - 1)
      let name = fields["x-playback-session-id"] ?? "unnamed"
      let (item, released) = lock.withLock {
        state.ranges.append(range)
        if !state.items.contains(name) { state.items.append(name) }
        return (state.items.firstIndex(of: name) ?? 0, state.released)
      }
      let limit = released ? nil : item == 0 ? fault.first : fault.later
      let sent = min(limit ?? .max, end + 1) - start
      let through = start + max(0, min(sent, fault.eachConnection))
      var response = "HTTP/1.1 206 Partial Content\r\n"
      response += "Content-Type: audio/ogg\r\n"
      response += "Accept-Ranges: bytes\r\n"
      response += "Content-Range: bytes \(start)-\(end)/\(data.count)\r\n"
      response += "Content-Length: \(end - start + 1)\r\n"
      response += "Connection: close\r\n\r\n"
      var out = Data(response.utf8)
      if through > start { out.append(data.subdata(in: start..<through)) }
      if through > end || fault.closes || fault.eachConnection < .max {
        connection.send(content: out, completion: .contentProcessed { _ in connection.cancel() })
      } else {
        lock.withLock { state.held.append(connection) }
        connection.send(content: out, completion: .contentProcessed { _ in })
        hold(connection, from: through, end: end, trickle: through > start && !fault.stops ? 16 : 0)
      }
    }
  }

  private func set(seconds: Int) -> SavedSet {
    SavedSet(
      id: "held", url: "https://www.youtube.com/watch?v=held1234567", title: "Held",
      source: .youtube, tags: [], createdAt: "2026-01-01T00:00:00.000Z", releasedAt: nil,
      creator: nil, artworkUrl: nil, artworkLargeUrl: nil, durationSeconds: seconds,
      metadataState: "enriched", downloadState: "ready", playlistIds: [],
      playbackPositionSeconds: 0, listenCount: 0, finishCount: 0, lastListenedAt: nil)
  }

  private func withPlayer(
    requestTimeout: TimeInterval? = nil, fault: Fault, seconds: Int = 60, audioPages: Int = 300,
    cache: Bool = true,
    _ test: (AudioPlayer, HoldingServer) async throws -> Void
  ) async throws {
    let server = HoldingServer(data: AudioCacheTestAudio.longOgg(audioPages: audioPages), fault: fault)
    try server.start()
    defer { server.stop() }
    let directory = URL.temporaryDirectory.appending(
      path: "orbis-audio-stall-\(UUID().uuidString)", directoryHint: .isDirectory)
    AudioCache.debugOverrideEnabled = cache
    AudioCache.debugStore = try SparseAudioStore(directory: directory)
    AudioCache.debugRequestTimeout = requestTimeout
    defer {
      AudioCache.debugOverrideEnabled = nil
      AudioCache.debugStore = nil
      AudioCache.debugRequestTimeout = nil
      try? FileManager.default.removeItem(at: directory)
    }
    let player = AudioPlayer()
    defer { player.stop() }
    let base = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
    player.play(set: set(seconds: seconds), baseURL: base, token: "token")
    try await test(player, server)
    // AVPlayer asks the direct URL for two bytes first; the cache's loader asks for whole pages.
    XCTAssertFalse(server.ranges.isEmpty)
    XCTAssertEqual(server.ranges.contains("bytes=0-1"), !cache, "\(server.ranges)")
  }

  private func wait(
    _ description: String, for player: AudioPlayer, timeout: TimeInterval = 20,
    until condition: @escaping @MainActor () -> Bool
  ) async throws {
    let met = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in MainActor.assumeIsolated(condition) }, object: nil)
    let result = await XCTWaiter().fulfillment(of: [met], timeout: timeout)
    guard result == .completed else {
      XCTFail("Timed out waiting for \(description): \(player.state), \(try events(of: player))")
      throw URLError(.timedOut)
    }
  }

  /// The player's own words for what it did.
  private func events(of player: AudioPlayer) throws -> [String] {
    struct Report: Decodable {
      struct Entry: Decodable { let event: PlaybackDiagnostics.Event }
      let entries: [Entry]
    }
    let report = try JSONDecoder().decode(Report.self, from: Data(player.playbackReport().utf8))
    return report.entries.compactMap { entry in
      switch entry.event {
      case .stalled: "stalled"
      case .stallUnrecovered: "stallUnrecovered"
      case .item(let item) where item.phase == .failed:
        "failed.\(item.error?.domain.rawValue ?? "none")"
      case .command(let command) where command.kind == .reload: "reload"
      default: nil
      }
    }
  }

  func testAHeldStartLoadsTheSetAgain() async throws {
    try await withPlayer(requestTimeout: 1, fault: Fault(first: 0, later: nil)) { player, server in
      try await wait("the Set to sound", for: player) {
        player.state == .playing && player.elapsed > 0.2
      }
      XCTAssertEqual(try events(of: player), ["failed.url", "reload"])
      XCTAssertEqual(server.items, 2)
    }
  }

  func testAStartThatStaysHeldFailsAfterItsReload() async throws {
    try await withPlayer(requestTimeout: 1, fault: Fault(first: 0, later: 0)) { player, server in
      try await wait("the Set to fail", for: player) { !player.state.wantsSound }
      XCTAssertEqual(player.state, .failed("This audio would not play."))
      XCTAssertEqual(try events(of: player), ["failed.url", "reload", "failed.url"])
      XCTAssertEqual(server.items, 2)
    }
  }

  func testABodyThatSlowsToATrickleStallsAndLoadsTheSetAgain() async throws {
    try await withPlayer(fault: Fault(first: Self.tenSeconds, later: nil)) { player, server in
      try await wait("sound", for: player) { player.elapsed > 0.2 }
      try await wait("the sound to run out", for: player) { player.state == .loading }
      let place = player.elapsed
      for _ in 0..<PlaybackWatch.windowLooks { player.look() }
      try await wait("sound past the stall", for: player) {
        player.state == .playing && player.elapsed > place + 0.5
      }
      XCTAssertEqual(
        try events(of: player).filter { $0 != "stalled" }, ["stallUnrecovered", "reload"])
      XCTAssertTrue(try events(of: player).contains("stalled"))
      XCTAssertEqual(server.items, 2)
    }
  }

  func testABodyThatStopsAfterItsReloadKeepsTrying() async throws {
    try await withPlayer(fault: Fault(first: Self.tenSeconds, later: 0)) { player, server in
      try await wait("sound", for: player) { player.elapsed > 0.2 }
      try await wait("the sound to run out", for: player) { player.state == .loading }
      // AVPlayer can say it plays for a moment after each reload, until the watch sees its clock.
      for _ in 0..<PlaybackWatch.windowLooks { player.look() }
      try await wait("the first reload to ask", for: player) { server.items == 2 }
      XCTAssertTrue(player.state.wantsSound)
      for _ in 0..<(2 * PlaybackWatch.windowLooks) { player.look() }
      try await wait("the second reload to ask", for: player) { server.items == 3 }
      XCTAssertTrue(player.state.wantsSound)
      XCTAssertEqual(
        try events(of: player).filter { $0 != "stalled" },
        ["stallUnrecovered", "reload", "stallUnrecovered", "reload"])
    }
  }

  func testAStartThatDropsBeforeAnyAudioLoadsTheSetAgain() async throws {
    let fault = Fault(first: 15_000, closes: true)
    try await withPlayer(requestTimeout: 1, fault: fault) { player, server in
      try await wait("the Set to sound", for: player) {
        player.state == .playing && player.elapsed > 0.2
      }
      XCTAssertEqual(try events(of: player), ["failed.url", "reload"])
      XCTAssertEqual(server.items, 2)
    }
  }

  func testABodyThatDropsAtOnePlaceLoadsTheSetAgain() async throws {
    let fault = Fault(first: Self.tenSeconds, closes: true)
    // AVPlayer can take more than a second to sound, and the item must not give up before that.
    try await withPlayer(requestTimeout: 5, fault: fault) { player, server in
      try await wait("sound", for: player) { player.elapsed > 0.2 }
      try await wait("the sound to run out", for: player) { player.state == .loading }
      let place = player.elapsed
      XCTAssertEqual(server.items, 1)
      try await wait("sound past the drop", for: player) {
        player.state == .playing && player.elapsed > place + 0.5
      }
      XCTAssertEqual(try events(of: player).filter { $0 != "stalled" }, ["failed.url", "reload"])
      XCTAssertEqual(server.items, 2)
    }
  }

  func testConnectionsThatDropWithinAPageStillPlayTheSet() async throws {
    try await withPlayer(fault: Fault(eachConnection: 100_000)) { player, server in
      try await wait("sound past the first page", for: player) { player.elapsed > 11 }
      XCTAssertEqual(try events(of: player), [])
      XCTAssertEqual(server.items, 1)
    }
  }

  func testConnectionsThatDropBeforeOnePieceStillStartTheSet() async throws {
    let fault = Fault(eachConnection: AudioResourceLoader.deliveryBytes - 1_000)
    try await withPlayer(fault: fault) { player, server in
      // About one connection a second, so some 23 of them until AVPlayer has enough to start.
      try await wait("sound", for: player, timeout: 40) { player.elapsed > 0.2 }
      XCTAssertEqual(try events(of: player).filter { $0 != "stalled" }, [])
      XCTAssertEqual(server.items, 1)
    }
  }

  func testBytesThatComeBackInTimeLoadNothingAgain() async throws {
    try await withPlayer(fault: Fault(first: Self.tenSeconds)) { player, server in
      try await wait("sound", for: player) { player.elapsed > 0.2 }
      player.pause()
      try await wait("the pause", for: player) { player.state == .paused }
      player.resume()
      try await wait("sound after the pause", for: player) {
        player.state == .playing && player.elapsed > 1.5
      }
      XCTAssertEqual(try events(of: player), [])
      // AVPlayer's clock can stand still for some ten seconds after a seek inside a body that
      // stopped, on the direct URL too, and that counts as a stall. It goes on by itself.
      player.seek(to: 5)
      try await wait("sound after the seek", for: player) {
        player.state == .playing && player.elapsed > 5.2
      }
      server.release()
      try await wait("sound past the held bytes", for: player) { player.elapsed > 14 }
      XCTAssertEqual(try events(of: player).filter { $0 != "stalled" }, [])
      XCTAssertEqual(server.items, 1)
    }
  }

  func testTheRecordsSayWhatThePlayerWasGiven() async throws {
    struct Report: Decodable {
      struct Entry: Decodable { let snapshot: PlaybackDiagnostics.Snapshot }
      let entries: [Entry]
    }
    try await withPlayer(fault: Fault(first: 2_000_000, stops: true)) { player, server in
      try await wait("sound", for: player) { player.elapsed > 0.2 }
      let given = 60 * 2_000_000 / Double(server.size)
      try await wait("every byte that came", for: player) {
        guard
          let report = try? JSONDecoder().decode(
            Report.self, from: Data(player.playbackReport().utf8)),
          let ranges = report.entries.last?.snapshot.bufferRanges, ranges.count == 1,
          let start = ranges[0].start.value, let duration = ranges[0].duration.value
        else { return false }
        // The loader hands over at least `deliveryBytes` at a time.
        return start == 0 && abs(duration - given) < 1
      }
    }
  }

  func testHeldAudioThatRunsOutKeepsTheSetAndItsPlace() async throws {
    try await runOutInTheMiddle(cache: true, cut: false)
  }

  func testHeldAudioThatRunsOutKeepsTheSetAndItsPlaceWithNoCache() async throws {
    try await runOutInTheMiddle(cache: false, cut: false)
  }

  func testALostConnectionKeepsTheSetAndItsPlace() async throws {
    try await runOutInTheMiddle(cache: true, cut: true)
  }

  func testALostConnectionKeepsTheSetAndItsPlaceWithNoCache() async throws {
    try await runOutInTheMiddle(cache: false, cut: true)
  }

  /// The signal goes with about half of the Set handed over, and comes back once the held audio has
  /// run out. `cut` closes the connection and refuses new ones; without it the bytes just stop.
  private func runOutInTheMiddle(cache: Bool, cut: Bool) async throws {
    try await withPlayer(fault: Fault(first: 2_000_000, later: 0, stops: true), cache: cache) { player, server in
      let finished = expectation(description: "a finish")
      finished.isInverted = true
      player.onFinished = { _ in finished.fulfill() }
      try await wait("sound", for: player) { player.elapsed > 0.2 }
      player.seek(to: 22)
      try await wait("sound after the seek", for: player) { player.elapsed > 22.2 }
      if cut { server.stop() }
      try await wait("the sound to run out", for: player, timeout: 40) { player.state == .loading }
      let place = player.elapsed
      // AVPlayer ends the item there, and again after about nine seconds.
      await fulfillment(of: [finished], timeout: 12)
      XCTAssertTrue(player.state.wantsSound)
      XCTAssertEqual(player.elapsed, place, accuracy: 1)

      server.release()
      if cut { try server.start() }
      try await wait("sound past the held bytes", for: player, timeout: 60) {
        player.state == .playing && player.elapsed > place + 2
      }
    }
  }

  func testAWholeSetFinishesOnceWithNoNetwork() async throws {
    try await endWithNoNetwork(cache: true)
  }

  func testAWholeSetFinishesOnceWithNoNetworkAndNoCache() async throws {
    try await endWithNoNetwork(cache: false)
  }

  private func endWithNoNetwork(cache: Bool) async throws {
    // As long as AVPlayer plays it, and long enough that its last quarter holds the clock's step back.
    try await withPlayer(fault: Fault(), seconds: 132, audioPages: 600, cache: cache) { player, server in
      var finishes = 0
      player.onFinished = { _ in finishes += 1 }
      try await wait("sound", for: player) { player.elapsed > 0.2 }
      player.seek(to: 114)
      try await wait("the last bytes", for: player) {
        server.ranges.contains { $0.hasSuffix("-\(server.size - 1)") }
      }
      try await wait("sound after the seek", for: player) { player.elapsed > 115 }
      server.stop()
      // AVPlayer can end it with its clock up to 16 seconds back.
      try await wait("the end", for: player, timeout: 60) { finishes > 0 }
      let again = expectation(description: "a second finish")
      again.isInverted = true
      player.onFinished = { _ in again.fulfill() }
      await fulfillment(of: [again], timeout: 3)
      XCTAssertEqual(finishes, 1)
    }
  }
}
