import AppIntents
import Observation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

#if canImport(MediaIntents)
  import MediaIntents
#endif

/// Each intent's `perform()`, called as the system calls it, on a model in memory and an engine that
/// makes no sound. Ways this could go wrong: an intent that says "done" over silence, that waits for
/// ever, that starts a sound after it gave up, that stops the music it cannot replace, or that
/// crashes or says nothing in an app started with no window.
@MainActor
final class AppIntentTests: XCTestCase {
  /// The service as the stub plays it. The queue holds what was asked of it last.
  private final class Service: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [String] = []
    private var bodies: [String: String] = [:]
    private var state: State

    struct State {
      var sets: [String] = []
      var playlists = #"[{"id":"p1","name":"Long drives","setCount":2}]"#
      var members: [String] = []
      var active: String?
      var status = 200
    }

    init(_ state: State) { self.state = state }

    func change(_ work: (inout State) -> Void) { lock.withLock { work(&state) } }
    var log: [String] { lock.withLock { requests } }
    /// The last JSON a path was sent.
    func body(_ path: String) -> String? { lock.withLock { bodies[path] } }

    static func path(_ request: URLRequest) -> String {
      let path = request.url?.path() ?? ""
      return path.hasPrefix("/api/") ? String(path.dropFirst(4)) : path
    }

    func answer(_ request: URLRequest) -> (Int, String) {
      let path = Self.path(request)
      let method = request.httpMethod ?? ""
      return lock.withLock {
        requests.append("\(method) \(path)")
        if let body = request.httpBody { bodies[path] = String(decoding: body, as: UTF8.self) }
        guard state.status == 200 else { return (state.status, #"{"message":"No."}"#) }
        switch (method, path) {
        case ("GET", "/sets"):
          let isPlaylist = request.url?.query()?.contains("playlistId") == true
          return (200, Self.list(isPlaylist ? state.members : state.sets))
        case ("GET", "/playlists"): return (200, "{\"playlists\":\(state.playlists)}")
        case ("PUT", "/queue/active"):
          let asked = bodies[path] ?? ""
          state.active = ["1", "2", "3"].first { asked.contains("\"\($0)\"") }
          return (200, queue(state.sets))
        case ("PUT", "/queue/playlist"):
          state.active = state.members.isEmpty ? nil : "1"
          return (200, queue(state.members))
        case ("GET", "/queue"), ("POST", "/queue/entries"): return (200, queue(state.sets))
        default: return (404, "{}")
        }
      }
    }

    private static func list(_ sets: [String]) -> String {
      "{\"sets\":[\(sets.joined(separator: ","))]}"
    }

    private func queue(_ sets: [String]) -> String {
      let active = state.active.map { "\"\($0)\"" } ?? "null"
      let entries = state.active == nil ? "" : sets.joined(separator: ",")
      return "{\"queue\":{\"activeSetId\":\(active),\"entries\":[\(entries)]}}"
    }
  }

  private nonisolated static func set(
    _ id: String, _ title: String, creator: String = "Ada Lovelace", minutes: Int = 90,
    source: String = "youtube", download: String = "ready", heard: String? = nil
  ) -> String {
    let heard = heard.map { "\"\($0)\"" } ?? "null"
    return """
      {"id":"\(id)","url":"https://www.youtube.com/watch?v=\(id)abcdefg","title":"\(title)",
      "source":"\(source)","tags":[],"createdAt":"2026-01-01T00:00:00.000Z","creator":"\(creator)",
      "artworkUrl":null,"durationSeconds":\(minutes * 60),"metadataState":"enriched",
      "downloadState":"\(download)","playlistIds":[],"playbackPositionSeconds":0,
      "listenCount":0,"finishCount":0,"lastListenedAt":\(heard)}
      """
  }

  private nonisolated static let night = set("1", "Night session")
  private nonisolated static let morning = set("2", "Café mornings")
  private static let offline = PlaybackDiagnostics.NetworkState(
    path: .offline, expensive: false, constrained: false)

  private var engines: [FakeEngine] = []
  /// Whether an engine has its audio as soon as it is asked for.
  private var hasAudio = true
  private var models: [AppModel] = []

  override func setUp() async throws {
    PlaybackDiagnostics.network = nil
  }

  override func tearDown() async throws {
    for model in models { model.signOut() }
    models = []
    engines = []
    PlaybackDiagnostics.network = nil
  }

  private func model(
    _ service: Service, holding: @Sendable @escaping (URLRequest) -> TimeInterval = { _ in 0 }
  ) throws -> AppModel {
    let player = AudioPlayer(
      session: OwnSession().session,
      engines: { [unowned self] set in
        let engine = FakeEngine(source: set.source)
        engines.append(engine)
        engine.waiting = !hasAudio
        // After the player has taken the engine, as a real item is.
        if hasAudio { Task { engine.ready(duration: 5400) } }
        return engine
      })
    let client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
      session: StubProtocol.session(responder: { service.answer($0) }, holding: holding))
    let model = AppModel(client: client, settings: MemoryClientSettings(), player: player)
    models.append(model)
    return model
  }

