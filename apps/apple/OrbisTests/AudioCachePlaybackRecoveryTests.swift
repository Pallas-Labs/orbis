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
      case drop(after: Int)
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
          range: rangeHeader, start: requestedStart, end: requestedEnd, sent: 0))
      lock.unlock()

      let headers = responseHeaders(start: requestedStart, end: requestedEnd)
      switch action {
      case .full:
        var response = headers
        response.append(data.subdata(in: requestedStart..<(requestedEnd + 1)))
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
      case .drop(let after):
        let sent = min(max(0, after), requestedEnd - requestedStart + 1)
        var response = headers
        if sent > 0 { response.append(data.subdata(in: requestedStart..<(requestedStart + sent))) }
        markSent(index, sent)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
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

  /// 0.22 s of Opus audio per page: 11 packets of 20 ms.
  private let audio = AudioCacheTestAudio.longOgg(audioPages: 180, granuleStep: 10_560)
  private let pageBytes = Int(SparseAudioStore.pageBytes)

  /// The last complete Ogg page boundary at or before `limit`, so the body stops between Ogg pages
  /// and AVFoundation sees a clean end to the audio it has.
  private func oggBoundary(atOrBefore limit: Int) -> Int {
    var offset = 0
    var last = 0
    let signature = Data("OggS".utf8)
    while offset + 27 <= audio.count, offset < limit,
      audio[offset..<(offset + 4)] == signature
    {
      let segments = Int(audio[offset + 26])
      guard offset + 27 + segments <= audio.count else { break }
      let body = audio[(offset + 27)..<(offset + 27 + segments)].reduce(0) {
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
    player.player?.volume = 0
    player.player?.isMuted = true
    defer { player.stop() }
    let base = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
    player.play(set: set(duration: duration), baseURL: base, token: "token", startAt: 0)
    try await body(player, server)
  }

  private func eventName(_ event: PlaybackDiagnostics.Event) -> String {
    switch event {
    case .command(let command):
      return "command.\(command.kind.rawValue).\(command.origin.rawValue)"
    case .state(let state):
      return "state.\(state.from.rawValue)->\(state.to.rawValue)"
    case .sample:
      return "sample"
    case .waiting(let waiting):
      return "waiting.\(waiting.reason.rawValue)"
    case .stalled:
      return "stalled"
    case .stallUnrecovered:
      return "stallUnrecovered"
    case .item(let item):
      let error = item.error.map { ".\($0.domain.rawValue):\($0.code)" } ?? ""
      return "item.\(item.phase.rawValue)\(error)"
    case .buffer(let buffer):
      return "buffer.\(buffer.reason.rawValue)"
    case .access:
      return "access"
    case .error(let error):
      return "error.\(error.domain.rawValue):\(error.code)"
    case .session(let session):
      return "session.\(session.phase.rawValue)"
    default:
      return String(describing: event)
    }
  }

  private func dumpLive(_ name: String, _ player: AudioPlayer) {
    guard let av = player.player, let item = av.currentItem else { return }
    let ranges = item.loadedTimeRanges.map {
      "\(String(format: "%.2f", $0.timeRangeValue.start.seconds))+\(String(format: "%.2f", $0.timeRangeValue.duration.seconds))"
    }.joined(separator: ",")
    let time = av.currentTime().seconds
    let waiting = av.reasonForWaitingToPlay?.rawValue ?? "nil"
    print(
      "PAL4463 \(name) LIVE state=\(player.state) t=\(String(format: "%.2f", time)) itemDuration=\(String(format: "%.2f", item.duration.seconds)) status=\(item.status.rawValue) timeControl=\(av.timeControlStatus.rawValue) waiting=\(waiting) empty=\(item.isPlaybackBufferEmpty) full=\(item.isPlaybackBufferFull) likely=\(item.isPlaybackLikelyToKeepUp) ranges=[\(ranges)] error=\(String(describing: item.error))"
    )
  }

  private func dumpSamples(_ name: String, _ player: AudioPlayer) {
    guard let report = try? report(player) else { return }
    let current = report.current
    let currentActual = current.actualTime.value.map { String(format: "%.2f", $0) } ?? "nil"
    print(
      "PAL4463 \(name) CURRENT state=\(current.state.rawValue) item=\(current.itemState.rawValue) wait=\(current.waitingReason.rawValue) actual=\(currentActual) empty=\(current.bufferEmpty) full=\(current.bufferFull) likely=\(current.likelyToKeepUp)"
    )
    for entry in report.entries {
      let s = entry.snapshot
      let actual = s.actualTime.value.map { String(format: "%.2f", $0) } ?? "nil"
      let rate = s.rate.value.map { String(format: "%.2f", $0) } ?? "nil"
      let ranges = s.bufferRanges.map {
        "\(String(format: "%.1f", $0.start.value ?? -1))+\(String(format: "%.1f", $0.duration.value ?? -1))"
      }.joined(separator: ",")
      print(
        "PAL4463 \(name) seq=\(entry.sequence) event=\(eventName(entry.event)) state=\(s.state.rawValue) item=\(s.itemState.rawValue) wait=\(s.waitingReason.rawValue) actual=\(actual) rate=\(rate) empty=\(s.bufferEmpty) full=\(s.bufferFull) likely=\(s.likelyToKeepUp) ranges=[\(ranges)]"
      )
    }
  }

  private func assertPageRequests(
    _ server: FaultServer, file: StaticString = #filePath, line: UInt = #line
  ) {
    let requests = server.requests()
    XCTAssertFalse(requests.isEmpty, "the cache must have requested audio", file: file, line: line)
    for request in requests {
      XCTAssertNotNil(request.range, "every cache fetch has a range", file: file, line: line)
      XCTAssertEqual(
        request.start % pageBytes, 0, "range starts on a page boundary: \(request)", file: file,
        line: line)
      let expectedEnd = min(request.start + pageBytes - 1, audio.count - 1)
      XCTAssertEqual(
        request.end, expectedEnd, "a cache fetch asks for one 256 KiB page: \(request)",
        file: file, line: line)
    }
  }

  func testDebugDirectStall() async throws {
    let cutoff = oggBoundary(atOrBefore: 7 * pageBytes)
    let server = FaultServer(data: audio, mode: .stop(at: cutoff))
    try server.start()
    defer { server.stop() }
    AudioCache.debugOverrideEnabled = false
    AudioCache.debugStore = nil
    AudioCache.debugDirectory = nil
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    defer { player.stop() }
    let base = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))
    player.play(set: set(duration: 40), baseURL: base, token: "token", startAt: 0)
    try await waitFor("direct play", timeout: 10) {
      player.state == .playing && player.elapsed > 0.3
    }
    player.player?.volume = 0
    player.player?.isMuted = false
    for index in 0..<25 {
      await pause(ms: 2000)
      dumpLive("direct-\(index)", player)
      if case .failed = player.state { break }
    }
    print("PAL4463 direct requests=\(server.requests())")
  }

  func testHeldAudioStartReportsURLFailureAndReloadsThroughCache() async throws {
    let server = FaultServer(data: audio, mode: .hold)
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
      dumpSamples("held", player)
      let error = try XCTUnwrap(failure, "the held body must fail the item, not hang it")
      XCTAssertEqual(error.domain, .url, "a held body is a URL network failure")
      XCTAssertEqual(error.code, URLError.timedOut.rawValue)
      server.release()
      try await waitFor("the automatic reload to play", timeout: 10) {
        player.state == .playing && player.elapsed > 0.5
      }
      XCTAssertTrue(try report(player).entries.contains {
        if case .item(let item) = $0.event, item.phase == .failed { return true }
        return false
      })
      assertPageRequests(server)
    }
  }

  func testBufferedBodyStopsWithoutStallUntilDryAndBytesReturningEndIt() async throws {
    let cutoff = oggBoundary(atOrBefore: 7 * pageBytes)
    XCTAssertGreaterThan(cutoff, 0)
    let server = FaultServer(data: audio, mode: .stop(at: cutoff))
    try await withPlayer(server: server, duration: 40) { player, server in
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
      dumpSamples("buffered", player)

      player.pause()
      await pause(ms: 1200)
      XCTAssertFalse(hasStalled(try report(player)), "a pause is not a stall")
      player.resume()
      try await waitFor("the Set to resume", timeout: 5) { player.state == .playing }

      player.seek(to: 2)
      await pause(ms: 1200)
      XCTAssertFalse(hasStalled(try report(player)), "a seek is not a stall")
      XCTAssertEqual(player.state, .playing)

      let stallDeadline = Date().addingTimeInterval(45)
      var waited = 0.0
      while Date() < stallDeadline, !hasStalled(try report(player)) {
        await pause(ms: 250)
        waited += 0.25
        if waited.truncatingRemainder(dividingBy: 2) < 0.25 {
          dumpLive("stall-wait", player)
        }
      }
      dumpSamples("stall-wait-end", player)
      print("PAL4463 stall-wait requests=\(server.requests())")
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
      dumpSamples("returned", player)
      XCTAssertFalse(hasStallUnrecovered(final), "bytes returned before the window ended")
      XCTAssertFalse(hasAutomaticReload(final), "bytes returning must not reload the item")
      assertPageRequests(server)
    }
  }
}
