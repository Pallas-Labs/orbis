import CoreSpotlight
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// What the device's search is told, and what a tap on a result opens, with an index in memory. Ways
/// this could go wrong: a Person's names that outlive the sign-out, an update that writes after it, a
/// loading library that empties the index, a write for nothing, and a tap that opens nothing and says
/// nothing.
@MainActor
final class SpotlightTests: XCTestCase {
  /// The device's index, as a dictionary. It says what each batch wrote and removed.
  private final class MemoryIndex: SearchIndex, @unchecked Sendable {
    struct Batch: Equatable {
      var written: [String] = []
      var removed: [String] = []
    }

    private let lock = NSLock()
    private var held: [String: SpotlightItem] = [:]
    private var stamp: Data?
    private var log: [Batch] = []
    private var clears = 0
    private var available = true
    private var isBroken = false
    private var removalsToFail = 0
    private var removals = 0
    private var onWrite: (@Sendable () async -> Void)?

    var isAvailable: Bool { lock.withLock { available } }
    var items: [String: SpotlightItem] { lock.withLock { held } }
    var ids: [String] { items.keys.sorted() }
    var batches: [Batch] { lock.withLock { log } }
    var clearCount: Int { lock.withLock { clears } }
    /// How often a removal of everything was asked for, done or not.
    var clearTries: Int { lock.withLock { removals } }

    func setAvailable(_ value: Bool) { lock.withLock { available = value } }
    /// Every write and removal fails until it is mended.
    func setBroken(_ value: Bool) { lock.withLock { isBroken = value } }
    func failRemovals(_ count: Int) { lock.withLock { removalsToFail = count } }
    /// Runs inside each write, before it lands.
    func duringWrite(_ work: (@Sendable () async -> Void)?) { lock.withLock { onWrite = work } }
    func forgetLog() { lock.withLock { log = [] } }
    /// As a device that lost its index.
    func lose() {
      lock.withLock {
        held = [:]
        stamp = nil
      }
    }

    func state() async throws -> Data? { lock.withLock { stamp } }

    func write(_ items: [SpotlightItem], removing ids: [String], state: Data) async throws {
      let work = lock.withLock { onWrite }
      await work?()
      try lock.withLock {
        if isBroken { throw CocoaError(.fileWriteUnknown) }
        for item in items { held[item.id] = item }
        for id in ids { held[id] = nil }
        stamp = state
        log.append(Batch(written: items.map(\.id), removed: ids.sorted()))
      }
    }

