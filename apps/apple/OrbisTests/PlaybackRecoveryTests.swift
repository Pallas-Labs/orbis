import AVFoundation
import Foundation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// `AudioPlayer` with a stub engine whose clock can stand still while it says it plays, as an
/// iPhone's did for 44 s and 11 s (PAL-4331). Each test calls `look()` itself, once for each second
/// that passes, and moves the time only where the time matters.
///
/// Ways this could go wrong:
/// - "Playing" stays on the screen over silence.
/// - The watch takes a seek, a pause or an interruption for a stall, and shows loading or loads the
///   Set again under the person.
/// - Sound that comes back stays on loading.
/// - The next report from the engine says playing again while the clock still stands.
/// - A long Set recovers from its first bad stretch of network and gives up on the second.
/// - A stream that breaks after it started waits for the person, though the network is back.
/// - A dead stretch of the road longer than one reload ends the music until a tap.
/// - A Set that cannot play at all goes on trying, and the person waits for nothing.
/// - The player spends its one reload while there is no network to load from.
/// - Sound starts by itself long after the person gave up, above all in an app that iOS suspended and
///   the person opens hours later.
/// - A media reset stops the music in the car until the person presses Play, or the system's second
///   notice of the same reset uses up the one reload. An iPhone logged the item's failure, then a
///   notice 0.52 s later and another 13 ms after that.
/// - A reset brings back a Set the person had paused.
/// - iOS suspends a locked phone's app in the silence, so nothing brings the sound back.
/// - The app holds on to background time after the silence ends, and iOS ends the app for it.
/// - A dead item answers 0 for its time, so the Set starts over, or the service is told 0.
/// - The audio cache breaks, and the clock of the direct audio's new item, 0, counts as the Set's
///   place (PAL-4620).
/// - A seek while the Set waits goes to the dead item, whose failure ends the wait.
/// - The held audio runs out in the middle of a Set, and the Set counts as finished (PAL-4515).
/// - A Set that ended waits in Loading, because AVPlayer's clock says it is not at its end.
/// - A Set whose audio is far shorter than its stated length waits for ever at its end.
@MainActor
final class PlaybackRecoveryTests: XCTestCase {
  /// SplitMix64, so a seed names one sequence on every machine.
  private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var mixed = state
      mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
      mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
      return mixed ^ (mixed >> 31)
    }
  }

  private var engines: [FakeEngine] = []
  private var online = true
  private var now = ContinuousClock.now
  private var awake = false
  private let lost = PlaybackDiagnostics.NormalizedError(
    domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)

  private func playing(duration: Int = 5400, source: String = "youtube") async throws
    -> AudioPlayer
  {
    engines = []
    let player = AudioPlayer(
      session: OwnSession().session,
      engines: { [unowned self] set in
        let engine = FakeEngine(source: set.source)
        self.engines.append(engine)
        return engine
      },
      device: .init(
        isOnline: { [unowned self] in online }, now: { [unowned self] in now },
        stayAwake: { [unowned self] in awake = $0 }))
    try await play(player, duration: duration, source: source)
    XCTAssertEqual(player.state, .playing)
    return player
  }

  private func play(
    _ player: AudioPlayer, duration: Int = 5400, source: String = "youtube"
  ) async throws {
    let set = Fixtures.savedSet(title: "Night session", tags: [], downloadState: "ready")
      .replacingOccurrences(of: "\"durationSeconds\":5400", with: "\"durationSeconds\":\(duration)")
      .replacingOccurrences(
        of: "\"source\":\"youtube\"", with: "\"source\":\"\(source)\"")
    player.play(
      set: try JSONDecoder().decode(SavedSet.self, from: Data(set.utf8)),
      baseURL: try XCTUnwrap(URL(string: "http://10.255.255.1:9")), token: "token")
    try XCTUnwrap(engines.last).ready(duration: TimeInterval(duration))
    await player.sessionWork?.value
  }

  func testAStillClockShowsLoadingAndSoundThatReturnsShowsPlaying() async throws {
    let player = try await playing()
    defer { player.stop() }
    let engine = try XCTUnwrap(engines.last)
    engine.time = 30
    engine.send(.tick)
    for _ in 0..<4 { player.look() }
    XCTAssertEqual(player.state, .loading, "the player says it plays over silence")
    // The engine still says it plays, and more audio arrives; the clock has not moved.
    engine.send(.timeControlChanged)
    engine.send(.bufferChanged)
    XCTAssertEqual(player.state, .loading)

    engine.time = 30.5
    engine.send(.tick)
    XCTAssertEqual(player.state, .playing)
  }

  func testAClockThatStaysStillLoadsTheSetAgainAtItsPlaceThenFails() async throws {
    let player = try await playing()
    defer { player.stop() }
    let first = try XCTUnwrap(engines.last)
    first.time = 30
    first.send(.tick)
    for _ in 0..<(4 + PlaybackWatch.windowLooks) { player.look() }
    XCTAssertEqual(engines.count, 2, "a stall that lasts loads the Set again")
    let second = try XCTUnwrap(engines.last)
    second.ready(duration: 5400)
    await player.sessionWork?.value
    XCTAssertEqual(second.time, 30)
    for _ in 0..<(4 + PlaybackWatch.windowLooks) { player.look() }
    XCTAssertEqual(player.state, .failed("The audio stopped loading."))
    XCTAssertEqual(engines.count, 2)
  }

  /// The engine ends its item where it stands, and says the item is loaded to its end, as AVPlayer
  /// does of an Ogg file from its middle.
  private func end(_ engine: FakeEngine) async {
    engine.buffer.ranges = [(start: 0, duration: engine.length)]
    engine.playing = false
    engine.send(.ended)
    await Task.yield()
  }

  /// Without a signal the held audio ends again and again at one place.
  func testAudioThatRunsOutBeforeTheEndKeepsTheSetAndItsPlace() async throws {
    for place in [2700.0, 5200] {
      let player = try await playing()
      defer { player.stop() }
      var finishes = 0
      player.onFinished = { _ in finishes += 1 }
      let engine = try XCTUnwrap(engines.last)
      engine.time = place
      engine.send(.tick)
      for _ in 0..<3 { await end(engine) }
      XCTAssertEqual(player.state, .loading)
      XCTAssertEqual(finishes, 0)
      XCTAssertEqual(player.elapsed, place)

      engine.send(.bufferChanged)
      engine.time = place + 1
      engine.send(.tick)
      XCTAssertEqual(player.state, .playing)
      XCTAssertEqual(engines.count, 1)
    }
  }

  /// AVPlayer can say nothing more after such an end, though the signal is back.
  func testAudioThatRanOutIsAskedForAgain() async throws {
    let player = try await playing()
    defer { player.stop() }
    let first = try XCTUnwrap(engines.last)
    sound(player, first, seconds: 5)
    await end(first)
    await end(first)
    online = false
    for _ in 0..<100 { player.look() }
    XCTAssertEqual(engines.count, 1, "there is no network to load from")
    online = true
    for _ in 0..<PlaybackWatch.windowLooks { player.look() }
    XCTAssertEqual(engines.count, 2)
    let second = try XCTUnwrap(engines.last)
    second.ready(duration: 5400)
    await player.sessionWork?.value
    XCTAssertEqual(second.time, 5)
    XCTAssertEqual(player.state, .playing)
  }

  /// Such a Set ends like a dead stretch of road does: with words, and the person's Play.
  func testASetFarShorterThanItsStatedLengthStopsWithWords() async throws {
    let player = try await playing()
    defer { player.stop() }
    var finishes = 0
    player.onFinished = { _ in finishes += 1 }
    let first = try XCTUnwrap(engines.last)
    first.time = 4200
    sound(player, first, seconds: 5)
    await end(first)
    await end(first)
    var silent = 0
    while player.state == .loading, silent < 1_000 {
      silent += 1
      now += .seconds(1)
      let made = engines.count
      player.look()
      if engines.count > made, let engine = engines.last {
        engine.ready(duration: 5400)
        await player.sessionWork?.value
        await end(engine)
        await end(engine)
      }
    }
    XCTAssertEqual(player.state, .failed("The audio stopped loading."))
    XCTAssertEqual(silent, 300, accuracy: 2)
    XCTAssertEqual(player.elapsed, 4205)
    XCTAssertEqual(finishes, 0)
  }

  /// Every reload plays the last 40 seconds, and the clock steps back where they end.
  func testASetThatRepeatsItsLastSecondsStopsWithWords() async throws {
    let player = try await playing()
    defer { player.stop() }
    var finishes = 0
    player.onFinished = { _ in finishes += 1 }
    var engine = try XCTUnwrap(engines.last)
    engine.time = 4160
    var seconds = 0
    while player.state != .failed("The audio stopped loading."), seconds < 3_000 {
      listen(player, seconds: 40)
      seconds += 40
      engine.time = 4160
      engine.send(.tick)
      await end(engine)
      await end(engine)
      let made = engines.count
      while player.state == .loading, engines.count == made {
        now += .seconds(1)
        seconds += 1
        player.look()
      }
      guard engines.count > made else { break }
      engine = try XCTUnwrap(engines.last)
      engine.ready(duration: 5400)
      await player.sessionWork?.value
    }
    XCTAssertEqual(player.state, .failed("The audio stopped loading."))
    XCTAssertLessThan(seconds, 420)
    XCTAssertEqual(finishes, 0)
  }

  func testAFinishedSetAndTheNextOneAreLeftAlone() async throws {
    for early in [false, true] {
      let player = try await playing()
      defer { player.stop() }
      var finishes = 0
      player.onFinished = { _ in finishes += 1 }
      let first = try XCTUnwrap(engines.last)
      first.time = early ? 5300 : 5399
      first.send(.tick)
      await end(first)
      if early { await end(first) }
      XCTAssertEqual(finishes, 1)
      for _ in 0..<400 {
        now += .seconds(1)
        player.look()
      }
      XCTAssertEqual(engines.count, 1, "a finished Set must not load again")

      try await play(player)
      XCTAssertEqual(player.state, .playing)
      for _ in 0..<400 {
        listen(player, seconds: 1)
        XCTAssertEqual(player.state, .playing)
      }
      XCTAssertEqual(engines.count, 2)
      XCTAssertEqual(finishes, 1)
    }
  }

  func testAPauseOrAnotherSetEndsTheWaitForMoreAudio() async throws {
    for pauses in [true, false] {
      let player = try await playing()
      defer { player.stop() }
      let first = try XCTUnwrap(engines.last)
      sound(player, first, seconds: 5)
      await end(first)
      await end(first)
      for _ in 0..<5 { player.look() }
      XCTAssertEqual(player.state, .loading)
      if pauses { player.pause() } else { try await play(player) }
      let made = engines.count
      for _ in 0..<400 {
        first.send(.bufferChanged)
        if pauses {
          now += .seconds(1)
          player.look()
        } else {
          listen(player, seconds: 1)
        }
        XCTAssertEqual(player.state, pauses ? .paused : .playing)
      }
      XCTAssertEqual(engines.count, made)
      XCTAssertFalse(first.playing)
    }
  }

  /// Sound at places heard before is new when the person went back to them, so an earlier stall there
  /// uses up none of a later one's five minutes.
  func testAStallAfterGoingBackStillHasItsFiveMinutes() async throws {
    for way in ["a seek", "the same Set again", "the system's controls"] {
      let source = way == "the system's controls" ? "apple-music" : "youtube"
      let player = try await playing(source: source)
      defer { player.stop() }
      listen(player, seconds: 3600)
      switch way {
      case "a seek": player.seek(to: 600)
      case "the same Set again": try await play(player, source: source)
      default: engines.last?.time = 600
      }
      for _ in 0..<2 {
        listen(player, seconds: 360)
        XCTAssertEqual(player.state, .playing, way)
        engines.last?.waiting = true
        engines.last?.send(.timeControlChanged)
        engines.last?.send(.stalled)
        for _ in 0..<30 {
          now += .seconds(1)
          player.look()
          XCTAssertEqual(player.state, .loading, way)
        }
        let engine = try XCTUnwrap(engines.last)
        if engine.status == .unknown { engine.ready(duration: 5400) }
        await player.sessionWork?.value
        engine.waiting = false
        engine.send(.timeControlChanged)
      }
      listen(player, seconds: 60)
      XCTAssertEqual(player.state, .playing, way)
    }
  }

  /// AVPlayer's clock can step back by 45 seconds where its audio ends, in a Set of any length.
  func testASetThatEndsWithItsClockBackFinishesOnce() async throws {
    for duration in [600, 5400] {
      let player = try await playing(duration: duration)
      defer { player.stop() }
      var finishes = 0
      player.onFinished = { _ in finishes += 1 }
      let engine = try XCTUnwrap(engines.last)
      engine.time = TimeInterval(duration - 45)
      engine.send(.tick)
      for _ in 0..<3 { await end(engine) }
      XCTAssertEqual(finishes, 1)
    }
  }

  /// Sound for `seconds` of real time.
  private func listen(_ player: AudioPlayer, seconds: Int) {
    for _ in 0..<seconds {
      now += .seconds(1)
      if let engine = engines.last { sound(player, engine, seconds: 1) }
    }
  }

  /// Sound for `seconds`, from where the engine stands.
  private func sound(_ player: AudioPlayer, _ engine: FakeEngine, seconds: Int) {
    for _ in 0..<seconds {
      engine.time += 1
      engine.send(.tick)
      player.look()
    }
  }

  func testEachLongStallOfALongSetGetsItsReload() async throws {
    let player = try await playing()
    defer { player.stop() }
    for stall in 1...3 {
      let engine = try XCTUnwrap(engines.last)
      sound(player, engine, seconds: PlaybackWatch.steadyLooks + 2)
      XCTAssertEqual(player.state, .playing)
      let place = engine.time
      for _ in 0..<(4 + PlaybackWatch.windowLooks) { player.look() }
      XCTAssertEqual(engines.count, stall + 1, "stall \(stall) was not reloaded")
      let next = try XCTUnwrap(engines.last)
      next.ready(duration: 5400)
      await player.sessionWork?.value
      XCTAssertEqual(next.time, place)
      XCTAssertEqual(player.state, .playing)
    }
  }

  /// PAL-4462: the player looks between the engine's notice of a stall and its word that it waits.
  func testAStallSeenWhileTheSetStillShowsPlayingGetsItsReload() async throws {
    let player = try await playing()
    defer { player.stop() }
    let engine = try XCTUnwrap(engines.last)
    sound(player, engine, seconds: 5)
    engine.time += 0.6
    engine.send(.stalled)
    player.look()
    XCTAssertEqual(player.state, .playing)
    engine.waiting = true
    engine.send(.timeControlChanged)
    XCTAssertEqual(player.state, .loading)

    let made = engines.count
    for _ in 1..<PlaybackWatch.windowLooks { player.look() }
    XCTAssertEqual(engines.count, made + 1, "the audio must be asked for again")
  }

  /// A network with bars and no data: the path says it is up, and nothing arrives. Every item that
  /// the player loads fails, or hangs, until the data comes back.
  func testASetThatHasSoundedKeepsTryingThroughADeadStretch() async throws {
    for hangs in [false, true] {
      let player = try await playing()
      defer { player.stop() }
      sound(player, try XCTUnwrap(engines.last), seconds: 5)
      if hangs { engines.last?.send(.stalled) }
      engines.last?.waiting = hangs
      engines.last?.send(hangs ? .timeControlChanged : .failed(lost))
      var gaps: [Int] = []
      var gap = 0
      for second in 1...245 {
        let made = engines.count
        now += .seconds(1)
        player.look()
        gap += 1
        XCTAssertEqual(player.state, .loading)
        guard engines.count > made else { continue }
        gaps.append(gap)
        gap = 0
        if !hangs, second < 240 {
          engines.last?.status = .failed
          engines.last?.failure = lost
          engines.last?.send(.statusChanged)
        }
      }
      XCTAssertEqual(gaps, hangs ? [20, 40, 60, 60, 60] : [2, 4, 8, 16, 32, 60, 60, 60])

      // The data comes back.
      let last = try XCTUnwrap(engines.last)
      last.ready(duration: 5400)
      await player.sessionWork?.value
      XCTAssertEqual(last.time, 5)
      XCTAssertEqual(player.state, .playing)
    }
  }

  /// PAL-4463: the audio cache tells of a network that gives nothing, which AVPlayer cannot see.
  func testAStarvedSetLoadsAgainOnlyOnceItIsSilent() async throws {
    let player = try await playing()
    defer { player.stop() }
    let engine = try XCTUnwrap(engines.last)
    sound(player, engine, seconds: 5)
    engine.send(.starved(lost))
    XCTAssertEqual(player.state, .playing, "the sound it holds must play on")

    engine.waiting = true
    engine.send(.timeControlChanged)
    engine.send(.starved(lost))
    engine.send(.starved(lost))
    XCTAssertEqual(player.state, .loading)
    for _ in 0..<PlaybackWatch.reloadLooks { player.look() }
    XCTAssertEqual(engines.count, 2)

    player.pause()
    engines.last?.send(.starved(lost))
    XCTAssertEqual(player.state, .paused, "a paused Set wants no sound")
  }

  func testADeadStretchOfFiveMinutesEndsTheSet() async throws {
    let player = try await playing()
    defer { player.stop() }
    sound(player, try XCTUnwrap(engines.last), seconds: 5)
    engines.last?.send(.failed(lost))
    var silent = 0
    while player.state == .loading, silent < 1_000 {
      silent += 1
      now += .seconds(1)
      let made = engines.count
      player.look()
      if engines.count > made { engines.last?.send(.failed(lost)) }
    }
    XCTAssertEqual(player.state, .failed("The audio stopped loading."))
    XCTAssertEqual(silent, 300, accuracy: 2)
  }

  /// A person who just pressed Play learns soon that nothing comes.
  func testASetThatNeverSoundedTriesOnceMore() async throws {
    let player = try await playing()
    defer { player.stop() }
    engines.last?.send(.failed(lost))
    XCTAssertEqual(engines.count, 2)
    engines.last?.send(.failed(lost))
    XCTAssertEqual(player.state, .failed("The audio stopped loading."))
    XCTAssertEqual(engines.count, 2)
  }

  func testAnHTTPFailureAfterSoundEndsTheSetAtOnce() async throws {
    for failure in [
      PlaybackDiagnostics.NormalizedError(
        domain: NSURLErrorDomain, code: URLError.Code.fileDoesNotExist.rawValue),
      PlaybackDiagnostics.NormalizedError(
        domain: NSURLErrorDomain, code: URLError.Code.noPermissionsToReadFile.rawValue),
      PlaybackDiagnostics.NormalizedError(
        domain: NSURLErrorDomain, code: URLError.Code.userAuthenticationRequired.rawValue),
      PlaybackDiagnostics.NormalizedError(
        domain: NSURLErrorDomain, code: URLError.Code.badURL.rawValue),
      PlaybackDiagnostics.NormalizedError(
        domain: NSURLErrorDomain, code: URLError.Code.unsupportedURL.rawValue),
      PlaybackDiagnostics.NormalizedError(
        domain: AVFoundationErrorDomain, code: -11850),
    ] {
      let player = try await playing()
      defer { player.stop() }
      sound(player, try XCTUnwrap(engines.last), seconds: 5)
      let engine = try XCTUnwrap(engines.last)
      engine.status = .failed
      engine.failure = failure
      engine.send(.statusChanged)
      XCTAssertEqual(player.state, .failed("This audio would not play."))
      XCTAssertEqual(engines.count, 1, "a refusal or bad URL is not a dead stretch of the road")
    }
  }

  func testAnHTTPServerErrorAfterSoundKeepsTrying() async throws {
    for code in [
      URLError.Code.resourceUnavailable.rawValue,
      URLError.Code.badServerResponse.rawValue,
    ] {
      let player = try await playing()
      defer { player.stop() }
      sound(player, try XCTUnwrap(engines.last), seconds: 5)
      let engine = try XCTUnwrap(engines.last)
      engine.status = .failed
      engine.failure = PlaybackDiagnostics.NormalizedError(
        domain: NSURLErrorDomain, code: code)
      engine.send(.statusChanged)
      XCTAssertEqual(player.state, .loading)
      for _ in 0..<PlaybackWatch.reloadLooks { player.look() }
      XCTAssertEqual(engines.count, 2)
      let second = try XCTUnwrap(engines.last)
      second.ready(duration: 5400)
      await player.sessionWork?.value
      XCTAssertEqual(second.time, 5)
      XCTAssertEqual(player.state, .playing)
    }
  }

  func testABrokenFileFailsAtOnceThoughTheSetHasSounded() async throws {
    let player = try await playing()
    defer { player.stop() }
    sound(player, try XCTUnwrap(engines.last), seconds: 5)
    engines.last?.send(.failed(.init(domain: AVFoundationErrorDomain, code: -11829)))
    XCTAssertEqual(player.state, .failed("The audio stopped loading."))
    XCTAssertEqual(engines.count, 1)
  }

  func testABrokenStreamComesBackWithTheNetwork() async throws {
    let player = try await playing()
    defer { player.stop() }
    let first = try XCTUnwrap(engines.last)
    sound(player, first, seconds: 5)
    online = false
    first.status = .failed
    first.failure = lost
    first.send(.statusChanged)
    for _ in 0..<120 { player.look() }
    XCTAssertEqual(player.state, .loading)
    XCTAssertEqual(engines.count, 1, "the player loaded with no network")

    online = true
    player.look()
    player.look()
    XCTAssertEqual(engines.count, 2)
    let second = try XCTUnwrap(engines.last)
    second.ready(duration: 5400)
    await player.sessionWork?.value
    XCTAssertEqual(second.time, 5)
    XCTAssertEqual(player.state, .playing)
  }

  func testAPauseEndsTheWaitForTheNetworkAndSoDoesTime() async throws {
    let player = try await playing()
    defer { player.stop() }
    online = false
    engines.last?.send(.failed(lost))
    player.pause()
    online = true
    for _ in 0..<30 { player.look() }
    XCTAssertEqual(player.state, .paused)
    XCTAssertEqual(engines.count, 1, "the Set came back after the person paused it")

    let other = try await playing()
    defer { other.stop() }
    online = false
    engines.last?.send(.failed(lost))
    for _ in 0..<290 {
      now += .seconds(1)
      other.look()
    }
    XCTAssertEqual(other.state, .loading)
    now += PlaybackWatch.longestSilence
    other.look()
    XCTAssertEqual(other.state, .failed("The audio stopped loading."))
    online = true
    for _ in 0..<30 { other.look() }
    XCTAssertEqual(engines.count, 1, "the Set came back long after")
  }

  func testTheAppStaysAwakeOnlyWhileWantedSoundIsSilent() async throws {
    let player = try await playing()
    XCTAssertFalse(awake)
    let engine = try XCTUnwrap(engines.last)
    sound(player, engine, seconds: 5)
    online = false
    engine.send(.failed(lost))
    XCTAssertTrue(awake, "the phone may suspend the app in the silence")
    online = true
    for _ in 0..<PlaybackWatch.reloadLooks { player.look() }
    XCTAssertEqual(engines.count, 2)
    XCTAssertTrue(awake, "the reload needs the time as well")
    try XCTUnwrap(engines.last).ready(duration: 5400)
    await player.sessionWork?.value
    XCTAssertFalse(awake)

    let ends: [(AudioPlayer) -> Void] = [
      { $0.pause() }, { $0.stop() },
      { [self] in
        now += PlaybackWatch.longestSilence
        $0.look()
      },
    ]
    for end in ends {
      let player = try await playing()
      engines.last?.send(.stalled)
      engines.last?.waiting = true
      engines.last?.send(.timeControlChanged)
      XCTAssertTrue(awake)
      end(player)
      XCTAssertFalse(awake)
      player.stop()
    }
  }

  /// However the item dies, its clock may start over. The Set's place, and so what the service is
  /// told, stays that of the last tick.
  func testADeadItemThatForgetsItsTimeKeepsTheSetAtItsPlace() async throws {
    for status in [PlaybackEngineStatus.ready, .failed] {
      online = true
      let player = try await playing()
      defer { player.stop() }
      let first = try XCTUnwrap(engines.last)
      sound(player, first, seconds: 600)
      online = false
      first.time = 0
      first.status = status
      first.failure = lost
      if status == .failed {
        XCTAssertEqual(player.settledPosition, 600, "a report before the player hears of it")
        first.send(.statusChanged)
      } else {
        first.send(.failed(lost))
      }
      first.send(.tick)
      for _ in 0..<10 {
        player.look()
        XCTAssertEqual(player.settledPosition, 600)
        XCTAssertEqual(player.elapsed, 600)
      }
      online = true
      for _ in 0..<PlaybackWatch.reloadLooks { player.look() }
      XCTAssertEqual(engines.count, 2)
      try XCTUnwrap(engines.last).ready(duration: 5400)
      await player.sessionWork?.value
      XCTAssertEqual(engines.last?.time, 600)
    }
  }

  /// The direct audio takes the place of a broken cache: a new item, not ready, its clock at 0.
  private func replaceItem(_ engine: FakeEngine) {
    engine.time = 0
    engine.status = .unknown
    engine.send(.itemReplaced)
    engine.send(.tick)
  }

  func testAReplacedItemKeepsTheSetsPlaceAndWhatThePersonDoesMeanwhile() async throws {
    let acts: [(name: String, act: (AudioPlayer) -> Void, place: TimeInterval, sounds: Bool)] = [
      ("nothing", { _ in }, 600, true),
      ("a pause", { $0.pause() }, 600, false),
      (
        "a pause and a resume",
        {
          $0.pause()
          $0.resume()
        }, 600, true
      ),
      ("a seek", { $0.seek(to: 900) }, 900, true),
    ]
    for (name, act, place, sounds) in acts {
      let player = try await playing()
      defer { player.stop() }
      let engine = try XCTUnwrap(engines.last)
      sound(player, engine, seconds: 600)
      replaceItem(engine)
      act(player)
      await player.sessionWork?.value
      XCTAssertFalse(engine.playing, "\(name): the new item sounds before it is at the place")
      XCTAssertEqual(player.elapsed, place, name)
      XCTAssertNil(player.settledPosition, "\(name): the new item's clock would be saved")

      engine.ready(duration: 5400)
      XCTAssertEqual(engine.time, place, name)
      XCTAssertEqual(player.settledPosition, place, name)
      XCTAssertEqual(engine.playing, sounds, name)
      XCTAssertEqual(player.state, sounds ? .playing : .paused, name)
      XCTAssertEqual(engines.count, 1, name)
    }
  }

  func testAnItemReplacedDuringASeekStartsWhereTheSeekWent() async throws {
    let player = try await playing()
    defer { player.stop() }
    let engine = try XCTUnwrap(engines.last)
    sound(player, engine, seconds: 5)
    engine.holdsSeeks = true
    player.seek(to: 900)
    replaceItem(engine)
    // The old item's seek ends with it, unfinished, which is no failure of the Set.
    engine.landSeek(finished: false)
    XCTAssertEqual(player.state, .loading)
    engine.holdsSeeks = false
    engine.ready(duration: 5400)
    XCTAssertEqual(engine.time, 900)
    XCTAssertEqual(player.elapsed, 900)
    XCTAssertEqual(player.state, .playing)
  }

  func testAReplacedItemThatFailsTooLoadsTheSetAgainAtItsPlace() async throws {
    let player = try await playing()
    defer { player.stop() }
    let engine = try XCTUnwrap(engines.last)
    sound(player, engine, seconds: 600)
    replaceItem(engine)
    engine.status = .failed
    engine.failure = lost
    engine.send(.statusChanged)
    for _ in 0..<PlaybackWatch.reloadLooks { player.look() }
    XCTAssertEqual(engines.count, 2)
    try XCTUnwrap(engines.last).ready(duration: 5400)
    await player.sessionWork?.value
    XCTAssertEqual(engines.last?.time, 600)
    XCTAssertEqual(player.state, .playing)
  }

  func testASeekWhileTheSetWaitsIsWhereItComesBack() async throws {
    let player = try await playing()
    defer { player.stop() }
    let first = try XCTUnwrap(engines.last)
    sound(player, first, seconds: 5)
    online = false
    first.send(.failed(lost))
    player.seek(to: 900)
    XCTAssertEqual(first.time, 5, "the seek went to the dead item")
    XCTAssertEqual(player.state, .loading)
    online = true
    for _ in 0..<PlaybackWatch.reloadLooks { player.look() }
    XCTAssertEqual(engines.count, 2)
    try XCTUnwrap(engines.last).ready(duration: 5400)
    await player.sessionWork?.value
    XCTAssertEqual(engines.last?.time, 900)
    XCTAssertEqual(player.state, .playing)
  }

  /// The network goes, iOS suspends the app, and the person opens it ten hours later with the
  /// network back. Whatever speaks first then, the watch or the engine, the Set stays quiet.
  func testASuspendedAppDoesNotStartTheSetHoursLater() async throws {
    let ways: [(name: String, silence: (FakeEngine) -> Void)] = [
      (
        "a stall",
        {
          $0.waiting = true
          $0.send(.timeControlChanged)
          $0.send(.stalled)
        }
      ),
      (
        "a wait for data",
        {
          $0.waiting = true
          $0.send(.timeControlChanged)
        }
      ),
      ("a broken stream", { [self] in $0.send(.failed(lost)) }),
    ]
    for way in ways {
      for engineSpeaksFirst in [false, true] {
        online = true
        let player = try await playing()
        defer { player.stop() }
        let engine = try XCTUnwrap(engines.last)
        sound(player, engine, seconds: 5)
        online = false
        way.silence(engine)
        for _ in 0..<10 {
          now += .seconds(1)
          player.look()
        }
        XCTAssertEqual(player.state, .loading, way.name)

        now += .seconds(10 * 3600)
        online = true
        if engineSpeaksFirst {
          engine.waiting = false
          engine.time += 1
          engine.send(.timeControlChanged)
          XCTAssertEqual(
            player.state, .failed("The audio stopped loading."), "\(way.name) came back by itself")
          engine.send(.tick)
        }
        for _ in 0..<40 {
          now += .seconds(1)
          player.look()
        }
        XCTAssertEqual(player.state, .failed("The audio stopped loading."), way.name)
        XCTAssertEqual(engines.count, 1, "\(way.name) loaded the Set hours later")
        XCTAssertFalse(engine.playing, "\(way.name) left the engine playing")
      }
    }
  }

  #if !os(macOS)
    /// One reset, as an iPhone logged it.
    private func resetMediaServices(_ engine: FakeEngine) {
      engine.status = .failed
      engine.failure = .init(domain: AVFoundationErrorDomain, code: -11819)
      engine.send(.statusChanged)
      for _ in 0..<2 {
        NotificationCenter.default.post(
          name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
      }
    }

    func testAMediaResetBringsWantedSoundBackOnce() async throws {
      let player = try await playing()
      defer { player.stop() }
      let first = try XCTUnwrap(engines.last)
      sound(player, first, seconds: 5)
      resetMediaServices(first)
      XCTAssertEqual(player.state, .loading)
      for _ in 0..<PlaybackWatch.reloadLooks { player.look() }
      XCTAssertEqual(engines.count, 2, "one reset must load the Set again once")
      let second = try XCTUnwrap(engines.last)
      second.ready(duration: 5400)
      await player.sessionWork?.value
      XCTAssertEqual(second.time, 5)
      XCTAssertEqual(player.state, .playing)

      // A reset straight after the reload must not start a loop.
      resetMediaServices(second)
      XCTAssertEqual(player.state, .failed("Audio was reset on this device. Press Play to resume."))
      XCTAssertEqual(engines.count, 2)
    }

    func testEachResetOfALongDriveBringsTheSoundBack() async throws {
      let player = try await playing()
      defer { player.stop() }
      for reset in 1...4 {
        let engine = try XCTUnwrap(engines.last)
        sound(player, engine, seconds: PlaybackWatch.steadyLooks + 2)
        resetMediaServices(engine)
        for _ in 0..<PlaybackWatch.reloadLooks { player.look() }
        XCTAssertEqual(engines.count, reset + 1)
        engines.last?.ready(duration: 5400)
        await player.sessionWork?.value
        XCTAssertEqual(player.state, .playing)
      }
    }

    func testAMediaResetLeavesAPausedSetQuiet() async throws {
      let player = try await playing()
      defer { player.stop() }
      let engine = try XCTUnwrap(engines.last)
      player.pause()
      resetMediaServices(engine)
      for _ in 0..<30 { player.look() }
      XCTAssertEqual(engines.count, 1)
      XCTAssertFalse(player.state.wantsSound)
    }
  #endif

  func testPlayingOverAStillClockNeverLastsInAnyOrderOfEvents() async throws {
    var stops = 0
    var returns = 0
    for seed in UInt64(1)...200 {
      var random = SeededGenerator(state: seed)
      let player = try await playing()
      var trace: [String] = []
      // Looks in a row that began with the player playing and found the clock where it was.
      var still = 0
      for _ in 0..<80 {
        let engine = try XCTUnwrap(engines.last)
        let step = Int.random(in: 0..<20, using: &random)
        switch step {
        case 0..<11:
          let moves = step < 5 && engine.playing && !engine.waiting && !engine.isSeekHeld
          trace.append(moves ? "sound" : "silence")
          let before = player.state
          let made = engines.count
          if moves {
            engine.time += 1
            engine.send(.tick)
            still = 0
            if before.wantsSound, engine.status == .ready {
              XCTAssertEqual(player.state, .playing, "sound reads as loading; seed \(seed): \(trace)")
              if before == .loading { returns += 1 }
            }
          }
          for _ in 0..<(moves ? 1 : Int.random(in: 1...5, using: &random)) {
            let shown = player.state
            player.look()
            if shown == .playing, !engine.isSeekHeld {
              still += 1
              if still > PlaybackWatch.stillLooks {
                XCTAssertEqual(player.state, .loading, "playing over silence; seed \(seed): \(trace)")
                stops += 1
                still = 0
              } else {
                XCTAssertEqual(player.state, .playing, "stopped too soon; seed \(seed): \(trace)")
              }
            } else if shown != .loading {
              XCTAssertEqual(player.state, shown, "a look changed a quiet Set; seed \(seed): \(trace)")
              XCTAssertEqual(engines.count, made, "a look loaded a quiet Set; seed \(seed): \(trace)")
            }
            if shown != .playing { still = 0 }
          }
        case 11, 12:
          trace.append("seek")
          engine.holdsSeeks = Bool.random(using: &random)
          player.seek(to: Double(Int.random(in: 0..<5000, using: &random)))
          still = 0
        case 13:
          trace.append("land")
          if engine.isSeekHeld { still = 0 }
          engine.landSeek()
        case 14:
          trace.append("pause")
          player.pause()
          still = 0
        case 15, 16:
          trace.append("play")
          if !player.state.wantsSound { still = 0 }
          player.resume()
          await player.sessionWork?.value
        case 17:
          trace.append("stall")
          engine.send(.stalled)
        case 18:
          trace.append(engine.waiting ? "filled" : "waits")
          engine.waiting.toggle()
          engine.send(.timeControlChanged)
          still = 0
        default:
          if engine.status == .unknown {
            trace.append("ready")
            engine.ready(duration: 5400)
            still = 0
          } else {
            #if !os(macOS)
              trace.append("interruption")
              interrupt(.began)
              if Bool.random(using: &random) { interrupt(.ended) }
              still = 0
            #endif
          }
          await player.sessionWork?.value
        }
      }
      player.stop()
    }
    // Properties that hold because nothing stops would prove nothing.
    XCTAssertGreaterThan(stops, 50)
    XCTAssertGreaterThan(returns, 50)
  }

  #if !os(macOS)
    /// A phone call, which the Mac does not have.
    private func interrupt(_ type: AVAudioSession.InterruptionType) {
      NotificationCenter.default.post(
        name: AVAudioSession.interruptionNotification, object: nil,
        userInfo: [
          AVAudioSessionInterruptionTypeKey: type.rawValue,
          AVAudioSessionInterruptionOptionKey:
            AVAudioSession.InterruptionOptions.shouldResume.rawValue,
        ])
    }
  #endif
}
