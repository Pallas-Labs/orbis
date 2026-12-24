import AVFoundation
import MediaPlayer
import OrbisDesign
import OrbisKit
import os

#if os(macOS)
  import AppKit
#else
  import UIKit
#endif

/// What the player did and why, in Console under `app.orbis` / `player`. Positions, states and
/// normalized error codes are public; a Set's id is hashed so two lines can be matched without
/// naming it, and titles, addresses, tokens and SDK error text are never written.
private let logger = Logger(subsystem: "app.orbis", category: "player")

/// A position or length for a log line, to a tenth of a second; "unknown" when there is none.
private func clock(_ seconds: TimeInterval?) -> String {
  guard let seconds, seconds.isFinite else { return "unknown" }
  return String(format: "%.1fs", seconds)
}

/// Plays one Set through a `PlaybackEngine`: its Retained Audio through AVPlayer, or an Apple Music
/// Set through MusicKit.
///
/// Everything here stays on the main actor: playback control is not CPU-bound, and the
/// engine does its own threading. Engine events reach here on the main actor and read the
/// engine's current values before touching state. The audio session and the artwork decode
/// are the exceptions, and run off the main actor: see `sessionWork` and `artwork(from:)`.
@MainActor
@Observable
final class AudioPlayer {
  /// Where playback stands; `PlaybackStateMachine` holds the rules for every change.
  typealias PlaybackState = OrbisKit.PlaybackState

  enum Command {
    case play, pause, toggle
    case seek(TimeInterval)
  }

  @ObservationIgnored var onCommand: ((Command) -> Bool)?
  /// Asked for a Set whose item can play no more, with the place to start at, or nil to leave the
  /// place to the service. Told when `canResume` is false; a resume in answer would ask again.
  @ObservationIgnored var onReloadNeeded: ((String, TimeInterval?) -> Void)?
  /// Asked before a paused or interrupted Set plays again, with the Set's id and a test that
  /// answers whether the player still waits for this check. Answers a place to move to first,
  /// when another device saved a newer one, or nil to play from where the player stands. The
  /// sound and the position the reporter reads both wait for the answer, for at most
  /// `resumeCheckWait`. A pause, a seek, another Set, or the end of that wait drops the check,
  /// and the player then ignores its answer, so the answer must change nothing unless the test
  /// still passes.
  @ObservationIgnored var onResumeCheck: (@MainActor (String, @escaping @MainActor () -> Bool) async -> TimeInterval?)?
  /// Called once the answer of a resume check is dealt with, also one that came too late.
  @ObservationIgnored var onResumeCheckEnded: (@MainActor () -> Void)?

  /// Changed only by `send(_:)`, from `PlaybackStateMachine`'s answer.
  private(set) var state: PlaybackState = .idle {
    didSet {
      let before = diagnosticState(oldValue)
      let after = diagnosticState(state)
      if before != after { record(.state(.init(from: before, to: after))) }
      if state.wantsSound != oldValue.wantsSound { watchWantedSound() }
      if (state == .loading) != (oldValue == .loading) { device.stayAwake(state == .loading) }
      if state == .playing, oldValue != .playing, let currentSetId {
        onStartedPlaying?(currentSetId, settledPosition ?? elapsed)
      }
      if oldValue.wantsSound, !state.wantsSound, state != .idle, !completionReported,
        let currentSetId, let settledPosition
      {
        onSettled?(currentSetId, settledPosition)
      }
    }
  }
  /// Whether the play that waits for the service wants sound, or nil when none waits. The model
  /// sets it.
  var waitingPlayWantsSound: Bool?
  /// What a play control shows. A play that waits for the service reads as loading, because the
  /// person has asked for the sound and a press takes that back.
  var shownState: PlaybackState {
    switch waitingPlayWantsSound {
    case true?: .loading
    case false?: .paused
    case nil: state
    }
  }
  private(set) var currentSetId: String?
  private(set) var currentTitle = ""
  /// Who made the Set, for the artist line the system draws under the title.
  private(set) var currentArtist: String?
  private var cues: [Cue] = [] {
    didSet { updateCues() }
  }
  /// Where each Cue starts, for the marks along the seek bar.
  var cueStarts: [TimeInterval] { cues.compactMap(\.startSeconds) }
  /// Stored, not computed from `elapsed`, so a view that shows the Cue redraws when the mix
  /// moves into the next one rather than every time the clock ticks.
  private(set) var currentCue: Cue?
  /// The Cue the mix moves into next, once it has a start time.
  private(set) var nextCue: Cue?
  /// The Set's artwork, once it has arrived, for the lock screen, the Dynamic Island, and
  /// Control Center. Fetched after playback starts so a slow image never delays the sound.
  private var currentArtwork: MPMediaItemArtwork?
  private var artworkFetch: Task<Void, Never>?
  private(set) var elapsed: TimeInterval = 0 {
    didSet { updateCues() }
  }
  private(set) var duration: TimeInterval?

  var settledPosition: TimeInterval? {
    guard unanswered == nil, pendingSeek == nil, !isSeeking, !isCheckingResume, let engine else {
      return nil
    }
    // Nothing says a dead item keeps its time, and a 0 would send every device back to the start.
    let seconds = isItemDead(engine) ? elapsed : engine.currentTime
    guard seconds.isFinite, seconds >= 0 else { return nil }
    return seconds
  }

  /// Whether the item can play no more. Its clock counts for nothing then: the Set's place is that
  /// of the last tick, at most half a second before the end.
  private func isItemDead(_ engine: any PlaybackEngine) -> Bool {
    itemNeedsReload || engine.status == .failed
  }

  /// What makes the sound for the current Set; nil when nothing is loaded.
  private var engine: (any PlaybackEngine)?

  /// The AVPlayer behind the engine, for tests that read its clock and silence it.
  var player: AVPlayer? { (engine as? AVPlayerEngine)?.player }

  /// The Set's length as the service measured it, used until the item reports its own. Some
  /// streams never do (an Ogg file, a VBR MP3 without a header), and a seek bar with no length
  /// cannot be dragged.
  private var serviceDuration: TimeInterval?

  /// Where a resumed Set should start once its item is ready. AVPlayer refuses a seek before the
  /// item knows its own timeline, so the position waits here until it does.
  private var pendingSeek: TimeInterval?
  private var isSeeking = false
  /// True while a resume waits for `onResumeCheck`. The player stays quiet and reports no
  /// position, so its old place cannot overwrite a newer one from another device.
  private var isCheckingResume = false
  /// Which resume check is the newest. A seek, a pause, or a newer resume drops an older answer.
  @ObservationIgnored private var latestResumeCheck = 0
  /// How long a resume holds the sound for `onResumeCheck`. Past it the Set plays from its own
  /// place, because a jump once the sound has started is worse than an older place (PAL-3525).
  private let resumeCheckWait: Duration
  /// The generation of a Set installed by `prepare`, while its play waits for the service.
  @ObservationIgnored private var preparedGeneration: Int?
  /// What a retry of a play that got no answer needs.
  private struct Unanswered {
    /// The place the person chose, or nil to start at the service's.
    var startAt: TimeInterval?
  }
  /// Held while the Set in the player is one whose play got no answer. This device guessed its
  /// place, so the place is never reported.
  @ObservationIgnored private var unanswered: Unanswered?
  private var sessionReady = false
  private var itemNeedsReload = false

  /// What the current item was loaded from, so the player can load it again on its own.
  private struct Source {
    let set: SavedSet
    let baseURL: URL
    let token: String
  }
  @ObservationIgnored private var source: Source?
  /// Whether this Set already had its one automatic reload after a media reset, and, until it has
  /// sounded, its one automatic retry after a network failure and after a stall. A person's Play
  /// clears them, and so does sound that holds, so a long Set recovers from each bad stretch of the
  /// road.
  @ObservationIgnored private var retriedFailure = false
  @ObservationIgnored private var reloadedStall = false
  @ObservationIgnored private var reloadedReset = false
  /// Finds sound that stopped while the engine says it plays, and ends a stall, or a stall's
  /// reload, that lasts too long.
  @ObservationIgnored private var watch = PlaybackWatch(at: .now)
  /// Looks once a second while sound is wanted.
  @ObservationIgnored private var stallWatchdog: Task<Void, Never>?

  private struct TimelineSample {
    let mediaTime: TimeInterval
    let uptime: TimeInterval
    let rate: Float
  }
  @ObservationIgnored private var timelineSample: TimelineSample?
  @ObservationIgnored private var lastTimelineLog: TimeInterval = 0
  @ObservationIgnored private var soundRequestedAt: TimeInterval?
  @ObservationIgnored private var hasStartedSound = false
  @ObservationIgnored private var completionReported = false
  /// Where the item last ended early, and under which generation. Audio that is shorter than the
  /// service's duration ends again at the same place, with every byte loaded, and never moves.
  @ObservationIgnored private var prematureEnd: (generation: Int, position: TimeInterval)?
  /// Which seek is the newest. A seek that a later one interrupts still calls back, unfinished,
  /// and must not end the wait for the later one: a tick in between would put the old position
  /// back on the bar.
  @ObservationIgnored private var latestSeek = 0
  @ObservationIgnored private let diagnostics = PlaybackDiagnostics()
  @ObservationIgnored private var lastDiagnosticSample: TimeInterval = 0
  @ObservationIgnored private var diagnosticsEpoch = 0
  /// The guard last recorded as holding wanted sound, so each change of reason is recorded once.
  @ObservationIgnored private var heldReason: PlaybackDiagnostics.PlayHeldEvent.Reason?
  /// When the latest play command was made, and the media time the engine was told to play from.
  /// The first tick that sees the media time past that records the sound as started.
  @ObservationIgnored private var awaitingSound: (since: TimeInterval, baseline: TimeInterval?)?
  /// The drag on the seek bar in progress, if any.
  @ObservationIgnored private var scrub: Scrub?

  private struct Scrub {
    let began: TimeInterval
    var valueChanges = 0
  }

  /// Called with the Set that has just played to its natural end, so the caller can finish its
  /// Listen and start whatever the Listening Queue holds next. Nothing is called when playback
  /// stops early: that Set keeps its position and its Listen.
  @ObservationIgnored var onFinished: ((String) -> Void)?