    func removeAll() async throws {
      try lock.withLock {
        removals += 1
        if removalsToFail > 0 {
          removalsToFail -= 1
          throw CocoaError(.fileWriteUnknown)
        }
        if isBroken { throw CocoaError(.fileWriteUnknown) }
        held = [:]
        clears += 1
      }
    }
  }

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
  }

  private var index = MemoryIndex()
  private var directory = URL.temporaryDirectory
  private var file: URL { directory.appending(path: "ledger.json") }

  override func setUp() async throws {
    PlaybackDiagnostics.network = nil
    index = MemoryIndex()
    directory = URL.temporaryDirectory.appending(path: "orbis-spotlight-\(UUID().uuidString)")
  }

  override func tearDown() async throws {
    PlaybackDiagnostics.network = nil
    try? FileManager.default.removeItem(at: directory)
  }

  // MARK: - A model and its index

  private nonisolated static func json(
    _ id: String, _ title: String, download: String = "ready", artwork: String? = nil
  ) -> String {
    let set = Fixtures.savedSet(title: title, tags: [], downloadState: download)
      .replacingOccurrences(of: "\"id\":\"1\"", with: "\"id\":\"\(id)\"")
    guard let artwork else { return set }
    return set.replacingOccurrences(of: "\"artworkUrl\":null", with: "\"artworkUrl\":\"\(artwork)\"")
  }

  private func set(
    _ id: String, _ title: String, download: String = "ready", artwork: String? = nil
  ) throws -> SavedSet {
    let data = Data(Self.json(id, title, download: download, artwork: artwork).utf8)
    return try JSONDecoder().decode(SavedSet.self, from: data)
  }

  private nonisolated static func answer(_ request: URLRequest) -> (Int, String) {
    let path = request.url?.path() ?? ""
    if path.hasSuffix("/sign-in/code") {
      return (200, #"{"key":"grace-key","person":{"id":"p2","username":"grace"}}"#)
    }
    return (500, "{}")
  }

  /// A launch over the same index and ledger as the one before it.
  private func launch(
    key: String? = "ada-key", settings: any ClientSettingsStore = MemoryClientSettings(),
    copies: LibraryCopyStore? = nil,
    isKept: @escaping @Sendable (URL) async -> Bool = { _ in false },
    cover: @escaping @Sendable (URL) async -> Data? = { _ in nil },
    responder: @escaping @Sendable (URLRequest) -> (Int, String) = { SpotlightTests.answer($0) }
  ) -> (model: AppModel, spotlight: Spotlight) {
    if let key { settings.store(deviceToken: key) }
    let model = AppModel(
      settings: settings, session: StubProtocol.session(responder: responder), copies: copies)
    let spotlight = Spotlight(
      model: model, index: SpotlightIndex(index: index, file: file, isKept: isKept, cover: cover))
    model.spotlight = spotlight
    return (model, spotlight)
  }

  private func update(_ spotlight: Spotlight) async {
    spotlight.update()
    await spotlight.settled()
  }

  private func title(_ id: String) -> String? {
    switch index.items[id]?.entity {
    case .set(let set): set.title
    case .playlist(let playlist): playlist.name
    case nil: nil
    }
  }

  private static let drives = Playlist(id: "1", name: "Long drives", setCount: 2)

  /// A signed-in launch whose index holds two Sets and a Playlist.
  private func filled() async throws -> (model: AppModel, spotlight: Spotlight) {
    let app = launch()
    app.model.library = .loaded([try set("1", "Night session"), try set("2", "Morning session")])
    app.model.playlists = .loaded([Self.drives])
    await update(app.spotlight)
    XCTAssertEqual(index.ids, ["playlists/1", "sets/1", "sets/2"])
    index.forgetLog()
    return app
  }

  // MARK: - What is written

  func testASetIsIndexedByItsShownTitleAndWhoPlays() async throws {
    let set = try set("1", "Night session", artwork: "https://images.example.test/1.png")

    let item = SpotlightItem(set)

    guard case .set(let entity) = item.entity else { return XCTFail("a Set makes a Set") }
    XCTAssertEqual(entity.title, set.shownName.title)
    XCTAssertEqual(entity.artist, set.shownName.byline)
    let attributes = DeviceSearchIndex.searchable(item).attributeSet
    XCTAssertEqual(attributes.title, "Night session")
    XCTAssertEqual(attributes.artist, "Ada Lovelace")
    XCTAssertEqual(attributes.contentDescription, "Ada Lovelace · 1h 30m")
    XCTAssertNil(attributes.contentURL, "no address goes into the index")
    XCTAssertNil(attributes.thumbnailURL)
    XCTAssertNil(attributes.thumbnailData, "a cover that is not on the device is left out")
  }

  func testAnItemStaysUntilItIsRemoved() throws {
    let searchable = DeviceSearchIndex.searchable(SpotlightItem(Self.drives))
    XCTAssertEqual(searchable.uniqueIdentifier, "playlists/1")
    XCTAssertEqual(searchable.domainIdentifier, "playlists")
    XCTAssertEqual(searchable.expirationDate, .distantFuture)
  }

  func testOnlyWhatChangedIsWritten() async throws {
    let app = try await filled()

    await update(app.spotlight)
    XCTAssertEqual(index.batches, [], "an unchanged library writes nothing")

    // A new Set, a renamed one, and one that left the Library.
    app.model.library = .loaded([try set("3", "New session"), try set("1", "Renamed session")])
    await update(app.spotlight)
    XCTAssertEqual(
      index.batches, [.init(written: ["sets/3", "sets/1"], removed: ["sets/2"])])
    XCTAssertEqual(title("sets/1"), "Renamed session")
  }

  func testAListenedPlaceWritesNothing() async throws {
    let app = try await filled()
    let heard = Self.json("1", "Night session").replacingOccurrences(
      of: "\"playbackPositionSeconds\":0", with: "\"playbackPositionSeconds\":900")
    app.model.library = .loaded([
      try JSONDecoder().decode(SavedSet.self, from: Data(heard.utf8)), try set("2", "Morning session"),
    ])
    await update(app.spotlight)
    XCTAssertEqual(index.batches, [])
  }

  func testADeletedPlaylistLeavesAndTheSetWithItsIdStays() async throws {
    let app = try await filled()
    app.model.playlists = .loaded([])
    await update(app.spotlight)
    XCTAssertEqual(index.batches, [.init(removed: ["playlists/1"])])
    XCTAssertEqual(index.ids, ["sets/1", "sets/2"])
  }

  func testASetThatIsNotReadyIsIndexedAsTheLibraryShowsIt() async throws {
    let app = launch()
    app.model.library = .loaded([try set("1", "Night session", download: "downloading")])
    await update(app.spotlight)
    XCTAssertEqual(index.ids, ["sets/1"])
    index.forgetLog()
    app.model.library = .loaded([try set("1", "Night session")])
    await update(app.spotlight)
    XCTAssertEqual(index.batches, [], "its audio changes nothing that the index shows")
  }

  func testACoverComesFromThisDeviceAndALateOneAtTheNextLaunch() async throws {
    let picture = Data("picture".utf8)
    let first = launch()
    let sets = [try set("1", "Night session", artwork: "https://images.example.test/1.png")]
    first.model.library = .loaded(sets)
    await update(first.spotlight)
    XCTAssertNil(index.items["sets/1"]?.cover)
    index.forgetLog()

    let reads = Counter()
    let second = launch(
      isKept: { _ in true },
      cover: { _ in
        reads.add()
        return picture
      })
    second.model.library = .loaded(sets)
    await update(second.spotlight)
    XCTAssertEqual(index.items["sets/1"]?.cover, picture)
    XCTAssertEqual(index.batches, [.init(written: ["sets/1"])])
    XCTAssertEqual(reads.value, 1, "the look for it does not make the picture too")

    await update(second.spotlight)
    XCTAssertEqual(index.batches.count, 1)
  }

  func testACoverThatIsNoPictureIsNotTriedAtEachLaunch() async throws {
    let sets = [try set("1", "Night session", artwork: "https://images.example.test/1.png")]
    for _ in 0..<2 {
      let app = launch(isKept: { _ in true })
      app.model.library = .loaded(sets)
      await update(app.spotlight)
    }
    XCTAssertEqual(index.batches.count, 1)
  }

  func testASignOutStopsTheLookForCovers() async throws {
    let sets = try (1...50).map {
      try set("\($0)", "Session \($0)", artwork: "https://images.example.test/\($0).png")
    }
    let first = launch()
    first.model.library = .loaded(sets)
    await update(first.spotlight)

    let looking = expectation(description: "the first cover is looked for")
    looking.assertForOverFulfill = false
    let (signedOut, signOut) = AsyncStream<Void>.makeStream()
    let looks = Counter()
    let second = launch(isKept: { _ in
      looks.add()
      looking.fulfill()
      for await _ in signedOut {}
      return false
    })
    second.model.library = .loaded(sets)
    second.spotlight.update()
    await fulfillment(of: [looking], timeout: 10)
    second.model.signOut()
    signOut.finish()
    await second.spotlight.settled()
    XCTAssertEqual(looks.value, 1)
    XCTAssertEqual(index.ids, [])
  }

  func testAnswersThatHaveNotComeRemoveNothing() async throws {
    let first = try await filled()
    first.model.library = .loading
    first.model.playlists = .failed(OrbisError.unreachable.failure())
    await update(first.spotlight)

    // The next launch, before anything has answered, and then with the Playlists alone.
    let second = launch()
    await update(second.spotlight)
    second.model.playlists = .loaded([Self.drives])
    await update(second.spotlight)

    // The Library shows one Playlist, which is not the whole of it.
    second.model.selectedPlaylistId = "1"
    second.model.library = .loaded([try set("1", "Night session")])
    await update(second.spotlight)

    XCTAssertEqual(index.batches, [])
    XCTAssertEqual(index.ids, ["playlists/1", "sets/1", "sets/2"])
  }

  // MARK: - Large libraries, interruptions and two at once

  func testALargeLibraryIsWrittenInBatchesAndTheNextLaunchWritesNothing() async throws {
    let sets = try (1...3000).map { try set("\($0)", "Session \($0)") }
    let first = launch()
    first.model.library = .loaded(sets)
    await update(first.spotlight)
    XCTAssertEqual(index.items.count, 3000)
    XCTAssertEqual(index.batches.count, 3000 / SpotlightIndex.batchSize)
    index.forgetLog()

    let second = launch()
    second.model.library = .loaded(sets)
    await update(second.spotlight)
    XCTAssertEqual(index.batches, [])
  }

  func testAnUpdateThatFailedGoesOnWhereItStopped() async throws {
    let sets = try (1...250).map { try set("\($0)", "Session \($0)") }
    let first = launch()
    first.model.library = .loaded(sets)
    index.duringWrite { [index] in if index.batches.count == 1 { index.setBroken(true) } }
    await update(first.spotlight)
    XCTAssertEqual(index.items.count, 100, "one batch landed")

    index.duringWrite(nil)
    index.setBroken(false)
    index.forgetLog()
    let second = launch()
    second.model.library = .loaded(sets)
    await update(second.spotlight)
    XCTAssertEqual(index.batches.map(\.written.count), [100, 50])
    XCTAssertEqual(index.items.count, 250)
  }

  func testTwoUpdatesAtOnceRunOneAfterTheOther() async throws {
    let app = launch()
    app.model.library = .loaded([try set("1", "Night session"), try set("2", "Morning session")])
    app.spotlight.update()
    app.model.library = .loaded([try set("1", "Renamed session")])
    app.spotlight.update()
    await app.spotlight.settled()
    XCTAssertEqual(
      index.batches,
      [.init(written: ["sets/1", "sets/2"]), .init(written: ["sets/1"], removed: ["sets/2"])])
    XCTAssertEqual(title("sets/1"), "Renamed session")
  }

  // MARK: - Signing out

  func testSigningOutEmptiesTheIndex() async throws {
    let app = try await filled()
    app.model.signOut()
    await app.spotlight.settled()
    XCTAssertEqual(index.ids, [])
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
  }

  func testASignOutDuringAnUpdateLeavesNothing() async throws {
    let app = launch()
    let writing = expectation(description: "the first batch is being written")
    let (signedOut, signOut) = AsyncStream<Void>.makeStream()
    index.duringWrite {
      writing.fulfill()
      for await _ in signedOut {}
    }
    app.model.library = .loaded(try (1...250).map { try set("\($0)", "Session \($0)") })
    app.spotlight.update()
    await fulfillment(of: [writing], timeout: 10)

    app.model.signOut()
    signOut.finish()
    await app.spotlight.settled()

    XCTAssertEqual(index.batches.count, 1, "no batch began after the sign-out")
    XCTAssertEqual(index.ids, [])
  }

  /// The system may ask for items again at any time, and its request waits behind the update.
  func testASignOutStopsAnUpdateWithMoreWorkBehindIt() async throws {
    let app = launch()
    let writing = expectation(description: "the first batch is being written")
    writing.assertForOverFulfill = false
    let (signedOut, signOut) = AsyncStream<Void>.makeStream()
    index.duringWrite {
      writing.fulfill()
      for await _ in signedOut {}
    }
    app.model.library = .loaded(try (1...250).map { try set("\($0)", "Session \($0)") })
    app.spotlight.update()
    await fulfillment(of: [writing], timeout: 10)
    // Runs as far as its place in the line before this returns.
    let rebuilding = Task.immediate { await app.spotlight.rebuild() }

    app.model.signOut()
    signOut.finish()
    await rebuilding.value
    await app.spotlight.settled()

    XCTAssertEqual(index.batches.count, 1, "no batch began after the sign-out")
    XCTAssertEqual(index.ids, [])
  }

  func testAClearThatFailsIsTriedAgain() async throws {
    let app = try await filled()
    index.failRemovals(Spotlight.clearTries - 1)
    app.model.signOut()
    await app.spotlight.settled()
    XCTAssertEqual(index.ids, [])
  }

  func testAClearThatKeepsFailingIsGivenUpOn() async throws {
    let app = try await filled()
    let before = index.clearTries
    index.setBroken(true)
    app.model.signOut()
    await app.spotlight.settled()
    XCTAssertEqual(index.clearTries - before, Spotlight.clearTries)
  }

  /// A phone that restarted and was not unlocked still belongs to somebody.
  func testAKeyThatCannotBeReadLeavesTheIndexAsItIs() async throws {
    _ = try await filled()
    let clears = index.clearTries
    let locked = launch(key: nil, settings: LockedSettings())
    XCTAssertTrue(locked.model.isKeyUnreadable)
    await update(locked.spotlight)
    XCTAssertEqual(index.clearTries, clears)
    XCTAssertEqual(index.batches, [])
    XCTAssertEqual(index.ids.count, 3)
  }

  func testTheNextPersonSignsInToAnEmptyIndex() async throws {
    let app = try await filled()
    app.model.signOut()
    await app.model.signIn(.code("ABCD-EFGH"))
    XCTAssertTrue(app.model.isConfigured)
    await app.spotlight.settled()
    XCTAssertEqual(index.ids, [], "before any of their own Sets has arrived")
  }

  /// Even if the clear at the sign-out never ran, the owner in the ledger tells them apart.
  func testAnotherKeyEmptiesTheIndexInTheSameRun() async throws {
    let app = try await filled()
    app.model.spotlight = nil
    app.model.signOut()
    await app.model.signIn(.code("ABCD-EFGH"))
    app.model.library = .loaded([try set("7", "Grace's session")])
    await update(app.spotlight)
    XCTAssertEqual(index.ids, ["sets/7"])
  }

  /// The app was closed before the index was emptied. Whoever opens it next, nothing is written until
  /// the old items are gone.
  func testAClearThatWasCutOffIsFinishedByTheNextLaunch() async throws {
    let first = try await filled()
    index.setBroken(true)
    first.model.signOut()
    await first.spotlight.settled()
    XCTAssertEqual(index.ids.count, 3, "the clear did not happen")

    index.setBroken(false)
    let signedOut = launch(key: nil)
    await update(signedOut.spotlight)
    XCTAssertEqual(index.ids, [])
    XCTAssertEqual(index.batches, [])
  }

  func testAnotherPersonsLaunchEmptiesAnIndexThatWasNeverCleared() async throws {
    _ = try await filled()
    let clears = index.clearCount
    let next = launch(key: "grace-key")
    next.model.library = .loaded([try set("7", "Grace's session")])

    // While the index cannot be emptied, nothing of the next Person's is put beside the old items.
    index.setBroken(true)
    await update(next.spotlight)
    XCTAssertEqual(index.batches, [])

    index.setBroken(false)
    await update(next.spotlight)
    XCTAssertEqual(index.clearCount, clears + 1)
    XCTAssertEqual(index.ids, ["sets/7"])
  }

  func testTheIndexFollowsTheModelByItself() async throws {
    let app = launch()
    let written = expectation(description: "the new Set is written")
    index.duringWrite { written.fulfill() }
    let following = Task { await app.spotlight.follow() }
    app.model.library = .loaded([try set("1", "Night session")])
    await fulfillment(of: [written], timeout: 10)
    await app.spotlight.settled()
    XCTAssertEqual(index.ids, ["sets/1"])

    app.model.signOut()
    await app.spotlight.settled()
    XCTAssertEqual(index.ids, [])
    following.cancel()
  }

  // MARK: - An index that is not there

  func testADeviceWithNoIndexIsLeftAlone() async throws {
    index.setAvailable(false)
    let app = launch()
    app.model.library = .loaded([try set("1", "Night session")])
    await update(app.spotlight)
    app.model.signOut()
    await app.spotlight.settled()
    XCTAssertEqual(index.batches, [])
    XCTAssertEqual(index.clearCount, 0)
  }

  func testALostIndexIsFilledAgainAtTheNextLaunch() async throws {
    let first = try await filled()
    guard case .loaded(let sets) = first.model.library else { return XCTFail("no library") }
    index.lose()
    let second = launch()
    second.model.library = .loaded(sets)
    second.model.playlists = .loaded([Self.drives])
    await update(second.spotlight)
    XCTAssertEqual(index.ids, ["playlists/1", "sets/1", "sets/2"])
  }

  func testTheSystemAsksForWhatItLost() async throws {
    let app = try await filled()
    index.lose()
    await app.spotlight.rebuild()
    XCTAssertEqual(index.batches, [.init(written: ["sets/1", "sets/2", "playlists/1"])])
  }

  func testARequestForLostItemsOutlivesAFailedWrite() async throws {
    let app = try await filled()
    index.duringWrite { [index] in index.setBroken(true) }
    await app.spotlight.rebuild()
    XCTAssertEqual(index.batches, [], "the write failed")

    index.duringWrite(nil)
    index.setBroken(false)
    await update(app.spotlight)
    XCTAssertEqual(index.batches, [.init(written: ["sets/1", "sets/2", "playlists/1"])])
  }

  // MARK: - A tap on a result

  private func tap(_ set: SavedSet, on model: AppModel) async throws {
    let intent = OpenSetIntent()
    intent.target = SetEntity(set)
    intent.model = model
    _ = try await intent.perform()
  }

  private func tap(_ playlist: Playlist, on model: AppModel) async throws {
    let intent = OpenPlaylistIntent()
    intent.target = PlaylistEntity(playlist)
    intent.model = model
    _ = try await intent.perform()
  }

  func testATapOpensThePageOverWhateverWasOpen() async throws {
    let app = try await filled()
    app.model.isNowPlayingOpen = true
    app.model.isShowingSettings = true

    try await tap(try set("2", "Morning session"), on: app.model)
    XCTAssertEqual(app.model.openedSetId, "2")
    XCTAssertFalse(app.model.isNowPlayingOpen)
    XCTAssertFalse(app.model.isShowingSettings)

    try await tap(Self.drives, on: app.model)
    XCTAssertEqual(app.model.destination, .playlists)
    XCTAssertEqual(app.model.openedPlaylistId, "1")
    XCTAssertNil(app.model.linkNotice)
  }

  /// A cold start with no network: the page comes from the kept library, before any answer.
  func testATapWithNoNetworkOpensFromTheKeptLibrary() async throws {
    let copies = LibraryCopyStore(directory: directory.appending(path: "library"))
    let settings = MemoryClientSettings()
    let list = "{\"sets\":[\(Self.json("1", "Night session"))]}"
    let first = launch(
      settings: settings, copies: copies,
      responder: { request in
        let path = request.url?.path() ?? ""
        if path.hasSuffix("/playlists") {
          return (200, #"{"playlists":[{"id":"1","name":"Long drives","setCount":2}]}"#)
        }
        return path.hasSuffix("/sets") ? (200, list) : (404, "{}")
      })
    await first.model.loadLibrary()
    await first.model.loadPlaylists()

    PlaybackDiagnostics.network = .init(path: .offline, expensive: false, constrained: false)
    let second = launch(settings: settings, copies: copies)
    try await tap(try set("1", "Night session"), on: second.model)
    XCTAssertEqual(second.model.openedSetId, "1")
    XCTAssertNotNil(second.model.savedSet("1"), "the page has its Set to show")
    XCTAssertNil(second.model.openedLink, "nothing is asked of the service")

    try await tap(Self.drives, on: second.model)
    XCTAssertEqual(second.model.openedPlaylistId, "1")
    XCTAssertNil(second.model.linkNotice)
  }

  func testATapWaitsForALibraryStillOnItsWay() async throws {
    let app = launch()
    app.model.library = .loading
    let page = IntentPage(model: app.model)
    async let tapped: Void = page.openSet("1")
    await Task.yield()
    app.model.library = .loaded([try set("1", "Night session")])
    await tapped
    XCTAssertEqual(app.model.openedSetId, "1")
  }

  func testATapOnWhatIsGoneSaysSo() async throws {
    let app = try await filled()
    try await tap(try set("9", "Gone session"), on: app.model)
    XCTAssertEqual(app.model.linkNotice, "That set is not in your library any more.")
    XCTAssertNil(app.model.openedSetId)

    try await tap(Playlist(id: "9", name: "Gone", setCount: 1), on: app.model)
    XCTAssertEqual(app.model.linkNotice, "That playlist is not in your library any more.")
    XCTAssertNil(app.model.openedPlaylistId)
  }

  func testATapWhileSignedOutSaysToSignIn() async throws {
    let app = launch(key: nil)
    try await tap(try set("1", "Night session"), on: app.model)
    XCTAssertEqual(app.model.linkNotice, "Sign in to Orbis first.")
    XCTAssertNil(app.model.openedSetId)
    XCTAssertNil(app.model.openedLink, "the next Person to sign in is not shown this Set")
  }
}
