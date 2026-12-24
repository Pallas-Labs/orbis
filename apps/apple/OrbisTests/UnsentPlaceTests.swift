import Foundation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// Where a Set went quiet reaches the service at once, or later without undoing another device
/// (PAL-4352).
///
/// Ways this could go wrong, written before the code:
///
/// 1. A pause waits for the 5 s tick, and iOS suspends the app before it.
/// 2. A pause goes out at once, but nothing keeps the app awake for its answer.
/// 3. A pause that got no answer is forgotten when the app ends.
/// 4. It is sent after a wake or a restart over a newer place from another device.
/// 5. The service holds a place this device sent and heard no answer to, and the later one is
///    dropped as if another device had saved that.
/// 6. A play before the late send starts at the service's old place.
/// 7. A resume that a pause dropped before the sound sends the old place over a newer one.
/// 8. A Set moved while it is paused waits for the tick too.
/// 9. A Set plays on after an unsent pause, its later place lands without an answer, and the pause
///    is sent over it.
/// 10. A place this device heard later is dropped, because another device saved one before it.
/// 11. A pause goes over the place another device saved between the read and the send, or the resume
///     after it stays at the pause.
/// 12. An older service, which keeps no time, gets an old place over a newer one.
/// 13. Another device plays the Set further and then plays another one, which takes the Set out of
///     the queue, and the resume here stays at the pause (PAL-4589).
/// 14. That resume asks for the Set only once the queue has answered, and the two requests outlast
///     its wait.
@MainActor
final class UnsentPlaceTests: XCTestCase {
  /// The service as the stub plays it: the one place it holds, and each place sent to it.
  private final class Service: @unchecked Sendable {
    private let lock = NSLock()
    private var held = 600
    /// When the held place was heard, in Unix milliseconds.
    private var heldAt = Service.now - 60_000
    private var keepsTimes = true
    private var isQueued = true
    private var holdsQueue = false
    private var readsOfSet = 0
    private var savedBeforeNext: Int?
    private var isDown = false
    private var losesAnswers = false
    private var places: [Int] = []

    private static var now: Int { Int(Date.now.timeIntervalSince1970 * 1000) }

    /// Another device saves a place, `ago` seconds before now.
    func save(_ seconds: Int, ago: Int = 0) {
      lock.withLock { (held, heldAt) = (seconds, Self.now - ago * 1000) }
    }
    /// Another device saves a place just before the next one from here lands.
    func saveBeforeNext(_ seconds: Int) { lock.withLock { savedBeforeNext = seconds } }
    /// The service of before PAL-4361: it takes every place, and says no time.
    func forgetTimes() { lock.withLock { keepsTimes = false } }
    /// Another device plays another Set, which takes this one out of the queue.
    func leaveQueue() { lock.withLock { isQueued = false } }
    /// The queue's answer stays away for longer than a test waits.
    func holdQueue() { lock.withLock { holdsQueue = true } }
    func hold(_ request: URLRequest) -> TimeInterval {
      lock.withLock { holdsQueue && request.url?.path() == "/queue" ? 5 : 0 }
    }
    /// How many times the Set itself was read.
    var setReads: Int { lock.withLock { readsOfSet } }
    func goDown() { lock.withLock { isDown = true } }
    /// What it is sent lands, and no answer comes back.
    func loseAnswers() { lock.withLock { losesAnswers = true } }
    func recover() { lock.withLock { (isDown, losesAnswers) = (false, false) } }
    var place: Int { lock.withLock { held } }
    /// Every place sent, also one that failed.
    var sent: [Int] { lock.withLock { places } }

    func answer(_ request: URLRequest) -> (Int, String) {
      lock.withLock {
        let path = request.url?.path() ?? ""
        let isPlace = request.httpMethod == "PUT" && path == "/sets/a/position"
        if isPlace, let body = request.httpBody,
          let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
          let seconds = fields["seconds"] as? Int
        {
          places.append(seconds)
          if !isDown {
            if let other = savedBeforeNext { (held, heldAt, savedBeforeNext) = (other, Self.now + 1000, nil) }
            let heard = min(fields["savedAt"] as? Int ?? Self.now, Self.now)
            if !keepsTimes || heard >= heldAt { (held, heldAt) = (seconds, heard) }
          }
        }
        if path == "/sets/a", request.httpMethod == "GET" { readsOfSet += 1 }
        if isDown || (losesAnswers && isPlace) { return (503, "{}") }
        let time = keepsTimes ? "\"playbackPositionSavedAt\":\(heldAt)," : ""
        let set = """
          {\(time)"id":"a","url":"https://www.youtube.com/watch?v=aabcdefghij","title":"Set a",
          "source":"youtube","tags":[],"createdAt":"2026-01-01T00:00:00.000Z","creator":null,
          "artworkUrl":null,"durationSeconds":5400,"metadataState":"enriched",
          "downloadState":"ready","playlistIds":[],"playbackPositionSeconds":\(held),
          "listenCount":0,"finishCount":0,"lastListenedAt":null}
          """
        return switch path {
        case "/queue" where !isQueued: (200, "{\"queue\":{\"activeSetId\":null,\"entries\":[]}}")
        case "/queue", "/queue/active":
          (200, "{\"queue\":{\"activeSetId\":\"a\",\"entries\":[\(set)]}}")
        case "/sets/a", "/sets/a/position": (200, set)
        case "/sets": (200, "{\"sets\":[\(set)]}")
        default: (200, "{}")
        }
      }
    }
  }

