import Foundation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// The Listening Queue is what makes playback shared state: playing makes a Set active on the
/// service, and the queue that comes back is what the app shows. The requests each action makes
/// and the state that follows them are tested in OrbisKit with `swift test`, with no simulator.
/// These tests cover what only the app does with an answer: start and stop the player, ask for
/// Apple Music access, and read the Library again.
@MainActor
final class QueueTests: XCTestCase {
  /// Every request a model made, in order. `StubProtocol` keeps only the last one, and the order
  /// matters to a test that finishes a Set and watches what starts next.
  final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ request: URLRequest) {
      lock.withLock {
        entries.append("\(request.httpMethod ?? "") \(request.url?.path() ?? "")")
      }
    }

    var all: [String] { lock.withLock { entries } }
  }

  private nonisolated static func set(
    id: String,
    position: Int = 0,
    downloadState: String = "ready"
  ) -> String {
    """
    {"id":"\(id)","url":"https://www.youtube.com/watch?v=\(id)abcdefg","title":"Set \(id)",
    "source":"youtube","tags":[],"createdAt":"2026-01-01T00:00:00.000Z","creator":null,
    "artworkUrl":null,"durationSeconds":5400,"metadataState":"enriched",
    "downloadState":"\(downloadState)","playlistIds":[],"playbackPositionSeconds":\(position),
    "listenCount":0,"finishCount":0,"lastListenedAt":null}
    """
  }

  private nonisolated static func queueBody(active: String?, entries: [String]) -> String {
    let activeJson = active.map { "\"\($0)\"" } ?? "null"
    return "{\"queue\":{\"activeSetId\":\(activeJson),\"entries\":[\(entries.joined(separator: ","))]}}"
  }

  private nonisolated static func appleMusicSet(id: String) -> String {
    """
    {"id":"\(id)","url":"https://music.apple.com/album/1440818839","title":"Set \(id)",
    "source":"apple-music","tags":[],"createdAt":"2026-01-01T00:00:00.000Z","creator":null,
    "artworkUrl":null,"durationSeconds":5400,"metadataState":"enriched",
    "downloadState":"none","playlistIds":[],"playbackPositionSeconds":0,
    "listenCount":0,"finishCount":0,"lastListenedAt":null}
    """
  }

  /// How many times the model asked for Apple Music access, and the answer it gives.
  final class AccessRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var asked = 0
    var count: Int { lock.withLock { asked } }

    func authorization(answer: AppleMusicAccess) -> AppleMusicAuthorization {
      AppleMusicAuthorization(
        current: { .unknown },
        request: {
          self.lock.withLock { self.asked += 1 }
          return answer
        })
    }
  }

  /// The JSON a request carried, as fields, because `JSONEncoder` decides the order of keys and a
  /// test that compares raw text is testing the encoder rather than the request. Without the turn of
  /// a play, which OrbisKit's own `QueueTests` read.
  private func body(_ data: Data?) -> [String: String] {
    guard let data,
      var fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return [:] }
    fields["play"] = nil
    return fields as? [String: String] ?? [:]
  }

  private func model(
    log: RequestLog? = nil,
    responder: @Sendable @escaping (URLRequest) -> (Int, String)
  ) throws -> AppModel {
    let client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")),
      token: "token",
      session: StubProtocol.session(responder: { request in
        log?.record(request)
        return responder(request)
      })
    )
    return AppModel(client: client, settings: MemoryClientSettings())
  }

  private func queue(_ model: AppModel) -> ListeningQueue? {
    guard case .loaded(let loaded) = model.queue else { return nil }
    return loaded
  }

  func testPlayingASetMakesItTheActiveEntry() async throws {
    let model = try model { request in
      switch (request.httpMethod, request.url?.path()) {
      case ("PUT", "/queue/active"):
        return (200, Self.queueBody(active: "a", entries: [Self.set(id: "a")]))
      default:
        return (200, "{}")
      }
    }

    await model.playSet("a")

    XCTAssertEqual(StubProtocol.lastRequest?.httpMethod, "PUT")
    XCTAssertEqual(StubProtocol.lastRequest?.url?.path(), "/queue/active")
    XCTAssertEqual(body(StubProtocol.lastBody), ["setId": "a"])
    XCTAssertEqual(queue(model)?.activeSetId, "a")
    XCTAssertEqual(queue(model)?.entries.map(\.id), ["a"])
  }

  // MARK: - The play does not wait on the service's answer to load (PAL-3525)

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

  /// A model whose player makes `FakeEngine`s, whose Library holds Set a saved at 600 s, and whose
  /// service holds `PUT /queue/active` for `seconds`, then answers `activation`.
  private func preloadingModel(
    device: AudioPlayer.Device = .system, holding seconds: TimeInterval = 2,
    activation: @Sendable @escaping () -> (Int, String)
  ) throws -> (AppModel, () -> [FakeEngine]) {
    var made: [FakeEngine] = []
    let player = AudioPlayer(
      session: OwnSession().session,
      engines: { set in
        let engine = FakeEngine(source: set.source)
        made.append(engine)
        return engine
      }, device: device)
    let client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")),
      token: "token",
      session: StubProtocol.session(
        responder: { request in
          switch (request.httpMethod, request.url?.path()) {
          case ("PUT", "/queue/active"): return activation()
          case ("PUT", "/sets/a/position"): return (200, Self.set(id: "a", position: 900))
          default: return (200, "{}")
          }
        },
        holding: { $0.url?.path() == "/queue/active" ? seconds : 0 }))
    let model = AppModel(client: client, settings: MemoryClientSettings(), player: player)
    model.library = .loaded([
      try JSONDecoder().decode(SavedSet.self, from: Data(Self.set(id: "a", position: 600).utf8))
    ])
    return (model, { made })
  }

  /// The service saved 900 s since the Library was read, and the answer's place wins.
  private nonisolated static let answerAt900 =
    (200, queueBody(active: "a", entries: [set(id: "a", position: 900)]))

  /// Plays Set a and returns once its item is in the player, with `PUT /queue/active` still out.
  private func startPlay(_ model: AppModel) async throws -> Task<Void, Never> {
    let play = Task { await model.playSet("a") }
    await whenObserved { model.audioPlayer.currentSetId == "a" }
    XCTAssertNil(queue(model), "the item was installed after the service answered")
    return play
  }

  /// The item becomes ready while the service is out: it waits at the Library's place, quiet,
  /// even through a press of Play, then moves to the answer's place and sounds.
  func testAFirstPlayLoadsItsItemWhileTheServiceAnswers() async throws {
    let (model, made) = try preloadingModel { Self.answerAt900 }
    defer { model.signOut() }
    let player = model.audioPlayer
    let play = try await startPlay(model)
    let engine = try XCTUnwrap(made().last)
    engine.ready(duration: 5400)
    XCTAssertEqual(engine.time, 600)
    player.resume()
    XCTAssertFalse(engine.playing, "the Set sounded before the service accepted the play")
    XCTAssertEqual(player.state, .paused)

    await play.value
    XCTAssertEqual(queue(model)?.activeSetId, "a")
    await whenObserved { player.state == .playing }
    XCTAssertEqual(made().count, 1, "the answer loaded a second item")
    XCTAssertEqual(engine.time, 900)
    XCTAssertTrue(engine.playing)
  }

  /// The service answers before the item is ready: the answer's place waits as the item's held
  /// seek, and the sound starts there once it is ready.
  func testAFirstPlayWhoseItemIsReadyAfterTheAnswerStartsAtTheAnswersPlace() async throws {
    let (model, made) = try preloadingModel { Self.answerAt900 }
    defer { model.signOut() }
    let player = model.audioPlayer
    let play = try await startPlay(model)
    await play.value
    let engine = try XCTUnwrap(made().last)
    XCTAssertEqual(made().count, 1, "the answer loaded a second item")
    XCTAssertFalse(engine.playing)
    engine.ready(duration: 5400)
    await whenObserved { player.state == .playing }
    XCTAssertEqual(engine.time, 900)
    XCTAssertTrue(engine.playing)
  }

  /// A play the service refuses leaves nothing in the player to resume.
  func testARefusedFirstPlayEmptiesThePlayer() async throws {
    let (model, made) = try preloadingModel {
      (400, #"{"message":"Only sets with audio can be added to the queue."}"#)
    }
    defer { model.signOut() }
    let play = try await startPlay(model)
    let engine = try XCTUnwrap(made().last)
    engine.ready(duration: 5400)
    await play.value
    XCTAssertNil(model.audioPlayer.currentSetId)
    XCTAssertEqual(model.audioPlayer.state, .idle)
    XCTAssertFalse(engine.playing)
    XCTAssertTrue(engine.invalidated)
    XCTAssertNotNil(model.setFailure)
  }

  /// A play the service never answered keeps the tapped Set, failed, and reports no place for it.
  /// Play asks again and starts at the service's place.
  func testAFirstPlayWithNoAnswerKeepsTheSetAndPlayAsksAgain() async throws {
    let answers = Answers([(503, #"{"message":"Try again."}"#), Self.answerAt900])
    let (model, made) = try preloadingModel { answers.next() }
    defer { model.signOut() }
    let player = model.audioPlayer
    let play = try await startPlay(model)
    try XCTUnwrap(made().last).ready(duration: 5400)
    await play.value

    _ = try XCTUnwrap(player.currentSetId, "the failed play emptied the player")
    XCTAssertEqual(player.state, .failed(PlaybackFailure.unanswered.message))
    XCTAssertNil(player.settledPosition, "a place the service never confirmed would be reported")

    model.togglePlayback()
    await whenObserved { player.state == .paused }
    let engine = try XCTUnwrap(made().last)
    engine.ready(duration: 5400)
    await whenObserved { player.state == .playing }
    XCTAssertEqual(engine.time, 900)
    XCTAssertTrue(engine.playing)
  }

  /// The mini player holds the Set that did not play and says why, so no card says it again
  /// (PAL-4392). It does not tell of a Playlist that failed after it, nor of anything on the page
  /// where it stands aside.
  func testTheMiniPlayerTellsOfTheFailedPlayOfItsOwnSet() async throws {
    let (model, made) = try preloadingModel { (503, #"{"message":"Try again."}"#) }
    defer { model.signOut() }
    let play = try await startPlay(model)
    try XCTUnwrap(made().last).ready(duration: 5400)
    XCTAssertFalse(model.miniPlayerTellsFailure, "nothing has failed yet")
    await play.value
    XCTAssertNotNil(model.setFailure)
    XCTAssertTrue(model.miniPlayerTellsFailure)

    #if os(macOS)
      model.openedSetId = "a"
      XCTAssertFalse(model.miniPlayerTellsFailure, "the mini player is not on this page")
      model.openedSetId = nil
    #endif

    model.setFailure = OrbisError.unreachable.failure()
    XCTAssertFalse(model.miniPlayerTellsFailure, "a change that failed is not the play")
  }

  /// The retry of a play that named a place starts there, not at the service's place.
  func testTheRetryOfAnUnansweredPlayKeepsTheChosenPlace() async throws {
    let answers = Answers([(503, #"{"message":"Try again."}"#), Self.answerAt900])
    let (model, made) = try preloadingModel { answers.next() }
    defer { model.signOut() }
    await model.playSet("a", startAt: 1200)
    _ = try XCTUnwrap(model.audioPlayer.currentSetId, "the failed play emptied the player")

    model.togglePlayback()
    await whenObserved { model.audioPlayer.state == .paused }
    let engine = try XCTUnwrap(made().last)
    engine.ready(duration: 5400)
    await whenObserved { model.audioPlayer.state == .playing }
    XCTAssertEqual(engine.time, 1200)
  }

  /// The network breaks a playing Set at 950 s. `asks` counts how often the player then asks the
  /// model to load it.
  private func brokenOffline(_ device: AudioPlayer.Device) async throws -> (
    model: AppModel, made: () -> [FakeEngine], asks: () -> Int
  ) {
    let (model, made) = try preloadingModel(device: device, holding: 0) { Self.answerAt900 }
    let player = model.audioPlayer
    var asks = 0
    let reload = player.onReloadNeeded
    player.onReloadNeeded = {
      asks += 1
      reload?($0, $1)
    }
    await model.playSet("a")
    let engine = try XCTUnwrap(made().last)
    engine.ready(duration: 5400)
    await whenObserved { player.state == .playing }
    engine.time = 950
    engine.send(.tick)
    engine.send(
      .failed(
        PlaybackDiagnostics.NormalizedError(
          domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)))
    XCTAssertEqual(player.state, .loading)
    return (model, made, { asks })
  }

  /// PAL-4587: a pause while the Set waits for the network ends that wait, so the next Play has an
  /// item that can play no more and must load the Set again. It asked for itself for ever.
  func testPlayAfterAPauseInADeadStretchLoadsTheSetAgainAtItsPlace() async throws {
    var online = false
    var device = AudioPlayer.Device.system
    device.isOnline = { online }
    let (model, made, asks) = try await brokenOffline(device)
    defer { model.signOut() }
    let player = model.audioPlayer
    player.pause()
    online = true
    model.togglePlayback()
    let deadline = ContinuousClock.now + .seconds(5)
    while made().count < 2, ContinuousClock.now < deadline { await Task.yield() }
    XCTAssertEqual(made().count, 2, "Play did not load the Set again")
    XCTAssertEqual(asks(), 1, "Play went round in a circle")
    try XCTUnwrap(made().last).ready(duration: 5400)
    let sounded = ContinuousClock.now + .seconds(5)
    while player.state != .playing, ContinuousClock.now < sounded { await Task.yield() }
    XCTAssertEqual(player.state, .playing)
    XCTAssertEqual(made().last?.time, 950)
    XCTAssertEqual(made().count, 2)
  }

  /// Play for a Set that still waits for the network, as a tap on it in the car, leaves it waiting:
  /// a load now would fail and end the wait.
  func testPlayWhileTheSetWaitsForTheNetworkKeepsItWaiting() async throws {
    var online = false
    var device = AudioPlayer.Device.system
    device.isOnline = { online }
    let (model, made, asks) = try await brokenOffline(device)
    defer { model.signOut() }
    let player = model.audioPlayer
    await model.playSet("a")
    XCTAssertEqual(asks(), 0, "Play went round in a circle")
    XCTAssertEqual(made().count, 1, "the Set loaded with no network")
    XCTAssertEqual(player.state, .loading)

    online = true
    for _ in 0..<PlaybackWatch.reloadLooks { player.look() }
    XCTAssertEqual(made().count, 2)
    try XCTUnwrap(made().last).ready(duration: 5400)
    await whenObserved { player.state == .playing }
    XCTAssertEqual(made().last?.time, 950)
  }

  /// While the service is out the mini player shows a wait, and a press takes the sound back: the
  /// Set comes in paused. A second press asks for it again.
  func testThePlayControlShowsAndCancelsAPlayThatWaits() async throws {
    let (model, made) = try preloadingModel { Self.answerAt900 }
    defer { model.signOut() }
    let player = model.audioPlayer
    let play = try await startPlay(model)
    try XCTUnwrap(made().last).ready(duration: 5400)
    XCTAssertEqual(player.shownState, .loading)
    XCTAssertTrue(model.isPlaybackLoading(for: "a"))
    XCTAssertTrue(model.currentSetWantsSound, "a row offers Play for a play that waits")
    model.togglePlayback()
    XCTAssertEqual(player.shownState, .paused)
    XCTAssertFalse(model.isPlaybackLoading(for: "a"))
    XCTAssertFalse(model.currentSetWantsSound)
    model.togglePlayback()
    XCTAssertEqual(player.shownState, .loading)
    model.togglePlayback()

    await play.value
    XCTAssertEqual(player.currentSetId, "a")
    XCTAssertEqual(player.state, .paused)
    XCTAssertEqual(player.shownState, .paused)
    XCTAssertEqual(made().last?.playing, false, "the press did not cancel the play")
  }

  /// An iPhone's Set page has no seek bar, so the mini player stays on it (PAL-4387). The Mac's page
  /// has one, so there the mini player stands aside.
  func testTheMiniPlayerOnThePageOfTheSetInThePlayer() async throws {
    let model = try model { _ in
      (200, Self.queueBody(active: "a", entries: [Self.set(id: "a")]))
    }
    XCTAssertFalse(model.showsMiniPlayer, "nothing is in the player")

    await model.playSet("a")
    XCTAssertTrue(model.showsMiniPlayer)
    model.openedSetId = "b"
    XCTAssertTrue(model.showsMiniPlayer)

    model.openedSetId = "a"
    #if os(macOS)
      XCTAssertFalse(model.showsMiniPlayer)
    #else
      XCTAssertTrue(model.showsMiniPlayer)
    #endif

    // Another Set's page lies over it, until Back.
    model.openSet("b", above: 0, in: model.destination)
    XCTAssertTrue(model.showsMiniPlayer)
    model.closeSets(above: 0, in: model.destination)
    #if os(macOS)
      XCTAssertFalse(model.showsMiniPlayer)
    #else
      XCTAssertTrue(model.showsMiniPlayer)
    #endif
  }

  /// The card of a failed play offers the play again, and goes when a play starts.
  func testAFailedPlayOffersTheRetryAndTheNextPlayClearsTheCard() async throws {
    let log = RequestLog()
    let answers = Answers([(503, #"{"message":"Try again."}"#), nextQueue])
    let model = try model(log: log) { _ in answers.next() }
    await model.playPlaylist("closing", shuffled: true)
    XCTAssertNotNil(model.setFailure)
    let retry = try XCTUnwrap(model.retryFailedPlay, "the card offers no retry")

    await retry()

    XCTAssertNil(model.setFailure, "the card stayed over a play that started")
    XCTAssertNil(model.retryFailedPlay)
    XCTAssertEqual(model.audioPlayer.currentSetId, "b")
    XCTAssertEqual(
      log.all.filter { $0.hasPrefix("PUT /queue") }, ["PUT /queue/playlist", "PUT /queue/playlist"])
  }

  /// The Sets a filtered list plays get the same way back.
  func testAFailedPlayOfAFilteredListOffersTheRetry() async throws {
    let log = RequestLog()
    let answers = Answers([(503, #"{"message":"Try again."}"#), nextQueue])
    let model = try model(log: log) { _ in answers.next() }
    let set = try JSONDecoder().decode(SavedSet.self, from: Data(Self.set(id: "b").utf8))
    await model.playSets([set])
    let retry = try XCTUnwrap(model.retryFailedPlay, "the card offers no retry")

    await retry()

    XCTAssertNil(model.setFailure)
    XCTAssertEqual(model.audioPlayer.currentSetId, "b")
    XCTAssertEqual(
      log.all.filter { $0.hasPrefix("PUT /queue") }, ["PUT /queue/sets", "PUT /queue/sets"])
  }

  /// The same request would be refused again, so the card offers only to close it.
  func testARefusedPlayOffersNoRetry() async throws {
    let model = try model { _ in (400, #"{"message":"No."}"#) }
    await model.playSet("d")
    XCTAssertNotNil(model.setFailure)
    XCTAssertNil(model.retryFailedPlay)
  }

  func testPlayNextIsSentAsAnInsertAfterTheActiveSet() async throws {
    let model = try model { request in
      if request.url?.path() == "/queue/entries" {
        return (
          201,
          Self.queueBody(
            active: "a", entries: [Self.set(id: "a"), Self.set(id: "b")])
        )
      }
      return (200, "{}")
    }

    await model.playNext("b")

    XCTAssertEqual(StubProtocol.lastRequest?.url?.path(), "/queue/entries")
    XCTAssertEqual(body(StubProtocol.lastBody), ["placement": "next", "setId": "b"])
    XCTAssertEqual(queue(model)?.entries.map(\.id), ["a", "b"])
    XCTAssertEqual(model.queueNotice, "Plays next")
  }

  /// A shuffle whose first Set is from Apple Music asks for access before that Set starts, as
  /// playing the Set by itself does. Refused, the queue is the Playlist's and nothing plays.
  func testShufflingIntoAnAppleMusicSetAsksForAccessFirst() async throws {
    let model = try model { request in
      if request.url?.path() == "/queue/playlist" {
        return (
          200,
          Self.queueBody(active: "am", entries: [Self.appleMusicSet(id: "am"), Self.set(id: "b")])
        )
      }
      return (200, "{}")
    }
    let requests = AccessRequests()
    model.appleMusicAuthorization = requests.authorization(answer: .refused)

    await model.playPlaylist("closing", shuffled: true)

    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(model.appleMusicAccess, .refused)
    XCTAssertEqual(queue(model)?.entries.map(\.id), ["am", "b"])
    XCTAssertNil(model.audioPlayer.currentSetId)
  }

  /// A Set with Retained Audio at the front needs no Apple Music access, so nothing asks.
  func testShufflingIntoASetWithRetainedAudioAsksNothing() async throws {
    let model = try model { request in
      if request.url?.path() == "/queue/playlist" {
        return (200, Self.queueBody(active: "a", entries: [Self.set(id: "a"), Self.appleMusicSet(id: "am")]))
      }
      return (200, "{}")
    }
    let requests = AccessRequests()
    model.appleMusicAuthorization = requests.authorization(answer: .refused)

    await model.playPlaylist("closing", shuffled: true)

    XCTAssertEqual(requests.count, 0)
    XCTAssertEqual(model.audioPlayer.currentSetId, "a")
  }

  func testAPlaylistWithNothingPlayableStopsPlayback() async throws {
    let model = try model { request in
      if request.url?.path() == "/queue/playlist" {
        return (200, Self.queueBody(active: nil, entries: []))
      }
      return (200, "{}")
    }

    await model.playPlaylist("empty")

    XCTAssertEqual(queue(model)?.activeSetId, nil)
    XCTAssertNil(model.audioPlayer.currentSetId)
  }

  func testARefusedQueueActionSaysWhatTheServiceSaid() async throws {
    let model = try model { _ in
      (400, #"{"message":"Only sets with audio can be added to the queue."}"#)
    }

    await model.playNext("d")

    XCTAssertEqual(
      model.setFailure?.message.contains("Only sets with audio can be added to the queue."),
      true)
  }

  func testFinishingASetStartsTheNextEntry() async throws {
    let log = RequestLog()
    let model = try model(log: log) { request in
      switch (request.httpMethod, request.url?.path()) {
      case ("POST", "/queue/completion"):
        return (200, Self.queueBody(active: "b", entries: [Self.set(id: "b")]))
      case ("GET", "/sets"):
        return (200, "{\"sets\":[\(Self.set(id: "b"))]}")
      default:
        return (200, "{}")
      }
    }

    await model.finishedPlaying("a")

    XCTAssertTrue(log.all.contains("POST /queue/completion"))
    XCTAssertTrue(log.all.contains("GET /sets"))
    XCTAssertEqual(queue(model)?.activeSetId, "b")
  }

  /// Answers `/queue/completion` from `answers` in order, and the Library after it, so a test can
  /// say what each try of a completion meets.
  private func finishingModel(log: RequestLog, answers: [(Int, String)]) throws -> AppModel {
    let remaining = Answers(answers)
    let model = try model(log: log) { request in
      switch (request.httpMethod, request.url?.path()) {
      case ("POST", "/queue/completion"):
        return remaining.next()
      case ("GET", "/sets"):
        return (200, "{\"sets\":[\(Self.set(id: "b"))]}")
      default:
        return (200, "{}")
      }
    }
    // The waits of the service's retry schedule, shortened: the order is what is tested.
    model.queueStore.completionWaits = [.milliseconds(1), .milliseconds(2), .milliseconds(4)]
    return model
  }

  /// Answers handed out one at a time, the last one standing once the rest are used.
  final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [(Int, String)]

    init(_ answers: [(Int, String)]) { queue = answers }

    func next() -> (Int, String) {
      lock.withLock { queue.count > 1 ? queue.removeFirst() : queue[0] }
    }
  }

  private var nextQueue: (Int, String) {
    (200, Self.queueBody(active: "b", entries: [Self.set(id: "b")]))
  }

  func testACompletionRefusedWith503IsSentAgainAndTheQueueAdvances() async throws {
    let log = RequestLog()
    let model = try finishingModel(
      log: log, answers: [(503, #"{"message":"Try again."}"#), nextQueue])

    await model.finishedPlaying("a")

    XCTAssertEqual(log.all.filter { $0 == "POST /queue/completion" }.count, 2)
    XCTAssertEqual(queue(model)?.activeSetId, "b")
    XCTAssertEqual(model.audioPlayer.currentSetId, "b")
    XCTAssertNil(model.setFailure)
  }

  /// The Set did end, so a pause between two tries still saves the completion. It only keeps the
  /// next Set quiet.
  func testAPauseBetweenTheTriesOfACompletionKeepsTheNextSetQuiet() async throws {
    let log = RequestLog()
    let model = try finishingModel(
      log: log, answers: [(503, #"{"message":"Try again."}"#), nextQueue])
    model.queueStore.completionWaits = [.milliseconds(300)]
    let sent = expectation(description: "the first try was sent")
    sent.assertForOverFulfill = false
    let answer = try XCTUnwrap(StubProtocol.responder)
    StubProtocol.responder = { request in
      if request.url?.path() == "/queue/completion" { sent.fulfill() }
      return answer(request)
    }
    let finishing = Task { await model.finishedPlaying("a") }
    await fulfillment(of: [sent])

    model.audioPlayer.pause()
    await finishing.value

    XCTAssertEqual(log.all.filter { $0 == "POST /queue/completion" }.count, 2)
    XCTAssertEqual(model.audioPlayer.currentSetId, "b")
    XCTAssertFalse(model.playbackWantsSound(for: "b"))
  }

  func testACompletionThatFailsFourTimesSaysSoAfterTheFourthRequest() async throws {
    let log = RequestLog()
    let failure = (503, #"{"message":"Try again."}"#)
    let model = try finishingModel(
      log: log, answers: [failure, failure, failure, failure, nextQueue])

    await model.finishedPlaying("a")

    XCTAssertEqual(log.all.filter { $0 == "POST /queue/completion" }.count, 4)
    XCTAssertEqual(model.setFailure?.message.contains("Try again."), true)
    XCTAssertNil(model.audioPlayer.currentSetId)
  }

  func testACompletionRefusedWith404IsSentOnce() async throws {
    let log = RequestLog()
    let model = try finishingModel(
      log: log, answers: [(404, #"{"message":"No such set."}"#), nextQueue])

    await model.finishedPlaying("a")

    XCTAssertEqual(log.all.filter { $0 == "POST /queue/completion" }.count, 1)
    XCTAssertEqual(model.setFailure?.message.contains("No such set."), true)
  }

  func testAnEmptyQueueAfterAFinishLeavesNothingPlaying() async throws {
    let model = try model { request in
      if request.url?.path() == "/queue/completion" {
        return (200, Self.queueBody(active: nil, entries: []))
      }
      if request.url?.path() == "/sets" {
        return (200, #"{"sets":[]}"#)
      }
      return (200, "{}")
    }

    await model.finishedPlaying("a")

    XCTAssertNil(queue(model)?.activeSetId)
    XCTAssertNil(model.audioPlayer.currentSetId)
  }

  func testTheQueueIsReadAgainWhenASetIsRemoved() async throws {
    let log = RequestLog()
    let model = try model(log: log) { request in
      switch (request.httpMethod, request.url?.path()) {
      case ("DELETE", "/sets/a"):
        return (200, Self.set(id: "a"))
      case ("GET", "/queue"):
        return (200, Self.queueBody(active: nil, entries: [Self.set(id: "b")]))
      default:
        return (200, "{}")
      }
    }

    await model.remove("a")

    XCTAssertEqual(log.all, ["DELETE /sets/a", "GET /queue"])
    XCTAssertEqual(queue(model)?.entries.map(\.id), ["b"])
  }

  func testSigningOutClearsTheQueue() async throws {
    let model = try model { _ in (200, Self.queueBody(active: "a", entries: [Self.set(id: "a")])) }
    await model.loadQueue()
    XCTAssertEqual(queue(model)?.activeSetId, "a")

    model.signOut()

    XCTAssertNil(queue(model))
    if case .idle = model.queue {
    } else {
      XCTFail("the queue belonged to the service that was forgotten")
    }
    XCTAssertNil(model.queueNotice)
  }
}
