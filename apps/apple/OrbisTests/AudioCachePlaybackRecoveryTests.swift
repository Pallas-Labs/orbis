import AVFoundation
import Foundation
import Network
import XCTest

@testable import Orbis
@testable import OrbisKit

/// PAL-4463: the audio cache's page loader must hand a network failure to AVPlayer as a URL
/// failure, and a stopped body must not look like a stall while there is still sound to play.
///
/// The server serves a real Ogg stream in 256 KiB cache pages. A test checks the recorded ranges
/// to prove that the cache served the audio rather than AVPlayer's direct request.
@MainActor
final class AudioCachePlaybackRecoveryTests: XCTestCase {
  private final class FaultServer: @unchecked Sendable {
    enum Mode {
      case hold
      case full
      case stop(at: Int)
      case drop(at: Int)
    }

    struct RecordedRequest: Sendable {
      let range: String?
      let start: Int
      let end: Int
      let sent: Int
    }

    private final class Held {
      let connection: NWConnection
      let start: Int
      let end: Int
      let record: Int
      var sent: Int

      init(connection: NWConnection, start: Int, end: Int, record: Int, sent: Int) {
        self.connection = connection
        self.start = start
        self.end = end
        self.record = record
        self.sent = sent
      }
    }

    let data: Data
    private let queue = DispatchQueue(label: "orbis.audio-cache-playback-recovery")
    private let lock = NSLock()
    private var listener: NWListener?
    private var held: [Held] = []
    private var records: [RecordedRequest] = []
    private var mode: Mode
    private(set) var port: UInt16 = 0

    init(data: Data, mode: Mode) {
      self.data = data
      self.mode = mode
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
      lock.lock()
      let pending = held
      held = []
      lock.unlock()
      for item in pending { item.connection.cancel() }
    }

    func release() {
      lock.lock()
      mode = .full
      let pending = held
      held = []
      lock.unlock()
      for item in pending { sendRemainder(item) }
    }

    func requests() -> [RecordedRequest] {
      lock.lock()
      defer { lock.unlock() }
      return records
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
      var rangeHeader: String?
      var requestedStart = 0
      var requestedEnd = data.count - 1
      for line in head.components(separatedBy: "\r\n").dropFirst() {
        let lower = line.lowercased()
        guard lower.hasPrefix("range:") else { continue }
        let value = line.split(separator: ":", maxSplits: 1)[1]
          .trimmingCharacters(in: .whitespaces)
        rangeHeader = value
        let bounds = value.replacingOccurrences(of: "bytes=", with: "")
          .split(separator: "-", omittingEmptySubsequences: false)
        if let start = Int(bounds[0]) { requestedStart = start }
        if bounds.count > 1, let end = Int(bounds[1]) { requestedEnd = end }
        break
      }
      let rawRequestedEnd = requestedEnd
      requestedEnd = min(requestedEnd, data.count - 1)
      guard requestedStart >= 0, requestedStart < data.count, requestedEnd >= requestedStart else {
        let response = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        return
      }
      lock.lock()
      let action = mode
      let index = records.count
      records.append(
        RecordedRequest(
          range: rangeHeader, start: requestedStart, end: rawRequestedEnd, sent: 0))
      lock.unlock()

      let headers = responseHeaders(start: requestedStart, end: requestedEnd)
      switch action {
      case .full:
        var response = headers
        response.append(data.subdata(in: requestedStart..<(requestedEnd + 1)))
        markSent(index, requestedEnd - requestedStart + 1)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
      case .hold:
        connection.send(content: headers, completion: .contentProcessed { _ in })
        lock.lock()
        held.append(Held(connection: connection, start: requestedStart, end: requestedEnd, record: index, sent: 0))
        lock.unlock()
      case .stop(let cutoff):
        if requestedStart >= cutoff {
          connection.send(content: headers, completion: .contentProcessed { _ in })
          lock.lock()
          held.append(Held(connection: connection, start: requestedStart, end: requestedEnd, record: index, sent: 0))
          lock.unlock()
          return
        }
        let endExclusive = min(requestedEnd + 1, cutoff)
        let sent = max(0, endExclusive - requestedStart)
        var response = headers
        if sent > 0 { response.append(data.subdata(in: requestedStart..<(requestedStart + sent))) }
        if sent == requestedEnd - requestedStart + 1 {
          markSent(index, sent)
          connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        } else {
          markSent(index, sent)
          connection.send(content: response, completion: .contentProcessed { _ in })
          lock.lock()
          held.append(
            Held(connection: connection, start: requestedStart, end: requestedEnd, record: index, sent: sent))
          lock.unlock()
        }
      case .drop(let cutoff):
        let endExclusive = min(requestedEnd + 1, cutoff)
        let sent = max(0, endExclusive - requestedStart)
        var response = headers
        if sent > 0 { response.append(data.subdata(in: requestedStart..<(requestedStart + sent))) }
        markSent(index, sent)
        connection.send(content: response, completion: .contentProcessed { _ in
          self.queue.asyncAfter(deadline: .now() + 0.1) { connection.cancel() }
        })
      }
    }