  /// The audio an engine without any waited for.
  private func audioArrives() throws {
    let engine = try XCTUnwrap(engines.last)
    engine.waiting = false
    engine.ready(duration: 5400)
    engine.send(.timeControlChanged)
  }

  private func signedOutModel() -> AppModel {
    AppModel(
      settings: MemoryClientSettings(), session: StubProtocol.session { _ in (500, "{}") })
  }

  private func service(
    _ sets: [String] = [night, morning], members: [String] = [night, morning],
    active: String? = nil
  ) -> Service {
    Service(.init(sets: sets, members: members, active: active))
  }

  /// Runs the time limit out after a moment, and no other wait of the model. An intent keeps the
  /// limit it began with.
  private func hurry(_ model: AppModel) {
    let wait = model.sleep
    model.sleep = { try await wait($0 == .seconds(25) ? .milliseconds(500) : $0) }
  }

  /// Holds the answer to a play of one Set.
  private nonisolated static func holds(_ id: String, for seconds: TimeInterval)
    -> @Sendable (URLRequest) -> TimeInterval
  {
    { request in
      let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
      return Service.path(request) == "/queue/active" && body.contains("\"\(id)\"") ? seconds : 0
    }
  }

  /// Returns once `condition` holds, waking each time a value it reads changes, and fails when it
  /// has not held for a while.
  private func eventually(
    _ message: String, _ condition: @escaping @MainActor @Sendable () -> Bool
  ) async {
    let held = expectation(description: message)
    let watching = Task {
      for await holds in Observations({ @MainActor in condition() }) where holds {
        held.fulfill()
        return
      }
    }
    await fulfillment(of: [held], timeout: 10)
    watching.cancel()
  }

  /// Lets work that was just cancelled run to its end.
  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  private func fails(
    _ expected: IntentFailure, line: UInt = #line, _ perform: () async throws -> Void
  ) async {
    do {
      try await perform()
      XCTFail("Expected \(expected)", line: line)
    } catch {
      XCTAssertEqual(error as? IntentFailure, expected, line: line)
    }
  }

  // MARK: - The intents as a person asks for them

  private func playSet(_ id: String, _ title: String = "", on model: AppModel) async throws {
    let set = try JSONDecoder().decode(SavedSet.self, from: Data(Self.set(id, title).utf8))
    let intent = PlaySetIntent()
    intent.set = SetEntity(set)
    intent.model = model
    _ = try await intent.perform()
  }

  private func playPlaylist(
    _ id: String = "p1", shuffled: Bool = false, on model: AppModel
  ) async throws {
    let intent = PlayPlaylistIntent()
    intent.playlist = PlaylistEntity(Playlist(id: id, name: "Long drives", setCount: 2))
    intent.shuffled = shuffled
    intent.model = model
    _ = try await intent.perform()
  }

  private func resume(_ model: AppModel) async throws {
    let intent = ResumeIntent()
    intent.model = model
    _ = try await intent.perform()
  }

  private func pause(_ model: AppModel) async throws {
    let intent = PauseIntent()
    intent.model = model
    _ = try await intent.perform()
  }

  private func next(_ model: AppModel) async throws {
    let intent = NextTrackIntent()
    intent.model = model
    _ = try await intent.perform()
  }

  private func previous(_ model: AppModel) async throws {
    let intent = PreviousTrackIntent()
    intent.model = model
    _ = try await intent.perform()
  }

  private func find(_ text: String, on model: AppModel) async throws {
    let intent = FindInOrbisIntent()
    intent.text = text
    intent.model = model
    _ = try await intent.perform()
  }

