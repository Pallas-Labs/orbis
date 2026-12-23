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
  private let realAudio = Data(base64Encoded: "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")!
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
    let server = FaultServer(data: realAudio, mode: .stop(at: 34_000))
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