  /// Called with the Set and its place each time sound starts or resumes. The service counts
  /// Listening Time from the step between two saved places, measured against the time between
  /// them, so the place is saved here and the next step counts from now, not from the pause.
  @ObservationIgnored var onStartedPlaying: ((String, TimeInterval) -> Void)?
  /// Told where the Set went quiet, by a pause, an interruption or a failure, and where a quiet one
  /// is moved to. Not told of an end, whose completion sends the Set back to its start.
  @ObservationIgnored var onSettled: ((String, TimeInterval) -> Void)?

  /// Called with the Set, the place a seek leaves and the place it moves to, while sound plays.
  /// Both are saved, so the seconds before the seek and the step after it each count.
  @ObservationIgnored var onSeeking: ((String, TimeInterval, TimeInterval) -> Void)?

  /// Which observations are current: a callback carrying an older number is dropped.
  private var playbackGeneration = 0

  /// The audio session work still in flight. Bringing the session up or letting it go talks
  /// to the audio server and takes long enough to freeze a screen that waits for it, so it
  /// happens off the main actor. Each step waits for the one before it, because a stop that
  /// deactivates must never land after the play that follows it.
  private(set) var sessionWork: Task<Void, Never>?

  /// How the audio session comes up and goes away. The system's in the app; a test passes its own
  /// to hold activation open and press buttons while it is pending.
  struct Session: Sendable {
    var start: @Sendable () async -> Bool
    var end: @Sendable () async -> Void

    static let system = Session(
      start: { await AudioPlayer.startSession() },
      end: { await AudioPlayer.endSession() }
    )
  }

  private let session: Session

  /// What the player asks of the device. The system's answers in the app; a test gives its own.
  struct Device {
    /// Whether it has a network, or the system has yet to say.
    var isOnline: @MainActor () -> Bool
    /// The time, which goes on while the app is suspended.
    var now: @MainActor () -> ContinuousClock.Instant
    /// Holds off the suspension of the app while true, for as long as the system allows.
    var stayAwake: @MainActor (Bool) -> Void
    /// Waits out the time a resume gives `onResumeCheck`.
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    static let system = Device(
      isOnline: { PlaybackDiagnostics.network?.path != .offline }, now: { .now },
      stayAwake: { isWanted in
        #if canImport(UIKit)
          BackgroundTime.sound.set(isWanted)
        #endif
      })
  }

  private let device: Device

  /// Makes the engine for a Set. The app's chooses by the Set's source; a test passes its own.
  private let makeEngine: @MainActor (SavedSet) -> any PlaybackEngine

  /// The registrations this player made outside itself, held nonisolated so `deinit`, which
  /// cannot hop actors, takes back exactly its own handlers instead of clearing the shared
  /// command center. Ignored by observation: nothing reads them.
  ///
  /// `nonisolated(unsafe)` is sound only while this holds: every read and write outside
  /// `deinit` happens on the main actor (in `init`, `setupCommands`, `stop`, and the observe
  /// methods), and `deinit` runs when no other reference is left, so it has the arrays to
  /// itself. A write from anywhere else would be a data race the compiler no longer checks.
  @ObservationIgnored nonisolated(unsafe) private var commandTargets: [Any] = []
  @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
  private var isObservingInterruptions = false

  init(
    session: Session = .system,
    engines: @escaping @MainActor (SavedSet) -> any PlaybackEngine = AudioPlayer.engine(for:),
    resumeCheckWait: Duration = .milliseconds(300),
    device: Device = .system
  ) {
    self.session = session
    self.device = device
    makeEngine = engines
    self.resumeCheckWait = resumeCheckWait
    answerRemoteCommands()
  }

  /// The engine that plays a Set: MusicKit for an Apple Music Set, AVPlayer for Retained Audio.
  static func engine(for set: SavedSet) -> any PlaybackEngine {
    set.source == .appleMusic ? MusicKitEngine() : AVPlayerEngine()
  }

  func playbackReport() -> String {
    diagnostics.report(current: diagnosticSnapshot())
  }

  func diagnosticsTail() -> Int { diagnostics.tail }

  func startDiagnosticsDelivery() -> Int { diagnostics.startDelivery() }

  func pendingDiagnostics(for delivery: Int, limit: Int) -> PlaybackDiagnostics.Pending? {
    diagnostics.pending(for: delivery, limit: limit)
  }

  func settleDiagnostics(
    _ delivery: Int, through: Int, lostCount: Int, as settlement: PlaybackDiagnostics.Settlement
  ) {
    diagnostics.settle(delivery, through: through, lostCount: lostCount, as: settlement)
  }

  func resetDiagnostics() {
    diagnosticsEpoch += 1
    diagnostics.reset()
    lastDiagnosticSample = 0
  }

  func recordActivation(
    _ phase: PlaybackDiagnostics.ActivationEvent.Phase, generation: Int,
    wantsSound: Bool, target: TimeInterval?, latency: TimeInterval?
  ) {
    record(
      .activation(
        .init(
          phase: phase, generation: generation, wantsSound: wantsSound,
          target: .init(target), requestDuration: .init(latency))))
  }

  func recordError(_ error: any Error) {
    record(.error(.init(error)))
  }

  /// Records `reason` as what holds wanted sound, unless it is already the recorded reason.
  func recordPlayHeld(_ reason: PlaybackDiagnostics.PlayHeldEvent.Reason) {
    guard reason != heldReason else { return }
    heldReason = reason
    record(.playHeld(.init(reason: reason)))
  }

  func recordAPI(_ timing: APITiming) {
    record(.api(.init(timing)))
  }

  func recordAppOpened(_ event: PlaybackDiagnostics.AppOpenedEvent) {
    record(.appOpened(event))
  }

  func recordDownload(_ event: PlaybackDiagnostics.DownloadEvent) {
    record(.download(event))
  }

  /// A drag on the seek bar started. A value change before it starts the drag too.
  func scrubBegan() {
    guard scrub == nil else { return }
    scrub = Scrub(began: ProcessInfo.processInfo.systemUptime)
    record(.scrub(.began))
  }

  /// The drag moved the bar's value once.
  func scrubMoved() {
    scrubBegan()
    scrub?.valueChanges += 1
  }

  /// The drag ended, before its seek is sent.
  func scrubEnded() {
    guard let scrub else { return }
    self.scrub = nil
    let dragMs = (ProcessInfo.processInfo.systemUptime - scrub.began) * 1_000
    record(.scrub(.ended(dragMs: dragMs, valueChanges: scrub.valueChanges)))
  }

  private func record(_ event: PlaybackDiagnostics.Event) {
    diagnostics.record(event, snapshot: diagnosticSnapshot())
  }

  private func diagnosticSnapshot() -> PlaybackDiagnostics.Snapshot {
    let engine = self.engine
    let buffer = engine?.buffer ?? PlaybackEngineBuffer()
    let ranges = buffer.ranges.compactMap { range -> PlaybackDiagnostics.BufferRange? in
      guard range.start.isFinite, range.duration.isFinite else { return nil }
      return .init(start: .init(range.start), duration: .init(range.duration))
    }
    return PlaybackDiagnostics.Snapshot(
      state: diagnosticState(state), itemState: diagnosticItemState(engine?.status),
      waitingReason: engine?.waitingReason ?? .none,
      actualTime: .init(engine?.currentTime), displayedTime: .init(elapsed),
      duration: .init(duration), rate: .init(engine.map { Double($0.rate) }),
      sessionReady: sessionReady, pendingSeek: .init(pendingSeek), seekInFlight: isSeeking,
      playbackGeneration: playbackGeneration, seekID: latestSeek,
      bufferEmpty: buffer.isEmpty, bufferFull: buffer.isFull,
      likelyToKeepUp: buffer.isLikelyToKeepUp,
      bufferRanges: ranges, access: engine?.access.map(diagnosticAccessMetrics),
      setId: currentSetId)
  }

  private func diagnosticState(_ state: PlaybackState) -> PlaybackDiagnostics.PlaybackState {
    switch state {
    case .idle: .idle
    case .loading: .loading
    case .playing: .playing
    case .paused: .paused
    case .interrupted: .interrupted
    case .failed: .failed
    }
  }

  private func diagnosticItemState(_ status: PlaybackEngineStatus?) -> PlaybackDiagnostics.ItemState {
    switch status {
    case .none: .none
    case .some(.unknown): .unknown
    case .some(.ready): .ready
    case .some(.failed): .failed
    }
  }

  private func diagnosticAccessMetrics(_ entry: PlaybackEngineAccess)
    -> PlaybackDiagnostics.AccessMetrics
  {
    .init(
      bytesTransferred: entry.bytesTransferred,
      transferDuration: .init(entry.transferDuration),
      observedBitrate: .init(entry.observedBitrate),
      indicatedBitrate: .init(entry.indicatedBitrate), stalls: entry.stalls,
      downloadedDuration: .init(entry.downloadedDuration))
  }

  deinit {
    // A nonisolated deinit cannot touch MainActor state, so everything owned here
    // is released through stop(), which every play() enters through first. What
    // remains is global, and only this player's own registrations are taken back.
    for command in Self.remoteCommands() {
      for target in commandTargets { command.removeTarget(target) }
      command.isEnabled = false
    }
    let notifications = NotificationCenter.default
    for observer in observers {
      notifications.removeObserver(observer)
    }
  }

  /// The header fields an asset needs so the service trusts the stream. The token
  /// travels here, never in the URL. The SDK no longer declares the key (it is gone
  /// from the Xcode 26 headers on every platform), so it is spelled as the literal
  /// string AVFoundation has always honored. If playback ever answers 401 where the
  /// same token works over URLSession, this key stopped being honored and the asset
  /// needs a resource-loader delegate instead.
  static let assetHeaderFieldsKey = "AVURLAssetHTTPHeaderFieldsKey"

  static func assetOptions(token: String) -> [String: Any] {
    [assetHeaderFieldsKey: ["Authorization": "Bearer \(token)"]]
  }

