import Foundation
import Network
import XCTest

@testable import Orbis
@testable import OrbisKit

/// A Set whose audio cannot be served fails on the cache path as it does with the cache off,
/// whether the service answers 404, 403, 500 or a body that is not audio.
@MainActor
final class AudioCacheFailureTests: XCTestCase {
  /// Answers every request with one status and body over loopback, because AVPlayer does not use
  /// URLProtocol.
  private final class StatusServer: @unchecked Sendable {
    let status: Int
    let contentType: String
    let body: Data
    private let queue = DispatchQueue(label: "orbis.audio-cache-failure")
    private var listener: NWListener?
    private(set) var port: UInt16 = 0

    init(status: Int, contentType: String, body: String) {
      self.status = status
      self.contentType = contentType
      self.body = Data(body.utf8)
    }

    func start() throws {
      let listener = try NWListener(using: .tcp, on: .any)
      let ready = DispatchSemaphore(value: 0)
      listener.stateUpdateHandler = { state in
        if case .ready = state { ready.signal() }
      }
      listener.newConnectionHandler = { [weak self] connection in
        connection.start(queue: self?.queue ?? .global())
        self?.receive(connection)
      }
      listener.start(queue: queue)
      guard ready.wait(timeout: .now() + 5) == .success,
        let port = listener.port?.rawValue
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

    private func receive(_ connection: NWConnection) {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
        [weak self] data, _, isComplete, error in
        guard let self else {
          connection.cancel()
          return
        }
        if let data, data.range(of: Data("\r\n\r\n".utf8)) != nil || isComplete || error != nil {
          self.respond(connection)
        } else {
          self.receive(connection)
        }
      }
    }

    private func respond(_ connection: NWConnection) {
      var response = "HTTP/1.1 \(status) \(reason)\r\n"
      response += "Content-Type: \(contentType)\r\n"
      response += "Content-Length: \(body.count)\r\n"
      response += "Connection: close\r\n\r\n"
      var data = Data(response.utf8)
      data.append(body)
      connection.send(
        content: data,
        completion: .contentProcessed { _ in connection.cancel() })
    }

    private var reason: String {
      switch status {
      case 200: "OK"
      case 403: "Forbidden"
      case 404: "Not Found"
      case 500: "Internal Server Error"
      default: "Error"
      }
    }
  }

  private func set() -> SavedSet {
    SavedSet(
      id: "gone", url: "https://www.youtube.com/watch?v=gone1234567", title: "Gone",
      source: .youtube, tags: [], createdAt: "2026-01-01T00:00:00.000Z", releasedAt: nil,
      creator: nil, artworkUrl: nil, artworkLargeUrl: nil, durationSeconds: 60,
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

  /// A valid Opus header and half second of audio without its end-of-stream flag, so a
  /// partially cached page asks the loader for the rest of the file.
  private static let unfinishedOgg = Data(
    base64Encoded:
      "T2dnUwACAAAAAAAAAABzgzi8AAAAANlvW+kBE09wdXNIZWFkAQE4AYC7AAAAAABPZ2dTAAAAAAAAAAAAAHODOLwBAAAAEnPTrQE9T3B1c1RhZ3MMAAAATGF2ZjYxLjcuMTAzAQAAAB0AAABlbmNvZGVyPUxhdmM2MS4xOS4xMDEgbGlib3B1c09nZ1MAAPheAAAAAAAAc4M4vAIAAADiZsSsGg8REhISEhISEhISEhISEhISEhISEhISEhISeAvkwTbsxY2MSUaZpCaweAfJcifhROpV8fDA1d3pUmB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOB4B8l5yMlXwKISI/rvZ/NkwOA="
  )!

  private func failure(
    status: Int, contentType: String = "application/json", body: String = "{}", cache: Bool,
    prepareStore: ((SparseAudioStore) async throws -> Void)? = nil
  ) async throws -> String {
    let server = StatusServer(status: status, contentType: contentType, body: body)
    try server.start()
    defer { server.stop() }
    let directory = URL.temporaryDirectory.appending(
      path: "orbis-audio-failure-\(UUID().uuidString)", directoryHint: .isDirectory)
    let store = try SparseAudioStore(directory: directory)
    if let prepareStore { try await prepareStore(store) }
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
    let started = ContinuousClock.now
    player.play(set: set(), baseURL: base, token: "token", startAt: 0)
    var message: String?
    let deadline = Date().addingTimeInterval(4)
    while Date() < deadline {
      if case .failed(let failure) = player.state {
        message = failure
        break
      }
      await pause(ms: 20)
    }
    XCTAssertNotNil(message, "status \(status), cache \(cache) must fail")
    XCTAssertLessThan(
      ContinuousClock.now - started, .seconds(3),
      "status \(status), cache \(cache) must fail within a few seconds")
    return message ?? ""
  }

  func testMissingRefusedBrokenAndServerErrorAudioFailLikeTheCacheOff() async throws {
    let cases: [(status: Int, type: String, body: String, name: String)] = [
      (404, "application/json", #"{"message":"This set has no audio yet."}"#, "404"),
      (403, "application/json", #"{"message":"Forbidden"}"#, "403"),
      (500, "application/json", #"{"message":"Could not complete the library request."}"#, "500"),
      (200, "text/html", "<html>not audio</html>", "not audio"),
    ]
    for item in cases {
      let off = try await failure(
        status: item.status, contentType: item.type, body: item.body, cache: false)
      let on = try await failure(
        status: item.status, contentType: item.type, body: item.body, cache: true)
      XCTAssertEqual(on, off, "\(item.name) must fail as it does with the cache off")
    }
  }

  func testPartiallyKeptAudioWithMissingRestFailsLikeTheCacheOff() async throws {
    let off = try await failure(status: 404, cache: false)
    let on = try await failure(status: 404, cache: true) { store in
      var page = Data(count: SparseAudioStore.pageBytes)
      page.replaceSubrange(0..<Self.unfinishedOgg.count, with: Self.unfinishedOgg)
      let key = SparseAudioStore.Key(
        setId: "gone", fileSize: 600_000, fingerprint: "duration:60")
      let stored = try await store.write(page: 0, of: key, data: page)
      XCTAssertTrue(stored)
      let bytes = try await store.read(key: key, range: 0..<Int64(SparseAudioStore.pageBytes))
      XCTAssertEqual(bytes?.count, SparseAudioStore.pageBytes)
    }
    XCTAssertEqual(on, off, "partially kept audio must fail as it does with the cache off")
  }
}
