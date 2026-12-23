import AVFoundation
import OrbisKit

/// Plays a Set's retained audio with AVPlayer, streamed from the service with the device token.
///
/// AVPlayer does its own threading. KVO can call back on any thread, so each KVO handler only hops
/// to the main actor and reports what changed; the hops are separate tasks and can land in either
/// order, which is why the events carry no values. The tick, the seek completion, and the item
/// notifications are registered on the main queue and report without a hop.
@MainActor
final class AVPlayerEngine: PlaybackEngine {
  /// The player, for tests that read AVPlayer's own clock.
  private(set) var player: AVPlayer?
  private var onEvent: (@MainActor (PlaybackEngineEvent) -> Void)?
  private var timeObserver: Any?
  private var playerObservations: [NSKeyValueObservation] = []
  private var itemObservations: [NSKeyValueObservation] = []

  /// The cache loader and its custom-scheme asset. `AVAssetResourceLoader` holds its delegate
  /// weakly, so this engine owns the loader and clears the delegate before dropping it.
  private var resourceLoader: AudioResourceLoader?
  private var cacheAsset: AVURLAsset?
  private var loadSource: (set: SavedSet, baseURL: URL, token: String)?
  private var wantsPlay = false
  private var didFallBackFromCache = false
  private var fallbackResume: (position: TimeInterval, play: Bool)?

  /// The item notifications this engine registered, held nonisolated so `deinit`, which cannot
  /// hop actors, takes them back.
  ///
  /// `nonisolated(unsafe)` is sound only while this holds: every read and write outside `deinit`
  /// happens on the main actor (in `load`, `observeItem`, and `invalidate`), and `deinit` runs
  /// when no other reference is left, so it has the array to itself.
  nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

  var isSystemMusicPlayer: Bool { false }

  /// Whether this process plays muted. A simulator and a hosted unit test play through the
  /// speakers of the Mac they run on. Muting leaves the player's time, rate and buffering alone.
  /// A Release build for a device or a Mac compiles to `false`.
  private static var isSilent: Bool {
    #if targetEnvironment(simulator)
      true
    #elseif DEBUG
      ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    #else
      false
    #endif
  }

  deinit {
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  func load(
    _ set: SavedSet, baseURL: URL, token: String,
    onEvent: @escaping @MainActor (PlaybackEngineEvent) -> Void
  ) {
    self.onEvent = onEvent
    loadSource = (set, baseURL, token)
    didFallBackFromCache = false
    fallbackResume = nil
    // The asset is the Set's own audio file, not the service root: loading the
    // root answers 404 and the player fails without ever asking for audio.
    let item: AVPlayerItem
    if AudioCache.isEnabled, let store = AudioCache.store {
      let loader = AudioResourceLoader(
        set: set, baseURL: baseURL, token: token, store: store,
        requestTimeout: AudioCache.requestTimeout,
        onStarved: { [weak self] code in
          Task { @MainActor in self?.audioCacheStarved(code) }
        },
        onFailure: { [weak self] in
          Task { @MainActor in self?.audioCacheFailed() }
        })
      resourceLoader = loader
      let asset = AVURLAsset(url: AudioResourceLoader.assetURL(setID: set.id))
      cacheAsset = asset
      asset.resourceLoader.setDelegate(loader, queue: loader.queue)
      item = AVPlayerItem(asset: asset)
    } else {
      item = AVPlayerItem(
        asset: AudioPlayer.asset(
          url: AudioPlayer.fileURL(setID: set.id, baseURL: baseURL), token: token))
    }
    let player = AVPlayer(playerItem: item)
    if Self.isSilent { player.isMuted = true }
    self.player = player
    observePlayer(player)
    observeItem(item)
  }

  private func observePlayer(_ player: AVPlayer) {
    playerObservations = [
      player.observe(\.rate, options: [.new]) { [weak self] _, _ in
        Task { @MainActor in self?.report(.rateChanged) }
      },
      player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
        Task { @MainActor in self?.report(.timeControlChanged) }
      },
    ]
    timeObserver = player.addPeriodicTimeObserver(
      forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
      queue: .main
    ) { [weak self] time in
      // Registered on the main queue, so this closure is already on the main actor; assuming it
      // avoids a task on every tick.
      MainActor.assumeIsolated {
        guard let self else { return }
        self.resourceLoader?.updatePlayhead(time.seconds)
        self.report(.tick)
      }
    }
  }

