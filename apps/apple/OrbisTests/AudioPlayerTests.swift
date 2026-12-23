import AVFoundation
import Foundation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// What a press does while the audio session is still coming up, or after it has gone. Each test
/// holds the session's activation open, presses a button, then lets the session answer, and reads
/// the rate the player was asked for.
///
/// No test makes a sound: the audio address is one no host answers, so the item never loads, and
/// a requested rate of 1 is the evidence that the player was told to play.
@MainActor
final class AudioPlayerTests: XCTestCase {
  /// A session whose activation waits until the test lets it answer.
  final class SessionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Bool, Never>] = []
    private var starts = 0
    /// Set once a wait times out, so every activation answers at once and a failing test ends
    /// instead of hanging on a continuation nobody resumes.
    private var isOpen = false

    var startCount: Int { lock.withLock { starts } }

    var session: AudioPlayer.Session {
      AudioPlayer.Session(start: { await self.start() }, end: {})
    }

    private func start() async -> Bool {
      await withCheckedContinuation { continuation in
        let answersNow = lock.withLock {
          starts += 1
          if !isOpen { waiting.append(continuation) }
          return isOpen
        }
        if answersNow { continuation.resume(returning: true) }
      }
    }

    /// Waits until the player has asked for the session `count` times in all.
    func waitForStart(_ count: Int = 1) async {
      let deadline = ContinuousClock.now + .seconds(5)
      while startCount < count, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
      }
      guard startCount < count else { return }
      XCTFail("the player asked for the session \(startCount) times, not \(count)")
      lock.withLock { isOpen = true }
      release()
    }

    /// Answers every activation waiting now.
    func release(_ activated: Bool = true) {
      let pending = lock.withLock {
        let pending = waiting
        waiting.removeAll()
        return pending
      }
      for continuation in pending { continuation.resume(returning: activated) }
    }
  }

  /// An address in a block no host answers, so the item waits and never sounds.
  private var silentAddress: URL { get throws { try XCTUnwrap(URL(string: "http://10.255.255.1:9")) } }

  private func set(id: String = "1", durationSeconds: Int? = nil) -> SavedSet {
    SavedSet(
      id: id,
      url: "https://www.youtube.com/watch?v=abcdefghijk",
      title: "Night session",
      source: .youtube,
      tags: [],
      createdAt: "2026-01-01T00:00:00.000Z",
      releasedAt: nil,
      creator: nil,
      artworkUrl: nil,
      artworkLargeUrl: nil,
      durationSeconds: durationSeconds,
      metadataState: "enriched",
      downloadState: "ready",
      playlistIds: [],
      playbackPositionSeconds: 0,
      listenCount: 0,
      finishCount: 0,
      lastListenedAt: nil
    )
  }

  private func rate(_ player: AudioPlayer) -> Float {
    player.player?.rate ?? 0
  }

  /// The Mac that runs the tests has speakers, and a person beside it.
  func testAnEngineMadeUnderTestIsMuted() throws {
    let engine = AVPlayerEngine()
    engine.load(set(), baseURL: try silentAddress, token: "t", onEvent: { _ in })
    XCTAssertTrue(try XCTUnwrap(engine.player).isMuted)
  }

  /// AVPlayer hops each rate to the main actor, so the rise of a play can land after the pause
  /// that followed it. That late rise must not read as playing while the Set is quiet.
  func testALateRateRiseAfterAPauseKeepsTheSetPaused() async throws {
    let gate = SessionGate()
    let player = AudioPlayer(session: gate.session)
    player.play(set: set(), baseURL: try silentAddress, token: "token")
    await gate.waitForStart()
    gate.release()
    await player.sessionWork?.value
    player.stallChanged(status: .playing)
    XCTAssertEqual(player.state, .playing)

    player.pause()
    player.rateChanged(rate: 1)
    XCTAssertEqual(player.state, .paused, "a late rate rise undid the person's pause")
    XCTAssertEqual(rate(player), 0)
    player.stop()
  }

  /// Race 1: a pause that lands while the session is still activating must hold once the session
  /// answers.
  func testAPauseWhileTheSessionStartsIsKept() async throws {
    let gate = SessionGate()
    let player = AudioPlayer(session: gate.session)
    player.play(set: set(), baseURL: try silentAddress, token: "token")
    await gate.waitForStart()

    player.pause()
    gate.release()
    await player.sessionWork?.value

    XCTAssertEqual(rate(player), 0, "the player was told to play after the pause")
    XCTAssertEqual(player.state, .paused)
    player.stop()
  }

  /// Race 1, through the mini player's button: pressing it while the Set loads is a pause. This
  /// one goes through the model with the system's own session, which answers on a later turn.
  func testTheMiniPlayerToggleWhileLoadingPauses() async throws {
    let client = OrbisClient(
      address: try silentAddress,
      token: "token",
      session: StubProtocol.session(status: 200, body: "{}")
    )
    let model = AppModel(client: client, settings: MemoryClientSettings())
    let player = model.audioPlayer
    player.play(set: set(), baseURL: try silentAddress, token: "token")
    XCTAssertEqual(player.state, .loading)

    model.togglePlayback()
    await player.sessionWork?.value

    XCTAssertEqual(rate(player), 0, "the toggle while loading let the audio start")
    XCTAssertEqual(player.state, .paused)
    player.stop()
  }

  /// Race 3: a resume must wait for the session. Pausing during the start and resuming before the
  /// session answers leaves the player quiet until it does.
  func testAResumeWaitsForTheSession() async throws {
    let gate = SessionGate()
    let player = AudioPlayer(session: gate.session)
    player.play(set: set(), baseURL: try silentAddress, token: "token")
    await gate.waitForStart()
    player.pause()

    player.resume()
    XCTAssertEqual(rate(player), 0, "the resume played before the session was active")

    gate.release()
    await gate.waitForStart(2)
    XCTAssertEqual(rate(player), 0, "the start before the resume played ahead of it")
    gate.release()
    await player.sessionWork?.value
    XCTAssertEqual(rate(player), 1)
    player.stop()
  }

  /// Race 3, after the session failed: a resume asks for the session again rather than playing
  /// without one.
  func testAResumeAfterAFailedSessionAsksForTheSessionAgain() async throws {
    let gate = SessionGate()
    let player = AudioPlayer(session: gate.session)
    player.play(set: set(), baseURL: try silentAddress, token: "token")
    await gate.waitForStart()
    gate.release(false)
    await player.sessionWork?.value
    XCTAssertEqual(player.state, .failed("Audio could not start on this device."))

    player.resume()
    XCTAssertEqual(rate(player), 0, "the resume played without an active session")
    await gate.waitForStart(2)
    gate.release()
    await player.sessionWork?.value
    XCTAssertEqual(rate(player), 1)
    player.stop()
  }

  /// A start that fails while a later one waits behind it must not decide the outcome: the later
  /// press is what the person asked for last.
  func testAFailedStartDoesNotOverrideTheStartQueuedBehindIt() async throws {
    let gate = SessionGate()
    let player = AudioPlayer(session: gate.session)
    player.play(set: set(), baseURL: try silentAddress, token: "token")
    await gate.waitForStart()
    player.pause()
    player.resume()

    gate.release(false)
    await gate.waitForStart(2)
    gate.release()
    await player.sessionWork?.value

    XCTAssertEqual(rate(player), 1, "the earlier failure left the resumed Set quiet")
    XCTAssertEqual(player.state, .loading)
    player.stop()
  }

  #if !os(macOS)
    /// Waits up to five seconds for `condition`, and fails with `message` if it never holds.
    private func waitUntil(_ message: String, _ condition: () -> Bool) async {
      let deadline = ContinuousClock.now + .seconds(5)
      while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
      }
      XCTAssertTrue(condition(), message)
    }

    private func interrupt(_ type: AVAudioSession.InterruptionType, shouldResume: Bool = false) {
      var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
      if shouldResume {
        info[AVAudioSessionInterruptionOptionKey] =
          AVAudioSession.InterruptionOptions.shouldResume.rawValue
      }
      NotificationCenter.default.post(
        name: AVAudioSession.interruptionNotification, object: nil, userInfo: info)
    }

    /// An interruption that ends with "should resume" brings back only a Set that was playing
    /// when it began. A Set the person had paused stays paused.
    func testTheEndOfAnInterruptionLeavesAPausedSetPaused() async throws {
      let gate = SessionGate()
      let player = AudioPlayer(session: gate.session)
      player.play(set: set(), baseURL: try silentAddress, token: "token")
      await gate.waitForStart()
      gate.release()
      await player.sessionWork?.value
      player.pause()

      interrupt(.began)
      interrupt(.ended, shouldResume: true)
      // A resume would ask for the session again; give it the chance to.
      try? await Task.sleep(for: .milliseconds(100))
      gate.release()
      await player.sessionWork?.value

      XCTAssertEqual(rate(player), 0, "the end of the interruption played a paused Set")
      XCTAssertEqual(player.state, .paused)
      player.stop()
    }

    /// A Set that was playing when the interruption began comes back through the session.
    func testTheEndOfAnInterruptionResumesThroughTheSession() async throws {
      let gate = SessionGate()
      let player = AudioPlayer(session: gate.session)
      player.play(set: set(), baseURL: try silentAddress, token: "token")
      await gate.waitForStart()
      gate.release()
      await player.sessionWork?.value
      XCTAssertEqual(rate(player), 1)

      interrupt(.began)
      await waitUntil("the interruption did not stop the Set") { player.state == .interrupted }
      XCTAssertEqual(rate(player), 0)
      interrupt(.ended, shouldResume: true)
      // Asking for the session again is the sign the end was handled, so the rate is read only
      // once it has asked.
      await gate.waitForStart(2)
      XCTAssertEqual(rate(player), 0, "the end of the interruption played before the session")
      gate.release()
      await player.sessionWork?.value

      XCTAssertEqual(rate(player), 1)
      player.stop()
    }

    /// When the system interrupts, AVPlayer drops its own rate, and that change can reach the
    /// player before the interruption notification does. A stop the person did not ask for is not
    /// their pause, so the end of the interruption still brings the Set back.
    func testAnInterruptionThatArrivesAfterTheRateDropStillResumes() async throws {
      let gate = SessionGate()
      let player = AudioPlayer(session: gate.session)
      player.play(set: set(), baseURL: try silentAddress, token: "token")
      await gate.waitForStart()
      gate.release()
      await player.sessionWork?.value
      // The unloaded item cannot report playing, so the changes it would make are applied here.
      player.stallChanged(status: .playing)
      XCTAssertEqual(player.state, .playing)

      // The system stops the player first.
      player.rateChanged(rate: 0)
      player.stallChanged(status: .paused)
      interrupt(.began)
      interrupt(.ended, shouldResume: true)

      await waitUntil("the end of the interruption did not resume") { player.state == .loading }
      await gate.waitForStart(2)
      gate.release()
      await player.sessionWork?.value
      XCTAssertEqual(rate(player), 1)
      player.stop()
    }
  #endif

  // MARK: - The Set's length

  /// A player whose engine is a `FakeEngine` that reports the length a test gives it.
  private func playerWithEngine(serviceLength: Int?) throws -> (AudioPlayer, FakeEngine) {
    var made: FakeEngine?
    let player = AudioPlayer(
      session: OwnSession().session,
      engines: { set in
        let engine = FakeEngine(source: set.source)
        made = engine
        return engine
      })
    player.play(
      set: set(durationSeconds: serviceLength), baseURL: try silentAddress, token: "token",
      autoplay: false)
    return (player, try XCTUnwrap(made))
  }

  /// AVFoundation estimated 094dc0ed's Ogg Opus length at 127,984.5 s; ffprobe and the service
  /// measured 3,644 s. The bar must use the service's length.
  func testTheServiceLengthWinsOverAnOverstatedItemLength() throws {
    let (player, engine) = try playerWithEngine(serviceLength: 3644)
    defer { player.stop() }
    engine.ready(duration: 127_984.5)
    XCTAssertEqual(try XCTUnwrap(player.duration), 3644, accuracy: 1)
    engine.length = 130_000
    engine.send(.durationChanged)
    XCTAssertEqual(try XCTUnwrap(player.duration), 3644, accuracy: 1)
  }

  /// AVFoundation estimated d3ee83f6 at 7,014 s against the service's 7,173 s, which left the last
  /// 159 s out of reach of the bar.
  func testTheServiceLengthWinsOverAnUnderstatedItemLength() throws {
    let (player, engine) = try playerWithEngine(serviceLength: 7173)
    defer { player.stop() }
    engine.ready(duration: 7014)
    XCTAssertEqual(try XCTUnwrap(player.duration), 7173, accuracy: 1)
  }

  /// A Set the service has no length for takes the item's.
  func testTheItemLengthIsUsedWhenTheServiceHasNone() throws {
    let (player, engine) = try playerWithEngine(serviceLength: nil)
    defer { player.stop() }
    engine.ready(duration: 3644.2)
    XCTAssertEqual(try XCTUnwrap(player.duration), 3644.2, accuracy: 0.01)
  }

  /// On 2026-12-09 a drag on 094dc0ed sought to 44,731 s in a 3,644 s file, and the item ended.
  func testASeekPastTheEndStopsAtTheServiceLength() throws {
    let (player, engine) = try playerWithEngine(serviceLength: 3644)
    defer { player.stop() }
    engine.ready(duration: 127_984.5)
    player.seek(to: 50_000)

    XCTAssertLessThanOrEqual(engine.time, 3644)
    XCTAssertLessThanOrEqual(player.elapsed, 3644)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let report = try decoder.decode(
      PlaybackDiagnostics.Report.self, from: Data(player.playbackReport().utf8))
    let result = try XCTUnwrap(
      report.entries.compactMap { entry -> PlaybackDiagnostics.SeekEvent? in
        guard case .seekResult(let result) = entry.event else { return nil }
        return result
      }.last)
    XCTAssertLessThanOrEqual(try XCTUnwrap(result.target.value), 3644)
  }

  // MARK: - Where the time goes from a tap to the sound

  /// Holds `GET /queue` once armed, and says when the held request has reached the stub.
  final class ResumeCheckGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isArmed = false
    let reached: AsyncStream<Void>
    private let reach: AsyncStream<Void>.Continuation

    init() { (reached, reach) = AsyncStream.makeStream(of: Void.self) }

    func arm() { lock.withLock { isArmed = true } }

    /// Seconds to hold `request`: two for the armed resume check, none for anything else.
    func hold(_ request: URLRequest) -> TimeInterval {
      guard request.httpMethod == "GET", request.url?.path() == "/queue",
        lock.withLock({ isArmed })
      else { return 0 }
      reach.yield()
      return 2
    }
  }

  private nonisolated static func timingSet(id: String, state: String) -> String {
    """
    {"id":"\(id)","url":"https://www.youtube.com/watch?v=aabcdefghij","title":"Set \(id)",
    "source":"youtube","tags":[],"createdAt":"2026-01-01T00:00:00.000Z","creator":null,
    "artworkUrl":null,"durationSeconds":5400,"metadataState":"enriched",
    "downloadState":"\(state)","playlistIds":[],"playbackPositionSeconds":600,
    "listenCount":0,"finishCount":0,"lastListenedAt":null}
    """
  }

  /// Returns once `condition` holds, waking each time a value it reads changes. The test's own
  /// time limit ends a wait that never does.
  private func whenObserved(_ condition: () -> Bool) async {
    while !condition() {
      await withCheckedContinuation { continuation in
        withObservationTracking {
          _ = condition()
        } onChange: {
          continuation.resume()
        }
      }
    }
  }

  private func entries(_ player: AudioPlayer) throws -> [PlaybackDiagnostics.Entry] {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(
      PlaybackDiagnostics.Report.self, from: Data(player.playbackReport().utf8)
    ).entries
  }

  /// Moves the media clock by half a second over two ticks, as AVPlayer's twice-a-second ticks do
  /// once the sound plays.
  private func tickPlaying(_ engine: FakeEngine, from time: TimeInterval) {
    engine.time = time
    engine.send(.tick)
    engine.time = time + 0.5
    engine.send(.tick)
  }

  /// The recorded start is when the sound began, not when a tick saw it: a tick that finds 4 s
  /// already played takes them off (PAL-4331).
  func testTheSoundStartIsWhenItBeganNotWhenATickSawIt() async throws {
    var made: FakeEngine?
    let player = AudioPlayer(
      session: OwnSession().session,
      engines: { set in
        let engine = FakeEngine(source: set.source)
        made = engine
        return engine
      })
    defer { player.stop() }
    let requestedAt = ProcessInfo.processInfo.systemUptime - 10
    player.play(
      set: set(durationSeconds: 5400), baseURL: try silentAddress, token: "token", startAt: 600,
      requestedAt: requestedAt)
    let engine = try XCTUnwrap(made)
    engine.ready(duration: 5400)
    await whenObserved { player.state == .playing }
    engine.send(.tick)
    engine.time = 604
    // The tick reads the clock between these two, so they bound the start on any machine.
    let earliest = (ProcessInfo.processInfo.systemUptime - requestedAt - 4) * 1_000
    engine.send(.tick)
    let latest = (ProcessInfo.processInfo.systemUptime - requestedAt - 4) * 1_000
    let starts = try entries(player).compactMap { entry -> Double? in
      guard case .soundStarted(let sound) = entry.event else { return nil }
      return sound.msSinceCommand.value
    }
    XCTAssertEqual(starts.count, 1)
    let start = try XCTUnwrap(starts.first)
    XCTAssertGreaterThanOrEqual(start, earliest - 1)
    XCTAssertLessThanOrEqual(start, latest + 1)
  }

  /// PAL-3530: a resume whose `GET /queue` is held 2 s records the guard that held the sound,
  /// then the sound's start, so SigNoz can say where the 2 s went. The first play records its
  /// wait for the queue request and its start the same way. Then a drag and a Download tap, and
  /// the whole run is kept as the upload the relay's fixture test reads.
  func testAResumeHeldByItsQueueCheckRecordsTheHoldThenTheSound() async throws {
    let gate = ResumeCheckGate()
    let queue = "{\"queue\":{\"activeSetId\":\"a\",\"entries\":[\(Self.timingSet(id: "a", state: "ready"))]}}"
    var made: [FakeEngine] = []
    // The check answers after 2 s, inside this wait, so the hold lasts until the answer.
    let player = AudioPlayer(
      session: OwnSession().session,
      engines: { set in
        let engine = FakeEngine(source: set.source)
        made.append(engine)
        return engine
      },
      resumeCheckWait: .seconds(30))
    let model = AppModel(
      client: OrbisClient(
        address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
        session: StubProtocol.session(
          responder: { request in
            switch (request.httpMethod, request.url?.path()) {
            case ("PUT", "/queue/active"), ("GET", "/queue"): (200, queue)
            case ("PUT", "/sets/a/position"): (200, Self.timingSet(id: "a", state: "ready"))
            case ("POST", "/sets/b/audio/download"): (202, Self.timingSet(id: "b", state: "queued"))
            case ("POST", "/diagnostics/playback"): (404, "{}")
            default: (200, "{}")
            }
          },
          holding: { gate.hold($0) })
      ), settings: MemoryClientSettings(), player: player)
    defer { model.signOut() }

    // The first play waits for `PUT /queue/active`, then sounds.
    await model.playSet("a")
    let engine = try XCTUnwrap(made.last)
    engine.time = 600
    engine.ready(duration: 5400)
    await whenObserved { player.state == .playing }
    tickPlaying(engine, from: 600)

    // The resume asks the service where to play from, and the service takes 2 s to answer.
    player.pause()
    gate.arm()
    let resumedAt = try entries(player).last?.sequence ?? 0
    player.resume()
    for await _ in gate.reached { break }
    await player.sessionWork?.value
    let held = try entries(player).filter { $0.sequence > resumedAt }.map(\.event)
    XCTAssertTrue(
      held.contains(.playHeld(.init(reason: .isCheckingResume))),
      "with the session up, the resume check must be what holds the sound: \(held)")
    XCTAssertFalse(held.contains { if case .soundStarted = $0 { true } else { false } })
    await whenObserved { player.state == .playing }
    XCTAssertTrue(engine.playing)
    tickPlaying(engine, from: 600.5)

    let all = try entries(player)
    let resume = all.filter { $0.sequence > resumedAt }.map(\.event)
    let holdIndex = try XCTUnwrap(resume.firstIndex(of: .playHeld(.init(reason: .isCheckingResume))))
    let checkIndex = try XCTUnwrap(
      resume.firstIndex { if case .api(let api) = $0 { api.route == .queue } else { false } })
    let soundIndex = try XCTUnwrap(
      resume.firstIndex { if case .soundStarted = $0 { true } else { false } })
    XCTAssertLessThan(holdIndex, checkIndex)
    XCTAssertLessThan(checkIndex, soundIndex)
    guard case .api(let check) = resume[checkIndex], case .soundStarted(let sound) = resume[soundIndex]
    else { return XCTFail("unexpected entries") }
    XCTAssertEqual(check.outcome, .ok)
    XCTAssertEqual(check.status, 200)
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(check.ms.value), 1_900)
    // The tick that saw the sound found half a second played, which the fake clock moved at once.
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(sound.msSinceCommand.value), 1_400)

    // The first play: its hold on the queue request, its timing, and its start.
    let first = all.filter { $0.sequence <= resumedAt }.map(\.event)
    XCTAssertTrue(first.contains(.playHeld(.init(reason: .activationPending))), "\(first)")
    XCTAssertTrue(first.contains { if case .api(let api) = $0 { api.route == .activeQueue } else { false } })
    XCTAssertEqual(first.filter { if case .soundStarted = $0 { true } else { false } }.count, 1)
    XCTAssertEqual(
      resume.filter { if case .soundStarted = $0 { true } else { false } }.count, 1,
      "one start for each play command")

    // A drag on the bar and a Download tap, so the kept upload holds every timing entry.
    player.scrubBegan()
    for _ in 0..<4 { player.scrubMoved() }
    player.scrubEnded()
    player.seek(to: 900)
    model.library = .loaded([
      try JSONDecoder().decode(SavedSet.self, from: Data(Self.timingSet(id: "b", state: "none").utf8))
    ])
    model.markDownloadRequested("b")
    model.downloadControlShowed(.queued, for: "b")
    await model.downloadAudio("b")

    // The relay takes at most 32 entries a batch, the sender's own limit, so the kept upload is
    // the run's last 32, which must still hold every timing entry.
    let kept = Array(try entries(player).suffix(32))
    let kinds = Set(
      kept.compactMap { entry -> String? in
        switch entry.event {
        case .playHeld: "playHeld"
        case .soundStarted: "soundStarted"
        case .download: "download"
        case .scrub: "scrub"
        case .api: "api"
        default: nil
        }
      })
    XCTAssertEqual(kinds, ["playHeld", "soundStarted", "download", "scrub", "api"])
    let batch = try await PlaybackDiagnosticsEncoder().encode(
      pending: .init(entries: kept, lost: []), runID: UUID(), metadata: .current)
    XCTAssertEqual(batch.lastEntry, kept.last?.sequence, "the upload must carry the whole run")
    let attachment = XCTAttachment(data: batch.body, uniformTypeIdentifier: "public.json")
    attachment.name = "playback-timing-native-upload.json"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  /// PAL-3525: a resume waits 0.3 s for its queue check, then plays from its own place with the
  /// check still out, and the late answer, which names a newer place, does not move the player.
  /// The wait ends at once here and the check goes on when the test says so, so the order of
  /// events proves it and a busy machine cannot fail it (PAL-4432). How soon a real resume sounds
  /// is measured on the devices, as `soundStarted` (`playback.sound_started.ms` in SigNoz).
  func testAResumeWhoseQueueCheckIsSlowPlaysFromItsOwnPlace() async throws {
    let atPause = "{\"queue\":{\"activeSetId\":\"a\",\"entries\":[\(Self.timingSet(id: "a", state: "ready"))]}}"
    let elsewhere = atPause.replacingOccurrences(
      of: "\"playbackPositionSeconds\":600", with: "\"playbackPositionSeconds\":1200")
    XCTAssertNotEqual(atPause, elsewhere)
    let log = QueueTests.RequestLog()
    var made: [FakeEngine] = []
    var waits: [Duration] = []
    var device = AudioPlayer.Device.system
    device.sleep = { waits.append($0) }
    let player = AudioPlayer(
      session: OwnSession().session,
      engines: { set in
        let engine = FakeEngine(source: set.source)
        made.append(engine)
        return engine
      }, device: device)
    let model = AppModel(
      client: OrbisClient(
        address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
        session: StubProtocol.session(
          responder: { request in
            log.record(request)
            return switch (request.httpMethod, request.url?.path()) {
            case ("PUT", "/queue/active"): (200, atPause)
            // Another device saved 1200 s since the pause.
            case ("GET", "/queue"): (200, elsewhere)
            case ("PUT", "/sets/a/position"): (200, Self.timingSet(id: "a", state: "ready"))
            default: (404, "{}")
            }
          })
      ), settings: MemoryClientSettings(), player: player)
    defer { model.signOut() }
    let (ended, end) = AsyncStream.makeStream(of: Void.self)
    player.onResumeCheckEnded = { end.yield() }
    let (released, release) = AsyncStream.makeStream(of: Void.self)
    let check = try XCTUnwrap(player.onResumeCheck)
    player.onResumeCheck = { id, isCurrent in
      for await _ in released { break }
      return await check(id, isCurrent)
    }

    await model.playSet("a")
    let engine = try XCTUnwrap(made.last)
    engine.time = 600
    engine.ready(duration: 5400)
    await whenObserved { player.state == .playing }
    player.pause()
    engine.time = 610
    player.resume()
    let played = expectation(description: "the resume plays with its queue check still out")
    Task {
      await whenObserved { player.state == .playing }
      played.fulfill()
    }
    // Nothing on the way to the sound waits for a clock, so only a resume that waits for its
    // check reaches this limit.
    await fulfillment(of: [played], timeout: 10)
    XCTAssertEqual(waits, [.milliseconds(300)], "the resume must wait 0.3 s for its queue check")
    XCTAssertEqual(engine.time, 610, "the resume did not play from its own place")

    let reads = log.all.filter { $0 == "GET /queue" }.count
    release.yield()
    for await _ in ended { break }
    XCTAssertEqual(log.all.filter { $0 == "GET /queue" }.count, reads + 1)
    XCTAssertEqual(engine.time, 610, "the late answer moved the player")
    XCTAssertEqual(player.state, .playing)
    XCTAssertTrue(engine.playing)
    XCTAssertEqual(made.count, 1)
  }
}
