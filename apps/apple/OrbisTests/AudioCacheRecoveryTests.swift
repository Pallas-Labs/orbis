import AVFoundation
import Foundation
import Network
import XCTest

@testable import Orbis
@testable import OrbisKit

/// A Set that has sounded keeps playing when a range request gets 502 and can ask for the range
/// again once the service answers 206, with the cache off and with it on. A 404 answer after the
/// sound still ends the Set at once on the cache path. While the direct audio loads after a fault
/// of the cache, the Set keeps its place (PAL-4620).
///
/// The player is muted, so "sound" here means that its clock moves. Nothing here listens.
@MainActor
final class AudioCacheRecoveryTests: XCTestCase {
  private final class RangeServer: @unchecked Sendable {
    enum Mode {
      case ok
      case fail(Int)
    }

    let data: Data
    let partialBytes: Int?
    private let queue = DispatchQueue(label: "orbis.audio-cache-recovery")
    private let lock = NSLock()
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private var mode: Mode = .ok
    private var holdFrom: Int
    private var holdActive = true
    private var held: [(NWConnection, Int, Int)] = []
    private var bodyConnection: NWConnection?
    private var partialSent = false
    private var _failures = 0
    private var _recoveries = 0

    init(data: Data, holdFrom: Int, partialBytes: Int? = nil) {
      self.data = data
      self.holdFrom = holdFrom
      self.partialBytes = partialBytes
    }

    func start() throws {
      let listener = try NWListener(using: .tcp, on: .any)
      let ready = DispatchSemaphore(value: 0)
      listener.stateUpdateHandler = { state in
        if case .ready = state { ready.signal() }
      }
      listener.newConnectionHandler = { [weak self] connection in
        connection.start(queue: self?.queue ?? .global())
        self?.receive(connection, buffer: Data())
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
      listener = nil
    }

    func setMode(_ mode: Mode) {
      lock.lock()
      self.mode = mode
      lock.unlock()
    }

    /// Answers what waits, and holds every later request when `holdingRest`.
    func releaseHeld(holdingRest: Bool = false) {
      lock.lock()
      holdActive = holdingRest
      holdFrom = 0
      let pending = held
      held = []
      let mode = self.mode
      lock.unlock()
      for (connection, start, end) in pending {
        respond(connection, start: start, end: end, mode: mode)
      }
    }

    /// Whether a request from the first byte waits, which only the direct audio makes once the cache
    /// holds the first page.
    var holdsDirectAudio: Bool {
      lock.lock()
      defer { lock.unlock() }
      return held.contains { $0.1 == 0 }
    }

    func abortBody() {
      lock.lock()
      let connection = bodyConnection
      bodyConnection = nil
      lock.unlock()
      connection?.cancel()
    }

    var failures: Int {
      lock.lock()
      defer { lock.unlock() }
      return _failures
    }

    var recoveries: Int {
      lock.lock()
      defer { lock.unlock() }
      return _recoveries
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
        [weak self] data, _, isComplete, error in
        guard let self else {
          connection.cancel()
          return
        }
        var next = buffer
        if let data { next.append(data) }
        if next.range(of: Data("\r\n\r\n".utf8)) != nil || isComplete || error != nil {
          self.handle(connection, request: next)
        } else {
          self.receive(connection, buffer: next)
        }
      }
    }

    private func handle(_ connection: NWConnection, request: Data) {
      let head = String(decoding: request, as: UTF8.self)
      var range = (0, data.count - 1)
      for line in head.components(separatedBy: "\r\n").dropFirst()
      where line.lowercased().hasPrefix("range:") {
        let value = line.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)
        let parts = value.replacingOccurrences(of: "bytes=", with: "")
          .split(separator: "-", omittingEmptySubsequences: false)
        let start = Int(parts[0]) ?? 0
        let end = parts.count > 1 ? (Int(parts[1]) ?? data.count - 1) : data.count - 1
        range = (start, end)
      }
      lock.lock()
      let shouldHold = holdActive && range.0 >= holdFrom
      let mode = self.mode
      if shouldHold {
        held.append((connection, range.0, range.1))
        lock.unlock()
        return
      }
      lock.unlock()
      respond(connection, start: range.0, end: range.1, mode: mode)
    }