  private func observeItem(_ item: AVPlayerItem) {
    for observation in itemObservations { observation.invalidate() }
    itemObservations = [
      item.observe(\.status, options: [.new]) { [weak self] _, _ in
        Task { @MainActor in self?.itemStatusChanged() }
      },
      // The item can learn its length after it is ready, or revise it once more of a stream has
      // arrived.
      item.observe(\.duration, options: [.new]) { [weak self] _, _ in
        Task { @MainActor in self?.report(.durationChanged) }
      },
      item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
        Task { @MainActor in self?.report(.bufferChanged) }
      },
    ]
    observe(item)
  }

  private func itemStatusChanged() {
    if fallbackResume != nil {
      switch player?.currentItem?.status {
      case .some(.readyToPlay):
        resumeFallbackIfReady()
        return
      case .some(.failed):
        fallbackResume = nil
        report(.statusChanged)
        return
      default:
        return
      }
    }
    report(.statusChanged)
  }

  /// AVPlayer learns nothing of a network fault behind the loader, and fails the item minutes later
  /// with an error of its own that names no network, so the loader's own code is told.
  private func audioCacheStarved(_ code: URLError.Code) {
    guard resourceLoader != nil else { return }
    report(.starved(.init(domain: NSURLErrorDomain, code: code.rawValue)))
  }

  /// A loader fault falls back to today's direct URL once, at the same position and with the
  /// same play intent.
  private func audioCacheFailed() {
    guard let loader = resourceLoader, !didFallBackFromCache, let source = loadSource,
      let player
    else { return }
    didFallBackFromCache = true
    cacheAsset?.resourceLoader.setDelegate(nil, queue: nil)
    loader.invalidate()
    resourceLoader = nil
    cacheAsset = nil
    let current = player.currentTime().seconds
    let position = current.isFinite && current > 0 ? current : 0
    let shouldPlay = wantsPlay
    if position > 0.01 || shouldPlay {
      fallbackResume = (position, shouldPlay)
    }
    let direct = AudioPlayer.asset(
      url: AudioPlayer.fileURL(setID: source.set.id, baseURL: source.baseURL),
      token: source.token)
    let item = AVPlayerItem(asset: direct)
    player.replaceCurrentItem(with: item)
    observeItem(item)
  }

  private func resumeFallbackIfReady() {
    guard let resume = fallbackResume, let item = player?.currentItem,
      item.status == .readyToPlay
    else { return }
    fallbackResume = nil
    let finish: @MainActor () -> Void = { [weak self] in
      guard let self else { return }
      if resume.play { self.play() }
      self.report(.statusChanged)
    }
    if resume.position > 0.01 {
      player?.seek(
        to: CMTime(seconds: resume.position, preferredTimescale: 600),
        toleranceBefore: .zero, toleranceAfter: .zero
      ) { _ in
        Task { @MainActor in finish() }
      }
    } else {
      finish()
    }
  }

  private func report(_ event: PlaybackEngineEvent) {
    onEvent?(event)
  }

  /// The item's notifications, registered per item because each names the item it is about. A
  /// stream that breaks after it started playing never fails the item's status, so the failure
  /// notice is the only word of it.
  private func observe(_ item: AVPlayerItem) {
    let center = NotificationCenter.default
    for observer in observers {
      center.removeObserver(observer)
    }
    // Registered on the main queue, so each block is already on the main actor. Notification is
    // not Sendable, so plain values are read first.
    observers = [
      center.addObserver(
        forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.report(.ended) }
      },
      center.addObserver(
        forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
      ) { [weak self] notification in
        let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
        let normalized = error.map(PlaybackDiagnostics.NormalizedError.init)
        MainActor.assumeIsolated { self?.report(.failed(normalized)) }
      },
      center.addObserver(
        forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.report(.stalled) }
      },
      center.addObserver(
        forName: AVPlayerItem.newErrorLogEntryNotification, object: item, queue: .main
      ) { [weak self] notification in
        let entry = (notification.object as? AVPlayerItem).flatMap(Self.lastErrorLogEntry)
        MainActor.assumeIsolated { self?.report(.streamError(entry)) }
      },
      center.addObserver(
        forName: AVPlayerItem.timeJumpedNotification, object: item, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.report(.timeJumped) }
      },
      center.addObserver(
        forName: AVPlayerItem.newAccessLogEntryNotification, object: item, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.report(.accessLogged) }
      },
    ]
  }

  func play() {
    wantsPlay = true
    player?.play()
  }

  func pause() {
    wantsPlay = false
    player?.pause()
  }

  /// Seeks exactly. The default tolerance lets the player land seconds early on a compressed
  /// stream, so a tapped track started inside the one before it, the bar did not show the
  /// position asked for, and Next track found the same track again.
  func seek(to seconds: TimeInterval, completion: @escaping @MainActor (Bool) -> Void) {
    resourceLoader?.updatePlayhead(seconds)
    player?.seek(
      to: CMTime(seconds: seconds, preferredTimescale: 600),
      toleranceBefore: .zero,
      toleranceAfter: .zero
    ) { finished in
      Task { @MainActor in completion(finished) }
    }
  }

  func invalidate() {
    onEvent = nil
    wantsPlay = false
    fallbackResume = nil
    cacheAsset?.resourceLoader.setDelegate(nil, queue: nil)
    resourceLoader?.invalidate()
    resourceLoader = nil
    cacheAsset = nil
    if let timeObserver {
      player?.removeTimeObserver(timeObserver)
      self.timeObserver = nil
    }
    for observation in playerObservations { observation.invalidate() }
    playerObservations = []
    for observation in itemObservations { observation.invalidate() }
    itemObservations = []
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
    observers = []
  }

  var currentTime: TimeInterval { player?.currentTime().seconds ?? .nan }

  var duration: TimeInterval { player?.currentItem?.duration.seconds ?? .nan }

  var rate: Float { player?.rate ?? 0 }

  var status: PlaybackEngineStatus {
    switch player?.currentItem?.status {
    case .some(.readyToPlay): .ready
    case .some(.failed): .failed
    default: .unknown
    }
  }

  var timeControl: PlaybackEngineTimeControl {
    switch player?.timeControlStatus {
    case .some(.playing): .playing
    case .some(.waitingToPlayAtSpecifiedRate): .waiting
    default: .paused
    }
  }

  var waitingReason: PlaybackDiagnostics.WaitingReason {
    switch player?.reasonForWaitingToPlay?.rawValue {
    case nil: .none
    case "AVPlayerWaitingToMinimizeStallsReason": .minimizingStalls
    case "AVPlayerWaitingWhileEvaluatingBufferingRateReason": .evaluatingBufferingRate
    case "AVPlayerWaitingWithNoItemToPlayReason": .noItem
    case "AVPlayerWaitingDuringInterstitialEventReason": .interstitial
    default: .other
    }
  }

  var waitingReasonName: String? { player?.reasonForWaitingToPlay?.rawValue }

  var failure: PlaybackDiagnostics.NormalizedError? {
    guard let item = player?.currentItem else { return nil }
    return item.error.map(PlaybackDiagnostics.NormalizedError.init)
      ?? Self.lastErrorLogEntry(of: item)
  }

  var buffer: PlaybackEngineBuffer {
    guard let item = player?.currentItem else { return PlaybackEngineBuffer() }
    let ranges =
      resourceLoader?.handedRanges(duration: duration)
      ?? item.loadedTimeRanges.map { value in
        let range = value.timeRangeValue
        return (start: range.start.seconds, duration: range.duration.seconds)
      }
    return PlaybackEngineBuffer(
      isEmpty: item.isPlaybackBufferEmpty, isFull: item.isPlaybackBufferFull,
      isLikelyToKeepUp: item.isPlaybackLikelyToKeepUp,
      ranges: Array(ranges.prefix(8)),
      rangeCount: ranges.count)
  }

  var access: PlaybackEngineAccess? {
    guard let entry = player?.currentItem?.accessLog()?.events.last else { return nil }
    return PlaybackEngineAccess(
      bytesTransferred: entry.numberOfBytesTransferred, transferDuration: entry.transferDuration,
      observedBitrate: entry.observedBitrate, indicatedBitrate: entry.indicatedBitrate,
      stalls: entry.numberOfStalls, downloadedDuration: entry.segmentsDownloadedDuration)
  }

  private nonisolated static func lastErrorLogEntry(of item: AVPlayerItem)
    -> PlaybackDiagnostics.NormalizedError?
  {
    guard let entry = item.errorLog()?.events.last else { return nil }
    return .init(domain: entry.errorDomain, code: entry.errorStatusCode)
  }
}
