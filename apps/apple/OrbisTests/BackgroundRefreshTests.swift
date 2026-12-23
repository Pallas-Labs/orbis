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

    private func session(
      title: String = "Newer title", sets: Int = 1, artwork: Bool = true,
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
      _ = session(title: "Newest title")

      let window = Task { await model.readFirstScreens() }
      await Task.yield()
      work.cancel()
      await window.value

      XCTAssertEqual(titles(model), ["Newest title"])
    }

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
      await model.playSet("1")
      let engine = try XCTUnwrap(engines.last)
      engine.ready(duration: 5400)
      // The start reports its place once. After that only the wake-up is at work.
      let deadline = ContinuousClock.now + .seconds(5)
      while !log.all.contains("PUT /sets/1/position"), ContinuousClock.now < deadline {
        await Task.yield()
      }
      XCTAssertEqual(player.state, .playing)
      engine.time = 642
      engine.send(.tick)
      let before = log.all.count

      await refresh.run()

      let sent = log.all.dropFirst(before)
      XCTAssertEqual(sent.filter { !$0.hasPrefix("GET /") && !$0.hasPrefix("cover ") }, [])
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
