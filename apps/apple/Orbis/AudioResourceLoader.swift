import AVFoundation
import Foundation
import OrbisKit
import os

private let logger = Logger(subsystem: "app.orbis", category: "audio-cache")

/// Streams one Set's retained audio to AVPlayer through `SparseAudioStore`, behind
/// `Flags.audioCache`. Every callback and all mutable state live on one serial queue.
///
/// `AVAssetResourceLoader` holds its delegate weakly, so `AVPlayerEngine` owns the loader
/// strongly and clears the delegate in `invalidate()` and on the one fallback to the direct URL.
/// The loader owns its `AudioRangeFetcher`; fetch callbacks capture the loader weakly, so there
/// is no retain cycle.
///
/// The cache key is `(Set id, response file size, fingerprint)`. The fingerprint is the service's
/// probed `SavedSet.durationSeconds`, the only content identity in library metadata today: the
/// audio route sends no ETag or Last-Modified. When the service replaces a Set's audio and
/// re-probes its duration, the fingerprint changes and the old pages are left to eviction. A
/// replacement with the same duration cannot be told apart before a request, so `AppModel` clears
/// the Set on sign-out and deletion (see `AudioCache`); a running replacement with a different
/// size fails the loader and falls back to the direct URL.
final class AudioResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
  static let contentType = "org.xiph.ogg-audio"
  static let scheme = "orbis-audio-cache"
  static let holdbackSeconds: TimeInterval = 60
  static let pageBytes = Int64(SparseAudioStore.pageBytes)

  static func assetURL(setID: String) -> URL {
    var components = URLComponents()
    components.scheme = scheme
    components.host = "audio"
    components.path = "/\(setID)"
    return components.url!
  }

  /// The only content identity available from library metadata before any network response.
  static func fingerprint(for set: SavedSet) -> String {
    "duration:\(set.durationSeconds.map(String.init) ?? "unknown")"
  }

  let queue: DispatchQueue

  private let setId: String
  private let baseURL: URL
  private let token: String
  private let fingerprint: String
  private let durationSeconds: TimeInterval?
  private let store: SparseAudioStore
  private let onFailure: @Sendable () -> Void
  private let fetcher: AudioRangeFetcher
  private var fetcherQueueKey = DispatchSpecificKey<Void>()

  private final class LoadingRequest {
    let id: ObjectIdentifier
    let request: AVAssetResourceLoadingRequest
    let information: AVAssetResourceLoadingContentInformationRequest?
    let data: AVAssetResourceLoadingDataRequest?
    let offset: Int64
    let requestedLength: Int64
    let allToEnd: Bool
    var cursor: Int64
    var stale = false
    var informationCompleted = false
    var finished = false

    init(
      request: AVAssetResourceLoadingRequest,
      information: AVAssetResourceLoadingContentInformationRequest?,
      data: AVAssetResourceLoadingDataRequest?
    ) {
      self.id = ObjectIdentifier(request)
      self.request = request
      self.information = information
      self.data = data
      self.offset = data?.requestedOffset ?? 0
      self.requestedLength = Int64(data?.requestedLength ?? 0)
      self.allToEnd = data?.requestsAllDataToEndOfResource ?? false
      self.cursor = data?.requestedOffset ?? 0
    }

    /// AVPlayer sends a two-byte information request before its real range. It never moves the
    /// read-ahead anchor.
    var isInformationProbe: Bool {
      offset == 0 && !allToEnd && requestedLength <= 2
    }
  }

  private final class PageState: @unchecked Sendable {
    enum Phase { case idle, readingStore, fetching, ready }

    var phase: Phase = .idle
    var generation = 0
    var buffer = Data()
    var assembler: AudioPageAssembler?
    var task: AudioRangeTask?
    var cacheChecked = false
    var stored = false
    var writePending = false
    var authRetried = false
    var lastUsed: UInt64 = 0
  }

  private var requests: [ObjectIdentifier: LoadingRequest] = [:]
  private var pages: [Int: PageState] = [:]
  private var nextTick: UInt64 = 1
  private var activeFetchIndex: Int?

  private var warmLookedUp = false
  private var fileSize: Int64?
  private var key: SparseAudioStore.Key?
  private var resolvedURL: URL?
  private var playheadSeconds: TimeInterval = 0
  private var anchorByte: Int64 = 0
  private var anchorSeconds: TimeInterval = 0
  private var awaitingSeekAnchor = false
  private var seekPending = false
  private var pendingSeekTarget: TimeInterval = 0
  private var invalidated = false
  private var failed = false

  init(
    set: SavedSet,
    baseURL: URL,
    token: String,
    store: SparseAudioStore,
    queue: DispatchQueue = DispatchQueue(label: "app.orbis.audio-cache"),
    configuration: URLSessionConfiguration = .ephemeral,
    onFailure: @escaping @Sendable () -> Void
  ) {
    self.setId = set.id
    self.baseURL = baseURL
    self.token = token
    self.fingerprint = Self.fingerprint(for: set)
    self.durationSeconds = set.durationSeconds.flatMap { $0 > 0 ? TimeInterval($0) : nil }
    self.store = store
    self.queue = queue
    self.onFailure = onFailure
    self.fetcher = AudioRangeFetcher(configuration: configuration, callbackQueue: queue)
    super.init()
    queue.setSpecific(key: fetcherQueueKey, value: ())
    queue.async { [weak self] in self?.lookUpWarmKey() }
  }

  deinit {
    fetcher.invalidate()
  }

  private var originURL: URL {
    baseURL.appending(path: "sets/\(setId)/audio")
  }

  // MARK: - AVAssetResourceLoaderDelegate

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
  ) -> Bool {
    add(loadingRequest)
    return true
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForRenewalOfRequestedResource renewalRequest: AVAssetResourceRenewalRequest
  ) -> Bool {
    add(renewalRequest)
    return true
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    didCancel loadingRequest: AVAssetResourceLoadingRequest
  ) {
    guard let request = requests.removeValue(forKey: ObjectIdentifier(loadingRequest)) else { return }
    request.finished = true
    pruneFetches()
    pumpRequests()
  }

  // MARK: - Playback position

  /// Called from the player's periodic observer. Only the serial loader queue touches state.
  func updatePlayhead(_ seconds: TimeInterval) {
    guard seconds.isFinite, seconds >= 0 else { return }
    queue.async { [weak self] in
      guard let self, !self.invalidated, !self.failed, !self.awaitingSeekAnchor,
        !self.seekPending
      else { return }
      self.playheadSeconds = seconds
      self.pumpRequests()
    }
  }

  /// A seek cancels the old URLSession range at once and waits for AVPlayer's new request to
  /// anchor the read-ahead window at the seek's real byte offset.
  func didSeek(to seconds: TimeInterval) {
    let target = seconds.isFinite ? max(0, seconds) : 0
    queue.async { [weak self] in
      guard let self, !self.invalidated, !self.failed else { return }
      self.playheadSeconds = target
      self.anchorSeconds = target
      self.pendingSeekTarget = target
      self.seekPending = true
      self.awaitingSeekAnchor = true
      for request in self.requests.values { request.stale = true }
      self.cancelAllFetches(clearBuffers: true)
    }
  }

  func didFinishSeek(to seconds: TimeInterval, finished: Bool) {
    queue.async { [weak self] in
      guard let self, !self.invalidated, !self.failed, self.seekPending,
        abs(seconds - self.pendingSeekTarget) < 0.05
      else { return }
      self.seekPending = false
      if finished, seconds.isFinite, seconds >= 0 {
        self.playheadSeconds = seconds
      }
      self.pumpRequests()
    }
  }

  func invalidate() {
    queue.async { [self] in
      guard !invalidated else { return }
      invalidated = true
      cancelAllFetches(clearBuffers: true)
      for request in Array(requests.values) where !request.finished {
        request.finished = true
        request.request.finishLoading(with: URLError(.cancelled))
      }
      requests.removeAll()
      pages.removeAll()
      fetcher.invalidate()
    }
  }

  // MARK: - Requests

  private func add(_ loadingRequest: AVAssetResourceLoadingRequest) {
    guard !invalidated, !failed else {
      loadingRequest.finishLoading(with: URLError(.cancelled))
      return
    }
    let information = loadingRequest.contentInformationRequest
    let data = loadingRequest.dataRequest
    if let information {
      information.contentType = Self.contentType
      information.isByteRangeAccessSupported = true
    }
    let request = LoadingRequest(
      request: loadingRequest, information: information, data: data)
    if awaitingSeekAnchor && data != nil && !request.isInformationProbe {
      anchorByte = request.offset
      anchorSeconds = playheadSeconds
      awaitingSeekAnchor = false
      for existing in requests.values { existing.stale = true }
      cancelAllFetches(clearBuffers: true)
    }
    requests[request.id] = request
    logger.debug(
      "request offset=\(request.offset, privacy: .public) length=\(request.requestedLength, privacy: .public) all=\(request.allToEnd, privacy: .public) info=\(information != nil, privacy: .public) data=\(data != nil, privacy: .public)"
    )
    pumpRequests()
  }

  private func lookUpWarmKey() {
    guard !invalidated else { return }
    let store = self.store
    let setId = self.setId
    let fingerprint = self.fingerprint
    Task { [weak self] in
      let key = await store.cachedKey(setId: setId, fingerprint: fingerprint)
      self?.queue.async { [weak self] in
        self?.warmLookupFinished(key)
      }
    }
  }

  private func warmLookupFinished(_ cached: SparseAudioStore.Key?) {
    guard !invalidated, !failed, !warmLookedUp else { return }
    warmLookedUp = true
    if fileSize == nil, let cached, cached.setId == setId, cached.fingerprint == fingerprint,
      cached.fileSize >= 0
    {
      key = cached
      fileSize = cached.fileSize
      logger.debug("warm key pages present size=\(cached.fileSize, privacy: .public)")
    }
    pumpRequests()
  }

  private func adoptFileSize(_ total: Int64) {
    guard total >= 0 else {
      fail()
      return
    }
    if let fileSize {
      if fileSize != total {
        logger.error("audio changed size on the service")
        fail()
      }
      return
    }
    fileSize = total
    key = SparseAudioStore.Key(setId: setId, fileSize: total, fingerprint: fingerprint)
    logger.debug("file size=\(total, privacy: .public)")
  }

  private func completeInformationIfNeeded(_ request: LoadingRequest) -> Bool {
    guard let fileSize else { return false }
    if let information = request.information, !request.informationCompleted {
      information.contentType = Self.contentType
      information.contentLength = fileSize
      information.isByteRangeAccessSupported = true
      request.informationCompleted = true
    }
    if request.data == nil {
      finish(request)
      return false
    }
    return true
  }

  private func finish(_ request: LoadingRequest) {
    guard !request.finished else { return }
    request.finished = true
    requests.removeValue(forKey: request.id)
    request.request.finishLoading()
  }

  private func fail() {
    guard !failed, !invalidated else { return }
    failed = true
    cancelAllFetches(clearBuffers: true)
    onFailure()
  }

  // MARK: - Delivery

  private struct Window {
    let start: Int64
    let end: Int64
  }

  private func currentWindow(fileSize: Int64) -> Window {
    let played = max(0, playheadSeconds - anchorSeconds)
    let windowBytes: Int64
    if let durationSeconds, durationSeconds > 0 {
      let bytesPerSecond = Double(fileSize) / durationSeconds
      let raw = (played + Self.holdbackSeconds) * bytesPerSecond
      windowBytes = raw.isFinite && raw > 0 ? Int64(min(raw, Double(Int64.max))) : 0
    } else {
      windowBytes = 4 * Self.pageBytes
    }
    let end = min(fileSize, anchorByte &+ windowBytes)
    let start = max(0, anchorByte - 2 * Self.pageBytes)
    return Window(start: min(start, end), end: end)
  }

  private func pumpRequests() {
    guard warmLookedUp, !invalidated, !failed else { return }
    let snapshot = requests.values.sorted { $0.offset < $1.offset }
    guard !snapshot.isEmpty else { return }
    guard let fileSize else {
      if activeFetchIndex == nil {
        let index = Int(max(0, snapshot.first?.offset ?? 0) / Self.pageBytes)
        ensurePage(index)
      }
      return
    }
    if awaitingSeekAnchor {
      // The seek has not told us its real byte offset yet. Answer information-only requests
      // from the known size but never start a range at the old anchor.
      for request in snapshot where !request.finished && request.data == nil {
        _ = completeInformationIfNeeded(request)
      }
      return
    }
    let window = currentWindow(fileSize: fileSize)
    for request in snapshot {
      guard !request.finished, !request.stale else { continue }
      guard completeInformationIfNeeded(request) else { continue }
      guard let data = request.data else { continue }
      let targetEnd: Int64
      if request.allToEnd {
        targetEnd = fileSize
      } else {
        let (sum, overflow) = request.offset.addingReportingOverflow(request.requestedLength)
        targetEnd = max(request.offset, min(fileSize, overflow ? fileSize : sum))
      }
      if request.offset < 0 || request.offset > fileSize {
        logger.error("invalid requested offset")
        fail()
        return
      }
      if request.cursor < request.offset { request.cursor = request.offset }
      if request.cursor >= targetEnd {
        finish(request)
        continue
      }
      guard request.cursor >= window.start else { continue }
      let deliverEnd = min(targetEnd, window.end)
      while request.cursor < deliverEnd, !request.finished, !failed {
        let pageIndex = Int(request.cursor / Self.pageBytes)
        let pageStart = Int64(pageIndex) * Self.pageBytes
        let pageLength = Int(min(Self.pageBytes, fileSize - pageStart))
        let state = pages[pageIndex]
        let available = state?.buffer.count ?? 0
        let offsetInPage = Int(request.cursor - pageStart)
        if available > offsetInPage {
          let count = min(available - offsetInPage, Int(deliverEnd - request.cursor))
          if count > 0, let slice = state?.buffer.subdata(in: offsetInPage..<(offsetInPage + count)) {
            data.respond(with: slice)
            request.cursor += Int64(slice.count)
            state?.lastUsed = nextTick
            nextTick += 1
            continue
          }
        }
        let pageEndByte = pageStart + Int64(pageLength)
        if pageStart < window.end && pageEndByte > window.start {
          ensurePage(pageIndex)
        }
        break
      }
      if request.cursor >= targetEnd {
        finish(request)
      }
    }
  }

  private func trimPageBuffers() {
    let ready = pages.filter { $0.value.phase == .ready && !$0.value.writePending }
    guard ready.count > 16 else { return }
    let victims = ready.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(ready.count - 16)
    for (index, _) in victims {
      pages.removeValue(forKey: index)
    }
  }

  // MARK: - Pages

  private func ensurePage(_ index: Int) {
    guard !invalidated, !failed else { return }
    if let fileSize {
      guard index >= 0, Int64(index) * Self.pageBytes < fileSize else { return }
    }
    let state = pages[index] ?? PageState()
    pages[index] = state
    switch state.phase {
    case .ready, .readingStore, .fetching:
      return
    case .idle:
      break
    }
    if let key, !state.cacheChecked {
      state.phase = .readingStore
      state.generation += 1
      let generation = state.generation
      let start = Int64(index) * Self.pageBytes
      let end = min(start + Self.pageBytes, key.fileSize)
      guard end > start else { return }
      let pageRange = start..<end
      let store = self.store
      Task { [weak self] in
        let data = try? await store.read(key: key, range: pageRange)
        self?.queue.async { [weak self] in
          self?.storeReadFinished(index: index, generation: generation, data: data)
        }
      }
    } else if activeFetchIndex == nil {
      startFetch(index, state: state)
    }
  }

  private func storeReadFinished(index: Int, generation: Int, data: Data?) {
    guard !invalidated, !failed, let state = pages[index], state.generation == generation,
      state.phase == .readingStore
    else { return }
    state.cacheChecked = true
    if let data, let fileSize,
      data.count == Int(min(Self.pageBytes, fileSize - Int64(index) * Self.pageBytes))
    {
      state.phase = .ready
      state.buffer = data
      state.stored = true
      state.lastUsed = nextTick
      nextTick += 1
      logger.debug("cache hit page=\(index, privacy: .public) bytes=\(data.count, privacy: .public)")
      pumpRequests()
    } else {
      state.phase = .idle
      state.buffer = Data()
      pumpRequests()
    }
  }

  private func startFetch(_ index: Int, state: PageState) {
    guard activeFetchIndex == nil, !invalidated, !failed else { return }
    activeFetchIndex = index
    state.phase = .fetching
    state.generation += 1
    state.buffer = Data()
    state.assembler = nil
    state.authRetried = false
    let generation = state.generation
    let start = Int64(index) * Self.pageBytes
    let end: Int64
    if let fileSize {
      end = min(start + Self.pageBytes, fileSize)
    } else {
      end = start + Self.pageBytes
    }
    guard end > start else {
      activeFetchIndex = nil
      state.phase = .idle
      return
    }
    let url = resolvedURL ?? originURL
    var headers: [String: String] = [:]
    if resolvedURL == nil, !token.isEmpty {
      headers["Authorization"] = "Bearer \(token)"
    }
    logger.debug("fetch page=\(index, privacy: .public) range=\(start, privacy: .public)-\(end - 1, privacy: .public)")
    let task = fetcher.fetch(
      AudioRangeFetchRequest(
        url: url, headers: headers, byteRange: start..<end, timeout: 30),
      onResponse: { [weak self] response in
        self?.fetchResponse(index: index, generation: generation, response: response, start: start, requestedEnd: end)
      },
      onData: { [weak self] chunk in
        self?.fetchData(index: index, generation: generation, chunk: chunk)
      },
      onComplete: { [weak self] error in
        self?.fetchCompleted(index: index, generation: generation, error: error)
      })
    if state.generation == generation, state.phase == .fetching {
      state.task = task
    } else {
      task.cancel()
    }
  }

  private func fetchResponse(
    index: Int, generation: Int, response: AudioHTTPResponse, start: Int64, requestedEnd: Int64
  ) {
    guard let state = pages[index], state.generation == generation, state.phase == .fetching,
      activeFetchIndex == index
    else { return }
    guard response.statusCode == 206 else {
      if response.statusCode == 401 || response.statusCode == 403 || response.statusCode == 404 {
        retryAfterAuthFailure(index: index, state: state)
      } else {
        logger.error("audio HTTP status=\(response.statusCode, privacy: .public)")
        fail()
      }
      return
    }
    guard let total = response.totalByteCount, let rangeStart = response.contentRangeStart,
      rangeStart == start
    else {
      logger.error("audio response missing byte range")
      fail()
      return
    }
    if let existing = fileSize, existing != total {
      logger.error("audio size changed")
      fail()
      return
    }
    if fileSize == nil {
      adoptFileSize(total)
      guard fileSize == total, key != nil else { return }
    }
    guard let fileSize else { return }
    let pageEnd = min(requestedEnd, fileSize)
    guard pageEnd > start,
      let assembler = try? AudioPageAssembler(
        index: index, fileSize: fileSize, deliver: start..<pageEnd)
    else {
      logger.error("page out of range after response")
      fail()
      return
    }
    state.assembler = assembler
    if let responseURL = Optional(response.url), responseURL != originURL {
      resolvedURL = responseURL
    }
    pumpRequests()
  }

  private func fetchData(index: Int, generation: Int, chunk: Data) {
    guard let state = pages[index], state.generation == generation, state.phase == .fetching,
      activeFetchIndex == index, var assembler = state.assembler
    else { return }
    do {
      let result = try assembler.append(chunk)
      state.assembler = assembler
      state.buffer.append(result.deliver)
      state.lastUsed = nextTick
      nextTick += 1
      if let complete = result.completePage {
        pageCompleted(index: index, state: state, data: complete)
      } else {
        pumpRequests()
      }
    } catch {
      logger.error("page assembly failed")
      fail()
    }
  }

  private func pageCompleted(index: Int, state: PageState, data: Data) {
    state.phase = .ready
    state.stored = false
    state.writePending = true
    state.task = nil
    if activeFetchIndex == index { activeFetchIndex = nil }
    state.assembler = nil
    if let key {
      let store = self.store
      let indexCopy = index
      Task { [weak self] in
        let held = (try? await store.write(page: indexCopy, of: key, data: data)) ?? false
        self?.queue.async { [weak self] in
          self?.storeWriteFinished(index: indexCopy, state: state, held: held)
        }
      }
    } else {
      state.writePending = false
    }
    pumpRequests()
    trimPageBuffers()
  }

  private func storeWriteFinished(index: Int, state: PageState, held: Bool) {
    guard pages[index] === state else { return }
    state.writePending = false
    state.stored = held
  }

  private func fetchCompleted(index: Int, generation: Int, error: AudioRangeError?) {
    guard let state = pages[index], state.generation == generation, state.phase == .fetching,
      activeFetchIndex == index
    else { return }
    if let error {
      logger.error(
        "audio range failed domain=\(error.domain, privacy: .public) code=\(error.code, privacy: .public)")
      fail()
      return
    }
    logger.error("audio range ended before the page was complete")
    fail()
  }

  private func retryAfterAuthFailure(index: Int, state: PageState) {
    guard resolvedURL != nil, !state.authRetried else {
      logger.error("audio request refused after the grant was fresh")
      fail()
      return
    }
    state.authRetried = true
    state.task?.cancel()
    state.task = nil
    state.generation += 1
    state.phase = .idle
    state.buffer = Data()
    state.assembler = nil
    resolvedURL = nil
    if activeFetchIndex == index { activeFetchIndex = nil }
    logger.debug("refreshing the stream grant")
    pumpRequests()
  }

  private func cancelAllFetches(clearBuffers: Bool) {
    activeFetchIndex = nil
    for state in pages.values where state.phase == .fetching {
      state.task?.cancel()
      state.task = nil
      state.generation += 1
      state.phase = .idle
      state.assembler = nil
      if clearBuffers { state.buffer = Data() }
    }
  }

  private func pruneFetches() {
    guard let activeIndex = activeFetchIndex, let state = pages[activeIndex] else { return }
    guard let fileSize else { return }
    let window = currentWindow(fileSize: fileSize)
    let needed = neededPages(fileSize: fileSize, window: window)
    if !needed.contains(activeIndex) {
      logger.debug("cancel page=\(activeIndex, privacy: .public)")
      state.task?.cancel()
      state.task = nil
      activeFetchIndex = nil
      state.generation += 1
      state.phase = .idle
      state.assembler = nil
      state.buffer = Data()
    }
  }

  private func neededPages(fileSize: Int64, window: Window) -> Set<Int> {
    var needed: Set<Int> = []
    for request in requests.values where !request.finished && !request.stale {
      guard request.data != nil, request.offset <= fileSize else { continue }
      let targetEnd: Int64
      if request.allToEnd {
        targetEnd = fileSize
      } else {
        let (sum, overflow) = request.offset.addingReportingOverflow(request.requestedLength)
        targetEnd = max(request.offset, min(fileSize, overflow ? fileSize : sum))
      }
      if request.cursor >= targetEnd { continue }
      let start = max(request.cursor, window.start)
      let end = min(targetEnd, window.end)
      guard start < end else { continue }
      let first = Int(start / Self.pageBytes)
      let last = Int((end - 1) / Self.pageBytes)
      for index in first...last where index >= 0 {
        needed.insert(index)
      }
    }
    return needed
  }
}
