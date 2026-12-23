import AVFoundation
import Foundation
import Network
import OrbisKit

/// Streams one Set's retained Ogg audio to AVPlayer through `SparseAudioStore`.
/// `AVAssetResourceLoader` holds its delegate weakly, so `AVPlayerEngine` owns the loader strongly
/// and clears the delegate in `invalidate()` and on the one fallback to the direct URL. The loader
/// owns `AudioRangeFetcher`; fetch callbacks capture the loader weakly. Every callback and all
/// state live on one serial queue.
///
/// The key is `(Set id, response file size, fingerprint)`, where the fingerprint is the service's
/// probed `SavedSet.durationSeconds`; the audio route sends no ETag or Last-Modified. A different
/// duration makes a new key, a different running size falls back to the direct URL.
final class AudioResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
  static let contentType = "org.xiph.ogg-audio"
  static let scheme = "orbis-audio-cache"
  static let pageBytes = Int64(SparseAudioStore.pageBytes)
  static let readAheadSeconds: TimeInterval = 30 * 60
  /// The least kept ahead of the playhead before the next burst: enough for a long dead stretch of
  /// road, at the cost of a burst about every 10 minutes.
  static let leastReadAheadSeconds: TimeInterval = 20 * 60
  static let constrainedReadAheadSeconds: TimeInterval = 2 * 60
  static let constrainedLeastReadAheadSeconds: TimeInterval = 60
  /// Fixed byte rate used only when the Set has no duration, so the window advances with playback.
  static let fallbackBytesPerSecond: Double = 16_000
  static let minimumRequestReadAheadBytes: Int64 = 2 * 1024 * 1024

  static func assetURL(setID: String) -> URL {
    var components = URLComponents()
    components.scheme = scheme
    components.host = "audio"
    components.path = "/\(setID)"
    return components.url!
  }

  static func fingerprint(for set: SavedSet) -> String {
    "duration:\(set.durationSeconds.map(String.init) ?? "unknown")"
  }

  /// The least AVPlayer is given of a page still on its way. Fed an Ogg body in small pieces, it
  /// takes it for far more audio than it is, and its clock runs on over silence with no stall. With
  /// 4 KB it still did so at 1,000 bytes a second; with this it stalls (PAL-4463).
  static let deliveryBytes = 16 * 1024
  /// How long a fetch may go without a byte.
  static let requestTimeout: TimeInterval = 30

  let queue: DispatchQueue

  private let setId: String
  private let baseURL: URL
  private let token: String
  private let fingerprint: String
  private let durationSeconds: TimeInterval?
  private let store: SparseAudioStore
  private let onFailure: @Sendable () -> Void
  /// Told when the network has given the player nothing for about `requestTimeout`. The loader goes
  /// on trying, since the player may still have sound to play.
  private let onStarved: @Sendable (URLError.Code) -> Void
  private let requestTimeout: TimeInterval
  /// Names this item's requests, as AVPlayer names those it makes itself.
  private let playbackSessionId = UUID().uuidString
  private let fetcher: AudioRangeFetcher
  let monitor: NWPathMonitor

  private final class LoadingRequest {
    let id: ObjectIdentifier
    let order: UInt64
    let request: AVAssetResourceLoadingRequest
    let information: AVAssetResourceLoadingContentInformationRequest?
    let data: AVAssetResourceLoadingDataRequest?
    let offset: Int64
    let requestedLength: Int64
    let allToEnd: Bool
    var cursor: Int64
    var informationCompleted = false
    var finished = false

    init(order: UInt64, request: AVAssetResourceLoadingRequest) {
      self.id = ObjectIdentifier(request)
      self.order = order
      self.request = request
      self.information = request.contentInformationRequest
      self.data = request.dataRequest
      self.offset = request.dataRequest?.requestedOffset ?? 0
      self.requestedLength = Int64(request.dataRequest?.requestedLength ?? 0)
      self.allToEnd = request.dataRequest?.requestsAllDataToEndOfResource ?? false
      self.cursor = request.dataRequest?.requestedOffset ?? 0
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
    var earlyEndRetries = 0
    var lastUsed: UInt64 = 0
  }
  private var requests: [ObjectIdentifier: LoadingRequest] = [:]
  private var nextRequestOrder: UInt64 = 0
  private var pages: [Int: PageState] = [:]
  private var nextTick: UInt64 = 1
  private var activeFetchIndex: Int?
  private var warmLookedUp = false
  private var writeEpoch: SparseAudioStore.WriteEpoch?
  private var fileSize: Int64?
  private var key: SparseAudioStore.Key?
  private var resolvedURL: URL?
  private var playheadSeconds: TimeInterval = 0
  private var burstEnd: Int64 = 0
  private var isConstrained = false
  private var pathSatisfied = true
  private var retryWorkItem: DispatchWorkItem?
  private var retryAttempt = 0
  /// When the first fetch since the player last got bytes began.
  private var starvingSince: ContinuousClock.Instant?
  private var invalidated = false
  private var failed = false
  private let handedLock = NSLock()
  /// The bytes AVPlayer was given, and of how many. The one state read off the queue, under
  /// `handedLock`.
  private var handed = (bytes: RangeSet<Int64>(), fileSize: Int64(0))
  init(
    set: SavedSet, baseURL: URL, token: String, store: SparseAudioStore,
    queue: DispatchQueue = DispatchQueue(label: "app.orbis.audio-cache"),
    configuration: URLSessionConfiguration = .ephemeral,
    requestTimeout: TimeInterval,
    onStarved: @escaping @Sendable (URLError.Code) -> Void,
    onFailure: @escaping @Sendable () -> Void
  ) {
    self.setId = set.id
    self.baseURL = baseURL
    self.token = token
    self.fingerprint = Self.fingerprint(for: set)
    self.durationSeconds = set.durationSeconds.flatMap { $0 > 0 ? TimeInterval($0) : nil }
    self.store = store
    self.queue = queue
    self.requestTimeout = requestTimeout
    self.onStarved = onStarved
    self.onFailure = onFailure
    self.fetcher = AudioRangeFetcher(configuration: configuration, callbackQueue: queue)
    let monitor = NWPathMonitor()
    self.monitor = monitor
    super.init()
    monitor.pathUpdateHandler = { [weak self] path in
      let satisfied = path.status == .satisfied
      let constrained = path.isConstrained
      self?.applyPath(satisfied: satisfied, constrained: constrained)
    }
    monitor.start(queue: queue)
    queue.async { [weak self] in self?.lookUpWarmKey() }
  }
  deinit {
    retryWorkItem?.cancel()
    monitor.cancel()
    fetcher.invalidate()
  }
  private var originURL: URL { baseURL.appending(path: "sets/\(setId)/audio") }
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
  func updatePlayhead(_ seconds: TimeInterval) {
    guard seconds.isFinite, seconds >= 0 else { return }
    queue.async { [weak self] in
      guard let self, !self.invalidated, !self.failed else { return }
      self.playheadSeconds = seconds
      self.pumpRequests()
    }
  }
  /// The audio AVPlayer was given, in seconds of the Set, or of the item's `duration` when the service
  /// knows no length. AVPlayer's own figure for an Ogg file is an estimate that runs far past what it
  /// holds (PAL-4515).
  func handedRanges(duration: TimeInterval) -> [(start: TimeInterval, duration: TimeInterval)] {
    let duration = durationSeconds ?? duration
    let (bytes, fileSize) = handedLock.withLock { handed }
    guard duration.isFinite, duration > 0, fileSize > 0 else { return [] }
    let seconds = duration / Double(fileSize)
    return bytes.ranges.map {
      (start: Double($0.lowerBound) * seconds, duration: Double($0.count) * seconds)
    }
  }
  func invalidate() {
    queue.async { [self] in
      guard !invalidated else { return }
      invalidated = true
      retryWorkItem?.cancel()
      retryWorkItem = nil
      cancelAllFetches()
      for request in Array(requests.values) where !request.finished {
        request.finished = true
        request.request.finishLoading(with: URLError(.cancelled))
      }
      requests.removeAll()
      pages.removeAll()
      monitor.cancel()
      fetcher.invalidate()
    }
  }
  func applyPath(satisfied: Bool, constrained: Bool) {
    guard !invalidated, !failed else { return }
    let wasSatisfied = pathSatisfied
    let wasConstrained = isConstrained
    pathSatisfied = satisfied
    isConstrained = constrained
    if satisfied {
      if !wasSatisfied || retryWorkItem != nil {
        retryAttempt = 0
        retryWorkItem?.cancel()
        retryWorkItem = nil
        pumpRequests()
      } else if wasConstrained != constrained {
        pumpRequests()
      }
    } else if wasSatisfied {
      starvingSince = nil
      cancelAllFetches()
    }
  }
  private func scheduleRetry() {
    guard !invalidated, !failed, retryWorkItem == nil, activeFetchIndex == nil else { return }
    let delay = AudioRetryPolicy.backoffDelay(attempt: retryAttempt)
    retryAttempt += 1
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.retryWorkItem = nil
      guard !self.invalidated, !self.failed, self.pathSatisfied else { return }
      self.pumpRequests()
    }
    retryWorkItem = item
    queue.asyncAfter(deadline: .now() + delay, execute: item)
  }
  private func retryAfterFailure(_ index: Int, _ state: PageState, _ code: URLError.Code) {
    // A fetch that times out has starved for a little less than its limit by this clock.
    if let starvingSince, ContinuousClock.now - starvingSince >= .seconds(requestTimeout * 0.8) {
      onStarved(code)
    }
    resetFetch(index, state)
    state.authRetried = false
    scheduleRetry()
  }
  private func retryAfterAuthFailure(_ index: Int, _ state: PageState) {
    guard resolvedURL != nil, !state.authRetried else {
      fail()
      return
    }
    state.authRetried = true
    resetFetch(index, state)
    resolvedURL = nil
    pumpRequests()
  }
  private static func isOggContentType(_ value: String?) -> Bool {
    guard let value else { return false }
    let mime =
      value.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased()
      ?? ""
    return mime == "audio/ogg" || mime == "application/ogg" || mime == "audio/x-ogg"
  }
  private func add(_ loadingRequest: AVAssetResourceLoadingRequest) {
    guard !invalidated, !failed else {
      loadingRequest.finishLoading(with: URLError(.cancelled))
      return
    }
    let request = LoadingRequest(order: nextRequestOrder, request: loadingRequest)
    nextRequestOrder += 1
    requests[request.id] = request
    pumpRequests()
  }
  private func lookUpWarmKey() {
    guard !invalidated else { return }
    let store = self.store
    let setId = self.setId
    let fingerprint = self.fingerprint
    Task { [weak self] in
      let epoch = await store.epoch(for: setId)
      let key = await store.cachedKey(setId: setId, fingerprint: fingerprint)
      self?.queue.async { [weak self] in
        self?.writeEpoch = epoch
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
    }
    pumpRequests()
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
    retryWorkItem?.cancel()
    retryWorkItem = nil
    cancelAllFetches()
    onFailure()
  }
  private static func clampedAdd(_ value: Int64, _ addition: Int64, limit: Int64) -> Int64 {
    guard value < limit else { return limit }
    return value + min(max(0, addition), limit - value)
  }
  /// The playhead, and how far ahead of it AVPlayer is fed. That end stands still until the
  /// least read-ahead is left, so the audio comes in bursts and the radio rests between them. A Set
  /// with less room than the read-ahead gets its next burst sooner, so that most of its room stays
  /// full.
  private func window(fileSize: Int64) -> (playhead: Int64, limit: Int64) {
    let rate =
      durationSeconds.map { Double(fileSize) / $0 } ?? Self.fallbackBytesPerSecond
    let playheadRaw = max(0, playheadSeconds) * rate
    let playhead = min(fileSize, playheadRaw.isFinite && playheadRaw > 0 ? Int64(playheadRaw) : 0)
    func bytes(_ seconds: TimeInterval) -> Int64 {
      let raw = (seconds * rate).rounded(.up)
      return raw.isFinite && raw > 0 ? Int64(raw) : 0
    }
    let wanted = bytes(isConstrained ? Self.constrainedReadAheadSeconds : Self.readAheadSeconds)
    let wantedLeast = bytes(
      isConstrained ? Self.constrainedLeastReadAheadSeconds : Self.leastReadAheadSeconds)
    let ahead = min(wanted, key.map(store.readAheadRoom) ?? 0)
    let rest = min(wanted - wantedLeast, Self.minimumRequestReadAheadBytes)
    let least = min(wantedLeast, max(ahead / 2, ahead - rest))
    let end = Self.clampedAdd(playhead, ahead, limit: fileSize)
    if burstEnd < Self.clampedAdd(playhead, least, limit: fileSize) || burstEnd > end {
      burstEnd = end
    }
    return (playhead, burstEnd)
  }
  private func targetEnd(_ request: LoadingRequest, fileSize: Int64) -> Int64 {
    guard !request.allToEnd else { return fileSize }
    let (sum, overflow) = request.offset.addingReportingOverflow(request.requestedLength)
    return max(request.offset, min(fileSize, overflow ? fileSize : sum))
  }
  private func limit(for request: LoadingRequest, fileSize: Int64, playheadLimit: Int64) -> Int64 {
    max(
      playheadLimit,
      Self.clampedAdd(request.offset, Self.minimumRequestReadAheadBytes, limit: fileSize))
  }
  private func pumpRequests() {
    guard warmLookedUp, !invalidated, !failed else { return }
    guard let fileSize else {
      let sorted = requests.values.sorted {
        $0.offset != $1.offset ? $0.offset < $1.offset : $0.order < $1.order
      }
      guard let first = sorted.first else { return }
      if activeFetchIndex == nil {
        ensurePage(Int(max(0, first.offset) / Self.pageBytes))
      }
      return
    }
    let bounds = window(fileSize: fileSize)
    let estimatedPlayhead = bounds.playhead
    let sorted = requests.values.sorted { left, right in
      let leftDistance = abs(left.cursor - estimatedPlayhead)
      let rightDistance = abs(right.cursor - estimatedPlayhead)
      if leftDistance != rightDistance { return leftDistance < rightDistance }
      return left.order < right.order
    }
    for request in sorted {
      guard !request.finished else { continue }
      if let information = request.information, !request.informationCompleted {
        information.contentType = Self.contentType
        information.contentLength = fileSize
        information.isByteRangeAccessSupported = true
        request.informationCompleted = true
      }
      guard let data = request.data else {
        finish(request)
        continue
      }
      let end = targetEnd(request, fileSize: fileSize)
      if request.offset < 0 || request.offset > fileSize {
        fail()
        return
      }
      if request.cursor < request.offset { request.cursor = request.offset }
      if request.cursor >= end {
        finish(request)
        continue
      }
      let deliverEnd = min(end, limit(for: request, fileSize: fileSize, playheadLimit: bounds.limit))
      while request.cursor < deliverEnd, !request.finished, !failed {
        let pageIndex = Int(request.cursor / Self.pageBytes)
        let pageStart = Int64(pageIndex) * Self.pageBytes
        let state = pages[pageIndex]
        let available = state?.buffer.count ?? 0
        let offsetInPage = Int(request.cursor - pageStart)
        let count = min(available - offsetInPage, Int(deliverEnd - request.cursor))
        let tooSmall =
          state?.phase != .ready && count < Self.deliveryBytes
          && request.cursor + Int64(max(0, count)) < deliverEnd
        if !tooSmall, available > offsetInPage,
          let slice = state?.buffer.subdata(in: offsetInPage..<(offsetInPage + count))
        {
          data.respond(with: slice)
          starvingSince = nil
          let next = request.cursor + Int64(slice.count)
          handedLock.withLock {
            handed.bytes.insert(contentsOf: request.cursor..<next)
            handed.fileSize = fileSize
          }
          request.cursor = next
          state?.lastUsed = nextTick
          nextTick += 1
          continue
        }
        ensurePage(pageIndex)
        break
      }
      if request.cursor >= end { finish(request) }
    }
  }
  private func trimPageBuffers() {
    let ready = pages.filter { $0.value.phase == .ready && !$0.value.writePending }
    guard ready.count > 16 else { return }
    for (index, _) in ready.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(ready.count - 16) {
      pages.removeValue(forKey: index)
    }
  }
  private func ensurePage(_ index: Int) {
    guard !invalidated, !failed else { return }
    if let fileSize, index < 0 || Int64(index) * Self.pageBytes >= fileSize { return }
    let state = pages[index] ?? PageState()
    pages[index] = state
    switch state.phase {
    case .ready, .readingStore, .fetching: return
    case .idle: break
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
      state.assembler = nil
      state.stored = true
      state.lastUsed = nextTick
      nextTick += 1
    } else {
      state.phase = .idle
    }
    pumpRequests()
  }
  private func startFetch(_ index: Int, state: PageState) {
    guard activeFetchIndex == nil, retryWorkItem == nil, pathSatisfied, !invalidated, !failed else {
      return
    }
    activeFetchIndex = index
    starvingSince = starvingSince ?? .now
    state.phase = .fetching
    state.generation += 1
    state.task = nil
    let generation = state.generation
    let pageStart = Int64(index) * Self.pageBytes
    let start = pageStart + Int64(state.buffer.count)
    let end = fileSize.map { min(pageStart + Self.pageBytes, $0) } ?? (pageStart + Self.pageBytes)
    guard end > start else {
      activeFetchIndex = nil
      state.phase = .idle
      return
    }
    let url = resolvedURL ?? originURL
    var headers = ["X-Playback-Session-Id": playbackSessionId]
    if resolvedURL == nil, !token.isEmpty {
      headers["Authorization"] = "Bearer \(token)"
    }
    let task = fetcher.fetch(
      AudioRangeFetchRequest(
        url: url, headers: headers, byteRange: start..<end, timeout: requestTimeout),
      onResponse: { [weak self] response in
        self?.fetchResponse(
          index: index, generation: generation, response: response, start: start, requestedEnd: end)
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
    if response.statusCode == 401 || response.statusCode == 403 || response.statusCode == 404 {
      retryAfterAuthFailure(index, state)
      return
    }
    if AudioRetryPolicy.shouldRetry(statusCode: response.statusCode) {
      retryAfterFailure(index, state, .badServerResponse)
      return
    }
    guard response.statusCode == 206, Self.isOggContentType(response.headers["content-type"]),
      let total = response.totalByteCount, let rangeStart = response.contentRangeStart,
      rangeStart == start
    else {
      fail()
      return
    }
    if let fileSize, fileSize != total {
      fail()
      return
    }
    if fileSize == nil {
      fileSize = total
      key = SparseAudioStore.Key(setId: setId, fileSize: total, fingerprint: fingerprint)
    }
    guard let fileSize else { return }
    let pageEnd = min(requestedEnd, fileSize)
    guard pageEnd > start,
      let assembler = state.assembler
        ?? (try? AudioPageAssembler(index: index, fileSize: fileSize, deliver: start..<pageEnd))
    else {
      fail()
      return
    }
    state.assembler = assembler
    if response.url != originURL { resolvedURL = response.url }
    retryAttempt = 0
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
      fail()
    }
  }
  private func fetchCompleted(index: Int, generation: Int, error: AudioRangeError?) {
    guard let state = pages[index], state.generation == generation, state.phase == .fetching,
      activeFetchIndex == index
    else { return }
    if let error {
      if AudioRetryPolicy.isRetryable(error) {
        retryAfterFailure(index, state, URLError.Code(rawValue: error.code))
      } else {
        fail()
      }
      return
    }
    guard AudioRetryPolicy.shouldRetryEarlyEnd(after: state.earlyEndRetries) else {
      fail()
      return
    }
    state.earlyEndRetries += 1
    retryAfterFailure(index, state, .networkConnectionLost)
  }
  private func pageCompleted(index: Int, state: PageState, data: Data) {
    state.phase = .ready
    state.stored = false
    state.writePending = true
    state.task = nil
    if activeFetchIndex == index { activeFetchIndex = nil }
    state.assembler = nil
    state.authRetried = false
    state.earlyEndRetries = 0
    if let key, let writeEpoch {
      let store = self.store
      Task { [weak self] in
        let held =
          (try? await store.write(page: index, of: key, data: data, epoch: writeEpoch)) ?? false
        self?.queue.async { [weak self] in
          self?.storeWriteFinished(index: index, state: state, held: held)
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
  /// Ends the fetch and keeps the bytes that came. The next one goes on from there, so a page
  /// completes on connections that each drop within it.
  private func resetFetch(_ index: Int, _ state: PageState) {
    state.task?.cancel()
    state.task = nil
    state.generation += 1
    state.phase = .idle
    if activeFetchIndex == index { activeFetchIndex = nil }
  }
  private func cancelAllFetches() {
    activeFetchIndex = nil
    for (index, state) in Array(pages) where state.phase == .fetching {
      resetFetch(index, state)
      state.authRetried = false
    }
  }
  private func neededPages(fileSize: Int64) -> Set<Int> {
    let bounds = window(fileSize: fileSize)
    var needed: Set<Int> = []
    for request in requests.values where !request.finished {
      guard request.data != nil, request.offset <= fileSize else { continue }
      let end = targetEnd(request, fileSize: fileSize)
      if request.cursor >= end { continue }
      let deliverEnd = min(end, limit(for: request, fileSize: fileSize, playheadLimit: bounds.limit))
      guard request.cursor < deliverEnd else { continue }
      let first = Int(request.cursor / Self.pageBytes)
      let last = Int((deliverEnd - 1) / Self.pageBytes)
      for index in first...last where index >= 0 { needed.insert(index) }
    }
    return needed
  }
  private func pruneFetches() {
    guard let index = activeFetchIndex, let state = pages[index], state.phase == .fetching,
      let fileSize, !neededPages(fileSize: fileSize).contains(index)
    else { return }
    resetFetch(index, state)
    state.authRetried = false
    state.assembler = nil
    state.buffer = Data()
  }
}