  private func sets(_ model: AppModel) -> SetQuery {
    let query = SetQuery()
    query.model = model
    return query
  }

  private func playlists(_ model: AppModel) -> PlaylistQuery {
    let query = PlaylistQuery()
    query.model = model
    return query
  }

  // MARK: - Play

  func testPlaysASetAndAnswersOnceItSounds() async throws {
    let service = service()
    let model = try model(service)

    try await playSet("2", on: model)

    XCTAssertEqual(model.audioPlayer.currentSetId, "2")
    XCTAssertEqual(model.audioPlayer.state, .playing)
    XCTAssertTrue(service.log.contains("PUT /queue/active"), "the queue follows, as in the app")
    // The car draws its rows from the same model, so its screen follows with nothing to tell it.
    XCTAssertEqual(CarPlayCatalog(model: model).playingSetId, "2")
  }

  func testPlaysAPlaylist() async throws {
    let service = service()
    let model = try model(service)

    try await playPlaylist(on: model)

    XCTAssertEqual(model.audioPlayer.currentSetId, "1")
    XCTAssertEqual(model.audioPlayer.state, .playing)
    XCTAssertTrue(service.log.contains("PUT /queue/playlist"))
  }

  func testShufflesAPlaylist() async throws {
    let service = service()
    let model = try model(service)

    try await playPlaylist(shuffled: true, on: model)

    XCTAssertEqual(model.audioPlayer.state, .playing)
    let body = try XCTUnwrap(service.body("/queue/playlist"))
    XCTAssertTrue(body.contains("shuffled"), "the service shuffles")
  }

  func testAnEmptyPlaylistLeavesTheMusicAlone() async throws {
    let service = service(members: [Self.set("3", "Not here yet", download: "none")])
    let model = try model(service)
    try await playSet("1", on: model)

    await fails(.playlistEmpty("Long drives")) { try await self.playPlaylist(on: model) }

    XCTAssertEqual(model.audioPlayer.state, .playing)
    XCTAssertFalse(service.log.contains("PUT /queue/playlist"))
  }

  func testAPlaylistEmptiedElsewhereLeavesTheMusicAlone() async throws {
    let service = service()
    let model = try model(service)
    try await playPlaylist(on: model)
    service.change { $0.members = [] }

    await fails(.playlistEmpty("Long drives")) { try await self.playPlaylist(on: model) }

    XCTAssertEqual(model.audioPlayer.state, .playing)
  }

  func testASetThatIsNotReadySaysSo() async throws {
    let service = service([Self.set("1", "Night session", download: "downloading")])
    let model = try model(service)

    await fails(.setNotReady("Night session")) { try await self.playSet("1", on: model) }

    XCTAssertTrue(engines.isEmpty)
    // Its audio arrives, and the model still holds the old copy.
    service.change { $0.sets = [Self.night] }
    try await playSet("1", on: model)
    XCTAssertEqual(model.audioPlayer.state, .playing)
  }

  func testASetAndAPlaylistThatAreGoneSaySo() async throws {
    let model = try model(service())

    await fails(.setGone) { try await self.playSet("9", on: model) }
    await fails(.playlistGone) { try await self.playPlaylist("p9", on: model) }
  }

  func testARefusalIsSaidInTheAppsWords() async throws {
    let service = service()
    let model = try model(service)
    _ = try await sets(model).suggestedEntities()
    service.change { $0.status = 400 }

    await fails(.refused("The service reported 400. No.")) {
      try await self.playSet("1", on: model)
    }
  }

  // MARK: - Resume

  func testResumeGoesOnWithThePausedSet() async throws {
    let model = try model(service())
    try await playSet("2", on: model)
    model.audioPlayer.pause()

    try await resume(model)

    XCTAssertEqual(model.audioPlayer.currentSetId, "2")
    XCTAssertEqual(model.audioPlayer.state, .playing)
    XCTAssertEqual(engines.count, 1, "the same item goes on")
  }

  func testResumeTakesTheQueuesActiveSet() async throws {
    let heard = Self.set("1", "Night session", heard: "2026-02-01T00:00:00.000Z")
    let model = try model(service([heard, Self.morning], active: "2"))

    try await resume(model)

    XCTAssertEqual(model.audioPlayer.currentSetId, "2")
  }