  static func asset(url: URL, token: String) -> AVURLAsset {
    AVURLAsset(url: url, options: assetOptions(token: token))
  }

  /// The Set's own audio file under the service address.
  static func fileURL(setID: String, baseURL: URL) -> URL {
    baseURL.appending(path: "sets/\(setID)/audio")
  }

  /// The Now Playing dictionary for a moment in time. Elapsed time and rate are set
  /// at play, pause, seek, and track change only: the system extrapolates between
  /// them, and a timer would only add jitter.
  static func nowPlayingInfo(
    title: String,
    artist: String? = nil,
    cue: Cue? = nil,
    artwork: MPMediaItemArtwork? = nil,
    duration: TimeInterval?,
    elapsed: TimeInterval,
    isPlaying: Bool
  ) -> [String: Any] {
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: cue?.title ?? title,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
      MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
      // A Set is one long recording, which the system otherwise treats as a song and
      // offers to skip past.
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
    ]
    if let cue {
      if !cue.artist.isEmpty { info[MPMediaItemPropertyArtist] = cue.artist }
      info[MPMediaItemPropertyAlbumTitle] = title
    } else if let artist, !artist.isEmpty {
      info[MPMediaItemPropertyArtist] = artist
    }
    if let artwork {
      info[MPMediaItemPropertyArtwork] = artwork
    }
    if let duration {
      info[MPMediaItemPropertyPlaybackDuration] = duration
    }
    return info
  }

  /// The image the provider offered, as the system wants it: a handler that returns the same
  /// image at any size, since the provider gives one size and the system scales it.
  ///
  /// `@concurrent`, so the decode and crop run off the main actor rather than on the thread
  /// that draws the screen. Nonisolated for a second reason too: the system calls the handler
  /// on its own Now Playing queue whenever it wants the image at a new size, so a handler built
  /// on the main actor traps the moment it is asked. Nothing in here touches the main actor:
  /// the image is already decoded and the handler only hands back what it captured.
  @concurrent nonisolated static func artwork(from data: Data) async -> sending MPMediaItemArtwork? {
    #if os(macOS)
      guard let source = NSImage(data: data),
        let cg = source.cgImage(forProposedRect: nil, context: nil, hints: nil)
      else { return nil }
      let cropped = widescreen(cg)
      let image = NSImage(
        cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
    #else
      guard let source = UIImage(data: data), let cg = source.cgImage else { return nil }
      // Decoded here rather than on first draw, so the pixels are ready before the system asks
      // and the uncropped original is not kept alive behind the crop.
      let cropped = UIImage(cgImage: widescreen(cg))
      let image = cropped.preparingForDisplay() ?? cropped
    #endif
    return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
  }

  /// The middle 16:9 band of an image that is taller than 16:9; an image that is already as
  /// wide, or wider, is returned as it is.
  nonisolated static func widescreen(_ image: CGImage) -> CGImage {
    let width = image.width
    let height = image.height
    let target = width * 9 / 16
    // A few pixels of tolerance, so a 1280×721 render is not cropped for nothing.
    guard height > target + 2 else { return image }
    let rect = CGRect(x: 0, y: (height - target) / 2, width: width, height: target)
    return image.cropping(to: rect) ?? image
  }

  /// Brings the audio session up for playback and answers whether it came up.
  ///
  /// `@concurrent`, so none of it runs on the main actor whatever the caller's isolation:
  /// activation is a slow call that the system warns will freeze a screen that makes it. From
  /// iOS 27 the framework offers a handler and never blocks at all; before that the blocking
  /// call is the only one there is, and running it here keeps it off the main thread just the
  /// same.
  @concurrent fileprivate nonisolated static func startSession() async -> Bool {
    #if os(macOS)
      return true
    #else
      let session = AVAudioSession.sharedInstance()
      do {
        try session.setCategory(.playback, mode: .default)
      } catch {
        logger.error("Audio session category refused: \(Self.describe(error), privacy: .public)")
        return false
      }
      if #available(iOS 27.0, tvOS 27.0, *) {
        return await withCheckedContinuation { continuation in
          session.activate(options: []) { activated, error in
            if !activated {
              logger.error(
                "Audio session did not activate: \(error.map(Self.describe) ?? "no error", privacy: .public)"
              )
            }
            continuation.resume(returning: activated)
          }
        }
      }
      do {
        try session.setActive(true)
        return true
      } catch {
        logger.error("Audio session did not activate: \(Self.describe(error), privacy: .public)")
        return false
      }
    #endif
  }

  /// Lets the audio session go, off the main actor for the same reason, and tells whoever this
  /// playback interrupted that it may resume. Waits for the answer, so the next activation
  /// queued behind it cannot be undone by this deactivation landing late.
  @concurrent fileprivate nonisolated static func endSession() async {
    #if !os(macOS)
      let session = AVAudioSession.sharedInstance()
      if #available(iOS 27.0, tvOS 27.0, *) {
        await withCheckedContinuation { continuation in
          session.deactivate(options: .notifyOthersOnDeactivation) { _, _ in
            continuation.resume()
          }
        }
      } else {
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
      }
    #endif
  }

  /// `requestedAt` is the uptime of the tap that asked for this play, when it came before the
  /// play, so the time to the first sound counts from the tap.
  func play(
    set: SavedSet, baseURL: URL, token: String, startAt: TimeInterval = 0,
    autoplay: Bool = true, requestedAt: TimeInterval? = nil, startedByQueue: Bool = false
  ) {
    retriedFailure = false
    reloadedStall = false
    reloadedReset = false
    load(
      set: set, baseURL: baseURL, token: token, startAt: startAt, autoplay: autoplay,
      requestedAt: requestedAt)
    if startedByQueue { watch.keepTrying() }
  }

  /// Installs a Set's item quietly, so its audio loads while the play that asked for it waits
  /// for the service. Nothing sounds until `adoptPrepared` takes the item; `discardPrepared`
  /// empties the player of one that no play took. Answers the item's generation.
  func prepare(set: SavedSet, baseURL: URL, token: String, startAt: TimeInterval) -> Int {
    play(set: set, baseURL: baseURL, token: token, startAt: startAt, autoplay: false)
    preparedGeneration = playbackGeneration
    return playbackGeneration
  }

  /// Plays the item `prepare` installed under `generation`, from the place the service answered
  /// with the Set's facts. Answers false, and changes nothing, when the player has moved on or
  /// the item failed: the caller then plays the Set afresh.
  func adoptPrepared(
    _ generation: Int, set: SavedSet, startAt: TimeInterval, autoplay: Bool,
    requestedAt: TimeInterval?
  ) -> Bool {
    guard preparedGeneration == generation, playbackGeneration == generation,
      currentSetId == set.id, state == .paused, !itemNeedsReload, let engine,
      engine.status != .failed, let prepared = source
    else { return false }
    preparedGeneration = nil
    source = Source(set: set, baseURL: prepared.baseURL, token: prepared.token)
    retriedFailure = false
    reloadedStall = false
    reloadedReset = false
    serviceDuration = set.durationSeconds.flatMap { $0 > 0 ? TimeInterval($0) : nil }
    durationChanged(engine.status == .ready ? engine.duration : .nan)
    let target = boundedPosition(startAt)
    elapsed = target
    if engine.status == .ready {
      // The item applied its held seek at ready, so the answer's place moves it now, even to 0.
      pendingSeek = nil
      if isSeeking || abs(engine.currentTime - target) > 0.25 { move(to: target) }
    } else {
      pendingSeek = target > 0 ? target : nil
    }
    let span = "from \(clock(target)) of \(clock(duration))"
    logger.info("Play prepared \(set.id, privacy: .private(mask: .hash)) \(span, privacy: .public)")
    guard autoplay else {
      publishNowPlaying(isPlaying: false)
      return true
    }
    soundRequestedAt = ProcessInfo.processInfo.systemUptime
    awaitingSound = (requestedAt ?? ProcessInfo.processInfo.systemUptime, nil)
    perform(send(.play))
    return true
  }

  /// Empties the player of an item `prepare` installed that no play took, so a Set the service
  /// never accepted cannot be resumed.
  func discardPrepared() {
    guard let preparedGeneration, preparedGeneration == playbackGeneration else { return }
    stop()
  }

  /// Keeps the item `prepare` installed under `generation` as a failed Set, for a play that got no
  /// answer: Play then asks for the Set again. `startAt` is the place the person chose, if any.
  func failPrepared(_ generation: Int, startAt: TimeInterval?) {
    guard preparedGeneration == generation, playbackGeneration == generation else { return }
    preparedGeneration = nil
    unanswered = Unanswered(startAt: startAt)
    failItem(as: .unanswered)
  }

  private func load(
    set: SavedSet, baseURL: URL, token: String, startAt: TimeInterval, autoplay: Bool,
    requestedAt: TimeInterval? = nil
  ) {
    let engine = makeEngine(set)
    // The system's music player needs Orbis's session gone; another item of ours takes it over.
    unload(releasingSession: engine.isSystemMusicPlayer)
    source = Source(set: set, baseURL: baseURL, token: token)
    currentSetId = set.id
    currentTitle = set.shownName.title
    currentArtist = set.shownName.byline
    cues = []
    currentArtwork = nil
    serviceDuration = set.durationSeconds.flatMap { $0 > 0 ? TimeInterval($0) : nil }
    duration = serviceDuration
    let start = boundedPosition(startAt)
    elapsed = start
    isSeeking = false
    pendingSeek = start > 0 ? start : nil
    let effects = send(.load(autoplay: autoplay))
    soundRequestedAt = autoplay ? ProcessInfo.processInfo.systemUptime : nil
    awaitingSound = autoplay ? (requestedAt ?? ProcessInfo.processInfo.systemUptime, nil) : nil
    let span = "from \(clock(start)) of \(clock(serviceDuration))"
    logger.info("Play \(set.id, privacy: .private(mask: .hash)) \(span, privacy: .public)")
    playbackGeneration += 1
    let generation = playbackGeneration
    // The generation check drops an event that a stopped or replaced engine queued before this
    // one took over.
    engine.load(set, baseURL: baseURL, token: token) { [weak self] event in
      guard let self, self.playbackGeneration == generation else { return }
      self.engineEvent(event)
    }
    self.engine = engine
    takeSystemControls(from: engine)
    publishNowPlaying(isPlaying: false)
    record(.item(.init(phase: .installed, error: nil)))
    observeInterruptions()
    // The screen already reads as loading, so the sound can wait for the session rather than
    // the screen waiting for both.
    perform(effects)
    fetchArtwork(for: set, generation: generation)
  }

  /// Loads the current Set again from `position`, as the player's own act, and keeps its
  /// Cues and artwork.
  private func reloadAutomatically(from position: TimeInterval) {
    guard let source else { return }
    record(.command(.init(kind: .reload, origin: .automatic, target: .init(position))))
    logger.notice("Reloading on its own from \(clock(position), privacy: .public)")
    let keptCues = cues
    let keptArtwork = currentArtwork
    let keptWatch = watch
    load(
      set: source.set, baseURL: source.baseURL, token: source.token, startAt: position,
      autoplay: true)
    cues = keptCues
    currentArtwork = keptArtwork
    // The silence goes on until the new item sounds, so its limit does too.
    watch = keptWatch
    watch.clockMoves()
    publishNowPlaying(isPlaying: false)
  }

  /// Looks at playback once a second from the moment sound is wanted until it is not.
  private func watchWantedSound() {
    stallWatchdog?.cancel()
    stallWatchdog = nil
    watch = PlaybackWatch(at: device.now())
    guard wantsSound else { return }
    stallWatchdog = Task { [weak self] in
      while true {
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled, let self else { return }
        self.look()
      }
    }
  }

  /// One look at whether wanted sound still sounds. An engine can say it plays while its clock
  /// stands still, with no stall notice, so the clock decides. Internal so a test need not wait
  /// out the seconds.
  func look() {
    guard wantsSound, !completionReported, let engine else { return }
    let playing = state == .playing && !isSeeking && pendingSeek == nil
    // The system's own controls move an Apple Music Set without a seek here.
    if engine.isSystemMusicPlayer { watch.placeChosen() }
    switch watch.look(
      clock: engine.currentTime, playing: playing, online: device.isOnline(), at: device.now())
    {
    case .clockStopped:
      stalled(engine)
      send(.engineStalled)
      publishNowPlaying(isPlaying: false)
    case .windowEnded: stallWindowEnded()
    case .reload:
      reloadAutomatically(from: elapsed)
      watch.stallBegan()
    case .gaveUp:
      logger.error("Silent for too long at \(clock(self.elapsed), privacy: .public)")
      failItem(as: .stopped)
    case .steady:
      retriedFailure = false
      reloadedStall = false
      reloadedReset = false
    case nil: break
    }
  }

  /// Keeps the Set in loading, at its place, and loads it again shortly, once there is a network.
  private func waitToReload() {
    itemNeedsReload = true
    timelineSample = nil
    engine?.pause()
    send(.engineStalled)
    watch.reloadSoon()
    publishNowPlaying(isPlaying: false)
  }

  /// What a broken item does next. Without a network any failure is the network's, so the Set waits
  /// for it. With one, a network failure is often a slow path that the next try crosses: a Set that
  /// has sounded keeps trying until the silence is too long, and one that has not tries once more
  /// before it shows the failure.
  private func itemFailed(_ error: PlaybackDiagnostics.NormalizedError?, as failure: PlaybackFailure) {
    record(.item(.init(phase: .failed, error: error)))
    if error?.isMediaServicesReset == true, reloadAfterReset() { return }
    let isFinal = error?.isFinalFailure ?? true
    if wantsSound, !device.isOnline() || (watch.keepsTrying && !isFinal) {
      retriedFailure = false
      waitToReload()
    } else if wantsSound, !retriedFailure, !isFinal {
      retriedFailure = true
      reloadAutomatically(from: elapsed)
    } else {
      failItem(as: failure)
    }
  }

  /// Brings wanted sound back once after the system reset its media services, which took the engine
  /// and the session with it. The item fails about half a second before the system's notice, and the
  /// notice can come twice, so each of them starts the same wait again. Answers false, and changes
  /// nothing, when the person wants quiet or the Set has just been brought back.
  private func reloadAfterReset() -> Bool {
    let isWaiting = state == .loading && itemNeedsReload
    guard wantsSound, isWaiting || !reloadedReset else { return false }
    reloadedReset = true
    sessionReady = false
    waitToReload()
    return true
  }

  /// Leaves the Set failed, with the person's Play as the way back.
  private func failItem(as failure: PlaybackFailure) {
    itemNeedsReload = true
    timelineSample = nil
    perform(send(.engineFailed(failure)))
    publishNowPlaying(isPlaying: false)
  }

  /// Records a stall, whether the engine told of it or its clock did.
  private func stalled(_ engine: any PlaybackEngine) {
    timelineSample = nil
    record(.stalled)
    logger.notice("Playback stalled at \(clock(self.elapsed), privacy: .public)")
    logBuffer(engine, reason: .stalled)
  }

  /// A stall that is still loading after the window reloads the item. A Set that has sounded does so
  /// again after each longer window; one that has not fails after its first reload, so the screen
  /// says so instead of loading for good.
  private func stallWindowEnded() {
    guard state == .loading, let engine else { return }
    capturePosition()
    if !reloadedStall || watch.keepsTrying {
      reloadedStall = true
      // The stall's reload is its one automatic retry, so a failure of the reloaded item goes
      // to the stall's Failed state instead of a second reload.
      retriedFailure = true
      record(.stallUnrecovered)
      logger.error("Playback still stalled at \(clock(self.elapsed), privacy: .public)")
      logBuffer(engine, reason: .stalled)
      reloadAutomatically(from: elapsed)
      watch.stallBegan()
      return
    }
    logger.error("Playback did not recover at \(clock(self.elapsed), privacy: .public)")
    failItem(as: .stopped)
  }

  /// Starts the sound once the audio session is up. Every start goes through here (the first
  /// play, a resume, the lock screen's Play, the end of an interruption), so none plays without
  /// an active session. It queues behind the session work already in flight and asks for the
  /// session again each time: asking costs little when the session is up, and is what brings it
  /// back after a failure or an interruption took it down.
  ///
  /// What the person asks for while it waits wins. A pause in the meantime leaves the state at
  /// `.paused`, and the player stays quiet when the session answers. A generation that has
  /// moved on drops what comes back.
  ///
  /// Only the latest start acts. One queued behind it answers for the newer press, so an earlier
  /// start that fails cannot mark the Set failed under it, and one that succeeds does not play
  /// ahead of it.
  ///
  /// The system's music player brings up its own session, and its start interrupts an active one
  /// of Orbis's, which would pause it again at once. So for that engine the start waits only for
  /// the session work before it, which lets a previous Set's session go first.
  private func startPlayback() {
    sessionReady = false
    timelineSample = nil
    let generation = playbackGeneration
    latestStart += 1
    let start = latestStart
    let previous = sessionWork
    let startSession = session.start
    let needsSession = engine?.isSystemMusicPlayer != true
    record(
      .session(
        .init(phase: .startRequested, requestID: start, playbackGeneration: generation)))
    sessionWork = Task { [weak self] in
      await previous?.value
      let started = needsSession ? await startSession() : true
      guard let self, self.playbackGeneration == generation, self.latestStart == start,
        self.wantsSound
      else { return }
      guard started else {
        self.record(
          .session(.init(phase: .failed, requestID: start, playbackGeneration: generation)))
        logger.error("Playback not started: the audio session is unavailable")
        self.perform(self.send(.engineFailed(.sessionUnavailable)))
        self.publishNowPlaying(isPlaying: false)
        return
      }
      self.sessionReady = true
      self.record(
        .session(.init(phase: .ready, requestID: start, playbackGeneration: generation)))
      logger.debug(
        "Session ready generation=\(generation, privacy: .public) start=\(start, privacy: .public)")
      self.playIfReady()
    }
  }

  private func playIfReady() {
    guard wantsSound, let engine else { return }
    if let reason = holdReason(engine) {
      recordPlayHeld(reason)
      return
    }
    heldReason = nil
    if awaitingSound?.baseline == nil, engine.currentTime.isFinite {
      awaitingSound?.baseline = engine.currentTime
    }
    if engine.rate == 0 { engine.play() }
    stallChanged(status: engine.timeControl)
  }

  /// The first guard that keeps wanted sound from starting, in the order a reader checks them;
  /// nil when none does.
  private func holdReason(_ engine: any PlaybackEngine) -> PlaybackDiagnostics.PlayHeldEvent.Reason? {
    if isCheckingResume { return .isCheckingResume }
    if pendingSeek != nil { return .pendingSeek }
    if isSeeking { return .seeking }
    if !sessionReady { return .sessionNotReady }
    if isItemDead(engine) { return .itemNeedsReload }
    return nil
  }

  /// Records the sound as started at the first tick whose media time is past the place it plays
  /// from. That tick can come half a second after the sound, so the seconds already played are
  /// taken off the time it is seen.
  private func recordSoundIfStarted(_ engine: any PlaybackEngine) {
    guard let awaiting = awaitingSound, let baseline = awaiting.baseline else { return }
    let now = engine.currentTime
    guard engine.rate > 0, !isSeeking, pendingSeek == nil, now.isFinite, now > baseline else {
      return
    }
    awaitingSound = nil
    heldReason = nil
    let seen = ProcessInfo.processInfo.systemUptime - awaiting.since
    let played = (now - baseline) / Double(engine.rate)
    record(.soundStarted(.init(msSinceCommand: .init(max(seen - played, 0) * 1_000))))
  }

  /// Moves `state` by `PlaybackStateMachine`'s rule for `event`, the one place it changes, and
  /// answers what the caller must do next. A state that stays the same is not written, so views
  /// that read it do not redraw.
  @discardableResult
  private func send(_ event: PlaybackEvent) -> [PlaybackEffect] {
    let next = PlaybackStateMachine.reduce(state, event)
    if next.state != state { state = next.state }
    return next.effects
  }

  private func perform(_ effects: [PlaybackEffect]) {
    for effect in effects {
      switch effect {
      case .quiet: engine?.pause()
      case .startSession: startPlayback()
      case .playIfReady: playIfReady()
      }
    }
  }

  /// Which `startPlayback()` call is the newest; an older one that finishes first does nothing.
  @ObservationIgnored private var latestStart = 0

  /// True while the person has asked to hear the Set, whether or not the sound has started.
  private var wantsSound: Bool { state.wantsSound }

  /// The largest image the provider offered, fetched off the play path. A stale fetch, one that
  /// lands after another Set took over, is dropped by the generation it was made under.
  private func fetchArtwork(for set: SavedSet, generation: Int) {
    artworkFetch?.cancel()
    guard let url = (set.artworkLargeUrl ?? set.artworkUrl).flatMap(URL.init(string:)) else {
      return
    }
    artworkFetch = Task { [weak self] in
      guard let data = try? await ArtworkStore.shared.data(for: url) else { return }
      let artwork = await Self.artwork(from: data)
      guard let self, self.playbackGeneration == generation, let artwork else { return }
      self.currentArtwork = artwork
      self.publishNowPlaying(isPlaying: self.state == .playing)
    }
  }

  /// Quiets the Set and records that the person asked for quiet, so a session start still in
  /// flight does not play it when it lands.
  func pause(origin: PlaybackDiagnostics.Origin = .app) {
    record(.command(.init(kind: .pause, origin: origin)))
    logger.debug("Command pause generation=\(self.playbackGeneration, privacy: .public)")
    guard onCommand?(.pause) != true else { return }
    pausePlayback()
  }

  private func pausePlayback() {
    let requestedAt = ProcessInfo.processInfo.systemUptime
    timelineSample = nil
    soundRequestedAt = nil
    awaitingSound = nil
    heldReason = nil
    cancelResumeCheck()
    logger.debug("Pause from \(String(describing: self.state), privacy: .public)")
    perform(send(.pause))
    let delay = ProcessInfo.processInfo.systemUptime - requestedAt
    logger.debug(
      "Pause applied generation=\(self.playbackGeneration, privacy: .public) duration=\(delay, privacy: .public) rate=\(self.engine?.rate ?? 0, privacy: .public)"
    )
    publishNowPlaying(isPlaying: false)
  }

  /// Plays the Set in the player again. Waits for the audio session like any start, so a resume
  /// before the session is up, or after a failure or interruption took it down, still has one.
  /// An item that failed to load has nothing to resume; the caller starts the Set again.
  ///
  /// A paused or interrupted Set first asks `onResumeCheck` where to play from, so a place another
  /// device saved since the pause wins over the place this player holds.
  func resume(origin: PlaybackDiagnostics.Origin = .app) {
    record(.command(.init(kind: .play, origin: origin)))
    logger.debug("Command play generation=\(self.playbackGeneration, privacy: .public)")
    guard onCommand?(.play) != true else { return }
    resumePlayback()
  }

  /// Moves the Set in the player to `seconds` and plays it there. The place was chosen, so the
  /// resume asks nobody where to play from.
  func resume(at seconds: TimeInterval, origin: PlaybackDiagnostics.Origin = .app) {
    seek(to: seconds, origin: origin)
    record(.command(.init(kind: .play, origin: origin)))
    logger.debug("Command play generation=\(self.playbackGeneration, privacy: .public)")
    guard onCommand?(.play) != true else { return }
    resumePlayback(checkingPosition: false)
  }

  /// Whether Play goes on with the Set in the player. When false, only a new load plays it. A Set
  /// that waits for the network loads again on its own, so Play leaves it to that.
  var canResume: Bool {
    guard let engine else { return false }
    return (state == .loading && itemNeedsReload) || !isItemDead(engine)
  }

  private func resumePlayback(checkingPosition: Bool = true) {
    if let currentSetId, !canResume {
      if let unanswered {
        onReloadNeeded?(currentSetId, unanswered.startAt)
      } else {
        onReloadNeeded?(currentSetId, elapsed)
      }
      return
    }
    guard let engine, engine.status != .failed else {
      logger.notice("Resume ignored: no playable item")
      return
    }
    logger.debug("Resume from \(String(describing: self.state), privacy: .public)")
    let wasQuiet = state == .paused || state == .interrupted
    let effects = send(.play)
    if effects.contains(.startSession) {
      // Now Playing turns to playing when the sound does, in `startPlayback()`.
      soundRequestedAt = ProcessInfo.processInfo.systemUptime
      awaitingSound = (ProcessInfo.processInfo.systemUptime, nil)
      applyPendingSeek()
      if checkingPosition, wasQuiet, let currentSetId { checkResumePosition(of: currentSetId) }
    }
    perform(effects)
  }

  /// Holds the sound while `onResumeCheck` answers, then moves to the place it names, if any, and
  /// plays. A pause, a seek, or another Set in the meantime drops the answer. An answer slower
  /// than `resumeCheckWait` is dropped too: the Set plays from its own place, and the late answer
  /// is only logged.
  private func checkResumePosition(of id: String) {
    guard let onResumeCheck else { return }
    latestResumeCheck += 1
    let check = latestResumeCheck
    let generation = playbackGeneration
    isCheckingResume = true
    let isCurrent: @MainActor () -> Bool = { [weak self] in
      self?.playbackGeneration == generation && self?.latestResumeCheck == check
    }
    let wait = resumeCheckWait
    let sleep = device.sleep
    Task { [weak self] in
      await withTaskGroup(of: ResumeCheckEvent.self) { group in
        group.addTask { .answered(await onResumeCheck(id, isCurrent)) }
        group.addTask {
          await sleep(wait)
          return .waitEnded
        }
        var waitEnded = false
        for await event in group {
          guard let self else { return }
          switch event {
          case .waitEnded:
            guard !waitEnded, isCurrent() else { continue }
            waitEnded = true
            self.cancelResumeCheck()
            logger.notice("Resume check unanswered after \(wait, privacy: .public); playing from here")
            self.playIfReady()
          case .answered(let target):
            group.cancelAll()
            if waitEnded {
              logger.notice("Resume check answered after its wait; the answer is ignored")
              return
            }
            guard isCurrent() else { return }
            self.isCheckingResume = false
            if let target {
              logger.info("Resume moves to \(clock(target), privacy: .public), saved on another device")
              self.seek(to: target, origin: .internalOperation)
            }
            self.playIfReady()
            return
          }
        }
      }
      self?.onResumeCheckEnded?()
    }
  }

  /// What ends a resume check's wait: its answer, or the end of `resumeCheckWait`.
  private enum ResumeCheckEvent: Sendable {
    case answered(TimeInterval?)
    case waitEnded
  }

  private func cancelResumeCheck() {
    latestResumeCheck += 1
    isCheckingResume = false
  }

  /// What a single play/pause control does: pauses while sound is wanted, including while it
  /// is still loading, and resumes otherwise.
  func togglePlayPause(origin: PlaybackDiagnostics.Origin = .app) {
    record(.command(.init(kind: .toggle, origin: origin)))
    logger.debug("Command toggle generation=\(self.playbackGeneration, privacy: .public)")
    guard onCommand?(.toggle) != true else { return }
    if wantsSound {
      pausePlayback()
    } else {
      resumePlayback()
    }
  }

  /// Moves the playhead. An item that is ready moves now; one still loading keeps the position
  /// and moves once it is ready, whether or not it has reported a length by then. Waiting for
  /// the length instead stranded the seek on a stream that never reports one: the bar froze at
  /// the target and the sound never moved.
  func seek(to seconds: TimeInterval, origin: PlaybackDiagnostics.Origin = .app) {
    record(.command(.init(kind: .seek, origin: origin, target: .init(seconds))))
    logger.debug("Command seek generation=\(self.playbackGeneration, privacy: .public)")
    guard seconds.isFinite, onCommand?(.seek(seconds)) != true else { return }
    guard let engine, state != .idle else {
      logger.notice("Seek to \(clock(seconds), privacy: .public) ignored: nothing in the player")
      return
    }
    // A place the person chose wins over a resume check still out.
    cancelResumeCheck()
    watch.placeChosen()
    let target = boundedPosition(seconds)
    if state == .playing, let currentSetId {
      onSeeking?(currentSetId, settledPosition ?? elapsed, target)
    } else if !state.wantsSound, preparedGeneration == nil, unanswered == nil, let currentSetId {
      onSettled?(currentSetId, target)
    }
    elapsed = target
    unanswered?.startAt = target
    timelineSample = nil
    guard engine.status == .ready, !itemNeedsReload else {
      perform(send(.seekHeld))
      logger.debug("Seek to \(clock(target), privacy: .public) held until the item is ready")
      pendingSeek = target
      publishNowPlaying(isPlaying: false)
      return
    }
    pendingSeek = nil
    move(to: target)
    publishNowPlaying(isPlaying: state == .playing)
  }

  /// Whether the Set's Tracklist has start times to step between.
  var canSkipCues: Bool { !cueStarts.isEmpty }

  /// Writes the Cues only when they change, because every write wakes the views that read them.
  private func updateCues() {
    let current = cues.last { cue in cue.startSeconds.map { $0 <= elapsed } ?? false }
    let next = cues.first { cue in cue.startSeconds.map { $0 > elapsed } ?? false }
    if current != currentCue { currentCue = current }
    if next != nextCue { nextCue = next }
  }

  /// Jumps to the start of the next Cue. Past the last one there is nowhere to go.
  func skipToNextCue(origin: PlaybackDiagnostics.Origin = .app) {
    record(.command(.init(kind: .nextCue, origin: origin)))
    guard let start = nextCue?.startSeconds else { return }
    logger.debug("Next track at \(clock(start), privacy: .public)")
    seek(to: start, origin: .internalOperation)
  }

  /// Jumps back the way a music player's back button does: to the start of this Cue, or to the
  /// previous one when this one has barely begun.
  func skipToPreviousCue(origin: PlaybackDiagnostics.Origin = .app) {
    record(.command(.init(kind: .previousCue, origin: origin)))
    let starts = cueStarts.filter { $0 <= elapsed }
    guard let current = starts.last else {
      seek(to: 0, origin: .internalOperation)
      return
    }
    if elapsed - current > 3 || starts.count < 2 {
      seek(to: current, origin: .internalOperation)
    } else {
      seek(to: starts[starts.count - 2], origin: .internalOperation)
    }
  }

  func setCues(_ cues: [Cue]) {
    guard self.cues != cues else { return }
    self.cues = cues
    publishNowPlaying(isPlaying: state == .playing)
  }

  func stop() {
    unload(releasingSession: true)
  }

  /// Empties the player. An item that takes over from another keeps the audio session: letting it
  /// go and taking it back between the two gives another app the moment to take the sound.
  private func unload(releasingSession: Bool) {
    let hadPlayback = engine != nil || sessionWork != nil
    let endingGeneration = playbackGeneration
    let epoch = diagnosticsEpoch
    if engine != nil { record(.command(.init(kind: .stop, origin: .internalOperation))) }
    // Anything the player in hand still has queued belongs to a playback that is over.
    playbackGeneration += 1
    preparedGeneration = nil
    unanswered = nil
    artworkFetch?.cancel()
    artworkFetch = nil
    source = nil
    currentArtwork = nil
    cues = []
    if engine != nil {
      logger.debug("Stop at \(clock(self.elapsed), privacy: .public)")
    }
    engine?.pause()
    engine?.invalidate()
    engine = nil
    pendingSeek = nil
    isSeeking = false
    cancelResumeCheck()
    sessionReady = false
    itemNeedsReload = false
    timelineSample = nil
    lastTimelineLog = 0
    soundRequestedAt = nil
    awaitingSound = nil
    heldReason = nil
    scrub = nil
    hasStartedSound = false
    completionReported = false
    prematureEnd = nil
    lastDiagnosticSample = 0
    serviceDuration = nil
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
    observers.removeAll()
    isObservingInterruptions = false
    currentSetId = nil
    perform(send(.unload))
    // The item that takes over writes its own title at once, so the car and the Lock Screen never
    // go blank between two Sets.
    guard releasingSession else { return }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    let previous = sessionWork
    let endSession = session.end
    let requestID = latestStart
    if hadPlayback {
      record(
        .session(
          .init(
            phase: .endRequested, requestID: requestID,
            playbackGeneration: endingGeneration)))
    }
    sessionWork = Task { [weak self] in
      await previous?.value
      await endSession()
      guard hadPlayback, let self, self.diagnosticsEpoch == epoch else { return }
      self.record(
        .session(
          .init(
            phase: .ended, requestID: requestID, playbackGeneration: endingGeneration)))
    }
  }

  private func itemStatusChanged(_ engine: any PlaybackEngine) {
    switch engine.status {
    case .ready:
      let reported = engine.duration
      let service = clock(serviceDuration)
      logger.info(
        "Item ready; length \(clock(reported), privacy: .public), service says \(service, privacy: .public)"
      )
      record(.item(.init(phase: .ready, error: nil)))
      durationChanged(reported)
      logBuffer(engine, reason: .ready)
      applyPendingSeek()
      perform(send(.engineReady))
      publishNowPlaying(isPlaying: state == .playing)
    case .failed:
      let itemError = engine.failure
      let detail = itemError.map(Self.describe) ?? "no error"
      logger.error("Item failed: \(detail, privacy: .public)")
      itemFailed(itemError, as: reloadedStall ? .stopped : .unplayable)
    case .unknown:
      break
    }
  }

  /// The service's length when it has one, else the item's. AVFoundation estimates an Ogg Opus
  /// length from its bytes, and on Parth's iPhone that estimate was 35 times the real length, so
  /// a small drag on the bar jumped hours past the end. The service measured the retained file.
  /// A reported length more than a second from the service's is logged, as the sign of a stream
  /// whose timing is estimated.
  private func durationChanged(_ reported: Double) {
    let usable = reported.isFinite && reported > 0 ? reported : nil
    if let usable, let serviceDuration, abs(usable - serviceDuration) > 1 {
      logger.notice(
        "Item length \(clock(usable), privacy: .public) differs from the service's \(clock(serviceDuration), privacy: .public); using the service's"
      )
    }
    let next = serviceDuration ?? usable
    guard next != duration else { return }
    if let next, let duration, abs(next - duration) > 1 {
      logger.notice(
        "Length changed from \(clock(duration), privacy: .public) to \(clock(next), privacy: .public)"
      )
    }
    duration = next
    publishNowPlaying(isPlaying: state == .playing)
  }

  /// Where a saved position starts: from the beginning when it is at or within a few seconds of
  /// the end, because a Set resumed there would finish before a sound was heard.
  static func startPosition(_ requested: TimeInterval, duration: TimeInterval?) -> TimeInterval {
    let start = requested.isFinite ? max(requested, 0) : 0
    guard let duration, duration.isFinite, duration > 0, start >= duration - 5 else { return start }
    return 0
  }

  /// Where a resumed Set starts. A position past the end of the audio would leave the item
  /// finished the moment it began, so the seek is bounded by the length the item reports.
  private func applyPendingSeek() {
    guard let pendingSeek, engine?.status == .ready else { return }
    self.pendingSeek = nil
    let bounded = boundedPosition(pendingSeek)
    logger.debug("Applying held seek to \(clock(bounded), privacy: .public)")
    move(to: bounded)
    elapsed = bounded
  }

  private func boundedPosition(_ seconds: TimeInterval) -> TimeInterval {
    let position = seconds.isFinite ? max(seconds, 0) : 0
    guard let duration, duration.isFinite, duration > 0 else { return position }
    return min(position, duration)
  }

  /// Moves the engine to a time in the mix. A seek that a later one interrupts calls back
  /// unfinished and is dropped by its number.
  private func move(to seconds: TimeInterval) {
    guard let engine else { return }
    timelineSample = nil
    watch.clockMoves()
    awaitingSound?.baseline = nil
    isSeeking = true
    latestSeek += 1
    let seekNumber = latestSeek
    let generation = playbackGeneration
    prematureEnd = nil
    let requestedAt = ProcessInfo.processInfo.systemUptime
    logger.debug(
      "Seek requested generation=\(generation, privacy: .public) seek=\(seekNumber, privacy: .public) target=\(seconds, privacy: .public)"
    )
    engine.seek(to: seconds) { [weak self] finished in
      guard let self, self.playbackGeneration == generation, self.latestSeek == seekNumber,
        let engine = self.engine
      else { return }
      self.isSeeking = false
      self.timelineSample = nil
      self.awaitingSound?.baseline = nil
      let landed = engine.currentTime
      let outcome = finished ? "landed at" : "stopped at"
      logger.debug(
        "Seek to \(clock(seconds), privacy: .public) \(outcome, privacy: .public) \(clock(landed), privacy: .public)"
      )
      let delay = ProcessInfo.processInfo.systemUptime - requestedAt
      logger.debug(
        "Seek completed generation=\(generation, privacy: .public) seek=\(seekNumber, privacy: .public) finished=\(finished, privacy: .public) target=\(seconds, privacy: .public) actual=\(landed, privacy: .public) duration=\(delay, privacy: .public)"
      )
      self.record(
        .seekResult(
          .init(
            seekID: seekNumber, target: .init(seconds), actual: .init(landed),
            finished: finished, duration: .init(delay))))
      if finished, landed.isFinite {
        self.elapsed = landed
        self.playIfReady()
      } else {
        self.pendingSeek = seconds
        self.perform(self.send(.engineFailed(.seek)))
      }
      self.publishNowPlaying(isPlaying: self.state == .playing)
    }
  }

  /// What the current engine reported. The caller has already dropped events from an engine
  /// that is no longer current.
  private func engineEvent(_ event: PlaybackEngineEvent) {
    guard let engine else { return }
    // An app that was suspended can hear from its engine before its next look.
    if state == .loading, !completionReported, watch.hasGivenUp(at: device.now()) {
      look()
      return
    }
    switch event {
    case .statusChanged:
      itemStatusChanged(engine)
    case .itemReplaced:
      // The place waits for the new item as at the start of a Set, so nothing reads its clock. A
      // seek under way ends with the old item, and `elapsed` is already its target.
      latestSeek += 1
      isSeeking = false
      timelineSample = nil
      pendingSeek = elapsed
      perform(send(.seekHeld))
      publishNowPlaying(isPlaying: false)
    case .durationChanged:
      // The seek bar follows the item's length as it learns or revises it.
      durationChanged(engine.duration)
    case .bufferChanged:
      // Progressive file playback can pause on starvation and needs Play when data returns.
      guard state == .loading else { return }
      perform(send(.engineReady))
    case .rateChanged:
      rateChanged(rate: engine.rate)
    case .timeControlChanged:
      logWaiting(engine)
      stallChanged(status: engine.timeControl)
    case .tick:
      recordPeriodicSnapshotIfNeeded()
      recordSoundIfStarted(engine)
      sampleTimeline()
      let seconds = engine.currentTime
      guard !isSeeking, pendingSeek == nil, !isItemDead(engine), seconds.isFinite else { return }
      if let end = prematureEnd, abs(seconds - end.position) > 0.5 { prematureEnd = nil }
      let previousCue = currentCue?.position
      elapsed = seconds
      // The clock moves again after it stood still, which no other event tells.
      if watch.hasStopped { stallChanged(status: engine.timeControl) }
      if currentCue?.position != previousCue {
        publishNowPlaying(isPlaying: state == .playing)
      }
    case .ended:
      audioEnded(engine)
    case .failed(let error):
      // A stream that breaks after it started playing never fails the item's status, so without
      // this the screen would wait on a spinner for good.
      let detail = error.map(Self.describe) ?? "no error"
      logger.error(
        "Playback broke at \(clock(self.elapsed), privacy: .public): \(detail, privacy: .public)"
      )
      itemFailed(error, as: .stopped)
    case .pausedBySystem:
      record(.command(.init(kind: .pause, origin: .systemRemote)))
      logger.debug("Paused by the system's controls")
      pausePlayback()
    case .stalled:
      // The engine's own stall notice says the network fell behind, which reads the same as a
      // stuck load from outside.
      stalled(engine)
      watch.stallBegan()
    case .starved(let error):
      // Only silence makes this a failure: a Set that still sounds may get its bytes in time.
      guard state == .loading, !itemNeedsReload else { return }
      logger.error("Starved: \(Self.describe(error), privacy: .public)")
      itemFailed(error, as: reloadedStall ? .stopped : .unplayable)
    case .streamError(let entry):
      logger.notice("Stream error\(entry.map { "; " + Self.describe($0) } ?? "", privacy: .public)")
      if let entry { record(.error(entry)) }
    case .timeJumped:
      let seek = isSeeking ? String(latestSeek) : "none"
      let actual = engine.currentTime
      logger.debug(
        "Time jumped generation=\(self.playbackGeneration, privacy: .public) seek=\(seek, privacy: .public) actual=\(actual, privacy: .public)"
      )
      record(.timeJumped(.init(actual: .init(actual), seekID: isSeeking ? latestSeek : nil)))
    case .accessLogged:
      logAccess(engine)
    }
  }

  /// How far before its expected end a Set of `duration` can still count as finished. At the end of an
  /// Ogg file AVPlayer's clock can step back, by 16 seconds in a Set of one minute and by 40 in one of
  /// 50 minutes, so the margin is no small share of the Set.
  private static func endMargin(_ duration: TimeInterval) -> TimeInterval {
    min(duration / 4, 120)
  }

  /// The end of the audio, which is the one way a Listen finishes.
  private func audioEnded(_ engine: any PlaybackEngine) {
    guard !completionReported, let finished = currentSetId else { return }
    logger.info(
      "Item ended generation=\(self.playbackGeneration, privacy: .public) actual=\(engine.currentTime, privacy: .public) duration=\(self.duration ?? 0, privacy: .public)"
    )
    // Ogg duration can be estimated from bytes; the service measured the retained file.
    let actual = engine.currentTime
    if let duration = [duration, serviceDuration].compactMap({ $0 }).min(),
      actual.isFinite, actual < duration - 2
    {
      // A second early end near the expected one, at the same place, with no progress between and
      // the item loaded to the expected end, means the audio is shorter than the expected length
      // and nothing more will arrive. A held stream also ends twice at one place, and AVPlayer can
      // claim it loaded to its end from the middle of an Ogg file (PAL-4515).
      let loadedToEnd = engine.buffer.ranges.contains { $0.start + $0.duration >= duration - 2 }
      let repeats =
        prematureEnd.map {
          $0.generation == playbackGeneration && abs(actual - $0.position) <= 0.5
        } ?? false
      if repeats, loadedToEnd, actual >= duration - Self.endMargin(duration) {
        record(
          .ended(
            .init(
              actual: .init(actual), expected: .init(duration), premature: true,
              reason: .repeated)))
        logger.notice(
          "Repeated premature item end generation=\(self.playbackGeneration, privacy: .public) actual=\(actual, privacy: .public) duration=\(duration, privacy: .public); finishing"
        )
        completionReported = true
        onFinished?(finished)
        return
      }
      prematureEnd = (playbackGeneration, actual)
      record(.ended(.init(actual: .init(actual), expected: .init(duration), premature: true)))
      logger.notice(
        "Premature item end generation=\(self.playbackGeneration, privacy: .public) actual=\(actual, privacy: .public) duration=\(duration, privacy: .public)"
      )
      send(.engineEndedEarly)
      // AVPlayer gives no stall notice for it, and can stop asking for the rest once its connection
      // is lost, so the Set loads again as after a stall.
      watch.stallBegan()
      publishNowPlaying(isPlaying: false)
      // With every byte loaded, no buffer change follows to play the item again, so the second
      // end never comes and the Set waits in Loading. Play once more to see whether it repeats.
      if loadedToEnd, !repeats { playAfterLoadedEnd() }
      return
    }
    record(
      .ended(
        .init(
          actual: .init(actual), expected: .init(duration ?? serviceDuration), premature: false)))
    completionReported = true
    onFinished?(finished)
  }

  /// Plays an item that ended early with its expected end already loaded, after the end notice
  /// has settled the engine's rate. A newer item, a seek or a pause in between cancels it.
  private func playAfterLoadedEnd() {
    let generation = playbackGeneration
    Task { [weak self] in
      guard let self, self.playbackGeneration == generation, self.prematureEnd != nil,
        !self.completionReported
      else { return }
      logger.notice(
        "Playing again after a premature end with the item loaded generation=\(generation, privacy: .public) rate=\(self.engine?.rate ?? 0, privacy: .public)"
      )
      self.playIfReady()
    }
  }

  private func capturePosition() {
    if let settledPosition { elapsed = settledPosition }
  }

  private func recordPeriodicSnapshotIfNeeded() {
    let uptime = ProcessInfo.processInfo.systemUptime
    guard uptime - lastDiagnosticSample >= 5 else { return }
    lastDiagnosticSample = uptime
    record(.sample)
  }

  private func sampleTimeline() {
    guard state == .playing, sessionReady, !isSeeking, pendingSeek == nil,
      let engine, engine.timeControl == .playing, engine.rate > 0
    else {
      timelineSample = nil
      return
    }
    let actual = engine.currentTime
    guard actual.isFinite else { return }
    let uptime = ProcessInfo.processInfo.systemUptime
    let sample = TimelineSample(mediaTime: actual, uptime: uptime, rate: engine.rate)
    defer { timelineSample = sample }
    if let previous = timelineSample {
      let wallDelta = uptime - previous.uptime
      let mediaDelta = actual - previous.mediaTime
      let gap = mediaDelta - wallDelta * Double(previous.rate)
      if abs(gap) > 0.75 {
        logger.notice(
          "Timeline discontinuity generation=\(self.playbackGeneration, privacy: .public) actual=\(actual, privacy: .public) mediaDelta=\(mediaDelta, privacy: .public) wallDelta=\(wallDelta, privacy: .public) rate=\(previous.rate, privacy: .public) gap=\(gap, privacy: .public)"
        )
        record(
          .discontinuity(
            .init(
              mediaDelta: .init(mediaDelta), wallDelta: .init(wallDelta),
              rate: .init(Double(previous.rate)), gap: .init(gap))))
      }
    }
    if uptime - lastTimelineLog >= 5 {
      lastTimelineLog = uptime
      logger.debug(
        "Timeline sample generation=\(self.playbackGeneration, privacy: .public) actual=\(actual, privacy: .public) uptime=\(uptime, privacy: .public) rate=\(engine.rate, privacy: .public)"
      )
    }
  }

  private func logBuffer(
    _ engine: any PlaybackEngine, reason: PlaybackDiagnostics.BufferEvent.Reason
  ) {
    let label =
      switch reason {
      case .ready: "ready"
      case .stalled: "stall"
      case .waiting: "wait"
      }
    let buffer = engine.buffer
    let ranges = buffer.ranges.map { range in
      "\(clock(range.start))+\(clock(range.duration))"
    }.joined(separator: ",")
    logger.debug(
      "Buffer generation=\(self.playbackGeneration, privacy: .public) reason=\(label, privacy: .public) empty=\(buffer.isEmpty, privacy: .public) full=\(buffer.isFull, privacy: .public) likely=\(buffer.isLikelyToKeepUp, privacy: .public) rangeCount=\(buffer.rangeCount, privacy: .public) ranges=\(ranges, privacy: .public)"
    )
    record(.buffer(.init(reason: reason)))
  }

  private func logAccess(_ engine: any PlaybackEngine) {
    guard let entry = engine.access else { return }
    logger.debug(
      "Access generation=\(self.playbackGeneration, privacy: .public) bytes=\(entry.bytesTransferred, privacy: .public) transferDuration=\(entry.transferDuration, privacy: .public) observedBitrate=\(entry.observedBitrate, privacy: .public) indicatedBitrate=\(entry.indicatedBitrate, privacy: .public) stalls=\(entry.stalls, privacy: .public) downloadedDuration=\(entry.downloadedDuration, privacy: .public)"
    )
    record(.access(.init(metrics: diagnosticAccessMetrics(entry))))
  }

  /// Why the engine is waiting, when it is. The reason tells a slow network from a player that
  /// was never asked to play.
  private func logWaiting(_ engine: any PlaybackEngine) {
    switch engine.timeControl {
    case .waiting:
      let reason = engine.waitingReasonName ?? "no reason"
      logger.debug(
        "Waiting at \(clock(self.elapsed), privacy: .public): \(reason, privacy: .public)")
      timelineSample = nil
      record(.waiting(.init(reason: engine.waitingReason)))
      logBuffer(engine, reason: .waiting)
    case .playing:
      logger.debug("Playing at \(clock(self.elapsed), privacy: .public)")
    case .paused:
      logger.debug("Player paused at \(clock(self.elapsed), privacy: .public)")
    }
  }

  nonisolated static func describe(_ error: any Error) -> String {
    describe(PlaybackDiagnostics.NormalizedError(error))
  }

  nonisolated static func describe(_ error: PlaybackDiagnostics.NormalizedError) -> String {
    "domain=\(error.domain.rawValue) code=\(error.code)"
  }

  /// A rate drop can be buffering. Only an audio-session notification marks an interruption.
  ///
  /// A rate rise while the Set is quiet is a late report of a start the person has since paused,
  /// and changes nothing: AVPlayer hops each rate to the main actor, so the rise of a play can
  /// land after the pause that followed it. The system's music player is the exception, because
  /// its own controls start it without asking Orbis; that rise is the person's Play, as
  /// `.pausedBySystem` is their pause, and it resumes the Set through the session like any Play.
  ///
  /// Internal rather than private so a test can apply a change the system made, which it cannot
  /// make an unloaded player report.
  func rateChanged(rate: Float) {
    if rate == 0 { timelineSample = nil }
    switch state {
    case .playing where rate == 0:
      send(.engineStalled)
      publishNowPlaying(isPlaying: false)
    case .paused where rate > 0, .interrupted where rate > 0:
      guard engine?.isSystemMusicPlayer == true else { return }
      record(.command(.init(kind: .play, origin: .systemRemote)))
      logger.debug("Played by the system's controls")
      resumePlayback(checkingPosition: false)
    default:
      break
    }
  }

  func stallChanged(status: PlaybackEngineTimeControl) {
    switch status {
    case .playing:
      if state == .loading, sessionReady, pendingSeek == nil, !isSeeking, !itemNeedsReload,
        engine.map({ watch.canPlay(at: $0.currentTime) }) ?? true
      {
        watch.played()
        send(.engineStarted)
        if !hasStartedSound {
          hasStartedSound = true
          let delay = soundRequestedAt.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
          logger.info(
            "First playing generation=\(self.playbackGeneration, privacy: .public) actual=\(self.engine?.currentTime ?? 0, privacy: .public) delay=\(delay, privacy: .public)"
          )
        }
      }
    case .paused:
      // As with the rate: the person's own pause is already `.paused` by the time this lands.
      send(.engineStalled)
    case .waiting:
      send(.engineStalled)
    }
    publishNowPlaying(isPlaying: state == .playing)
  }

  private func publishNowPlaying(isPlaying: Bool) {
    guard !currentTitle.isEmpty, engine?.isSystemMusicPlayer != true else { return }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = Self.nowPlayingInfo(
      title: currentTitle,
      artist: currentArtist,
      cue: currentCue,
      artwork: currentArtwork,
      duration: duration,
      elapsed: elapsed,
      isPlaying: isPlaying
    )
  }

  /// The remote commands this player answers, in the order `setupCommands()` registers them.
  private nonisolated static func remoteCommands() -> [MPRemoteCommand] {
    let center = MPRemoteCommandCenter.shared()
    return [
      center.playCommand, center.pauseCommand, center.togglePlayPauseCommand,
      center.skipBackwardCommand, center.skipForwardCommand, center.changePlaybackPositionCommand,
      center.nextTrackCommand, center.previousTrackCommand,
    ]
  }

  /// Leaves the remote commands to an engine that answers them itself, and answers them here
  /// otherwise. Now Playing follows the same owner in `publishNowPlaying(isPlaying:)`.
  ///
  /// The handlers are taken away rather than the commands disabled: MusicKit may answer through
  /// the same shared command center, and a disabled command would grey out its buttons too.
  private func takeSystemControls(from engine: any PlaybackEngine) {
    if engine.isSystemMusicPlayer {
      leaveRemoteCommands()
    } else {
      answerRemoteCommands()
    }
  }

  /// Whether this player's handlers are on the remote commands now.
  var answersRemoteCommands: Bool { !commandTargets.isEmpty }

  private func leaveRemoteCommands() {
    for command in Self.remoteCommands() {
      for target in commandTargets { command.removeTarget(target) }
    }
    commandTargets = []
  }

  private func answerRemoteCommands() {
    guard commandTargets.isEmpty else { return }
    let center = MPRemoteCommandCenter.shared()
    let play = center.playCommand.addTarget { [weak self] _ in
      self?.resume(origin: .systemRemote)
      return .success
    }
    center.playCommand.isEnabled = true
    let pause = center.pauseCommand.addTarget { [weak self] _ in
      self?.pause(origin: .systemRemote)
      return .success
    }
    center.pauseCommand.isEnabled = true
    let toggle = center.togglePlayPauseCommand.addTarget { [weak self] _ in
      guard let self else { return .noSuchContent }
      self.togglePlayPause(origin: .systemRemote)
      return .success
    }
    center.togglePlayPauseCommand.isEnabled = true
    // The same skips as the transport beside Play, so the Lock Screen and the car offer them too.
    // The interval is set before the target, because the system reads it when the target arrives.
    center.skipBackwardCommand.preferredIntervals = [Self.skipBack as NSNumber]
    let back = center.skipBackwardCommand.addTarget { [weak self] event in
      self?.skip(
        by: -Self.interval(of: event, default: Self.skipBack), origin: .systemRemote)
      return .success
    }
    center.skipBackwardCommand.isEnabled = true
    center.skipForwardCommand.preferredIntervals = [Self.skipAhead as NSNumber]
    let ahead = center.skipForwardCommand.addTarget { [weak self] event in
      self?.skip(
        by: Self.interval(of: event, default: Self.skipAhead), origin: .systemRemote)
      return .success
    }
    center.skipForwardCommand.isEnabled = true
    // Dragging the scrubber on the Lock Screen, in Control Center, or in the Dynamic Island.
    let scrub = center.changePlaybackPositionCommand.addTarget { [weak self] event in
      guard let self, let event = event as? MPChangePlaybackPositionCommandEvent else {
        return .commandFailed
      }
      self.seek(to: event.positionTime, origin: .systemRemote)
      return .success
    }
    center.changePlaybackPositionCommand.isEnabled = true
    // Next and previous, from AirPods, headphones, and the car, step through the Cues. A Set
    // without a timed Tracklist has nothing to step between, so they skip like the buttons do.
    let next = center.nextTrackCommand.addTarget { [weak self] _ in
      guard let self else { return .noSuchContent }
      if self.canSkipCues {
        self.skipToNextCue(origin: .systemRemote)
      } else {
        self.record(.command(.init(kind: .nextCue, origin: .systemRemote)))
        self.skip(by: Self.skipAhead, origin: .internalOperation)
      }
      return .success
    }
    center.nextTrackCommand.isEnabled = true
    let previous = center.previousTrackCommand.addTarget { [weak self] _ in
      guard let self else { return .noSuchContent }
      if self.canSkipCues {
        self.skipToPreviousCue(origin: .systemRemote)
      } else {
        self.record(.command(.init(kind: .previousCue, origin: .systemRemote)))
        self.skip(by: -Self.skipBack, origin: .internalOperation)
      }
      return .success
    }
    center.previousTrackCommand.isEnabled = true
    commandTargets = [play, pause, toggle, back, ahead, scrub, next, previous]
  }

  static let skipBack: TimeInterval = 15
  static let skipAhead: TimeInterval = 30

  /// Moves the playhead by a number of seconds, back when negative.
  func skip(
    by seconds: TimeInterval, origin: PlaybackDiagnostics.Origin = .app
  ) {
    let kind: PlaybackDiagnostics.CommandKind = seconds < 0 ? .skipBackward : .skipForward
    record(.command(.init(kind: kind, origin: origin, target: .init(seconds))))
    seek(to: elapsed + seconds, origin: .internalOperation)
  }

  /// Siri can ask for a skip of its own length, so the event's interval wins over the button's.
  private static func interval(of event: MPRemoteCommandEvent, default fallback: TimeInterval)
    -> TimeInterval
  {
    (event as? MPSkipIntervalCommandEvent)?.interval ?? fallback
  }

  private func observeInterruptions() {
    guard !isObservingInterruptions else { return }
    isObservingInterruptions = true
    #if !os(macOS)
      let center = NotificationCenter.default
      // Registered on the main queue, so each block already runs on the main actor and
      // assumes it, like the completion observer, rather than queueing a task that could land
      // after a later press. Notification is not Sendable, so plain values are read first.
      observers.append(
        center.addObserver(
          forName: AVAudioSession.interruptionNotification,
          object: nil,
          queue: .main
        ) { [weak self] notification in
          guard let info = notification.userInfo,
            let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: raw)
          else { return }
          let shouldResume: Bool = {
            guard type == .ended,
              let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt
            else { return false }
            return AVAudioSession.InterruptionOptions(rawValue: rawOptions)
              .contains(.shouldResume)
          }()
          MainActor.assumeIsolated {
            self?.applyInterruption(type: type, shouldResume: shouldResume)
          }
        }
      )
      observers.append(
        center.addObserver(
          forName: AVAudioSession.routeChangeNotification,
          object: nil,
          queue: .main
        ) { [weak self] notification in
          guard let info = notification.userInfo,
            let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
            let reason = AVAudioSession.RouteChangeReason(rawValue: raw)
          else { return }
          MainActor.assumeIsolated {
            guard let self else { return }
            self.record(
              .route(
                .init(
                  reason: reason == .oldDeviceUnavailable ? .oldDeviceUnavailable : .other)))
            guard reason == .oldDeviceUnavailable else { return }
            logger.info("Audio route lost its output; pausing")
            self.pause(origin: .internalOperation)
          }
        }
      )
      observers.append(
        center.addObserver(
          forName: AVAudioSession.mediaServicesWereResetNotification,
          object: nil,
          queue: .main
        ) { [weak self] _ in
          MainActor.assumeIsolated {
            guard let self else { return }
            self.record(.reset)
            if self.reloadAfterReset() {
              logger.notice("Media services reset; loading the audio again")
              return
            }
            self.pause(origin: .internalOperation)
            self.playbackGeneration += 1
            self.sessionReady = false
            self.itemNeedsReload = true
            self.pendingSeek = nil
            self.isSeeking = false
            self.engine?.invalidate()
            self.engine = nil
            self.artworkFetch?.cancel()
            self.perform(self.send(.engineFailed(.reset)))
            self.publishNowPlaying(isPlaying: false)
            logger.notice("Media services reset; waiting for Play to reload the audio")
          }
        }
      )
    #endif
  }

  #if !os(macOS)
    private func applyInterruption(
      type: AVAudioSession.InterruptionType, shouldResume: Bool
    ) {
      let phase = type == .began ? "began" : "ended"
      logger.info(
        "Interruption \(phase, privacy: .public), resume allowed: \(shouldResume, privacy: .public)"
      )
      record(
        .interruption(
          .init(
            phase: type == .began ? .began : .ended, shouldResume: shouldResume)))
      switch type {
      case .began:
        // Only a Set the person wanted is marked interrupted; a paused one stays paused.
        guard wantsSound else { return }
        sessionReady = false
        timelineSample = nil
        perform(send(.interruptionBegan))
        publishNowPlaying(isPlaying: false)
      case .ended:
        guard state == .interrupted else { return }
        // The interruption took the session down; `resume()` brings it back before playing.
        // Without the system's leave to resume, the Set waits for the person's Play.
        if shouldResume {
          resumePlayback()
        } else {
          send(.interruptionEnded)
        }
      @unknown default:
        break
      }
    }
  #endif
}
