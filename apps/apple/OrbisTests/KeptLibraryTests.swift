import Foundation
import OrbisDesign
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// A launch opens on the library this device kept, and the service's answers replace it. Each
/// test is one way that can go wrong: a wait before anything shows, reads one after another, a
/// failed read that empties the screen, an old answer that undoes an edit, and a copy that outlives
/// its Person.
@MainActor
final class KeptLibraryTests: XCTestCase {
  /// The service as the stub plays it: each read's body, by path, and every request in order.
  private final class Service: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String: String] = [:]
    private var requests: [String] = []
    private var status = 200

    init(title: String = "Night session", tags: [String] = ["techno"]) {
      show(title: title, tags: tags)
    }

    func show(title: String, tags: [String] = ["techno"]) {
      let set = Fixtures.savedSet(title: title, tags: tags, downloadState: "ready")
      lock.withLock {
        bodies = [
          "/sets": "{\"sets\":[\(set)]}",
          "/sets/1": set,
          "/heavy-rotation": "{\"sets\":[\(set)]}",
          "/playlists": #"{"playlists":[{"id":"p1","name":"Long drives","setCount":4}]}"#,
          "/queue": "{\"queue\":{\"activeSetId\":\"1\",\"entries\":[\(set)]}}",
          "/collections":
            #"{"collections":[{"id":"k1","name":"Long ones","range":"year","minimumMinutes":60}]}"#,
          "/sign-in/code": #"{"key":"grace-key","person":{"id":"p2","username":"grace"}}"#,
        ]
      }
    }

    func fail(with status: Int) { lock.withLock { self.status = status } }
    func recover() { lock.withLock { status = 200 } }
    var log: [String] { lock.withLock { requests } }

    /// The route, without the address's own `/api`.
    static func path(_ request: URLRequest) -> String {
      let path = request.url?.path() ?? ""
      return path.hasPrefix("/api/") ? String(path.dropFirst(4)) : path
    }

    func answer(_ request: URLRequest) -> (Int, String) {
      let path = Self.path(request)
      return lock.withLock {
        requests.append("\(request.httpMethod ?? "") \(path)")
        guard status == 200 else { return (status, "{}") }
        // A change to the Set's title or Tags answers with the Set.
        return bodies[path.hasPrefix("/sets/1/") ? "/sets/1" : path].map { (200, $0) } ?? (404, "{}")
      }
    }
  }

  private static let firstScreens = [
    "GET /collections", "GET /heavy-rotation", "GET /playlists", "GET /queue", "GET /sets",
  ]
  private static let wifi = PlaybackDiagnostics.NetworkState(
    path: .wifi, expensive: false, constrained: false)
  private static let offline = PlaybackDiagnostics.NetworkState(
    path: .offline, expensive: false, constrained: false)

  private var directory = URL.temporaryDirectory
  /// One store for every launch in a test: its read waits for the writes asked for before it.
  private var store = LibraryCopyStore(directory: URL.temporaryDirectory)

  override func setUp() async throws {
    directory = URL.temporaryDirectory.appending(path: "orbis-kept-\(UUID().uuidString)")
    store = LibraryCopyStore(directory: directory)
  }

  override func tearDown() async throws {
    PlaybackDiagnostics.network = nil
    PlaybackDiagnostics.isCarPlayConnected = false
    try? FileManager.default.removeItem(at: directory)
  }

  private func settings(key: String = "ada-key") -> MemoryClientSettings {
    let settings = MemoryClientSettings()
    settings.store(deviceToken: key)
    return settings
  }

  /// A launch: a new model over what is on the disk.
  private func launch(
    _ service: Service, settings: (any ClientSettingsStore)? = nil,
    holding: @Sendable @escaping (URLRequest) -> TimeInterval = { _ in 0 }
  ) -> AppModel {
    AppModel(
      settings: settings ?? self.settings(),
      session: StubProtocol.session(responder: { service.answer($0) }, holding: holding),
      copies: store)
  }

  /// A device that opened the library once, so the next launch has a copy.
  private func openOnce(_ service: Service = Service()) async {
    let model = launch(service)
    await model.readFirstScreens()
    XCTAssertNotNil(titles(model), "the first launch reads the library")
  }

  private var file: URL { directory.appending(path: "library.json") }

  private func titles(_ model: AppModel) -> [String]? {
    guard case .loaded(let sets) = model.library else { return nil }
    return sets.map(\.title)
  }

  func testALaunchShowsTheKeptLibraryBeforeAnyRequest() async {
    await openOnce()
    let service = Service(title: "Newer title")

    let model = launch(service)

    XCTAssertEqual(service.log, [], "nothing was asked of the service yet")
    XCTAssertEqual(titles(model), ["Night session"])
    XCTAssertEqual(model.heavyRotation.map(\.title), ["Night session"])
    XCTAssertEqual(model.playlistItems.map(\.name), ["Long drives"])
    XCTAssertEqual(model.collectionItems.map(\.name), ["Long ones"])
    guard case .loaded(let queue) = model.queue else { return XCTFail("the queue was kept too") }
    XCTAssertEqual(queue.activeSetId, "1")
    XCTAssertEqual(CarPlayCatalog(model: model).library, .ready)
    XCTAssertFalse(model.hasReadLibrary)

    await model.readFirstScreens()

    XCTAssertEqual(titles(model), ["Newer title"], "the service's answer replaces the copy")
    XCTAssertEqual(service.log.sorted(), Self.firstScreens, "showing a copy sends nothing back")
  }

  func testTheFiveReadsStartTogether() async {
    let service = Service()
    let started = expectation(description: "every read is out")
    started.expectedFulfillmentCount = 5
    let model = AppModel(
      settings: settings(),
      session: StubProtocol.session(
        responder: { request in
          defer { started.fulfill() }
          return service.answer(request)
        }, holding: { _ in 1 }))

    async let opened: Void = model.readFirstScreens()
    await fulfillment(of: [started], timeout: 10)
    XCTAssertFalse(model.hasReadLibrary, "no read waited for another's answer")
    // The car asks while the phone's reads are out, and shares them.
    await model.readFirstScreens()
    await opened

    XCTAssertEqual(service.log.sorted(), Self.firstScreens)
    XCTAssertEqual(titles(model), ["Night session"])
  }

  /// The window becomes active while the launch's reads are out. The shelf has no place to show a
  /// failure, so a read that fails then has to be tried again, or Home goes without it.
  func testAShelfThatFailedIsReadAgainForTheWindowThatAskedMeanwhile() async {
    let service = Service()
    let model = AppModel(
      settings: settings(),
      session: StubProtocol.session(
        responder: { request in
          let answer = service.answer(request)
          guard Service.path(request) == "/heavy-rotation" else { return answer }
          let reads = service.log.filter { $0 == "GET /heavy-rotation" }.count
          return reads == 1 ? (503, "{}") : answer
        }, holding: { _ in 0.5 }))

    async let opened: Void = model.readFirstScreens()
    while service.log.isEmpty { await Task.yield() }
    await model.readFirstScreens()
    await opened

    XCTAssertEqual(model.heavyRotation.map(\.title), ["Night session"])
  }

  func testAFailedReadKeepsTheCopyAndSaysSoQuietly() async {
    await openOnce()
    let service = Service()
    service.fail(with: 503)
    let model = launch(service)

    await model.readFirstScreens()

    XCTAssertEqual(titles(model), ["Night session"])
    XCTAssertEqual(model.playlistItems.count, 1)
    XCTAssertEqual(model.collectionItems.count, 1)
    if case .loaded = model.queue {} else { XCTFail("the kept queue stays") }
    XCTAssertEqual(model.libraryNotice, OrbisError.server(status: 503, message: "").failure().title)

    service.recover()
    await model.networkChanged(to: Self.wifi)

    XCTAssertTrue(model.hasReadLibrary, "a network that comes back reads the library again")
    XCTAssertNil(model.libraryNotice)
  }

  func testNoNetworkSaysOfflineAtOnceAndOnlyOverACopy() async {
    await openOnce()
    let model = launch(Service())
    XCTAssertNil(model.libraryNotice, "nothing is known about the network yet")

    await model.networkChanged(to: Self.offline)

    XCTAssertEqual(model.libraryNotice, "Offline")
  }

  /// The service sends everything but the Collections, which never come.
  private nonisolated static func withoutCollections(_ request: URLRequest) -> TimeInterval {
    Service.path(request) == "/collections" ? 3600 : 0
  }

  /// The Collections are drawn before the Playlists, so late ones would push every Playlist along.
  /// Ones that never come must not hide the Playlists.
  func testNewPlaylistsWaitASecondAtMostForCollectionsThatNeverAnswer() async {
    let service = Service()
    let reads: Set = ["/collections", "/playlists", "/sets"]
    let started = expectation(description: "every read is out at once")
    started.expectedFulfillmentCount = reads.count
    started.assertForOverFulfill = false
    let model = AppModel(
      settings: settings(),
      session: StubProtocol.session(
        responder: { request in
          defer { if reads.contains(Service.path(request)) { started.fulfill() } }
          return service.answer(request)
        }, holding: Self.withoutCollections), copies: store)
    model.sleep = { XCTAssertEqual($0, .seconds(1)) }
    async let page: Void = model.readPlaylistsPage()
    await fulfillment(of: [started], timeout: 10)
    await model.loadPlaylists()
    XCTAssertEqual(model.playlistItems.map(\.name), ["Long drives"])
    XCTAssertTrue(model.isWaitingForCollections)

    await model.waitForCollections()

    XCTAssertTrue(isWaiting(model.collections))
    XCTAssertFalse(model.isWaitingForCollections)

    // Ends the read that would otherwise wait out the test.
    model.signOut()
    await page
  }

  func testKeptPlaylistsNeverWaitForTheCollections() async {
    await launch(Service()).loadPlaylists()
    let model = launch(Service(), holding: Self.withoutCollections)
    XCTAssertEqual(model.playlistItems.map(\.name), ["Long drives"])
    async let collections: Void = model.loadCollections()
    await model.loadPlaylists()

    XCTAssertTrue(isWaiting(model.collections))
    XCTAssertFalse(model.isWaitingForCollections)

    model.signOut()
    await collections
  }

  func testADeviceWithNoCopyStillShowsTheFailure() async {
    let service = Service()
    service.fail(with: 503)
    let model = launch(service)

    await model.readFirstScreens()

    guard case .failed = model.library else { return XCTFail("there is nothing else to show") }
    XCTAssertNil(model.libraryNotice)
  }

  private func isWaiting<Value>(_ loadable: Loadable<Value>) -> Bool {
    if case .loading = loadable { true } else { false }
  }

  private func hasFailed<Value>(_ loadable: Loadable<Value>) -> Bool {
    if case .failed = loadable { true } else { false }
  }

  /// With nothing kept and no network, the requests wait for a connection. The screens say so at
  /// once, and an answer that still comes replaces what they say.
  func testNoCopyAndNoNetworkSaysSoWhileTheReadsStillWait() async {
    let service = Service()
    let started = expectation(description: "every read is out")
    started.expectedFulfillmentCount = 5
    let model = AppModel(
      settings: settings(),
      session: StubProtocol.session(
        responder: { request in
          defer { started.fulfill() }
          return service.answer(request)
        }, holding: { _ in 0.5 }), copies: store)
    async let opened: Void = model.readFirstScreens()
    await fulfillment(of: [started], timeout: 10)
    XCTAssertTrue(isWaiting(model.library))

    await model.networkChanged(to: Self.offline)

    XCTAssertTrue(hasFailed(model.library))
    XCTAssertTrue(hasFailed(model.playlists))
    XCTAssertTrue(hasFailed(model.collections))
    XCTAssertEqual(
      CarPlayCatalog(model: model).library,
      .failed(OrbisError.unreachable.failure(at: model.serviceAddress)))

    await opened
    XCTAssertEqual(titles(model), ["Night session"], "the read that waited still answers")
    XCTAssertEqual(model.playlistItems.count, 1)
    XCTAssertEqual(model.collectionItems.count, 1)
  }

  func testTryingAgainWithNoNetworkNeverGoesBackToASpinner() async {
    let service = Service()
    let readIsOut = expectation(description: "the read is out")
    let model = AppModel(
      settings: settings(),
      session: StubProtocol.session(
        responder: { request in
          defer { if Service.path(request) == "/sets" { readIsOut.fulfill() } }
          return service.answer(request)
        }, holding: { _ in 0.5 }), copies: store)
    await model.networkChanged(to: Self.offline)

    async let retried: Void = model.loadLibrary()
    await fulfillment(of: [readIsOut], timeout: 10)

    XCTAssertTrue(hasFailed(model.library))
    await retried
    XCTAssertEqual(titles(model), ["Night session"])
  }

  /// The waiting read gave up before the network came back.
  func testANetworkThatComesBackReadsALibraryThatNeverLoaded() async {
    let service = Service()
    service.fail(with: 503)
    let model = launch(service)
    await model.readFirstScreens()
    XCTAssertTrue(hasFailed(model.library))
    service.recover()

    await model.networkChanged(to: Self.wifi)

    XCTAssertEqual(titles(model), ["Night session"])
  }

  func testADamagedCopyIsNoCopy() async throws {
    await openOnce()
    XCTAssertNotNil(titles(launch(Service())), "the copy is on the disk")
    try Data("{\"version\":".utf8).write(to: file)

    let model = launch(Service(title: "Newer title"))

    XCTAssertEqual(model.library, .idle)
    await model.readFirstScreens()
    XCTAssertEqual(titles(model), ["Newer title"])
  }

  /// The first read left before the edit and answers after it, with the old title.
  func testAnEditMadeWhileTheFirstReadIsOutSurvivesIt() async {
    await openOnce()
    let service = Service()
    let readIsOut = expectation(description: "the first read is out")
    readIsOut.assertForOverFulfill = false
    let model = AppModel(
      settings: settings(),
      session: StubProtocol.session(
        responder: { request in
          let isRead = request.httpMethod == "GET"
          if !isRead { service.show(title: "Renamed here") }
          defer { if isRead, Service.path(request) == "/sets" { readIsOut.fulfill() } }
          return service.answer(request)
        },
        holding: { $0.httpMethod == "GET" && Service.path($0) == "/sets" ? 0.5 : 0 }),
      copies: store)

    async let opened: Void = model.readFirstScreens()
    await fulfillment(of: [readIsOut], timeout: 10)
    await model.rename("1", to: "Renamed here")
    XCTAssertFalse(model.hasReadLibrary, "the old answer has not arrived yet")
    XCTAssertEqual(titles(model), ["Renamed here"])
    await opened

    XCTAssertEqual(titles(model), ["Renamed here"])
    XCTAssertEqual(service.log.count { $0 == "GET /sets" }, 2, "the older answer is read again")
  }

  /// A Tags change sends the whole list. Built on the copy, it would take back a Tag another
  /// device added since.
  func testATagAddedOverTheCopyKeepsWhatAnotherDeviceAdded() async throws {
    await openOnce()
    let service = Service(tags: ["techno", "live"])
    let model = launch(service)

    await model.replaceTags("1", with: ["techno", "house"])

    let body = try XCTUnwrap(StubProtocol.lastBody)
    let sent = try JSONDecoder().decode([String: [String]].self, from: body)
    XCTAssertEqual(sent["tags"], ["techno", "live", "house"])
  }

  func testAWholeListChangeIsRefusedWhileTheServiceCannotBeRead() async {
    await openOnce()
    let service = Service()
    service.fail(with: 503)
    let model = launch(service)

    await model.replaceTags("1", with: ["techno", "house"])

    XCTAssertNotNil(model.setFailure)
    XCTAssertEqual(service.log.filter { !$0.hasPrefix("GET") }, [], "the copy is never sent as news")
  }

  func testSigningOutLeavesNoFileBehindEvenWithReadsOut() async {
    await openOnce()
    let service = Service()
    let started = expectation(description: "every read is out")
    started.expectedFulfillmentCount = 5
    let model = AppModel(
      settings: settings(),
      session: StubProtocol.session(
        responder: { request in
          defer { started.fulfill() }
          return service.answer(request)
        }, holding: { _ in 0.5 }),
      copies: store)
    async let opened: Void = model.readFirstScreens()
    await fulfillment(of: [started], timeout: 10)

    model.signOut()
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path()))
    await opened

    XCTAssertEqual(model.library, .idle)
    XCTAssertEqual(model.heavyRotation, [])
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path()), "no late answer is kept")
    XCTAssertEqual(launch(Service()).library, .idle, "the next launch has no copy")
  }

  /// The read's answer comes after the sign-out, and the session may store it.
  func testAnAnswerAfterSigningOutIsNotLeftInTheCache() async throws {
    let service = Service()
    let started = expectation(description: "every read is out")
    started.expectedFulfillmentCount = 5
    let session = StubProtocol.session(
      responder: { request in
        defer { if Service.path(request) != "/later" { started.fulfill() } }
        return Service.path(request) == "/later" ? (200, "{}") : service.answer(request)
      }, holding: { Service.path($0) == "/later" ? 1 : 0.5 }, storesAnswers: true)
    let model = AppModel(settings: settings(), session: session, copies: store)
    let address = try XCTUnwrap(model.client?.address)
    async let opened: Void = model.readFirstScreens()
    await fulfillment(of: [started], timeout: 10)

    model.signOut()
    await opened
    // Answered after the reads would have been, so nothing of theirs is still to come. The cache
    // holding it shows that this session does store answers.
    let later = URLRequest(url: address.appending(path: "later"))
    _ = try await session.data(for: later)

    let cache = try XCTUnwrap(session.configuration.urlCache)
    XCTAssertNotNil(cache.cachedResponse(for: later))
    for path in ["sets", "playlists", "queue", "collections", "heavy-rotation"] {
      let request = URLRequest(url: address.appending(path: path))
      XCTAssertNil(cache.cachedResponse(for: request), "\(path) was stored after the sign-out")
    }
  }

  /// The cover's address is a file that is then removed, so only a kept copy can answer for it.
  func testSigningOutForgetsTheKeptCovers() async throws {
    await openOnce()
    let model = launch(Service())
    let cover = FileManager.default.temporaryDirectory.appending(path: "cover-\(UUID()).png")
    let png =
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJ"
      + "RU5ErkJggg=="
    let picture = try XCTUnwrap(Data(base64Encoded: png))
    try picture.write(to: cover)
    _ = try await ArtworkStore.shared.data(for: cover)
    try FileManager.default.removeItem(at: cover)
    let kept = try await ArtworkStore.shared.data(for: cover)
    XCTAssertEqual(kept, picture)

    model.signOut()

    // The files go just after, off the main thread.
    let deadline = ContinuousClock.now + .seconds(5)
    var left = kept
    while left != nil, ContinuousClock.now < deadline {
      left = try? await ArtworkStore.shared.data(for: cover)
      await Task.yield()
    }
    XCTAssertNil(left, "a kept cover outlived the sign-out")
  }

  func testSigningInAsSomeoneElseNeverShowsTheLastLibrary() async {
    await openOnce()
    XCTAssertEqual(launch(Service(), settings: settings(key: "grace-key")).library, .idle)

    await openOnce()
    let model = launch(Service(title: "Grace's"))
    model.signOut()
    await model.signIn(.code("ABCD-EFGH"))

    XCTAssertEqual(model.client?.token, "grace-key")
    XCTAssertEqual(titles(model), ["Grace's"])
  }

  /// A service holding three Sets and one Playlist, whose members a test can change.
  private final class PlaylistService: @unchecked Sendable {
    private let lock = NSLock()
    private var members: [String]
    private var isDown = false
    private var puts: [[String]] = []

    init(members: [String]) { self.members = members }

    func goDown() { lock.withLock { isDown = true } }
    var sent: [[String]] { lock.withLock { puts } }

    private static func list(_ ids: [String]) -> String {
      let set = Fixtures.savedSet(title: "Night session", tags: [], downloadState: "ready")
      let sets = ids.map {
        set.replacingOccurrences(of: "\"id\":\"1\"", with: "\"id\":\"\($0)\"")
      }
      return "{\"sets\":[\(sets.joined(separator: ","))]}"
    }

    func answer(_ request: URLRequest) -> (Int, String) {
      lock.withLock {
        guard !isDown else { return (503, "{}") }
        switch Service.path(request) {
        case "/sets":
          return (200, Self.list(request.url?.query() == nil ? ["1", "2", "3", "4"] : members))
        case "/playlists":
          return (200, #"{"playlists":[{"id":"p1","name":"Long drives","setCount":2}]}"#)
        case "/playlists/p1/sets":
          let body = request.httpBody ?? Data()
          members = (try? JSONDecoder().decode([String: [String]].self, from: body))?["setIds"] ?? []
          puts.append(members)
          return (200, Self.list(members))
        default: return (404, "{}")
        }
      }
    }
  }

  private func launch(_ service: PlaylistService) -> AppModel {
    AppModel(
      settings: settings(), session: StubProtocol.session(responder: { service.answer($0) }),
      copies: store)
  }

  /// A device that opened the Playlist once, while it held Sets 2 and 1.
  private func openPlaylistOnce() async {
    let model = launch(PlaylistService(members: ["2", "1"]))
    await model.readFirstScreens()
    model.openPlaylist("p1")
    await model.loadPlaylistMembers("p1")
  }

  private func memberIds(_ members: Loadable<[SavedSet]>) -> [String]? {
    guard case .loaded(let sets) = members else { return nil }
    return sets.map(\.id)
  }

  func testAPlaylistOpenedBeforeOpensOnItsKeptSetsAndAFailedReadKeepsThem() async {
    await openPlaylistOnce()
    let service = PlaylistService(members: [])
    service.goDown()
    let model = launch(service)

    model.openPlaylist("p1")
    XCTAssertEqual(memberIds(model.playlistMembers), ["2", "1"], "before any request")
    await model.loadPlaylistMembers("p1")

    XCTAssertEqual(memberIds(model.playlistMembers), ["2", "1"])
    let inTheCar = await model.playlistSets("p1")
    XCTAssertEqual(memberIds(inTheCar), ["2", "1"])
    model.openPlaylist("p2")
    XCTAssertEqual(model.playlistMembers, .idle, "a Playlist never read has no members to show")
  }

  /// A weak signal: the system says there is a network, the service takes each request, and no
  /// answer comes. Nothing this device kept may wait for one.
  func testAServiceThatNeverAnswersHoldsUpNothingThatWasKept() async throws {
    let first = Service()
    let once = launch(first)
    await once.readFirstScreens()
    once.openPlaylist("p1")
    await once.loadPlaylistMembers("p1")

    let service = Service()
    let started = expectation(description: "every read is out")
    started.expectedFulfillmentCount = 6
    let session = StubProtocol.session(
      responder: { request in
        defer { started.fulfill() }
        return service.answer(request)
      }, holding: { _ in 3600 })
    let model = AppModel(settings: settings(), session: session, copies: store)
    await model.networkChanged(to: Self.wifi)
    async let opened: Void = model.readFirstScreens()
    model.openPlaylist("p1")
    async let refreshed: Void = model.loadPlaylistMembers("p1")
    await fulfillment(of: [started], timeout: 10)

    XCTAssertFalse(model.hasReadLibrary)
    XCTAssertEqual(titles(model), ["Night session"])
    XCTAssertEqual(memberIds(model.playlistMembers), ["1"])
    model.showTag("techno")
    XCTAssertEqual(memberIds(model.visibleSets), ["1"])
    model.showTag("ambient")
    XCTAssertEqual(memberIds(model.visibleSets), [])
    // The car's tabs, and what its lists open on.
    let car = CarPlayCatalog(model: model)
    XCTAssertEqual(car.library, .ready)
    XCTAssertEqual(car.playlistsStatus, .ready)
    XCTAssertEqual(car.sets.map(\.id), ["1"])
    XCTAssertEqual(model.lastMembers("p1")?.map(\.id), ["1"])
    XCTAssertEqual(memberIds(model.rotationSets[.month] ?? .idle), ["1"])

    // Ends the reads that would otherwise wait out the test.
    model.signOut()
    _ = await (opened, refreshed)
  }

  /// The library's read works and the Playlist's does not, so only the Playlist's page says so.
  func testAPlaylistWhoseRefreshFailedSaysSoOnItsOwnPage() async {
    await openPlaylistOnce()
    let service = PlaylistService(members: ["2", "1"])
    let model = launch(service)
    await model.readFirstScreens()
    model.openPlaylist("p1")
    XCTAssertNil(model.playlistNotice)
    service.goDown()

    await model.loadPlaylistMembers("p1")

    XCTAssertEqual(
      model.playlistNotice, OrbisError.server(status: 503, message: "").failure().title)
    XCTAssertNil(model.libraryNotice)
    model.openPlaylist("p1")
    XCTAssertNil(model.playlistNotice, "a page opened again has not failed yet")
  }

  /// A Playlist change sends every member. Built on the copy, it would take back what another
  /// device changed since.
  func testAMemberChangeOverTheCopyKeepsWhatAnotherDeviceChanged() async {
    await openPlaylistOnce()
    // Another device removed 1 and added 3.
    let service = PlaylistService(members: ["2", "3"])
    let model = launch(service)
    model.openPlaylist("p1")

    await model.addSetToPlaylist("p1", setId: "4")

    XCTAssertEqual(service.sent, [["2", "4", "3"]])
    XCTAssertEqual(memberIds(model.playlistMembers), ["2", "4", "3"])
  }

  func testAMemberChangeIsRefusedWhileTheServiceCannotBeRead() async {
    await openPlaylistOnce()
    let service = PlaylistService(members: ["2", "3"])
    service.goDown()
    let model = launch(service)
    model.openPlaylist("p1")

    await model.addSetToPlaylist("p1", setId: "4")

    XCTAssertNotNil(model.playlistFailure)
    XCTAssertEqual(memberIds(model.playlistMembers), ["2", "1"])
  }

  /// CarPlay can start Orbis before the iPhone was unlocked once. The copy waits for the key.
  func testTheCopyShowsOnceALockedKeyIsReadable() async {
    await openOnce()
    let service = Service()
    service.fail(with: 503)
    let locked = LockedSettings()
    let model = launch(service, settings: locked)
    XCTAssertEqual(CarPlayCatalog(model: model).library, .keyNotReadable)

    locked.storedKey = .key("ada-key")
    await model.readKeyAgain()

    XCTAssertEqual(titles(model), ["Night session"])
    XCTAssertEqual(CarPlayCatalog(model: model).library, .ready)
  }

  /// An opening is recorded once the network is named, so its snapshot carries it.
  func testAnOpeningSaysWhereTheLibraryCameFrom() async throws {
    await openOnce()
    PlaybackDiagnostics.isCarPlayConnected = true
    let model = launch(Service())
    XCTAssertEqual(try openings(model).count, 0)

    await model.networkChanged(to: Self.wifi)
    await model.readFirstScreens()
    model.openedByPerson(returning: true)

    let entries = try openings(model)
    XCTAssertEqual(entries.map(\.event.start), [.cold, .warm])
    XCTAssertEqual(entries.map(\.event.librarySource), [.disk, .network])
    XCTAssertEqual(entries.map(\.event.key), [.found, .found])
    XCTAssertNotNil(entries.first?.event.msToLibrary?.value)
    XCTAssertEqual(entries.map(\.snapshot.network), [Self.wifi, Self.wifi])
    XCTAssertEqual(entries.map(\.snapshot.carPlay), [true, true])
  }

  private func openings(
    _ model: AppModel
  ) throws -> [(event: PlaybackDiagnostics.AppOpenedEvent, snapshot: PlaybackDiagnostics.Snapshot)] {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let report = try decoder.decode(
      PlaybackDiagnostics.Report.self, from: Data(model.audioPlayer.playbackReport().utf8))
    return report.entries.compactMap { entry in
      guard case .appOpened(let event) = entry.event else { return nil }
      return (event, entry.snapshot)
    }
  }
}

/// A device whose key the keychain will not hand over until the test says so.
@MainActor
private final class LockedSettings: ClientSettingsStore {
  var storedKey: StoredKey = .notReadable
  let ownKey: String? = nil
  var isKeyLent = false

  @discardableResult
  func store(deviceToken newToken: String?) -> Bool {
    storedKey = newToken.map(StoredKey.key) ?? .absent
    return true
  }
}