  func testResumeFallsBackToTheSetHeardLast() async throws {
    let model = try model(
      service([
        Self.set("1", "Night session", heard: "2026-02-01T00:00:00.000Z"),
        Self.set("2", "Café mornings", heard: "2026-03-01T00:00:00.000Z"),
        Self.set("3", "Never heard"),
      ]))

    try await resume(model)

    XCTAssertEqual(model.audioPlayer.currentSetId, "2")
  }

  /// The lock screen's Play goes on with the play that waits, and not with the Set before it.
  func testResumeGoesOnWithAPlayThatWasPausedWhileItWaited() async throws {
    let model = try model(service(), holding: Self.holds("1", for: 1))
    try await playSet("2", on: model)
    let play = Task { await model.playSet("1") }
    await eventually("the play waits") { model.audioPlayer.shownState == .loading }
    try await pause(model)
    XCTAssertEqual(model.audioPlayer.shownState, .paused)

    try await resume(model)

    await play.value
    XCTAssertEqual(model.audioPlayer.currentSetId, "1")
    XCTAssertEqual(model.audioPlayer.state, .playing)
  }

  /// The app's own Play button leaves an old failure on screen.
  func testResumeDoesNotReportAnOlderFailure() async throws {
    hasAudio = false
    let model = try model(service())
    await model.playSet("1")
    XCTAssertEqual(model.audioPlayer.state, .loading)
    model.setFailure = OrbisError.unreachable.failure()

    let resumed = Task { try await self.resume(model) }
    await settle()
    try audioArrives()

    try await resumed.value
    XCTAssertEqual(model.audioPlayer.state, .playing)
  }

  func testResumeWithNothingEverPlayedSaysSo() async throws {
    let model = try model(service())

    await fails(.nothingPlayed) { try await self.resume(model) }
  }

  // MARK: - The lock screen's commands

  func testPauseStopsTheSound() async throws {
    let model = try model(service())
    try await playSet("1", on: model)

    try await pause(model)

    XCTAssertEqual(model.audioPlayer.state, .paused)
    XCTAssertEqual(engines.last?.playing, false)
  }

  func testPauseWithNothingPlayingIsNoFailureAndHoldsNothingBack() async throws {
    let model = try model(service())

    try await pause(model)
    try await playSet("1", on: model)

    XCTAssertEqual(model.audioPlayer.state, .playing)
  }

  func testAPauseWhileTheSetIsLookedForWins() async throws {
    let model = try model(service(), holding: { Service.path($0) == "/sets" ? 1 : 0 })
    let asked = Task { try await self.playSet("1", on: model) }
    await eventually("the library is being read") { model.library == .loading }

    try await pause(model)
    try await asked.value

    XCTAssertTrue(engines.isEmpty, "it played after the person said Pause")
  }

  /// A Set with no timed Tracklist has no track to skip to, so the lock screen's Next moves 30
  /// seconds and its Previous 15.
  func testNextAndPreviousSkipAsTheLockScreenDoes() async throws {
    let model = try model(service())
    try await playSet("1", on: model)
    let engine = try XCTUnwrap(engines.last)

    try await next(model)
    XCTAssertEqual(engine.time, 30)
    try await previous(model)
    XCTAssertEqual(engine.time, 15)

    model.audioPlayer.setCues([try cue(0, at: 0), try cue(1, at: 600), try cue(2, at: 1200)])
    try await next(model)
    XCTAssertEqual(engine.time, 600)
  }

  private func cue(_ position: Int, at seconds: Int) throws -> Cue {
    let json =
      #"{"position":\#(position),"startSeconds":\#(seconds),"artist":"A","title":"T","appleMusicId":null,"artworkUrl":null}"#
    return try JSONDecoder().decode(Cue.self, from: Data(json.utf8))
  }

  func testNextAndPreviousWithNothingPlayingSaySo() async throws {
    let model = try model(service())

    await fails(.nothingPlaying) { try await self.next(model) }
    await fails(.nothingPlaying) { try await self.previous(model) }
  }

  // MARK: - Find

  func testFindOpensSearchOnTheWords() async throws {
    let model = try model(service())
    model.isNowPlayingOpen = true
    model.isShowingSettings = true
    model.openedSets[.search] = "1"

    try await find("night", on: model)

    XCTAssertEqual(model.destination, .search)
    XCTAssertEqual(model.searchQuery, "night")
    XCTAssertNil(model.openedSetId, "the results are not under a Set")
    XCTAssertFalse(model.isNowPlayingOpen)
    XCTAssertFalse(model.isShowingSettings)
  }

