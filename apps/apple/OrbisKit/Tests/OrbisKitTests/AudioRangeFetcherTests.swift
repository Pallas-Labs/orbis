import Foundation
import Testing

@testable import OrbisKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// A URLProtocol that answers on a background queue with several timed chunks, so cancellation
/// can stop it mid-body.
private final class WeakProtocolBox: @unchecked Sendable {
  weak var value: StreamingProtocol?
  init(_ value: StreamingProtocol) { self.value = value }
}

private final class StreamingProtocol: URLProtocol {
  struct Behavior: Sendable {
    let status: Int
    let headers: [String: String]
    let chunks: [Data]
    let chunkDelay: TimeInterval
    let failAfterChunks: Bool
  }

  private static let stateLock = NSLock()
  nonisolated(unsafe) private static var behavior: Behavior?
  nonisolated(unsafe) private static var requestLog: [URLRequest] = []
  nonisolated(unsafe) private static var bytesLoaded = 0
  private static let stopSignal = DispatchSemaphore(value: 0)

  static func install(_ behavior: Behavior) {
    stateLock.withLock {
      Self.behavior = behavior
      requestLog = []
      bytesLoaded = 0
    }
  }

  static var requests: [URLRequest] { stateLock.withLock { requestLog } }
  static var loadedBytes: Int { stateLock.withLock { bytesLoaded } }

  private let queue = DispatchQueue(label: "streaming.protocol")
  private let lock = NSLock()
  private var stopped = false
  private var index = 0

  private var isStopped: Bool { lock.withLock { stopped } }

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "stream.test"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let selected = Self.stateLock.withLock { Self.behavior }
    Self.stateLock.withLock { Self.requestLog.append(request) }
    guard let selected, let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: selected.status, httpVersion: "HTTP/1.1",
        headerFields: selected.headers)
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    sendNext(selected)
  }

  private func sendNext(_ selected: Behavior) {
    guard !isStopped else { return }
    if index < selected.chunks.count {
      let chunk = selected.chunks[index]
      index += 1
      let weakBox = WeakProtocolBox(self)
      queue.asyncAfter(deadline: .now() + selected.chunkDelay) {
        guard let self = weakBox.value, !self.isStopped else { return }
        Self.stateLock.withLock { Self.bytesLoaded += chunk.count }
        self.client?.urlProtocol(self, didLoad: chunk)
        self.sendNext(selected)
      }
    } else {
      let weakBox = WeakProtocolBox(self)
      queue.asyncAfter(deadline: .now() + selected.chunkDelay) {
        guard let self = weakBox.value, !self.isStopped else { return }
        if selected.failAfterChunks {
          self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        } else {
          self.client?.urlProtocolDidFinishLoading(self)
        }
      }
    }
  }

  override func stopLoading() {
    lock.withLock { stopped = true }
  }
}

private final class ValueBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value
  init(_ value: Value) { self.value = value }
  func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
    lock.withLock { body(&value) }
  }
}

