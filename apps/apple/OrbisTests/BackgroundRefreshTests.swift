#if os(iOS)
  import Foundation
  import OrbisKitTesting
  import XCTest

  @testable import Orbis
  @testable import OrbisDesign
  @testable import OrbisKit

  /// What a wake-up in the background reads and keeps, and what it leaves alone. iOS itself is not
  /// here: its scheduler refuses every request on a simulator, so a closure stands in for it.
  @MainActor
  final class BackgroundRefreshTests: XCTestCase {
    /// What reached iOS, the service and the cover provider, in order.
    private final class Log: @unchecked Sendable {
      private let lock = NSLock()
      private var entries: [String] = []
      func add(_ entry: String) { lock.withLock { entries.append(entry) } }
      var all: [String] { lock.withLock { entries } }
      var reads: [String] { all.filter { $0.hasPrefix("GET /") }.sorted() }
      var libraryReads: Int { all.filter { $0 == "GET /sets" }.count }
      var covers: [String] { all.filter { $0.hasPrefix("cover ") } }
    }

    private typealias Network = PlaybackDiagnostics.NetworkState
    private static let wifi = Network(path: .wifi, expensive: false, constrained: false)
    private static let mobile = Network(path: .cellular, expensive: true, constrained: false)
    private static let lowData = Network(path: .wifi, expensive: false, constrained: true)
    private static let lists = [
      "GET /collections", "GET /heavy-rotation", "GET /playlists", "GET /queue", "GET /sets",
    ]
    private nonisolated static let picture =
      Data(
        base64Encoded:
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
      ) ?? Data()

    private var log = Log()
    private var directory = URL.temporaryDirectory
    private var copies = LibraryCopyStore(directory: URL.temporaryDirectory)

    override func setUp() async throws {
      log = Log()
      directory = URL.temporaryDirectory.appending(path: "orbis-refresh-\(UUID().uuidString)")
      copies = LibraryCopyStore(directory: directory.appending(path: "library"))
    }

    override func tearDown() async throws {
      PlaybackDiagnostics.network = nil
      PlaybackDiagnostics.isCarPlayConnected = false
      try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - The service, the covers and iOS

    /// Set `id` was saved on day `id`, so the highest is the newest.
    private nonisolated static func set(_ id: Int, title: String) -> String {
      Fixtures.savedSet(title: title, tags: [], downloadState: "ready")
        .replacingOccurrences(of: "\"id\":\"1\"", with: "\"id\":\"\(id)\"")
        .replacingOccurrences(of: "2026-01-01T", with: String(format: "2026-01-%02dT", id))
        .replacingOccurrences(of: "\"artworkUrl\":null", with: "\"artworkUrl\":\"\(cover(id))\"")
    }

    private nonisolated static func cover(_ id: Int) -> String {
      "https://images.example.test/\(id).png"
    }

    /// The first `refusals` reads of the library answer 503.
    private func session(
      title: String = "Newer title", sets: Int = 1, artwork: Bool = true, refusals: Int = 0,
      holding: @Sendable @escaping (URLRequest) -> TimeInterval = { _ in 0 }
    ) -> URLSession {
      let bodies = (1...sets).map { id in
        let set = Self.set(id, title: title)
        return artwork ? set : set.replacingOccurrences(of: "\"\(Self.cover(id))\"", with: "null")
      }
      let list = bodies.joined(separator: ",")
      let first = bodies[0]
      return StubProtocol.session(
        responder: { [log] request in
          let path = request.url?.path().replacingOccurrences(of: "/api/", with: "/") ?? ""
          log.add("\(request.httpMethod ?? "") \(path)")
          if path == "/sets", log.libraryReads <= refusals { return (503, "{}") }
          return switch path {
          case "/sets", "/heavy-rotation": (200, "{\"sets\":[\(list)]}")
          case "/playlists": (200, #"{"playlists":[]}"#)
          case "/collections": (200, #"{"collections":[]}"#)
          case "/queue", "/queue/active":
            (200, "{\"queue\":{\"activeSetId\":\"1\",\"entries\":[\(first)]}}")
          case "/sets/1/position": (200, first)
          default: (404, "{}")
          }
        }, holding: holding)
    }

    private func coverStore(
      fetch: @escaping @Sendable () async -> Void = {}
    ) -> ArtworkStore {
      ArtworkStore(directory: directory.appending(path: "covers"), capacity: 1_000_000) { [log] url in
        log.add("cover \(url.deletingPathExtension().lastPathComponent)")
        await fetch()
        return (Self.picture, URLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil))
      }
    }

    private var scheduler: BackgroundRefresh.Scheduler {
      .init(book: { [log] _ in log.add("book") }, cancel: { [log] in log.add("cancel") })
    }

    private func launch(_ session: URLSession, key: String? = "ada-key") -> AppModel {
      let settings = MemoryClientSettings()
      settings.store(deviceToken: key)
      return AppModel(settings: settings, session: session, copies: copies)
    }

    /// Gives `model` a refresh over `network`, as `AppModel` makes its own over the real one.
    private func refresh(
      _ model: AppModel, over network: PlaybackDiagnostics.NetworkState?, covers: ArtworkStore? = nil,
      scheduler: BackgroundRefresh.Scheduler? = nil
    ) -> BackgroundRefresh {
      let refresh = BackgroundRefresh(
        model: model, scheduler: scheduler ?? self.scheduler, network: { network },
        covers: covers ?? coverStore())
      model.backgroundRefresh = refresh
      return refresh
    }

    /// A device that opened the library once, so it holds a copy.
    private func openOnce() async {
      await launch(session(title: "Older title")).readFirstScreens()
      log = Log()
    }

    private func titles(_ model: AppModel) -> [String]? {
      guard case .loaded(let sets) = model.library else { return nil }
      return sets.map(\.title)
    }

    /// What the next launch opens on, before it asks for anything.
    private var keptTitles: [String]? { titles(launch(session())) }

    // MARK: - Booking

    func testSignedOutBooksAndReadsNothing() async {
      let model = launch(session(), key: nil)

      await refresh(model, over: Self.wifi).wake()

      XCTAssertEqual(log.all, [])
    }

    func testTheNextWakeUpIsBookedBeforeTheWork() async {
      let model = launch(session())

      await refresh(model, over: Self.wifi).wake()

      XCTAssertEqual(log.all.first, "book")
      XCTAssertEqual(log.all.filter { $0 == "book" }.count, 1)
      XCTAssertEqual(log.reads, Self.lists)
    }

    func testAWakeUpIsAtLeastFourHoursAway() async {
      let model = launch(session())
      let earliest = expectation(description: "booked")
      let soonest = Date.now + 4 * 60 * 60
      let refresh = refresh(
        model, over: Self.wifi,
        scheduler: .init(
          book: { date in
            XCTAssertGreaterThanOrEqual(date, soonest)
            XCTAssertLessThan(date, soonest + 60)
            earliest.fulfill()
          }, cancel: {}))

      await refresh.scheduleNext()

      await fulfillment(of: [earliest], timeout: 1)
    }

    /// Background App Refresh is off, or this is a simulator.
    func testARefusedBookingChangesNothingAndIsNotTriedAgain() async {
      let model = launch(session())
      let refresh = refresh(
        model, over: Self.wifi,
        scheduler: .init(
          book: { [log] _ in
            log.add("book")
            throw URLError(.unknown)
          }, cancel: {}))

      await refresh.wake()

      XCTAssertEqual(log.all.filter { $0 == "book" }.count, 1)
      XCTAssertEqual(titles(model), ["Newer title"])
      XCTAssertNil(model.linkNotice)
    }

    func testSigningOutCancelsTheRequest() async {
      let model = launch(session())
      let refresh = refresh(model, over: Self.wifi)
      await refresh.scheduleNext()

      model.signOut()

      XCTAssertEqual(log.all, ["book", "cancel"])
    }

    /// iOS may take a while to accept a request.
    func testARequestAcceptedAfterASignOutIsCancelled() async {
      let model = launch(session())
      let refresh = refresh(
        model, over: Self.wifi,
        scheduler: .init(
          book: { [log] _ in
            await model.signOut()
            log.add("book")
          }, cancel: { [log] in log.add("cancel") }))

      await refresh.scheduleNext()

      XCTAssertEqual(log.all, ["cancel", "book", "cancel"])
    }

    // MARK: - The network

    func testWhatEachNetworkAllows() {
      typealias Reads = BackgroundRefresh.Reads
      func reads(_ path: Network.Path, expensive: Bool = false, constrained: Bool = false) -> Reads {
        BackgroundRefresh.reads(
          over: .init(path: path, expensive: expensive, constrained: constrained))
      }
      XCTAssertEqual(reads(.wifi), .listsAndCovers)
      XCTAssertEqual(reads(.wired), .listsAndCovers)
      XCTAssertEqual(reads(.wifi, expensive: true), .lists, "another phone's hotspot")
      XCTAssertEqual(reads(.cellular, expensive: true), .lists)
      XCTAssertEqual(reads(.cellular), .lists)
      XCTAssertEqual(reads(.other), .lists)
      XCTAssertEqual(reads(.wifi, constrained: true), .nothing)
      XCTAssertEqual(reads(.cellular, expensive: true, constrained: true), .nothing)
      XCTAssertEqual(reads(.offline), .nothing)
    }

    func testLowDataModeReadsNothing() async {
      let model = launch(session())

      await refresh(model, over: Self.lowData).run()

      XCTAssertEqual(log.all, [])
    }

    func testMobileDataReadsTheListsAndNoCovers() async {
      await openOnce()
      let model = launch(session())

      await refresh(model, over: Self.mobile).run()

      XCTAssertEqual(log.reads, Self.lists)
      XCTAssertEqual(log.covers, [])
      XCTAssertEqual(keptTitles, ["Newer title"], "the next launch opens on what the wake-up read")
    }

    func testWiFiFetchesTheNewestMissingCoversUpToTheLimit() async throws {
      let covers = coverStore()
      for id in [30, 28] {
        _ = try await covers.data(for: try XCTUnwrap(URL(string: Self.cover(id))))
      }
      log = Log()
      let model = launch(session(sets: 30))
      let store = coverStore()

      await refresh(model, over: Self.wifi, covers: store).run()

      let expected = ([29] + (9...27)).map { "cover \($0)" }
      XCTAssertEqual(expected.count, BackgroundRefresh.coverLimit)
      XCTAssertEqual(log.covers.sorted(), expected.sorted())
    }

    // MARK: - Stopping

    /// The service takes each request and never answers, until iOS says the time is up.
    func testAStoppedWakeUpKeepsTheOldCopy() async {
      await openOnce()
      let started = expectation(description: "every read is out")
      started.expectedFulfillmentCount = 5
      let model = launch(
        session(holding: { _ in
          started.fulfill()
          return 3600
        }))
      let refresh = refresh(model, over: Self.wifi)
      let work = Task { await refresh.run() }
      await fulfillment(of: [started], timeout: 10)

      work.cancel()
      await work.value

      XCTAssertEqual(titles(model), ["Older title"])
      XCTAssertNil(model.libraryNotice)
      XCTAssertEqual(log.covers, [])
      XCTAssertEqual(keptTitles, ["Older title"])
    }

    /// With no copy to show, the stopped read must not leave a spinner that no later read replaces.
    func testAWindowAfterAStoppedFirstReadStillLoads() async {
      let started = expectation(description: "every read is out")
      started.expectedFulfillmentCount = 5
      let model = launch(
        session(holding: { _ in
          started.fulfill()
          return 3600
        }))
      let refresh = refresh(model, over: Self.wifi)
      let work = Task { await refresh.run() }
      await fulfillment(of: [started], timeout: 10)
      work.cancel()
      await work.value
      XCTAssertEqual(model.library, .idle)

      _ = session(title: "Read again")
      await model.readFirstScreens()

      XCTAssertEqual(titles(model), ["Read again"])
    }

    // MARK: - Reads that overlap

    /// Holds every wait for someone else's read until the test opens the gate.
    private func holdWaits(of model: AppModel, count: Int) -> (
      waiting: XCTestExpectation, open: AsyncStream<Void>.Continuation
    ) {
      let (stream, open) = AsyncStream<Void>.makeStream()
      let gate = Task { for await _ in stream {} }
      let waiting = expectation(description: "\(count) waiting for the read that is out")
      waiting.expectedFulfillmentCount = count
      waiting.assertForOverFulfill = false
      model.sleep = { _ in
        waiting.fulfill()
        await gate.value
        try Task.checkCancellation()
      }
      return (waiting, open)
    }

    /// iOS can stop the wake-up under a window that opened meanwhile, so the window reads for itself.
    func testAWindowThatOpensDuringAWakeUpGetsItsOwnRead() async {
      await openOnce()
      let started = expectation(description: "the wake-up's reads are out")
      started.expectedFulfillmentCount = 5
      let model = launch(
        session(holding: { _ in
          started.fulfill()
          return 3600
        }))
      let refresh = refresh(model, over: Self.wifi)
      let work = Task { await refresh.run() }
      await fulfillment(of: [started], timeout: 10)
      let (waiting, open) = holdWaits(of: model, count: 1)
      _ = session(title: "Newest title")

      let window = Task { await model.readFirstScreens() }
      await fulfillment(of: [waiting], timeout: 10)
      XCTAssertEqual(log.libraryReads, 1, "the window waits for the wake-up")
      work.cancel()
      await work.value
      open.finish()
      await window.value

      XCTAssertEqual(titles(model), ["Newest title"])
    }

    func testEveryoneWhoWaitedForAWakeUpSharesOneRead() async {
      await openOnce()
      let model = launch(session(refusals: 1))
      await model.readFirstScreens()
      XCTAssertNotNil(model.libraryNotice, "a change of network reads again only after a failure")
      log = Log()
      let started = expectation(description: "the wake-up's reads are out")
      started.expectedFulfillmentCount = 5
      _ = session(holding: { _ in
        started.fulfill()
        return 3600
      })
      let refresh = refresh(model, over: Self.wifi)
      let work = Task { await refresh.run() }
      await fulfillment(of: [started], timeout: 10)
      let (waiting, open) = holdWaits(of: model, count: 3)
      // Held, so that the read is still out when each of the others comes to share it.
      _ = session(title: "Newest title", holding: { _ in 0.5 })

      let window = Task { await model.readFirstScreens() }
      let car = Task { await model.readFirstScreens() }
      let network = Task { await model.networkChanged(to: Self.wifi) }
      await fulfillment(of: [waiting], timeout: 10)
      work.cancel()
      await work.value
      open.finish()
      for waiter in [window, car, network] { await waiter.value }

      XCTAssertEqual(log.libraryReads, 2, "the wake-up's, and one for the three")
      XCTAssertEqual(titles(model), ["Newest title"])
    }

    func testAWakeUpThatJoinsAWindowsFailingReadGetsAnother() async {
      await openOnce()
      let started = expectation(description: "the window's reads are out")
      started.expectedFulfillmentCount = 5
      started.assertForOverFulfill = false
      let model = launch(
        session(
          refusals: 1,
          holding: { _ in
            started.fulfill()
            return 1
          }))
      let refresh = refresh(model, over: Self.mobile)
      let (waiting, open) = holdWaits(of: model, count: 1)
      let window = Task { await model.readFirstScreens() }
      await fulfillment(of: [started], timeout: 10)

      let work = Task { await refresh.run() }
      await fulfillment(of: [waiting], timeout: 10)
      XCTAssertEqual(titles(model), ["Older title"], "the window's read is still out")
      await window.value
      open.finish()
      await work.value

      XCTAssertEqual(log.libraryReads, 2)
      XCTAssertEqual(titles(model), ["Newer title"])
      XCTAssertNil(model.libraryNotice)
    }

    // MARK: - What counts as opening the app

    private func openings(_ model: AppModel) throws -> [PlaybackDiagnostics.AppOpenedEvent] {
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      let report = try decoder.decode(
        PlaybackDiagnostics.Report.self, from: Data(model.audioPlayer.playbackReport().utf8))
      return report.entries.compactMap { entry in
        guard case .appOpened(let event) = entry.event else { return nil }
        return event
      }
    }

    /// The system can name the network before or after iOS hands the app its wake-up.
    func testAWakeUpIsNotAnOpeningAndThePersonWhoComesLaterReturns() async throws {
      for isNetworkFirst in [true, false] {
        await openOnce()
        let model = launch(session())
        let refresh = refresh(model, over: Self.wifi)
        if isNetworkFirst { await model.networkChanged(to: Self.wifi) }
        await refresh.wake()
        if !isNetworkFirst { await model.networkChanged(to: Self.wifi) }
        XCTAssertEqual(try openings(model), [], "nobody opened it")

        model.openedByPerson()
        model.openedByPerson()

        let warm = PlaybackDiagnostics.AppOpenedEvent(
          start: .warm, key: .found, librarySource: .network, msToLibrary: .init(0))
        XCTAssertEqual(try openings(model), [warm])

        await refresh.wake()
        model.openedByPerson(returning: true)
        XCTAssertEqual(try openings(model), [warm, warm], "a wake-up between two visits adds nothing")
      }
    }

    /// A window that iOS built for the wake-up can also have seen the background.
    func testAReturningWindowAfterAWakeUpIsOneOpening() async throws {
      await openOnce()
      let model = launch(session())
      await model.networkChanged(to: Self.wifi)
      await refresh(model, over: Self.lowData).wake()

      model.openedByPerson(returning: true)

      XCTAssertEqual(try openings(model).map(\.start), [.warm])
      XCTAssertEqual(try openings(model).map(\.librarySource), [.disk])
    }

    /// With nothing kept, the library first arrives after the person does. The launch was still the
    /// wake-up's.
    func testALibraryThatArrivesAfterThePersonAddsNoColdOpening() async throws {
      let model = launch(session())
      await model.networkChanged(to: Self.wifi)
      await refresh(model, over: Self.lowData).wake()

      model.openedByPerson()
      await model.readFirstScreens()

      XCTAssertEqual(titles(model), ["Newer title"])
      XCTAssertEqual(try openings(model).map(\.start), [.warm])
    }

    /// The window and the car both say so through `openedByPerson`.
    func testALaunchByAPersonIsColdWithItsTimeFromTheLaunch() async throws {
      await openOnce()
      let launched = ContinuousClock.now
      let model = launch(session())
      let launchMs = (ContinuousClock.now - launched) / .milliseconds(1)
      await model.networkChanged(to: Self.wifi)
      XCTAssertEqual(try openings(model), [])

      model.openedByPerson()
      model.openedByPerson(returning: true)

      let opened = try openings(model)
      XCTAssertEqual(opened.map(\.start), [.cold, .warm])
      XCTAssertEqual(opened.map(\.librarySource), [.disk, .disk])
      let ms = try XCTUnwrap(opened.first?.msToLibrary?.value)
      XCTAssertLessThanOrEqual(ms, launchMs, "the wait for the window is not in it")
    }

    // MARK: - Stopping while a cover is out

    /// A cover's address that never answers must not hold up the end of the wake-up.
    func testAStoppedWakeUpDoesNotWaitForACover() async {
      let (gate, open) = AsyncStream<Void>.makeStream()
      let started = expectation(description: "the cover was asked for")
      let model = launch(session())
      let covers = coverStore {
        started.fulfill()
        for await _ in gate {}
      }
      let refresh = refresh(model, over: Self.wifi, covers: covers)
      let ended = expectation(description: "the wake-up ended")
      let work = Task {
        await refresh.run()
        ended.fulfill()
      }
      await fulfillment(of: [started], timeout: 10)

      work.cancel()

      await fulfillment(of: [ended], timeout: 5)
      XCTAssertEqual(titles(model), ["Newer title"], "lists that arrived whole stay")
      open.finish()
    }

    // MARK: - Signing out

    func testAnAnswerAfterASignOutIsNotKept() async {
      await openOnce()
      let started = expectation(description: "every read is out")
      started.expectedFulfillmentCount = 5
      let model = launch(
        session(holding: { _ in
          started.fulfill()
          return 0.5
        }))
      let refresh = refresh(model, over: Self.wifi)
      let work = Task { await refresh.run() }
      await fulfillment(of: [started], timeout: 10)

      model.signOut()
      await work.value

      XCTAssertEqual(model.library, .idle)
      XCTAssertEqual(log.covers, [])
      XCTAssertNil(keptTitles)
    }

    func testACoverThatLandsAfterASignOutIsNotKept() async throws {
      let (gate, open) = AsyncStream<Void>.makeStream()
      let started = expectation(description: "the cover was asked for")
      let model = launch(session())
      let covers = coverStore {
        started.fulfill()
        for await _ in gate {}
      }
      let refresh = refresh(model, over: Self.wifi, covers: covers)
      let work = Task { await refresh.run() }
      await fulfillment(of: [started], timeout: 10)

      model.signOut()
      open.finish()
      await work.value

      let url = try XCTUnwrap(URL(string: Self.cover(1)))
      // The files go just after, off the main thread.
      let deadline = ContinuousClock.now + .seconds(5)
      var isGone = false
      while !isGone, ContinuousClock.now < deadline {
        isGone = await covers.missing(from: [url], limit: 1) == [url]
        await Task.yield()
      }
      XCTAssertTrue(isGone, "a cover outlived the sign-out")
    }

    // MARK: - Playback

    func testAPlayingSetIsLeftAlone() async throws {
      var engines: [FakeEngine] = []
      let player = AudioPlayer(
        session: OwnSession().session,
        engines: { set in
          let engine = FakeEngine(source: set.source)
          engines.append(engine)
          return engine
        })
      let client = OrbisClient(
        address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "ada-key",
        session: session(artwork: false))
      let model = AppModel(client: client, settings: MemoryClientSettings(), player: player)
      let refresh = refresh(model, over: Self.wifi)
      // Straight into the player: `playSet` would also start the 5-second position reports.
      let set = try JSONDecoder().decode(
        SavedSet.self, from: Data(Fixtures.savedSet(title: "Newer title", tags: [], downloadState: "ready").utf8))
      player.play(set: set, baseURL: client.address, token: "ada-key")
      let engine = try XCTUnwrap(engines.last)
      engine.ready(duration: 5400)
      // The start reports its place once.
      let deadline = ContinuousClock.now + .seconds(5)
      while !log.all.contains("PUT /sets/1/position"), ContinuousClock.now < deadline {
        await Task.yield()
      }
      XCTAssertEqual(player.state, .playing)
      engine.time = 642
      engine.send(.tick)
      let before = log.all.count

      await refresh.run()

      // The app sends its playback diagnostics on a timer of its own.
      let sent = log.all.dropFirst(before).filter { !$0.hasSuffix("/diagnostics/playback") }
      XCTAssertEqual(sent.sorted(), Self.lists, "it only reads")
      XCTAssertEqual(player.state, .playing)
      XCTAssertEqual(player.currentSetId, "1")
      XCTAssertEqual(player.elapsed, 642)
      XCTAssertTrue(engine.playing)
      XCTAssertFalse(engine.invalidated)
      XCTAssertEqual(engines.count, 1)
      guard case .loaded(let queue) = model.queue else { return XCTFail("the queue stays") }
      XCTAssertEqual(queue.activeSetId, "1")
    }
  }
#endif