    private func responseHeaders(start: Int, end: Int) -> Data {
      var headers = "HTTP/1.1 206 Partial Content\r\n"
      headers += "Content-Type: audio/ogg\r\n"
      headers += "Accept-Ranges: bytes\r\n"
      headers += "Content-Range: bytes \(start)-\(end)/\(data.count)\r\n"
      headers += "Content-Length: \(end - start + 1)\r\n"
      headers += "Connection: keep-alive\r\n\r\n"
      return Data(headers.utf8)
    }

    private func markSent(_ index: Int, _ sent: Int) {
      lock.lock()
      if index < records.count {
        let old = records[index]
        records[index] = RecordedRequest(range: old.range, start: old.start, end: old.end, sent: sent)
      }
      lock.unlock()
    }

    private func sendRemainder(_ item: Held) {
      let total = item.end - item.start + 1
      let remaining = total - item.sent
      markSent(item.record, item.sent + remaining)
      if remaining <= 0 {
        item.connection.cancel()
        return
      }
      let body = data.subdata(in: (item.start + item.sent)..<(item.end + 1))
      item.connection.send(content: body, completion: .contentProcessed { _ in item.connection.cancel() })
    }
  }

  private let heldAudio = AudioCacheTestAudio.longOgg(audioPages: 180)
  private let audio = AudioCacheTestAudio.playbackOgg
  private let pageBytes = Int(SparseAudioStore.pageBytes)

  /// The last complete Ogg page boundary at or before `limit`, so the body stops between Ogg pages
  /// and AVFoundation sees a clean end to the audio it has.
  private func oggBoundary(in data: Data, atOrBefore limit: Int) -> Int {
    var offset = 0
    var last = 0
    let signature = Data("OggS".utf8)
    while offset + 27 <= data.count, offset < limit,
      data[offset..<(offset + 4)] == signature
    {
      let segments = Int(data[offset + 26])
      guard offset + 27 + segments <= data.count else { break }
      let body = data[(offset + 27)..<(offset + 27 + segments)].reduce(0) {
        $0 + Int($1)
      }
      let next = offset + 27 + segments + body
      guard next <= limit else { break }
      last = next
      offset = next
    }
    return last
  }

  private func set(duration: Int) -> SavedSet {
    SavedSet(
      id: "recovery", url: "https://www.youtube.com/watch?v=recovery123", title: "Recovery",
      source: .youtube, tags: [], createdAt: "2026-01-01T00:00:00.000Z", releasedAt: nil,
      creator: nil, artworkUrl: nil, artworkLargeUrl: nil, durationSeconds: duration,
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

  private func waitFor(_ description: String, timeout: TimeInterval, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return }
      await pause(ms: 50)
    }
    XCTFail("Timed out waiting for \(description)")
    throw URLError(.timedOut)
  }

  private func report(_ player: AudioPlayer) throws -> PlaybackDiagnostics.Report {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(
      PlaybackDiagnostics.Report.self, from: Data(player.playbackReport().utf8))
  }

  private func hasStalled(_ report: PlaybackDiagnostics.Report) -> Bool {
    report.entries.contains {
      if case .stalled = $0.event { return true }
      return false
    }
  }

  private func hasStallUnrecovered(_ report: PlaybackDiagnostics.Report) -> Bool {
    report.entries.contains {
      if case .stallUnrecovered = $0.event { return true }
      return false
    }
  }

  private func hasAutomaticReload(_ report: PlaybackDiagnostics.Report) -> Bool {
    report.entries.contains {
      guard case .command(let command) = $0.event else { return false }
      return command.kind == .reload && command.origin == .automatic
    }
  }

  private func automaticReloads(_ report: PlaybackDiagnostics.Report) -> Int {
    report.entries.filter {
      if case .command(let command) = $0.event {
        return command.kind == .reload && command.origin == .automatic
      }
      return false
    }.count
  }