@Suite(.serialized)
struct AudioRangeFetcherTests {
  private func configuration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StreamingProtocol.self]
    return configuration
  }

  @Test func streamsChunksInOrderOnTheCallbackQueueAndReportsHeaders() {
    let body = Data((0..<1000).map { UInt8(truncatingIfNeeded: $0) })
    let chunks = [body[0..<100], body[100..<400], body[400..<401], body[401..<1000]].map { Data($0) }
    StreamingProtocol.install(
      .init(
        status: 206,
        headers: [
          "Content-Range": "bytes 10-1009/5000", "Content-Length": "1000",
          "Content-Type": "audio/ogg",
        ],
        chunks: chunks, chunkDelay: 0.002, failAfterChunks: false))
    let queue = DispatchQueue(label: "range.test.callbacks")
    let fetcher = AudioRangeFetcher(configuration: configuration(), callbackQueue: queue)
    let done = DispatchSemaphore(value: 0)
    let responseBox = ValueBox<AudioHTTPResponse?>(nil)
    let dataBox = ValueBox<Data>(Data())
    let errorBox = ValueBox<AudioRangeError?>(nil)
    let callbackQueueKey = DispatchSpecificKey<Void>()
    queue.setSpecific(key: callbackQueueKey, value: ())
    let offQueue = ValueBox(false)
    var task: AudioRangeTask?
    task = fetcher.fetch(
      .init(
        url: URL(string: "https://stream.test/audio")!,
        headers: ["Authorization": "Bearer t"],
        byteRange: 10..<1010, timeout: 5),
      onResponse: { response in
        if DispatchQueue.getSpecific(key: callbackQueueKey) == nil {
          offQueue.withLock { $0 = true }
        }
        responseBox.withLock { $0 = response }
      },
      onData: { data in dataBox.withLock { $0.append(data) } },
      onComplete: { error in
        errorBox.withLock { $0 = error }
        done.signal()
      })
    #expect(done.wait(timeout: .now() + 5) == .success)
    _ = task
    #expect(offQueue.withLock { $0 } == false)
    #expect(dataBox.withLock { $0 } == body)
    let response = responseBox.withLock { $0 }
    #expect(response?.statusCode == 206)
    #expect(response?.totalByteCount == 5000)
    #expect(response?.contentRangeStart == 10)
    #expect(response?.headers["content-type"] == "audio/ogg")
    #expect(errorBox.withLock { $0 } == nil)
    let recorded = StreamingProtocol.requests.first
    #expect(recorded?.value(forHTTPHeaderField: "Range") == "bytes=10-1009")
    #expect(recorded?.value(forHTTPHeaderField: "Authorization") == "Bearer t")
  }

  @Test func cancellationStopsTheBodyAndDropsLaterCallbacks() {
    let chunks = (0..<6).map { _ in Data(repeating: 1, count: 100) }
    StreamingProtocol.install(
      .init(
        status: 206, headers: ["Content-Length": "600"], chunks: chunks, chunkDelay: 0.03,
        failAfterChunks: false))
    let queue = DispatchQueue(label: "range.test.cancel")
    let fetcher = AudioRangeFetcher(configuration: configuration(), callbackQueue: queue)
    let done = DispatchSemaphore(value: 0)
    let taskReady = DispatchSemaphore(value: 0)
    let stopped = DispatchSemaphore(value: 0)
    let taskBox = ValueBox<AudioRangeTask?>(nil)
    let dataCount = ValueBox(0)
    let completed = ValueBox(false)
    let received = fetcher.fetch(
      .init(
        url: URL(string: "https://stream.test/audio")!,
        headers: [:], byteRange: 0..<600, timeout: 5),
      onResponse: { _ in
        _ = taskReady.wait(timeout: .now() + 2)
        taskBox.withLock { $0?.cancel() }
        stopped.signal()
      },
      onData: { data in dataCount.withLock { $0 += data.count } },
      onComplete: { _ in
        completed.withLock { $0 = true }
        done.signal()
      })
    taskBox.withLock { $0 = received }
    taskReady.signal()
    // Cancelling when the response arrives drops the body and never completes.
    #expect(stopped.wait(timeout: .now() + 3) == .success)
    _ = done.wait(timeout: .now() + 0.3)
    #expect(completed.withLock { $0 } == false)
    #expect(dataCount.withLock { $0 } == 0)
  }

  @Test func transportFailureReportsAnErrorAfterEarlierChunks() {
    let chunks = [Data(repeating: 7, count: 50), Data(repeating: 8, count: 50)]
    StreamingProtocol.install(
      .init(
        status: 206, headers: ["Content-Length": "500"], chunks: chunks, chunkDelay: 0.001,
        failAfterChunks: true))
    let queue = DispatchQueue(label: "range.test.failure")
    let fetcher = AudioRangeFetcher(configuration: configuration(), callbackQueue: queue)
    let done = DispatchSemaphore(value: 0)
    let dataBox = ValueBox<Data>(Data())
    let errorBox = ValueBox<AudioRangeError?>(nil)
    _ = fetcher.fetch(
      .init(
        url: URL(string: "https://stream.test/audio")!,
        headers: [:], byteRange: 0..<500, timeout: 5),
      onResponse: { _ in },
      onData: { data in dataBox.withLock { $0.append(data) } },
      onComplete: { error in
        errorBox.withLock { $0 = error }
        done.signal()
      })
    #expect(done.wait(timeout: .now() + 5) == .success)
    #if canImport(FoundationNetworking)
      // The Darwin URL loading system buffers a custom URLProtocol's body and drops it when the
      // protocol fails; the Linux implementation forwards the earlier chunks first.
      #expect(dataBox.withLock { $0 }.count == 100)
    #endif
    let error = errorBox.withLock { $0 }
    #expect(error != nil)
    #expect(error?.code == URLError.Code.networkConnectionLost.rawValue)
  }
}