  // MARK: - No key, no network, no answer

  func testSignedOutEveryIntentSaysToSignIn() async {
    let model = signedOutModel()

    await fails(.signedOut) { try await self.resume(model) }
    await fails(.signedOut) { try await self.playSet("1", on: model) }
    await fails(.signedOut) { try await self.playPlaylist(on: model) }
    await fails(.signedOut) { try await self.pause(model) }
    await fails(.signedOut) { try await self.next(model) }
    await fails(.signedOut) { try await self.previous(model) }
    await fails(.signedOut) { try await self.find("night", on: model) }
    await fails(.signedOut) { _ = try await self.sets(model).entities(matching: "night") }
    await fails(.signedOut) { _ = try await self.sets(model).entities(for: ["1"]) }
  }

  /// What the system asks after its search found nothing.
  func testSignedOutNoIdsFindNothing() async throws {
    let model = signedOutModel()

    let sets = try await sets(model).entities(for: [])
    let playlists = try await playlists(model).entities(for: [])

    XCTAssertEqual(sets, [])
    XCTAssertEqual(playlists, [])
  }

  func testSignedOutNothingIsSuggested() async throws {
    let model = signedOutModel()

    let sets = try await sets(model).suggestedEntities()
    let playlists = try await playlists(model).suggestedEntities()

    XCTAssertEqual(sets, [])
    XCTAssertEqual(playlists, [])
  }

  /// The device restarted and Siri started the app before the first unlock. The intent reads the
  /// key again by itself, so the first request after the unlock works.
  func testALockedKeySaysToUnlockAndIsReadAgain() async throws {
    let operations = FakeKeychainOperations(storedToken: "synthetic-key")
    operations.readStatus = errSecInteractionNotAllowed
    let service = service()
    let model = AppModel(
      settings: LiveClientSettings(
        keychain: KeychainStore(
          service: "app.orbis.tests", account: "device-token", operations: operations),
        legacy: nil, developmentToken: { nil }),
      session: StubProtocol.session { service.answer($0) })
    models.append(model)

    await fails(.locked) { try await self.resume(model) }
    await fails(.locked) { try await self.pause(model) }
    let suggested = try await sets(model).suggestedEntities()
    XCTAssertEqual(suggested, [])

    operations.readStatus = errSecSuccess
    let found = try await sets(model).entities(matching: "night session")
    XCTAssertEqual(found.map(\.id), ["1"])
  }

  func testOfflineSaysSoAndLeavesThePlayerAlone() async throws {
    let service = service()
    let model = try model(service)
    try await playSet("1", on: model)
    PlaybackDiagnostics.network = Self.offline

    await fails(.offline) { try await self.playSet("2", on: model) }
    await fails(.offline) { try await self.playPlaylist(on: model) }

    XCTAssertEqual(model.audioPlayer.currentSetId, "1")
    XCTAssertEqual(model.audioPlayer.state, .playing)
  }

  func testOfflineTheSetInThePlayerStillResumes() async throws {
    let model = try model(service())
    try await playSet("1", on: model)
    model.audioPlayer.pause()
    PlaybackDiagnostics.network = Self.offline

    try await resume(model)
    XCTAssertEqual(model.audioPlayer.state, .playing)

    model.audioPlayer.pause()
    try await playSet("1", on: model)
    XCTAssertEqual(model.audioPlayer.state, .playing)
  }

