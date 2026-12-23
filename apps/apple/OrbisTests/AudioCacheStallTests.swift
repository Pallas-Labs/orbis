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
/// - The audio came from the direct URL, so the test says nothing of the cache.
@MainActor
final class AudioCacheStallTests: XCTestCase {
  /// How many bytes of the file an item gets before its body slows to 16 bytes a second; nil for
  /// the whole file.
  private struct Fault {
    let first: Int?
    let later: Int?
  }

  /// Enough audio for AVPlayer to start, and about ten seconds until it runs out. It never starts
  /// on 270,000 bytes with no more to come.
  private static let tenSeconds = 340_000

  private final class HoldingServer: @unchecked Sendable {
    private struct State {
      var items: [String] = []
      var ranges: [String] = []
      var held: [NWConnection] = []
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

    func start() throws {
      let listener = try NWListener(using: .tcp, on: .any)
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

    private func trickle(_ connection: NWConnection, from: Int, end: Int) {
      queue.asyncAfter(deadline: .now() + 1) { [weak self] in
        guard let self, from + 16 <= end, connection.state == .ready else { return }
        connection.send(
          content: self.data.subdata(in: from..<(from + 16)), completion: .contentProcessed { _ in })
        self.trickle(connection, from: from + 16, end: end)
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
      let item = lock.withLock {
        state.ranges.append(range)
        if !state.items.contains(name) { state.items.append(name) }
        return state.items.firstIndex(of: name) ?? 0
      }
      let through = min((item == 0 ? fault.first : fault.later) ?? .max, end + 1)
      var response = "HTTP/1.1 206 Partial Content\r\n"
      response += "Content-Type: audio/ogg\r\n"
      response += "Accept-Ranges: bytes\r\n"
      response += "Content-Range: bytes \(start)-\(end)/\(data.count)\r\n"
      response += "Content-Length: \(end - start + 1)\r\n"
      response += "Connection: close\r\n\r\n"
      var out = Data(response.utf8)
      if through > start { out.append(data.subdata(in: start..<through)) }
      if through > end {
        connection.send(content: out, completion: .contentProcessed { _ in connection.cancel() })
      } else {
        lock.withLock { state.held.append(connection) }
        connection.send(content: out, completion: .contentProcessed { _ in })
        if through > start { trickle(connection, from: through, end: end) }
      }
    }
  }

  private func set() -> SavedSet {
    SavedSet(
      id: "held", url: "https://www.youtube.com/watch?v=held1234567", title: "Held",
      source: .youtube, tags: [], createdAt: "2026-01-01T00:00:00.000Z", releasedAt: nil,
      creator: nil, artworkUrl: nil, artworkLargeUrl: nil, durationSeconds: 60,
      metadataState: "enriched", downloadState: "ready", playlistIds: [],
      playbackPositionSeconds: 0, listenCount: 0, finishCount: 0, lastListenedAt: nil)
  }

  private func withPlayer(
    requestTimeout: TimeInterval? = nil, fault: Fault,
    _ test: (AudioPlayer, HoldingServer) async throws -> Void
  ) async throws {
    let server = HoldingServer(data: AudioCacheTestAudio.longOgg(audioPages: 300), fault: fault)
    try server.start()
    defer { server.stop() }
    let directory = URL.temporaryDirectory.appending(
      path: "orbis-audio-stall-\(UUID().uuidString)", directoryHint: .isDirectory)
    AudioCache.debugOverrideEnabled = true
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
    player.play(set: set(), baseURL: base, token: "token")
    try await test(player, server)
    // AVPlayer asks the direct URL for two bytes first; the cache's loader asks for whole pages.
    XCTAssertFalse(server.ranges.isEmpty)
    XCTAssertFalse(server.ranges.contains("bytes=0-1"), "not the cache: \(server.ranges)")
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
}