    private func respond(_ connection: NWConnection, start: Int, end: Int, mode: Mode) {
      switch mode {
      case .fail(let status):
        lock.lock()
        _failures += 1
        lock.unlock()
        let body = Data("{\"message\":\"status\"}".utf8)
        var response = "HTTP/1.1 \(status) Status\r\n"
        response += "Content-Type: application/json\r\n"
        response += "Content-Length: \(body.count)\r\n"
        response += "Connection: close\r\n\r\n"
        var out = Data(response.utf8)
        out.append(body)
        connection.send(content: out, completion: .contentProcessed { _ in connection.cancel() })
      case .ok:
        let finishedEnd = min(end, data.count - 1)
        let fullBody = data.subdata(in: start..<(finishedEnd + 1))
        lock.lock()
        let canPartial = !partialSent
        if canPartial, partialBytes != nil, start == 0, end > 1_000 {
          partialSent = true
        }
        if _failures > 0 { _recoveries += 1 }
        lock.unlock()
        let partial =
          partialBytes.flatMap {
            canPartial && $0 < fullBody.count && start == 0 && end > 1_000 ? $0 : nil
          }
        let body = partial.map { fullBody.subdata(in: 0..<$0) } ?? fullBody
        var response = "HTTP/1.1 206 Partial Content\r\n"
        response += "Content-Type: audio/ogg\r\n"
        response += "Accept-Ranges: bytes\r\n"
        response += "Content-Range: bytes \(start)-\(finishedEnd)/\(data.count)\r\n"
        response += "Content-Length: \(fullBody.count)\r\n"
        response += "Connection: \(partial == nil ? "close" : "keep-alive")\r\n\r\n"
        var out = Data(response.utf8)
        out.append(body)
        if partial != nil {
          lock.lock()
          bodyConnection = connection
          lock.unlock()
          connection.send(content: out, completion: .contentProcessed { _ in })
        } else {
          connection.send(content: out, completion: .contentProcessed { _ in connection.cancel() })
        }
      }
    }
  }

  private let audio = AudioCacheTestAudio.longOgg()

  private func set() -> SavedSet {
    SavedSet(
      id: "recovery", url: "https://www.youtube.com/watch?v=recovery123", title: "Recovery",
      source: .youtube, tags: [], createdAt: "2026-01-01T00:00:00.000Z", releasedAt: nil,
      creator: nil, artworkUrl: nil, artworkLargeUrl: nil, durationSeconds: 21,
      metadataState: "enriched", downloadState: "ready", playlistIds: [],
      playbackPositionSeconds: 0, listenCount: 0, finishCount: 0, lastListenedAt: nil)
  }

  private func pause(ms: Double) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      DispatchQueue.main.asyncAfter(deadline: .now() + ms / 1000) {
        continuation.resume()
      }
    }
  }

  private func wait(
    _ description: String, timeout: Double = 8, until condition: () -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return }
      await pause(ms: 30)
    }
    XCTFail("Timed out waiting for \(description)")
    throw URLError(.timedOut)
  }

  private func withPlayer(
    cache: Bool, _ test: (AudioPlayer, RangeServer) async throws -> Void
  ) async throws {
    let server = RangeServer(
      data: audio, holdFrom: cache ? 524_288 : 1, partialBytes: cache ? nil : 550_000)
    try server.start()
    defer { server.stop() }
    let directory = URL.temporaryDirectory.appending(
      path: "orbis-audio-recovery-\(UUID().uuidString)", directoryHint: .isDirectory)
    let store = try SparseAudioStore(directory: directory)
    AudioCache.debugOverrideEnabled = cache
    AudioCache.debugStore = cache ? store : nil
    defer {
      AudioCache.debugOverrideEnabled = nil
      AudioCache.debugStore = nil
      try? FileManager.default.removeItem(at: directory)
    }
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    defer { player.stop() }
    let base = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
    player.play(set: set(), baseURL: base, token: "token", startAt: 0)
    try await wait("the Set to sound with cache \(cache)") {
      player.state == .playing && player.elapsed > 0.2
    }
    try await test(player, server)
  }

  func testServerErrorAfterSoundRecoversWhen206Returns() async throws {
    for cache in [false, true] {
      try await withPlayer(cache: cache) { player, server in
        let before = player.elapsed
        server.setMode(.fail(502))
        server.releaseHeld()
        server.abortBody()
        try await wait("a 502 after sound with cache \(cache)") { server.failures > 0 }
        await pause(ms: 400)
        assertNotFailed(player, cache: cache)
        server.setMode(.ok)
        try await wait("a 206 after the 502 with cache \(cache)", timeout: 30) {
          server.recoveries > 0
        }
        let landed = player.elapsed
        await pause(ms: 1_100)
        XCTAssertEqual(player.state, .playing, "cache \(cache)")
        XCTAssertGreaterThan(player.elapsed, landed + 0.1, "cache \(cache)")
        XCTAssertGreaterThan(player.elapsed, before, "cache \(cache)")
      }
    }
  }

  /// With the cache on, a 404 after sound must not leave the player on Loading: the loader fails,
  /// falls back to the direct URL, and the final answer fails the Set at once. The player's own
  /// post-sound handling of each final URL code with the flag off is covered by
  /// `PlaybackRecoveryTests.testAnHTTPFailureAfterSoundEndsTheSetAtOnce`.
  func testNotFoundAfterSoundFailsAtOnce() async throws {
    try await withPlayer(cache: true) { player, server in
      server.setMode(.fail(404))
      server.releaseHeld()
      try await wait("the 404 after sound to fail the Set", timeout: 4) {
        if case .failed = player.state { return true }
        return false
      }
      XCTAssertEqual(player.state, .failed("This audio would not play."))
    }
  }

  /// The place on the screen, or the one a report would save when that is lower.
  private func lowerPlace(_ player: AudioPlayer) -> TimeInterval {
    min(player.elapsed, player.settledPosition ?? player.elapsed)
  }

  /// The cache fails in the middle of a Set and the direct audio is slow. Neither the clock on the
  /// screen nor the place to save falls back meanwhile, whether the direct audio then plays or not.
  func testAFaultInTheMiddleOfASetKeepsItsPlace() async throws {
    for directPlays in [true, false] {
      try await withPlayer(cache: true) { player, server in
        try await wait("the middle of the Set") { player.elapsed > 2 }
        let place = player.elapsed
        var lowest = place
        server.setMode(.fail(404))
        server.releaseHeld(holdingRest: true)
        try await wait("the direct audio to be asked for") {
          lowest = min(lowest, lowerPlace(player))
          return server.holdsDirectAudio
        }
        for _ in 0..<40 {
          lowest = min(lowest, lowerPlace(player))
          await pause(ms: 30)
        }
        if directPlays { server.setMode(.ok) }
        server.releaseHeld()
        try await wait("the end of the fault, direct audio \(directPlays)") {
          lowest = min(lowest, lowerPlace(player))
          if directPlays { return player.state == .playing && player.elapsed > place + 0.5 }
          return player.state == .failed("This audio would not play.")
        }
        lowest = min(lowest, lowerPlace(player))
        // A seek lands within a packet of the last tick.
        XCTAssertGreaterThan(lowest, place - 0.1, "direct audio \(directPlays)")
      }
    }
  }

  private func assertNotFailed(_ player: AudioPlayer, cache: Bool) {
    if case .failed = player.state {
      XCTFail("audio failed during 502 with cache \(cache): \(player.state)")
    }
  }
}