  private func stallUnrecovered(_ report: PlaybackDiagnostics.Report) -> Int {
    report.entries.filter {
      if case .stallUnrecovered = $0.event { return true }
      return false
    }.count
  }

  private func withPlayer(
    server: FaultServer, duration: Int,
    _ body: (AudioPlayer, FaultServer) async throws -> Void
  ) async throws {
    try server.start()
    defer { server.stop() }
    let directory = URL.temporaryDirectory.appending(
      path: "orbis-audio-playback-recovery-\(UUID().uuidString)", directoryHint: .isDirectory)
    let store = try SparseAudioStore(directory: directory)
    AudioCache.debugOverrideEnabled = true
    AudioCache.debugDirectory = directory
    AudioCache.debugStore = store
    defer {
      AudioCache.debugOverrideEnabled = nil
      AudioCache.debugDirectory = nil
      AudioCache.debugStore = nil
      try? FileManager.default.removeItem(at: directory)
    }
    let player = AudioPlayer()
    defer { player.stop() }
    let base = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
    player.play(set: set(duration: duration), baseURL: base, token: "token", startAt: 0)
    player.player?.volume = 0
    player.player?.isMuted = true
    try await body(player, server)
  }

  private func assertPageRequests(
    _ server: FaultServer, data: Data, file: StaticString = #filePath, line: UInt = #line
  ) {
    let requests = server.requests()
    XCTAssertFalse(requests.isEmpty, "the cache must have requested audio", file: file, line: line)
    XCTAssertTrue(
      requests.contains { $0.end - $0.start + 1 == pageBytes },
      "the cache must ask for 256 KiB pages: \(requests)", file: file, line: line)
    for request in requests {
      XCTAssertNotNil(request.range, "every cache fetch has a range", file: file, line: line)
      XCTAssertEqual(
        request.start % pageBytes, 0, "range starts on a page boundary: \(request)", file: file,
        line: line)
      let pageEnd = request.start + pageBytes - 1
      let fileEnd = request.start + min(pageBytes, data.count - request.start) - 1
      XCTAssertTrue(
        request.end == pageEnd || request.end == fileEnd,
        "a cache fetch asks for one 256 KiB page: \(request)", file: file, line: line)
    }
  }

  func testHeldAudioStartReportsURLFailureAndReloadsThroughCache() async throws {
    let server = FaultServer(data: heldAudio, mode: .hold)
    try await withPlayer(server: server, duration: 40) { player, server in
      var failure: PlaybackDiagnostics.NormalizedError?
      let deadline = Date().addingTimeInterval(45)
      while Date() < deadline {
        let entries = try report(player).entries
        for entry in entries {
          if case .item(let item) = entry.event, item.phase == .failed, let error = item.error {
            failure = error
          }
        }
        if failure != nil { break }
        await pause(ms: 100)
      }
      let error = try XCTUnwrap(failure, "the held body must fail the item, not hang it")
      XCTAssertEqual(error.domain, .url, "a held body is a URL network failure")
      XCTAssertEqual(error.code, URLError.timedOut.rawValue)
      server.release()
      try await waitFor("the automatic reload to play", timeout: 10) {
        player.state == .playing && player.elapsed > 0.5
      }
      let reloaded = try report(player)
      XCTAssertTrue(hasAutomaticReload(reloaded), "the failed held item must reload automatically")
      XCTAssertEqual(
        reloaded.entries.filter {
          if case .item(let item) = $0.event, item.phase == .failed { return true }
          return false
        }.count, 1, "one failed item, then one automatic reload")
      assertPageRequests(server, data: heldAudio)
    }
  }

