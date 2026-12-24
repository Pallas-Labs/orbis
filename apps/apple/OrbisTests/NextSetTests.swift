import Foundation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// The next Set starts at the end of the one before, and the end reaches the service later, once
/// (PAL-4350).
///
/// Ways this could go wrong, written before the code:
///
/// 1. The next Set waits for the service, and iOS suspends the quiet app first.
/// 2. An end that got no answer is forgotten, at the next Set or when the app ends.
/// 3. An end whose answer was lost counts again after a restart, or ends the Set after it.
/// 4. Two ends go out in the wrong order, and the service counts only one.
/// 5. Another device changed the queue, and this one never follows it, or cuts a Set that has
///    played for minutes.
/// 6. A play a person asks for goes out before the end, which then no longer counts.
/// 7. Another device plays the Set again, and the old end stops it there.
/// 8. The next Set starts at the old place this device knows, though the service has a newer one.
/// 9. A person taps a Set while the service is silent, and waits for the held end first.
/// 10. The queue is read while an end is held, and the screens mark the Set that ended.
/// 11. A person plays the Set again whose end is held, and the queue on screen lacks it, or the old
///     end stops it.
@MainActor
final class NextSetTests: XCTestCase {
  /// The service as the stub plays it, with its own rule for an end: only the active Set's counts.
  private final class Service: @unchecked Sendable {
    private let lock = NSLock()
    private var queue = ["a", "b", "c"]
    private var active: String? = "a"
    private var places: [String: Int] = [:]
    /// When each place was heard, in Unix milliseconds.
    private var times: [String: Int] = [:]
    private var counted: [String] = []
    private var isDown = false
    private var losesEnds = false
    private var refusesEnds = false
    private var isSilent = false

    func goDown() { lock.withLock { isDown = true } }
    /// An end lands, and no answer comes back.
    func loseEnds() { lock.withLock { losesEnds = true } }
    /// No end lands, and all else works.
    func refuseEnds() { lock.withLock { refusesEnds = true } }
    /// How long a silent service holds its answers. The app gives a request up after 15 s, so a play
    /// that waits for one ends no sooner than this.
    static let silence = 14.0
    /// A read of the queue and an end get no answer for `silence` seconds.
    func goSilent() { lock.withLock { isSilent = true } }
    func recover() {
      lock.withLock { (isDown, losesEnds, refusesEnds, isSilent) = (false, false, false, false) }
    }
    func wait(for request: URLRequest) -> TimeInterval {
      let isHeld = ["/queue", "/queue/completion"].contains(request.url?.path() ?? "")
      return lock.withLock { isSilent && isHeld } ? Self.silence : 0
    }
    /// Another device changes the queue or a place.
    func change(queue ids: [String], active id: String?) {
      lock.withLock { (queue, active) = (ids, id) }
    }
    func save(_ id: String, _ seconds: Int) {
      lock.withLock { (places[id], times[id]) = (seconds, Self.now) }
    }
    private static var now: Int { Int(Date.now.timeIntervalSince1970 * 1000) }
    /// The Sets whose end counted, in order.
    var ends: [String] { lock.withLock { counted } }
    func place(of id: String) -> Int? { lock.withLock { places[id] } }
    var activeId: String? { lock.withLock { active } }

