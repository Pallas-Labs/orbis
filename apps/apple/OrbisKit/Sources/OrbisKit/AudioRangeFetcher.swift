import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// A transport error, reduced to fixed fields so it can cross callback queues under Swift 6.
public struct AudioRangeError: Error, Equatable, Sendable {
  public let domain: String
  public let code: Int
  public let message: String

  public init(domain: String, code: Int, message: String) {
    self.domain = domain
    self.code = code
    self.message = message
  }
}

/// The response headers a range fetcher reports; byte count total comes from `Content-Range`
/// (206) or `Content-Length` (200).
public struct AudioHTTPResponse: Equatable, Sendable {
  public let statusCode: Int
  public let url: URL
  public let headers: [String: String]

  public init(statusCode: Int, url: URL, headers: [String: String]) {
    self.statusCode = statusCode
    self.url = url
    self.headers = headers
  }

  public var totalByteCount: Int64? {
    if let range = headers["content-range"],
      let slash = range.lastIndex(of: "/"),
      let total = Int64(range[range.index(after: slash)...])
    {
      return total
    }
    if statusCode == 200, let length = headers["content-length"], let total = Int64(length) {
      return total
    }
    return nil
  }

  public var contentRangeStart: Int64? {
    guard let range = headers["content-range"] else { return nil }
    let parts = range.split(separator: " ")
    guard parts.count >= 2, parts[0] == "bytes", let dash = parts[1].firstIndex(of: "-"),
      let start = Int64(parts[1][..<dash])
    else { return nil }
    return start
  }
}

public struct AudioRangeFetchRequest: Sendable {
  public let url: URL
  public let headers: [String: String]
  public let byteRange: Range<Int64>?
  public let timeout: TimeInterval

  public init(
    url: URL, headers: [String: String] = [:], byteRange: Range<Int64>? = nil,
    timeout: TimeInterval = 30
  ) {
    self.url = url
    self.headers = headers
    self.byteRange = byteRange
    self.timeout = timeout
  }
}

public final class AudioRangeTask: @unchecked Sendable {
  private let lock = NSLock()
  private var fetcher: AudioRangeFetcher?
  private let id: Int
  private var isCancelled = false

  fileprivate init(id: Int, fetcher: AudioRangeFetcher?) {
    self.id = id
    self.fetcher = fetcher
  }

  public func cancel() {
    let target: AudioRangeFetcher? = lock.withLock {
      if isCancelled { return nil }
      isCancelled = true
      let target = fetcher
      fetcher = nil
      return target
    }
    if let target { target.cancel(id: id) }
  }
}

/// Streams one HTTP range response with URLSession's data delegate, delivering response, chunks
/// and completion in order on one serial callback queue. Cancelling marks the entry stopped and
/// cancels the URLSession task; no chunk or completion arrives after cancellation.
public final class AudioRangeFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private final class Entry: @unchecked Sendable {
    let task: URLSessionDataTask
    let onResponse: @Sendable (AudioHTTPResponse) -> Void
    let onData: @Sendable (Data) -> Void
    let onComplete: @Sendable (AudioRangeError?) -> Void
    private let lock = NSLock()
    private var stopped = false
    private var completed = false

    init(
      task: URLSessionDataTask,
      onResponse: @escaping @Sendable (AudioHTTPResponse) -> Void,
      onData: @escaping @Sendable (Data) -> Void,
      onComplete: @escaping @Sendable (AudioRangeError?) -> Void
    ) {
      self.task = task
      self.onResponse = onResponse
      self.onData = onData
      self.onComplete = onComplete
    }

    var isStopped: Bool { lock.withLock { stopped } }

    func stop() -> Bool {
      lock.withLock {
        if stopped || completed { return false }
        stopped = true
        return true
      }
    }

