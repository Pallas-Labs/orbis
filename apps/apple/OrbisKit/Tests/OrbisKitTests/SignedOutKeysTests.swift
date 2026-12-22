import Foundation
import OrbisKitTesting
import XCTest

@testable import OrbisKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// A sign-out's key is revoked once the service can hear of it, and no other key ever is (PAL-4344).
@MainActor
final class SignedOutKeysTests: XCTestCase {
  private final class Storage: SignedOutKeyStorage {
    var keys: [SignedOutKey]? = []
    func read() -> [SignedOutKey]? { keys }
    func write(_ keys: [SignedOutKey]) { self.keys = keys }
  }

  /// A service that knows `known`, and hears nothing while it is not reachable.
  private final class Service: @unchecked Sendable {
    private let lock = NSLock()
    private var known: Set<String>
    private var asked: [String] = []
    init(knowing known: Set<String>) { self.known = known }

    var keys: Set<String> { lock.withLock { known } }
    var requests: [String] { lock.withLock { asked } }

    func answer(_ request: URLRequest) -> (Int, String) {
      lock.withLock {
        let key = String((request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst(7))
        let host = request.url?.host() ?? ""
        asked.append("\(request.httpMethod ?? "") \(host)\(request.url?.path() ?? "") \(key)")
        guard request.httpMethod == "DELETE", request.url?.path() == "/me/devices/current" else {
          return (500, "{}")
        }
        return known.remove(key) == nil ? (401, "{}") : (200, "{}")
      }
    }

    var session: URLSession { StubProtocol.session(responder: { self.answer($0) }) }
  }

  private func client(_ key: String, host: String = "orbis.example.test") throws -> OrbisClient {
    OrbisClient(address: try XCTUnwrap(URL(string: "https://\(host)")), token: key)
  }

  func testTheServiceRevokesTheKeyAndTheDeviceDropsIt() async throws {
    let service = Service(knowing: ["old", "other"])
    let storage = Storage()
    let keys = SignedOutKeys(storage: storage, session: service.session)
    keys.add(try client("old"))
    XCTAssertTrue(keys.holds("old"))
    await keys.revoke()
    XCTAssertEqual(service.keys, ["other"])
    XCTAssertEqual(service.requests, ["DELETE orbis.example.test/me/devices/current old"])
    XCTAssertEqual(storage.keys, [])
    XCTAssertFalse(keys.isUnanswered)
  }

  func testAKeyWaitsForAnAnswer() async throws {
    for failure in [URLError.Code.notConnectedToInternet, .timedOut, .cannotConnectToHost] {
      let storage = Storage()
      let started = ContinuousClock.now
      let offline = SignedOutKeys(
        storage: storage, session: StubProtocol.session(failure: URLError(failure)))
      offline.add(try client("old"))
      await offline.revoke()
      XCTAssertTrue(offline.isUnanswered)
      XCTAssertEqual(storage.keys?.map(\.key), ["old"])
      XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "it must not wait for a network")
    }
  }

  /// The app was killed after two sign-outs with no network. The next one revokes both.
  func testTwoSignOutsOfflineAreBothRevokedByTheNextLaunch() async throws {
    let storage = Storage()
    let offline = SignedOutKeys(
      storage: storage, session: StubProtocol.session(failure: URLError(.notConnectedToInternet)))
    offline.add(try client("first"))
    await offline.revoke()
    offline.add(try client("second"))
    offline.add(try client("second"))
    await offline.revoke()
    XCTAssertEqual(storage.keys?.map(\.key), ["first", "second"])

    let service = Service(knowing: ["first", "second", "signed-in"])
    let launched = SignedOutKeys(storage: storage, session: service.session)
    await launched.revoke()
    XCTAssertEqual(service.keys, ["signed-in"], "the key in use is never revoked")
    XCTAssertEqual(storage.keys, [])
    XCTAssertFalse(launched.isUnanswered)
  }

  func testAKeyTheServiceNoLongerKnowsIsDropped() async throws {
    let storage = Storage()
    let keys = SignedOutKeys(storage: storage, session: Service(knowing: []).session)
    keys.add(try client("gone"))
    await keys.revoke()
    XCTAssertEqual(storage.keys, [])
  }

  /// A service without the route answers 404 while the key still works.
  func testAnOlderServiceKeepsTheKeyWaitingAndSaysNothing() async throws {
    let storage = Storage()
    let keys = SignedOutKeys(
      storage: storage,
      session: StubProtocol.session(status: 404, body: #"{"message":"Key not found."}"#))
    keys.add(try client("old"))
    await keys.revoke()
    XCTAssertEqual(storage.keys?.map(\.key), ["old"])
    XCTAssertFalse(keys.isUnanswered)
  }

  func testAKeyGoesOnlyToItsOwnService() async throws {
    let service = Service(knowing: ["here", "there"])
    let keys = SignedOutKeys(storage: Storage(), session: service.session)
    keys.add(try client("here"))
    keys.add(try client("there", host: "other.example.test"))
    await keys.revoke()
    XCTAssertEqual(
      service.requests,
      [
        "DELETE orbis.example.test/me/devices/current here",
        "DELETE other.example.test/me/devices/current there",
      ])
  }

  /// A second sign-out while the first key's revoke is out.
  func testAKeyAddedDuringARevokeIsRevokedToo() async throws {
    let service = Service(knowing: ["first", "second"])
    let storage = Storage()
    let session = StubProtocol.session(
      responder: { service.answer($0) }, holding: { _ in 0.2 })
    let keys = SignedOutKeys(storage: storage, session: session)
    keys.add(try client("first"))
    async let running: Void = keys.revoke()
    while service.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    keys.add(try client("second"))
    await keys.revoke()
    await running
    XCTAssertTrue(service.keys.isEmpty)
    XCTAssertEqual(storage.keys, [])
  }

  func testKeysThatCannotBeReadAreLeftAlone() async throws {
    let service = Service(knowing: ["old"])
    let storage = Storage()
    storage.keys = nil
    let keys = SignedOutKeys(storage: storage, session: service.session)
    keys.add(try client("old"))
    await keys.revoke()
    XCTAssertEqual(storage.keys, nil)
    XCTAssertTrue(service.requests.isEmpty)
  }

  /// The share extension's save, which waits for a network while the person signs out in the app.
  func testARequestThatIsNoLongerWantedIsNotSentAfterItsWait() async throws {
    var waiting = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "old",
      session: StubProtocol.session(
        failure: URLError(.notConnectedToInternet), times: 1, then: #"{"sets":[]}"#))
    waiting.networkWait = (.seconds(5), .milliseconds(1))
    do {
      _ = try await waiting.sending(while: { false }).library()
      XCTFail("the request must not be sent")
    } catch {
      XCTAssertEqual(error as? OrbisError, .cancelled)
    }
  }
}