    func answer(_ request: URLRequest) -> (Int, String) {
      lock.withLock {
        guard !isDown else { return (503, "{}") }
        let path = request.url?.path() ?? ""
        let fields =
          request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) }
          as? [String: Any] ?? [:]
        let named = fields["setId"] as? String ?? fields["id"] as? String
        switch (request.httpMethod, path) {
        case ("POST", "/queue/completion") where refusesEnds: return (503, "{}")
        case ("POST", "/queue/completion"):
          if let named, named == active, let at = queue.firstIndex(of: named) {
            active = at + 1 < queue.count ? queue[at + 1] : nil
            queue.remove(at: at)
            (places[named], times[named]) = (0, Self.now)
            counted.append(named)
          }
          return losesEnds ? (503, "{}") : (200, queueBody)
        case ("PUT", "/queue/active"):
          if let named {
            if let at = queue.firstIndex(of: named) {
              queue.removeFirst(at)
            } else {
              queue = [named] + queue.drop { $0 != active }.dropFirst()
            }
            active = named
          }
          return (200, queueBody)
        case (_, "/queue"): return (200, queueBody)
        case (_, "/sets"):
          return (200, "{\"sets\":[\(["a", "b", "c", "x"].map(set).joined(separator: ","))]}")
        default:
          let parts = path.split(separator: "/").map(String.init)
          guard parts.first == "sets", parts.count > 1 else { return (200, "{}") }
          if parts.last == "position", let seconds = fields["seconds"] as? Int {
            let heard = min(fields["savedAt"] as? Int ?? Self.now, Self.now)
            if heard >= times[parts[1]] ?? 0 { (places[parts[1]], times[parts[1]]) = (seconds, heard) }
          }
          return (200, set(parts[1]))
        }
      }
    }

    private var queueBody: String {
      let id = active.map { "\"\($0)\"" } ?? "null"
      let entries = queue.map(set).joined(separator: ",")
      return "{\"queue\":{\"activeSetId\":\(id),\"entries\":[\(entries)]}}"
    }

    private func set(_ id: String) -> String {
      let time = times[id].map { "\"playbackPositionSavedAt\":\($0)," } ?? ""
      return """
        {\(time)"id":"\(id)","url":"https://www.youtube.com/watch?v=\(id)abcdefghij","title":"Set \(id)",
        "source":"youtube","tags":[],"createdAt":"2026-01-01T00:00:00.000Z","creator":null,
        "artworkUrl":null,"durationSeconds":5400,"metadataState":"enriched",
        "downloadState":"ready","playlistIds":[],"playbackPositionSeconds":\(places[id] ?? 0),
        "listenCount":0,"finishCount":0,"lastListenedAt":null}
        """
    }
  }

  private let service = Service()
  private var engine: FakeEngine?
  /// Whether a new engine waits for its data, as a stream does. Else it sounds at once.
  private var isBuffering = false
  private var awake: [Bool] = []
  private var directory = URL.temporaryDirectory
  private var store = LibraryCopyStore(directory: URL.temporaryDirectory)

  override func setUp() async throws {
    directory = URL.temporaryDirectory.appending(path: "orbis-next-\(UUID().uuidString)")
    store = LibraryCopyStore(directory: directory)
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: directory)
  }

  /// A launch: a new model over what is on the disk. One try for each end, so a test that takes the
  /// service away does not wait for the others.
  private func launch() throws -> AppModel {
    let client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
      session: StubProtocol.session(
        responder: { [service] in service.answer($0) },
        holding: { [service] in service.wait(for: $0) }, clock: { .now }))
    let player = AudioPlayer(
      session: OwnSession().session,
      engines: { [unowned self] set in
        let made = FakeEngine(source: set.source)
        made.waiting = isBuffering
        engine = made
        return made
      })
    let model = AppModel(
      client: client, settings: MemoryClientSettings(), player: player, copies: store)
    model.stayAwake = { [unowned self] in awake.append($0) }
    model.queueStore.completionWaits = []
    return model
  }

  private func launchPlaying(_ id: String = "a") async throws -> AppModel {
    let model = try launch()
    await model.playSet(id)
    try await sound(id, in: model)
    await settle("the start is not saved") { self.awake.last == false }
    return model
  }

  private func sound(_ id: String, in model: AppModel) async throws {
    let engine = try XCTUnwrap(engine)
    engine.waiting = false
    engine.ready(duration: 5400)
    engine.send(.timeControlChanged)
    await settle("\(id) does not sound") {
      model.audioPlayer.currentSetId == id && model.audioPlayer.state == .playing
    }
  }

  /// Plays the Set in the player to its end, and waits until every request about it is over.
  private func end(_ model: AppModel, then next: String?) async throws {
    let engine = try XCTUnwrap(engine)
    awake = []
    engine.time = 5400
    engine.send(.ended)
    await settle("\(next ?? "nothing") does not follow") {
      model.audioPlayer.currentSetId == next && self.awake.last == false
    }
  }

  /// Waits less than the first tick, so what it waits for did not come from one.
  private func settle(
    _ message: String, file: StaticString = #filePath, line: UInt = #line, _ holds: () -> Bool
  ) async {
    let deadline = ContinuousClock.now + .seconds(3)
    while !holds(), ContinuousClock.now < deadline { await Task.yield() }
    XCTAssertTrue(holds(), message, file: file, line: line)
  }

  func testTheNextSetStartsWithNoServiceAndTheEndGoesOutLater() async throws {
    let model = try await launchPlaying()
    service.goDown()

    // Failure 1.
    try await end(model, then: "b")
    try await sound("b", in: model)
    XCTAssertNil(model.setFailure, "the next Set plays, so there is nothing to tell")
    XCTAssertEqual(service.ends, [])

    // Failure 2.
    service.recover()
    await model.readFirstScreens()
    XCTAssertEqual(service.ends, ["a"])
    XCTAssertEqual(service.activeId, "b")
    XCTAssertEqual(model.audioPlayer.state, .playing, "the answer cut the Set that plays")
    model.audioPlayer.stop()
  }

  func testTwoEndsGoOutInOrderAfterARestartAndCountOnce() async throws {
    let model = try await launchPlaying()
    service.goDown()
    try await end(model, then: "b")
    try await sound("b", in: model)
    try await end(model, then: "c")
    model.audioPlayer.stop()

    // Failures 2 and 4.
    service.recover()
    let next = try launch()
    await next.readFirstScreens()
    XCTAssertEqual(service.ends, ["a", "b"])
    XCTAssertEqual(service.activeId, "c")
    XCTAssertNil(next.audioPlayer.currentSetId, "a launch must start nothing")
    guard case .loaded(let queue) = next.queueStore.state else { return XCTFail("no queue") }
    XCTAssertEqual(queue.entries.map(\.id), ["c"])

    await next.readFirstScreens()
    XCTAssertEqual(service.ends, ["a", "b"])
  }

  func testAnEndWhoseAnswerWasLostCountsOnceAndEndsNothingElse() async throws {
    let model = try await launchPlaying()

    // Failure 3.
    service.loseEnds()
    try await end(model, then: "b")
    XCTAssertEqual(service.ends, ["a"])
    model.audioPlayer.stop()

    service.recover()
    let next = try launch()
    await next.readFirstScreens()
    XCTAssertEqual(service.ends, ["a"])
    XCTAssertEqual(service.activeId, "b")
    XCTAssertEqual(service.place(of: "a"), 0, "the end went out again")
  }

  func testAQueueAnotherDeviceChangedIsFollowedAtOnceButCutsNoSetLater() async throws {
    let model = try await launchPlaying()
    service.change(queue: ["a", "x", "b"], active: "a")

    // Failure 5.
    try await end(model, then: "x")
    model.audioPlayer.stop()

    let later = try await launchPlaying()
    later.followsServiceFor = .zero
    service.change(queue: ["a", "x", "b"], active: "a")
    try await end(later, then: "b")
    await settle("the end did not land") { self.service.activeId == "x" }
    XCTAssertEqual(later.audioPlayer.currentSetId, "b")
    guard case .loaded(let queue) = later.queueStore.state else { return XCTFail("no queue") }
    XCTAssertEqual(queue.activeSetId, "x", "the queue on show must be the service's")
    XCTAssertEqual(
      queue.entries.map(\.id).filter { later.isPlayingNow($0, in: queue) }, ["b"],
      "the queue must mark the Set that sounds")
    later.audioPlayer.stop()
  }

  func testAnEndGoesOutBeforeAPlayThatWouldUndoIt() async throws {
    let model = try await launchPlaying()
    service.goDown()
    try await end(model, then: "b")
    try await sound("b", in: model)

    // Failure 6.
    service.recover()
    await model.playSet("x")
    XCTAssertEqual(service.ends, ["a"])
    XCTAssertEqual(service.activeId, "x")
    XCTAssertEqual(model.audioPlayer.currentSetId, "x")
    model.audioPlayer.stop()
  }

  func testATapWithASilentServiceDoesNotWaitForTheHeldEnd() async throws {
    let model = try await launchPlaying()
    model.queueStore.endsBeforePlay = .milliseconds(200)
    service.goDown()
    try await end(model, then: "b")
    try await sound("b", in: model)

    // Failure 9.
    service.recover()
    service.goSilent()
    let tapped = ContinuousClock.now
    await model.playSet("x")
    XCTAssertLessThan(
      ContinuousClock.now - tapped, .seconds(Service.silence), "the tap waited for the end")
    XCTAssertEqual(model.audioPlayer.currentSetId, "x")
    model.audioPlayer.stop()

    service.recover()
    await model.readFirstScreens()
    XCTAssertEqual(service.activeId, "x", "the old end came after the play")
  }

  func testASetPlayedAgainWhileItsEndIsHeldIsShownAndGoesOn() async throws {
    let model = try await launchPlaying()
    service.refuseEnds()
    try await end(model, then: "b")
    try await sound("b", in: model)

    // Failure 11.
    await model.playSet("a")
    XCTAssertEqual(model.audioPlayer.currentSetId, "a")
    guard case .loaded(let queue) = model.queueStore.state else { return XCTFail("no queue") }
    XCTAssertEqual(queue.activeSetId, "a")
    XCTAssertEqual(queue.entries.map(\.id), ["a", "b", "c"])

    service.recover()
    await model.readFirstScreens()
    XCTAssertEqual(service.ends, [])
    XCTAssertEqual(service.activeId, "a", "the old end stopped the new play")
    model.audioPlayer.stop()
  }

  func testARefreshWithAHeldEndKeepsTheMarkOnTheSetThatPlays() async throws {
    let model = try await launchPlaying()
    service.refuseEnds()
    try await end(model, then: "b")
    try await sound("b", in: model)

    // Failure 10.
    await model.readFirstScreens()
    XCTAssertEqual(service.activeId, "a", "the end must still be held")
    guard case .loaded(let queue) = model.queueStore.state else { return XCTFail("no queue") }
    XCTAssertEqual(queue.entries.map(\.id), ["b", "c"])
    XCTAssertEqual(queue.activeSetId, "b")
    XCTAssertTrue(model.isPlayingNow("b", in: queue))
    model.audioPlayer.stop()
  }

  func testAnOldEndDoesNotStopTheSetWhereAnotherDevicePlaysItAgain() async throws {
    let model = try await launchPlaying()
    service.goDown()
    try await end(model, then: "b")
    model.audioPlayer.stop()

    // Failure 7.
    service.recover()
    service.save("a", 1200)
    let next = try launch()
    await next.readFirstScreens()
    XCTAssertEqual(service.ends, [])
    XCTAssertEqual(service.activeId, "a")
  }

  func testTheNextSetStartsAtTheServicesPlaceWhenThatIsNewer() async throws {
    let model = try await launchPlaying()
    service.save("b", 1500)
    isBuffering = true

    // Failure 8: the queue on this device says 0. The answer comes before the Set sounds.
    try await end(model, then: "b")
    try await sound("b", in: model)
    XCTAssertEqual(engine?.time, 1500)
    model.audioPlayer.stop()
  }
}