  func testOfflineWithNoWindowTheNamesComeFromTheKeptCopy() async throws {
    let directory = URL.temporaryDirectory.appending(path: "orbis-intents-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = LibraryCopyStore(directory: directory)
    let settings = MemoryClientSettings()
    settings.store(deviceToken: "ada-key")
    let service = service()
    let first = AppModel(
      settings: settings, session: StubProtocol.session { service.answer($0) }, copies: store)
    await first.readFirstScreens()
    let asked = service.log.count
    PlaybackDiagnostics.network = Self.offline

    let model = AppModel(
      settings: settings, session: StubProtocol.session { service.answer($0) }, copies: store)
    let sets = try await sets(model).entities(matching: "cafe")
    let playlists = try await playlists(model).entities(matching: "long drives")

    XCTAssertEqual(sets.map(\.id), ["2"])
    XCTAssertEqual(playlists.map(\.id), ["p1"])
    XCTAssertEqual(service.log.count, asked, "no request was made")
  }

  /// The service takes longer than the system lets an intent run. The intent answers first, and the
  /// sound does not start on its own once the answer comes.
  func testASlowServiceIsGivenUpOn() async throws {
    let model = try model(
      service(), holding: { Service.path($0) == "/queue/active" ? 5 : 0 })
    hurry(model)

    await fails(.tookTooLong) { try await self.playSet("1", on: model) }

    await eventually("the play is given up") { model.audioPlayer.shownState != .loading }
    XCTAssertFalse(engines.contains { $0.playing })
  }

  func testAudioThatNeverComesIsGivenUpOn() async throws {
    hasAudio = false
    let model = try model(service())
    hurry(model)

    await fails(.tookTooLong) { try await self.playSet("1", on: model) }

    await eventually("the play is given up") { model.audioPlayer.shownState != .loading }
    try audioArrives()
    XCTAssertNotEqual(model.audioPlayer.state, .playing, "it started after it said it would not")
  }

  // MARK: - Plays that overlap

  /// The first play waits for the service when a newer one takes over. Its limit passes while the
  /// newer one still loads.
  func testAnOldIntentLeavesANewerPlayAlone() async throws {
    hasAudio = false
    let model = try model(service(), holding: Self.holds("1", for: 5))
    hurry(model)
    let old = Task { try await self.playSet("1", on: model) }
    await eventually("the first play waits") { model.audioPlayer.shownState == .loading }

    await model.playSet("2")
    try await old.value
    await settle()

    XCTAssertEqual(model.audioPlayer.currentSetId, "2")
    XCTAssertEqual(model.audioPlayer.shownState, .loading, "the old intent stopped the new play")
  }

  func testAnOldPlaylistIntentLeavesANewerPlayAlone() async throws {
    hasAudio = false
    let model = try model(
      service(), holding: { Service.path($0) == "/queue/playlist" ? 5 : 0 })
    hurry(model)
    let old = Task { try await self.playPlaylist(on: model) }
    await eventually("the Playlist waits") { model.audioPlayer.shownState == .loading }

    await model.playSet("2")
    try await old.value
    await settle()

    XCTAssertEqual(model.audioPlayer.currentSetId, "2")
    XCTAssertEqual(model.audioPlayer.shownState, .loading, "the old intent stopped the new play")
  }

  func testAPlaylistIntentThatGivesUpStopsTheSetItStarted() async throws {
    hasAudio = false
    let model = try model(service())
    hurry(model)

    await fails(.tookTooLong) { try await self.playPlaylist(on: model) }

    await eventually("the play is given up") { model.audioPlayer.shownState != .loading }
    XCTAssertEqual(model.audioPlayer.state, .paused)
  }

  func testResumeNeverStopsAPlayTheAppStarted() async throws {
    hasAudio = false
    let model = try model(service())
    await model.playSet("1")
    hurry(model)

    await fails(.tookTooLong) { try await self.resume(model) }
    await fails(.tookTooLong) { try await self.playSet("1", on: model) }
    await settle()

    XCTAssertEqual(model.audioPlayer.state, .loading)
    try audioArrives()
    await eventually("the app's play sounds") { model.audioPlayer.state == .playing }
  }

  func testTheSameSetAskedForTwiceOutlivesTheFirstLimit() async throws {
    let service = service()
    let model = try model(service, holding: Self.holds("1", for: 2))
    let unhurried = model.sleep
    hurry(model)
    let first = Task { await self.fails(.tookTooLong) { try await self.playSet("1", on: model) } }
    await eventually("the first play waits") { model.audioPlayer.shownState == .loading }
    model.sleep = unhurried

    try await playSet("1", on: model)
    await first.value

    XCTAssertEqual(model.audioPlayer.state, .playing)
    XCTAssertEqual(service.log.filter { $0 == "PUT /queue/active" }.count, 1, "one request for both")
  }

  // MARK: - Apple Music

  private static let appleMusic = set(
    "1", "Night session", source: "apple-music", download: "none")

  /// An intent has no window to ask in, so it says where to allow access and never asks.
  func testAnAppleMusicSetNeedsAccessFirst() async throws {
    let answers: [(AppleMusicAccess, IntentFailure)] = [
      (.unknown, .appleMusicNotAsked), (.refused, .appleMusicRefused),
      (.noSubscription, .appleMusicNoSubscription),
    ]
    for (access, failure) in answers {
      let model = try model(service([Self.appleMusic], members: [Self.appleMusic]))
      model.appleMusicAuthorization = AppleMusicAuthorization(
        current: { access },
        request: {
          XCTFail("asked for access")
          return .refused
        })

      await fails(failure) { try await self.playSet("1", on: model) }
      await fails(failure) { try await self.playPlaylist(on: model) }
    }
  }

  func testAnAppleMusicSetPlaysWithAccess() async throws {
    let model = try model(service([Self.appleMusic]))
    model.appleMusicAuthorization = AppleMusicAuthorization(
      current: { .allowed }, request: { .allowed })

    try await playSet("1", on: model)

    XCTAssertEqual(engines.last?.source, .appleMusic)
    XCTAssertEqual(model.audioPlayer.state, .playing)
  }

  // MARK: - Names

  func testANameIsFoundAsItIsSaid() async throws {
    let query = sets(try model(service()))
    for said in ["Café mornings", "cafe mornings", "CAFE MORNINGS", "play cafe mornings in Orbis"] {
      let found = try await query.entities(matching: said)
      XCTAssertEqual(found.map(\.id), ["2"], said)
    }
    let byArtist = try await query.entities(matching: "night by ada lovelace")
    XCTAssertEqual(byArtist.map(\.id), ["1"])
    let nothing = try await query.entities(matching: "something else")
    XCTAssertEqual(nothing, [])
    let silence = try await query.entities(matching: " ")
    XCTAssertEqual(silence, [])
  }

  /// The device still holds the lists it read before these were made on the web.
  func testANameMadeElsewhereIsFoundAfterARefresh() async throws {
    let service = service()
    let model = try model(service)
    _ = try await sets(model).suggestedEntities()
    _ = try await playlists(model).suggestedEntities()
    service.change {
      $0.sets.append(Self.set("3", "Late addition"))
      $0.playlists = #"[{"id":"p2","name":"Quiet hours","setCount":1}]"#
    }

    let set = try await sets(model).entities(matching: "late addition")
    let playlist = try await playlists(model).entities(matching: "quiet hours")

    XCTAssertEqual(set.map(\.id), ["3"])
    XCTAssertEqual(playlist.map(\.id), ["p2"])
  }

  func testAWholeNameWinsOverALongerOne() async throws {
    let query = sets(try model(service([Self.night, Self.set("3", "Night session two")])))

    let whole = try await query.entities(matching: "night session")
    let part = try await query.entities(matching: "night")

    XCTAssertEqual(whole.map(\.id), ["1"])
    XCTAssertEqual(part.map(\.id), ["1", "3"])
  }

  /// Both go back to the system, which asks which one. Their second lines tell them apart.
  func testTwoWithOneNameAreBothOffered() async throws {
    let twin = Self.set("3", "Night session", creator: "Grace Hopper", minutes: 60)
    let service = service([Self.night, twin])
    service.change {
      $0.playlists =
        #"[{"id":"p1","name":"Drives","setCount":4},{"id":"p2","name":"Drives","setCount":1}]"#
    }
    let model = try model(service)

    let sets = try await sets(model).entities(matching: "night session")
    let playlists = try await playlists(model).entities(matching: "drives")

    XCTAssertEqual(sets.map(\.id), ["1", "3"])
    XCTAssertEqual(Set(sets.map(\.subtitle)).count, 2)
    XCTAssertEqual(playlists.map(\.id), ["p1", "p2"])
  }

  /// A saved shortcut names a Set by its id, which may be gone.
  func testIdsFindWhatIsStillThere() async throws {
    let model = try model(service())

    let sets = try await sets(model).entities(for: ["2", "9"])
    let playlists = try await playlists(model).entities(for: ["p9", "p1"])

    XCTAssertEqual(sets.map(\.id), ["2"])
    XCTAssertEqual(playlists.map(\.id), ["p1"])
  }

  func testOnlyWhatCanPlayIsSuggested() async throws {
    let service = service([
      Self.set("1", "Not here yet", download: "none"), Self.morning,
      Self.set("3", "Heard", heard: "2026-02-01T00:00:00.000Z"),
    ])
    service.change {
      $0.playlists =
        #"[{"id":"p1","name":"Empty","setCount":0},{"id":"p2","name":"Drives","setCount":1}]"#
    }
    let model = try model(service)

    let sets = try await sets(model).suggestedEntities()
    let playlists = try await playlists(model).suggestedEntities()

    XCTAssertEqual(sets.map(\.id), ["3", "2"])
    XCTAssertEqual(playlists.map(\.id), ["p2"])
  }

  // MARK: - Phrases

  /// The system drops an app's eleventh shortcut.
  func testThereAreAtMostTenShortcuts() {
    XCTAssertLessThanOrEqual(OrbisShortcuts.appShortcuts.count, 10)
  }

  /// The Playlist names the model held each time the system was told to read them.
  @Observable
  @MainActor
  final class Told { var names: [[String]] = [] }

  func testThePhrasesFollowTheLibraryAndSignOut() async throws {
    let service = service()
    let model = try model(service)
    let told = Told()
    let keeping = OrbisShortcuts.keepPhrases(for: model) {
      told.names.append(model.playlistItems.map(\.name))
    }
    defer { keeping.cancel() }

    await model.loadLibrary()
    await model.loadPlaylists()
    await eventually("the first names are told") { told.names == [["Long drives"]] }

    service.change { $0.playlists = #"[{"id":"p1","name":"Quiet hours","setCount":2}]"# }
    await model.refreshPlaylistsQuietly()
    await eventually("the new name is told") { told.names.last == ["Quiet hours"] }

    // A read that failed says nothing about the names, so the system keeps those it has.
    model.playlists = .failed(OrbisError.unreachable.failure())
    await settle()
    XCTAssertEqual(told.names, [["Long drives"], ["Quiet hours"]])

    model.signOut()
    await eventually("no phrase names the last Person's Playlists") { told.names.last == [] }
    let suggested = try await playlists(model).suggestedEntities()
    XCTAssertEqual(suggested, [])
  }

  // MARK: - iOS 27 and macOS 27

  #if canImport(MediaIntents)
    @available(iOS 27.0, macOS 27.0, *)
    private func search(_ criteria: AudioSearch.Criteria, _ model: AppModel) async throws
      -> [String]
    {
      let query = AudioSearchQuery()
      query.model = model
      return try await query.values(for: AudioSearch(criteria: criteria)).map { item in
        switch item {
        case .songCollection(let set): set.id
        case .playlist(let playlist): playlist.id
        }
      }
    }

    func testTheAudioSchemaFindsSetsAndPlaylists() async throws {
      guard #available(iOS 27.0, macOS 27.0, *) else { throw XCTSkip("needs iOS 27 or macOS 27") }
      let model = try model(service(active: "2"))

      let playlist = try await search(.searchQuery("long drives"), model)
      let set = try await search(.searchQuery("night session"), model)
      let link = try await search(.url([OrbisLink.url(forSet: "1")]), model)
      let anything = try await search(.unspecified, model)

      XCTAssertEqual(playlist, ["p1"])
      XCTAssertEqual(set, ["1"])
      XCTAssertEqual(link, ["1"])
      XCTAssertEqual(anything, ["2"])
    }

    func testTheAudioSchemaPlaysAndQueues() async throws {
      guard #available(iOS 27.0, macOS 27.0, *) else { throw XCTSkip("needs iOS 27 or macOS 27") }
      let service = service()
      let model = try model(service)
      let saved = try JSONDecoder().decode(SavedSet.self, from: Data(Self.night.utf8))
      let playlist = AudioPlaylistEntity(Playlist(id: "p1", name: "Long drives", setCount: 2))
      let intent = PlayAudioIntent()
      intent.model = model
      intent.playbackAttributes = []

      intent.audioEntity = .songCollection(AudioSetEntity(SetEntity(saved)))
      _ = try await intent.perform()
      XCTAssertEqual(model.audioPlayer.currentSetId, "1")
      XCTAssertEqual(model.audioPlayer.state, .playing)

      intent.queueLocation = .next
      _ = try await intent.perform()
      XCTAssertTrue(service.log.contains("POST /queue/entries"))

      intent.audioEntity = .playlist(playlist)
      await fails(.playlistCannotQueue) { _ = try await intent.perform() }

      intent.queueLocation = nil
      _ = try await intent.perform()
      XCTAssertTrue(service.log.contains("PUT /queue/playlist"))
    }
  #endif
}