    func complete() -> Bool {
      lock.withLock {
        if stopped || completed { return false }
        completed = true
        return true
      }
    }
  }

  private let callbackQueue: DispatchQueue
  private let lock = NSLock()
  private var entries: [Int: Entry] = [:]
  private var session: URLSession!
  private var invalidated = false

  public init(
    configuration: URLSessionConfiguration = .ephemeral,
    callbackQueue: DispatchQueue
  ) {
    self.callbackQueue = callbackQueue
    super.init()
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 1
    queue.name = "orbis.range-fetcher"
    let configuration = configuration.copy() as? URLSessionConfiguration ?? configuration
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
  }

  deinit {
    invalidate()
  }

  /// Stops every stream and releases the session's strong hold on this delegate.
  public func invalidate() {
    let entries = lock.withLock { () -> [Entry]? in
      if invalidated { return nil }
      invalidated = true
      let entries = Array(self.entries.values)
      self.entries.removeAll()
      return entries
    }
    guard let entries else { return }
    for entry in entries where entry.stop() {
      entry.task.cancel()
    }
    session.invalidateAndCancel()
  }

  public func fetch(
    _ request: AudioRangeFetchRequest,
    onResponse: @escaping @Sendable (AudioHTTPResponse) -> Void,
    onData: @escaping @Sendable (Data) -> Void,
    onComplete: @escaping @Sendable (AudioRangeError?) -> Void
  ) -> AudioRangeTask {
    if let range = request.byteRange, range.lowerBound < 0 || range.upperBound <= range.lowerBound {
      callbackQueue.async {
        onComplete(
          AudioRangeError(domain: "AudioRangeFetcher", code: 1, message: "invalid range"))
      }
      return AudioRangeTask(id: -1, fetcher: nil)
    }
    var urlRequest = URLRequest(url: request.url, timeoutInterval: request.timeout)
    for (name, value) in request.headers {
      urlRequest.setValue(value, forHTTPHeaderField: name)
    }
    if let range = request.byteRange {
      urlRequest.setValue(
        "bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
    }
    let accepted = lock.withLock { () -> URLSessionDataTask? in
      guard !invalidated else { return nil }
      let task = session.dataTask(with: urlRequest)
      let id = task.taskIdentifier
      entries[id] = Entry(
        task: task, onResponse: onResponse, onData: onData, onComplete: onComplete)
      return task
    }
    guard let task = accepted else {
      callbackQueue.async {
        onComplete(AudioRangeError(domain: "AudioRangeFetcher", code: 2, message: "invalidated"))
      }
      return AudioRangeTask(id: -1, fetcher: nil)
    }
    task.resume()
    return AudioRangeTask(id: task.taskIdentifier, fetcher: self)
  }

  fileprivate func cancel(id: Int) {
    let entry = lock.withLock { entries.removeValue(forKey: id) }
    guard let entry, entry.stop() else { return }
    entry.task.cancel()
  }

  private func entry(for task: URLSessionTask) -> Entry? {
    lock.withLock { entries[task.taskIdentifier] }
  }

  public func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    completionHandler(.allow)
    guard let entry = entry(for: dataTask) else { return }
    let url = response.url ?? dataTask.originalRequest?.url ?? dataTask.currentRequest?.url
    let http = response as? HTTPURLResponse
    var headers: [String: String] = [:]
    if let http {
      for (key, value) in http.allHeaderFields {
        headers["\(key)".lowercased()] = "\(value)"
      }
    }
    let info = AudioHTTPResponse(
      statusCode: http?.statusCode ?? 0,
      url: url ?? URL(string: "about:blank")!,
      headers: headers)
    callbackQueue.async {
      guard !entry.isStopped else { return }
      entry.onResponse(info)
    }
  }

  public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard let entry = entry(for: dataTask) else { return }
    callbackQueue.async {
      guard !entry.isStopped else { return }
      entry.onData(data)
    }
  }

  public func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
  ) {
    let entry = lock.withLock { entries.removeValue(forKey: task.taskIdentifier) }
    guard let entry else { return }
    let failure: AudioRangeError?
    if let urlError = error as? URLError {
      failure = AudioRangeError(
        domain: NSURLErrorDomain, code: urlError.errorCode,
        message: urlError.localizedDescription)
    } else if let error {
      let nsError = error as NSError
      failure = AudioRangeError(
        domain: nsError.domain, code: nsError.code, message: nsError.localizedDescription)
    } else {
      failure = nil
    }
    callbackQueue.async {
      guard entry.complete() else { return }
      entry.onComplete(failure)
    }
  }
}