  func testBufferedBodyStopsWithoutStallUntilDryAndBytesReturningEndIt() async throws {
    let cutoff = oggBoundary(in: audio, atOrBefore: 32_000)
    XCTAssertGreaterThan(cutoff, 0)
    let server = FaultServer(data: audio, mode: .stop(at: cutoff))
    try await withPlayer(server: server, duration: 45) { player, server in
      player.player?.volume = 0.0001
      player.player?.isMuted = false
      try await waitFor("the Set to play", timeout: 10) {
        player.state == .playing && player.elapsed > 0.3
      }
      try await waitFor("the loader to stop at the held page", timeout: 10) {
        server.requests().contains {
          $0.start <= cutoff && cutoff <= $0.end && $0.sent >= cutoff - $0.start
        }
      }
      let before = player.elapsed
      await pause(ms: 2500)
      XCTAssertEqual(player.state, .playing)
      XCTAssertGreaterThan(player.elapsed, before + 1.5, "sound still comes from the buffer")
      XCTAssertFalse(hasStalled(try report(player)), "bytes stopped, but 30 s of audio is still buffered")

      player.pause()
      await pause(ms: 1200)
      XCTAssertFalse(hasStalled(try report(player)), "a pause is not a stall")
      player.resume()
      try await waitFor("the Set to resume", timeout: 5) { player.state == .playing }

      player.seek(to: 2)
      await pause(ms: 1200)
      XCTAssertFalse(hasStalled(try report(player)), "a seek is not a stall")
      XCTAssertEqual(player.state, .playing)

      try await waitFor("a stall once the buffered audio runs out", timeout: 45) {
        hasStalled(try! report(player))
      }
      let stalled = try report(player)
      let sample = try XCTUnwrap(
        stalled.entries.first {
          if case .stalled = $0.event { return true }
          return false
        }, "a stall once buffered audio runs out; requests=\(server.requests())")
      XCTAssertGreaterThan(sample.snapshot.actualTime.value ?? 0, 25, "the place ran out of audio first")
      XCTAssertFalse(hasStallUnrecovered(stalled))
      XCTAssertFalse(hasAutomaticReload(stalled))

      server.release()
      try await waitFor("sound to return after bytes arrive", timeout: 10) {
        player.state == .playing && player.elapsed > (sample.snapshot.actualTime.value ?? 0) + 0.5
      }
      await pause(ms: 1500)
      let final = try report(player)
      XCTAssertFalse(hasStallUnrecovered(final), "bytes returned before the window ended")
      XCTAssertFalse(hasAutomaticReload(final), "bytes returning must not reload the item")
      assertPageRequests(server, data: audio)
    }
  }

  /// A body that drops every time it reaches the same place makes the player stall again after each
  /// automatic reload. Each stall window must still get its own reload, the way a dead stretch of
  /// road keeps retrying (PAL-4462).
  func testEachStallGetsItsReloadWhenTheBodyDropsAgain() async throws {
    let cutoff = oggBoundary(in: audio, atOrBefore: 10_000)
    XCTAssertGreaterThan(cutoff, 0)
    let server = FaultServer(data: audio, mode: .drop(at: cutoff))
    try await withPlayer(server: server, duration: 45) { player, server in
      // Playback must reach the renderer for AVPlayer to stall on a dropped body. Volume stays zero.
      player.player?.volume = 0
      player.player?.isMuted = false
      try await waitFor("the Set to play", timeout: 10) {
        player.state == .playing && player.elapsed > 0.3
      }
      try await waitFor("the loader to stop at the dropped body", timeout: 10) {
        server.requests().contains { $0.start <= cutoff && cutoff <= $0.end }
      }
      try await waitFor("a stall once the buffered audio runs out", timeout: 35) {
        hasStalled(try! report(player))
      }
      XCTAssertTrue(hasStalled(try report(player)))
      XCTAssertFalse(hasAutomaticReload(try report(player)), "a stall alone does not reload")

      for _ in 0..<PlaybackWatch.windowLooks { player.look() }
      try await waitFor("the first stall reload", timeout: 5) {
        automaticReloads(try! report(player)) == 1
      }
      let first = try report(player)
      XCTAssertEqual(stallUnrecovered(try report(player)), 1)
      XCTAssertEqual(automaticReloads(first), 1)
      XCTAssertEqual(player.state, .loading, "the reload waits for audio")

      for _ in 0..<(PlaybackWatch.windowLooks * 2) { player.look() }
      try await waitFor("the second stall reload", timeout: 5) {
        automaticReloads(try! report(player)) == 2
      }
      let second = try report(player)
      XCTAssertEqual(stallUnrecovered(second), 2, "each stall is recorded before its reload")
      XCTAssertEqual(automaticReloads(second), 2)
      XCTAssertEqual(player.state, .loading, "the Set keeps trying for sound")
      XCTAssertFalse(
        second.entries.contains {
          if case .item(let item) = $0.event, item.phase == .failed { return true }
          return false
        }, "a stall that keeps trying does not fail the item")
      server.release()
      try await waitFor("sound to come back after the reloads", timeout: 15) {
        player.state == .playing && player.elapsed > 0.5
      }
      XCTAssertEqual(automaticReloads(try report(player)), 2, "returning bytes do not reload again")
      assertPageRequests(server, data: audio)
    }
  }
}