  private let service = Service()
  private var engine: FakeEngine?
  private var awake: [Bool] = []
  private var directory = URL.temporaryDirectory
  private var store = LibraryCopyStore(directory: URL.temporaryDirectory)

  override func setUp() async throws {
    directory = URL.temporaryDirectory.appending(path: "orbis-place-\(UUID().uuidString)")
    store = LibraryCopyStore(directory: directory)
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: directory)
  }

  /// A launch: a new model over what is on the disk.
  private func launch() throws -> AppModel {
    let client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
      session: StubProtocol.session(
        responder: { [service] in service.answer($0) }, holding: { [service] in service.hold($0) },
        clock: { .now }))
    let player = AudioPlayer(
      session: OwnSession().session,
      engines: { [unowned self] set in
        let made = FakeEngine(source: set.source)
        engine = made
        return made
      })
    let model = AppModel(
      client: client, settings: MemoryClientSettings(), player: player, copies: store)
    model.stayAwake = { [unowned self] in awake.append($0) }
    return model
  }

  /// A launch whose Set plays, with its start saved.
  private func launchPlaying() async throws -> AppModel {
    let model = try launch()
    await model.playSet("a")
    try XCTUnwrap(engine).ready(duration: 5400)
    await settle("the start is not saved") {
      model.audioPlayer.state == .playing && self.awake.last == false
    }
    return model
  }

  /// Waits less than the first tick, so what it waits for did not come from one.
  private func settle(
    _ message: String, file: StaticString = #filePath, line: UInt = #line, _ holds: () -> Bool
  ) async {
    let deadline = ContinuousClock.now + .seconds(3)
    while !holds(), ContinuousClock.now < deadline { await Task.yield() }
    XCTAssertTrue(holds(), message, file: file, line: line)
  }

  /// Plays to `seconds` and pauses there while the service is down, as in a dead stretch.
  private func pauseUnsent(_ model: AppModel, at seconds: TimeInterval) async throws {
    service.goDown()
    try XCTUnwrap(engine).time = seconds
    model.audioPlayer.pause()
    await settle("the pause was not sent at once") {
      self.service.sent.last == Int(seconds) && self.awake.last == false
    }
  }

  func testAPauseGoesOutAtOnceAndTheAppStaysAwakeForIt() async throws {
    let model = try await launchPlaying()
    awake = []

    // Failures 1 and 2.
    try XCTUnwrap(engine).time = 702
    model.audioPlayer.pause()
    XCTAssertEqual(awake, [true], "the app may be suspended before the pause is saved")
    await settle("the pause waited for the tick") { self.service.place == 702 }
    await settle("the app is held awake after the answer") { self.awake == [true, false] }

    // Failure 8.
    model.audioPlayer.seek(to: 1500)
    await settle("the move waited for the tick") { self.service.place == 1500 }
    model.audioPlayer.stop()
  }

  func testAPauseCutOffByASuspensionGoesOutAfterARestart() async throws {
    let model = try await launchPlaying()
    try await pauseUnsent(model, at: 702)
    model.audioPlayer.stop()

    // Failure 3.
    service.recover()
    let next = try launch()
    await next.readFirstScreens()
    XCTAssertEqual(service.place, 702, "the place was lost with the app")

    let sent = service.sent
    await next.readFirstScreens()
    XCTAssertEqual(service.sent, sent, "a confirmed place went out again")
  }

  func testANewerPlaceFromAnotherDeviceWinsAfterAWakeAndARestart() async throws {
    let model = try await launchPlaying()
    try await pauseUnsent(model, at: 702)
    let sent = service.sent

    // Failure 4: the same app wakes, then a new one starts.
    service.recover()
    service.save(2400)
    let next = try launch()
    await model.readFirstScreens()
    await next.readFirstScreens()
    XCTAssertEqual(service.place, 2400, "an old place went over a newer one")
    XCTAssertEqual(service.sent, sent)

    // The Set in the player moves to the newer place before it sounds.
    model.audioPlayer.resume()
    await settle("the resume kept the old place") { self.engine?.time == 2400 }
    model.audioPlayer.stop()
  }

  func testAPlaceHeardHereAfterAnotherDevicesStillGoesOut() async throws {
    let model = try await launchPlaying()
    try await pauseUnsent(model, at: 702)

    // Failure 10.
    service.recover()
    service.save(2400, ago: 30)
    await model.readFirstScreens()
    XCTAssertEqual(service.place, 702, "the later place was dropped")
    model.audioPlayer.stop()
  }

  func testAPauseRefusedForALaterPlaceLeavesTheResumeToFindIt() async throws {
    let model = try await launchPlaying()

    // Failure 11. The service's clock runs a little ahead of what this device makes of it.
    service.saveBeforeNext(2400)
    try XCTUnwrap(engine).time = 702
    model.audioPlayer.pause()
    await settle("the pause was not sent") {
      self.service.sent.last == 702 && self.awake.last == false
    }
    XCTAssertEqual(service.place, 2400, "the pause went over the later place")

    model.audioPlayer.resume()
    await settle("the resume stayed at the pause") { self.engine?.time == 2400 }
    model.audioPlayer.stop()
  }

  func testAResumeOfASetThatLeftTheQueueFindsTheLaterPlace() async throws {
    let model = try await launchPlaying()
    try XCTUnwrap(engine).time = 702
    model.audioPlayer.pause()
    await settle("the pause was not saved") { self.service.place == 702 && self.awake.last == false }

    // Failure 13.
    service.save(2400)
    service.leaveQueue()
    let sent = service.sent.count
    model.audioPlayer.resume()
    await settle("the resume was not saved") {
      self.service.sent.count > sent && self.awake.last == false
    }
    XCTAssertEqual(engine?.time, 2400, "the resume stayed at the pause")
    XCTAssertEqual(service.place, 2400, "the old place went over the later one")
    model.audioPlayer.stop()
  }

  func testAResumeAsksForTheSetWithoutWaitingForTheQueue() async throws {
    let model = try await launchPlaying()
    try XCTUnwrap(engine).time = 702
    model.audioPlayer.pause()
    await settle("the pause was not saved") { self.service.place == 702 && self.awake.last == false }

    // Failure 14.
    service.leaveQueue()
    service.holdQueue()
    let reads = service.setReads
    model.audioPlayer.resume()
    await settle("the Set's read waited for the queue's") { self.service.setReads > reads }
    model.audioPlayer.stop()
  }

  func testAnOlderServiceKeepsAPlaceFromAnotherDevice() async throws {
    service.forgetTimes()
    let model = try await launchPlaying()
    try await pauseUnsent(model, at: 702)

    // Failure 12.
    service.recover()
    service.save(2400)
    await model.readFirstScreens()
    XCTAssertEqual(service.place, 2400, "an old place went over a newer one")

    model.audioPlayer.resume()
    await settle("the resume kept the old place") { self.engine?.time == 2400 }
    try await pauseUnsent(model, at: 2500)
    service.recover()
    await model.readFirstScreens()
    XCTAssertEqual(service.place, 2500, "the unsent place was lost")
    model.audioPlayer.stop()
  }

  func testAPlaceWhoseAnswerWasLostIsNotTakenForAnotherDevices() async throws {
    let model = try await launchPlaying()
    let engine = try XCTUnwrap(engine)

    // Failure 5: the seek lands on the service, its answer does not, and then nothing lands.
    service.loseAnswers()
    engine.time = 650
    model.audioPlayer.seek(to: 900)
    await settle("the seek was not sent") { self.service.place == 900 && self.awake.last == false }
    try await pauseUnsent(model, at: 1300)
    XCTAssertEqual(service.place, 900)

    service.recover()
    await model.readFirstScreens()
    XCTAssertEqual(service.place, 1300, "the later place was dropped")
    model.audioPlayer.stop()
  }

  func testAnUnsentPauseDoesNotGoOverALaterPlaceFromHere() async throws {
    let model = try await launchPlaying()
    try await pauseUnsent(model, at: 702)

    // Failure 9.
    service.recover()
    service.loseAnswers()
    model.audioPlayer.resume()
    await settle("the resume was not sent") { self.service.place == 702 }
    model.audioPlayer.seek(to: 1500)
    await settle("the seek was not sent") {
      self.service.place == 1500 && self.awake.last == false
    }
    model.audioPlayer.stop()

    service.recover()
    let next = try launch()
    await next.readFirstScreens()
    XCTAssertEqual(service.place, 1500, "the old pause went over the later place")
  }

  func testAPlayBeforeTheLateSendStartsAtTheUnsentPlace() async throws {
    let model = try await launchPlaying()
    try await pauseUnsent(model, at: 702)
    model.audioPlayer.stop()

    // Failure 6.
    service.recover()
    let next = try launch()
    await next.playSet("a")
    let engine = try XCTUnwrap(engine)
    engine.ready(duration: 5400)
    XCTAssertEqual(engine.time, 702)
    await settle("the start was not saved") { self.service.place == 702 }
    next.audioPlayer.stop()
  }

  func testAResumeDroppedBeforeTheSoundSavesNothing() async throws {
    let model = try await launchPlaying()
    try XCTUnwrap(engine).time = 702
    model.audioPlayer.pause()
    await settle("the pause was not saved") { self.service.place == 702 && self.awake.last == false }

    // Failure 7.
    service.save(2400)
    let sent = service.sent
    model.audioPlayer.resume()
    model.audioPlayer.pause()
    XCTAssertEqual(awake.last, false, "a place went out")
    XCTAssertEqual(service.sent, sent)
    model.audioPlayer.stop()
  }
}
