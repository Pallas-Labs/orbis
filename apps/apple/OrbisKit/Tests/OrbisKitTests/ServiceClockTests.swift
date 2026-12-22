import Foundation
import OrbisKitTesting
import XCTest

@testable import OrbisKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Which of two devices' places counts, by the service's clock (PAL-4361).
///
/// Ways this could go wrong, written before the code:
///
/// 1. A person sets the device's clock, and its places claim to be newer or older than they are. The
///    clock here takes no wall time from the device, so there is nothing to set.
/// 2. A slow or cached answer sets the clock back.
/// 3. A place heard before the first answer never gets its time, or gets the time of that answer.
/// 4. A place is lifted over a later one from another device that this device read before it sent its
///    own.
/// 5. A clock set by whole seconds puts a place before the one it follows, and the service refuses it.
/// 6. An older service, which gives no times, gets old places over newer ones.
/// 7. A web page in front of the service sets the clock.
@MainActor
final class ServiceClockTests: XCTestCase {
  private let start = ContinuousClock.now
  private let noon = Date(timeIntervalSince1970: 1_798_027_200)

  /// The time `seconds` after noon, in Unix milliseconds.
  private func time(_ seconds: Int) -> Int { (1_798_027_200 + seconds) * 1000 }

  /// The clock of a service whose noon is `start`.
  private func clock() -> ServiceClock {
    let clock = ServiceClock()
    clock.learn(noon, at: start)
    return clock
  }

  private func place(_ seconds: Int, known: ServicePlace? = nil, heardAfter wait: Int, _ clock: ServiceClock)
    -> UnsentPlace
  {
    UnsentPlace(seconds: seconds, known: known, heard: start + .seconds(wait), clock: clock)
  }

  func testTheClosestAnswerSetsTheClock() {
    let clock = clock()
    XCTAssertEqual(clock.time(at: start + .seconds(90)), time(90))

    // Failure 2: it was written 20 s before it arrived.
    clock.learn(noon.addingTimeInterval(80), at: start + .seconds(100))
    XCTAssertEqual(clock.time(at: start + .seconds(100)), time(100))

    clock.learn(noon.addingTimeInterval(201), at: start + .seconds(200))
    XCTAssertEqual(clock.time(at: start + .seconds(200)), time(201), "a closer answer counts")
  }

  func testAPlaceHeardBeforeTheFirstAnswerGetsItsOwnTime() throws {
    let clock = ServiceClock()
    var place = place(100, heardAfter: 0, clock)
    XCTAssertNil(place.heardAt)
    let lost = try JSONDecoder().decode(UnsentPlace.self, from: JSONEncoder().encode(place))

    // Failure 3.
    var times = 0
    clock.onSet = { times += 1 }
    clock.learn(noon.addingTimeInterval(300), at: start + .seconds(300))
    clock.learn(noon.addingTimeInterval(400), at: start + .seconds(400))
    XCTAssertEqual(times, 1)
    place.setTime(by: clock)
    XCTAssertEqual(place.heardAt, time(0))

    // The app ended before the answer: the next launch cannot say when that was.
    var kept = lost
    kept.setTime(by: clock)
    XCTAssertNil(kept.heardAt)
    XCTAssertEqual(kept.seconds, 100)
  }

  /// The phone hears 100 s with no network, another device saves 50 s later, and the phone reads
  /// that one before it sends its own.
  func testAPlaceIsNotLiftedOverALaterOneReadAfterIt() {
    let clock = clock()
    var place = place(100, known: ServicePlace(seconds: 40, savedAt: time(-60)), heardAfter: 0, clock)
    let other = ServicePlace(seconds: 90, savedAt: time(50))

    // Failure 4.
    clock.learn(noon.addingTimeInterval(60), at: start + .seconds(60))
    place.setTime(by: clock)
    XCTAssertEqual(place.heardAt, time(0))
    XCTAssertTrue(place.yields(to: other))
    XCTAssertTrue(place.isOlder(than: other))

    let earlier = ServicePlace(seconds: 90, savedAt: time(-1))
    XCTAssertFalse(place.yields(to: earlier), "the place heard later counts, though it was sent later")
  }

  func testAPlaceIsNeverBeforeTheOneItFollows() {
    // Failure 5.
    let known = ServicePlace(seconds: 100, savedAt: time(10) + 700)
    let place = place(102, known: known, heardAfter: 10, clock())
    XCTAssertEqual(place.heardAt, known.savedAt)
    XCTAssertFalse(place.yields(to: known))
  }

  func testWithoutTimesAPlaceOtherThanTheKnownOneIsAnotherDevices() {
    // Failure 6.
    let known = ServicePlace(seconds: 600, savedAt: nil)
    let place = place(702, known: known, heardAfter: 0, clock())
    XCTAssertFalse(place.yields(to: known))
    XCTAssertTrue(place.yields(to: ServicePlace(seconds: 2400, savedAt: nil)))
    XCTAssertFalse(place.yields(to: ServicePlace(seconds: 702, savedAt: nil)), "it landed")
    XCTAssertFalse(place.isOlder(than: ServicePlace(seconds: 2400, savedAt: nil)))
  }

  func testTheServicesAnswersSetTheClockAndAWebPageDoesNot() async throws {
    let address = try XCTUnwrap(URL(string: "https://orbis.example.test"))
    let set = Fixtures.savedSet(title: "Night session", tags: [])
      .replacingOccurrences(
        of: "\"playbackPositionSeconds\":0",
        with: "\"playbackPositionSeconds\":90,\"playbackPositionSavedAt\":\(time(5))")
    let client = OrbisClient(
      address: address, token: "token",
      session: StubProtocol.session(
        responder: { request in
          request.url?.path == "/queue" ? (200, "<html>Sign in to the network</html>") : (200, set)
        }, clock: { [noon] in noon }))

    // Failure 7.
    _ = try? await client.listeningQueue()
    XCTAssertNil(client.clock.time(at: .now))

    let saved = try await client.withoutNetworkWait.reportPosition("1", seconds: 90, savedAt: time(3))
    XCTAssertEqual(saved.place, ServicePlace(seconds: 90, savedAt: time(5)))
    let sent = try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: Any]
    XCTAssertEqual(sent?["savedAt"] as? Int, time(3))
    let now = try XCTUnwrap(client.clock.time(at: .now), "a copy of the client set another clock")
    XCTAssertLessThan(abs(now - time(0)), 5000)

    _ = try await client.reportPosition("1", seconds: 91)
    let bare = try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: Any]
    XCTAssertNil(bare?["savedAt"], "an unknown time must not be sent")
  }
}
