import Foundation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// What a sign-out leaves behind (PAL-4344): nothing on this device but a key that waits for its
/// revoke, and in the end no key on the service. `SignedOutKeysTests` covers the waiting itself.
@MainActor
final class SignOutTests: XCTestCase {
  /// The keys each revoke came with.
  private final class Service: @unchecked Sendable {
    private let lock = NSLock()
    private var revoked: [String] = []

    var revokedKeys: [String] { lock.withLock { revoked } }

    func answer(_ request: URLRequest) -> (Int, String) {
      let path = request.url?.path() ?? ""
      if path.hasSuffix("/sign-in/code") {
        return (200, #"{"key":"new-key","person":{"id":"p1","username":"ada"}}"#)
      }
      guard request.httpMethod == "DELETE", path.hasSuffix("/me/devices/current") else {
        return (500, "{}")
      }
      let key = String((request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst(7))
      lock.withLock { revoked.append(key) }
      return (200, "{}")
    }
  }

  private func signedIn(_ key: String = "old-key") -> MemoryClientSettings {
    let settings = MemoryClientSettings()
    settings.store(deviceToken: key)
    return settings
  }

  func testSignOutForgetsTheKeyAtOnceAndTheServiceRevokesIt() async {
    let service = Service()
    let settings = signedIn()
    let model = AppModel(
      settings: settings, session: StubProtocol.session(responder: { service.answer($0) }))
    model.signOut()
    XCTAssertFalse(model.isConfigured)
    XCTAssertNil(settings.deviceToken)
    XCTAssertEqual(service.revokedKeys, [], "the sign-out waits for nothing")
    await model.signedOutKeys.revoke()
    XCTAssertEqual(service.revokedKeys, ["old-key"])
    XCTAssertNil(model.signOutNotice)
  }

  func testWithNoAnswerTheNextSignInKeepsItsKeyAndTheOldOneIsRevokedLater() async {
    let settings = signedIn()
    let waiting = SignedOutMemory()
    let model = AppModel(
      settings: settings,
      session: StubProtocol.session(failure: URLError(.notConnectedToInternet)),
      signedOutKeys: waiting)
    model.signOut()
    XCTAssertNil(settings.deviceToken)
    await model.signedOutKeys.revoke()
    XCTAssertEqual(
      model.signOutNotice,
      "Signed out on this device. Orbis will remove it from your account when it can connect.")

    // The app opens again, with a network, and the person signs in before the revoke.
    let service = Service()
    let opened = AppModel(
      settings: settings, session: StubProtocol.session(responder: { service.answer($0) }),
      signedOutKeys: waiting)
    await opened.signIn(.code("ABCD-EFGH"))
    XCTAssertEqual(settings.deviceToken, "new-key")
    await opened.signedOutKeys.revoke()
    XCTAssertEqual(service.revokedKeys, ["old-key"])
    XCTAssertEqual(waiting.read(), [])
    XCTAssertEqual(settings.deviceToken, "new-key")
    XCTAssertTrue(opened.isConfigured)
  }

  /// The key is kept for the revoke before the device forgets it, so a kill between the two finds
  /// it in both places. The person did sign out.
  func testAnAppKilledInsideASignOutOpensSignedOut() async throws {
    let settings = signedIn()
    let address = try XCTUnwrap(URL(string: "https://orbis.example.test"))
    let waiting = SignedOutMemory()
    waiting.write([SignedOutKey(address: address, key: "old-key")])
    let service = Service()
    let model = AppModel(
      settings: settings, session: StubProtocol.session(responder: { service.answer($0) }),
      signedOutKeys: waiting)
    XCTAssertFalse(model.isConfigured)
    XCTAssertNil(settings.deviceToken)
    await model.signedOutKeys.revoke()
    XCTAssertEqual(service.revokedKeys, ["old-key"])
  }

  /// A failed play offers to ask again, which would send the last Person's Set with the next one's
  /// key.
  func testTheNextPersonSeesNoMessageAndNoRetryOfTheLastOne() async {
    let service = Service()
    let model = AppModel(
      settings: signedIn(), session: StubProtocol.session(responder: { service.answer($0) }))
    model.searchQuery = "harbour"
    model.linkToFile = "https://youtu.be/abcdefghijk"
    model.pasteNotice = "The clipboard holds no link."
    await model.playSet("s1")
    XCTAssertNotNil(model.setFailure)
    XCTAssertNotNil(model.retryFailedPlay)

    model.signOut()
    XCTAssertNil(model.setFailure)
    XCTAssertNil(model.retryFailedPlay)
    XCTAssertEqual(model.searchQuery, "")
    XCTAssertEqual(model.linkToFile, "")
    XCTAssertNil(model.pasteNotice)

    // A change that was still out at the sign-out fails after it.
    model.setFailure = OrbisError.unreachable.failure()
    await model.signIn(.code("ABCD-EFGH"))
    XCTAssertTrue(model.isConfigured)
    XCTAssertNil(model.setFailure)
    XCTAssertNil(model.retryFailedPlay)
  }

  /// A key the device only borrows is in use elsewhere.
  func testALentKeyIsNeverRevoked() async {
    let service = Service()
    let settings = signedIn("lane-key")
    settings.isKeyLent = true
    let model = AppModel(
      settings: settings, session: StubProtocol.session(responder: { service.answer($0) }))
    model.signOut()
    await model.signedOutKeys.revoke()
    XCTAssertNil(settings.deviceToken)
    XCTAssertEqual(service.revokedKeys, [])
  }

  func testOnlyAKeyFromASignInIsTheDevicesOwn() throws {
    let name = "app.orbis.tests.\(UUID().uuidString)"
    let keychain = KeychainStore(service: name, account: "device-token")
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer {
      keychain.delete()
      defaults.removePersistentDomain(forName: name)
    }
    let settings = LiveClientSettings(
      keychain: keychain, developmentToken: { "development-key" }, defaults: defaults)
    XCTAssertEqual(settings.deviceToken, "development-key")
    XCTAssertNil(settings.ownKey, "other tools use the development file's key too")

    XCTAssertTrue(settings.store(deviceToken: "lane-key"))
    settings.isKeyLent = true
    let openedAgain = LiveClientSettings(
      keychain: keychain, developmentToken: { nil }, defaults: defaults)
    XCTAssertEqual(openedAgain.deviceToken, "lane-key")
    XCTAssertNil(openedAgain.ownKey)

    XCTAssertTrue(openedAgain.store(deviceToken: "own-key"))
    XCTAssertEqual(openedAgain.ownKey, "own-key")
  }

  /// Only the app hands a model the keychain. A model given no store leaves nothing on the Mac that
  /// runs the tests, where the next run would open signed out.
  func testAModelGivenNoStoreLeavesNoKeyForTheNext() {
    for _ in 0..<2 {
      let settings = LiveClientSettings(
        keychain: KeychainStore(
          service: "app.orbis.tests", account: "device-token",
          operations: FakeKeychainOperations(storedToken: "synthetic-key")),
        developmentToken: { nil })
      let model = AppModel(settings: settings, session: StubProtocol.session(status: 500, body: "{}"))
      XCTAssertTrue(model.isConfigured)
      model.signOut()
    }
  }

  func testTheWaitingKeysAreAKeychainItemOfTheirOwn() throws {
    let name = "app.orbis.tests.\(UUID().uuidString)"
    let keychain = KeychainStore(service: name, account: "keys")
    defer { keychain.delete() }
    let address = try XCTUnwrap(URL(string: "https://orbis.example.test"))
    let keys = [
      SignedOutKey(address: address, key: "first"), SignedOutKey(address: address, key: "second"),
    ]
    XCTAssertEqual(SignedOutKeychain(keychain: keychain).read(), [])
    SignedOutKeychain(keychain: keychain).write(keys)
    XCTAssertEqual(SignedOutKeychain(keychain: keychain).read(), keys)
    SignedOutKeychain(keychain: keychain).write([])
    XCTAssertEqual(keychain.read(), .absent)
  }

  func testABulkImportStopsAtSignOut() async throws {
    let session = StubProtocol.session { request in
      let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) }
      let url = (body as? [String: Any])?["url"] as? String ?? ""
      let saved = Fixtures.savedSet(title: "Filed \(url.suffix(11))", tags: [])
      return (201, String(saved.dropLast()) + #","autoDownloadResult":"queued"}"#)
    }
    let client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "old-key",
      session: session)
    let importer = BulkImport()
    let count = BulkImport.concurrency + 3
    importer.text = (0..<count).map { "https://youtu.be/importlink\($0)" }.joined(separator: "\n")
    var asked = 0
    await importer.run(client: client, filed: []) {
      asked += 1
      return asked <= BulkImport.concurrency
    }
    let outcomes = try XCTUnwrap(importer.results).map(\.outcome)
    XCTAssertEqual(outcomes.count, count)
    XCTAssertEqual(outcomes.suffix(3), Array(repeating: .skipped(BulkImport.signedOut), count: 3))
    XCTAssertFalse(outcomes.prefix(BulkImport.concurrency).contains(.skipped(BulkImport.signedOut)))
  }

  /// The share sheet is another process, so it learns of the sign-out from the stored key.
  func testAShareThatWaitedForANetworkIsNotSentAfterASignOut() async throws {
    let settings = signedIn()
    var client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "old-key",
      session: StubProtocol.session(failure: URLError(.notConnectedToInternet)))
    client.networkWait = (.seconds(30), .milliseconds(20))
    let link = try XCTUnwrap(URL(string: "https://www.youtube.com/watch?v=abcdefghijk"))
    // Runs when the save first waits, so the save has read the key by then.
    Task { settings.store(deviceToken: nil) }
    let shown = await ShareCapture.save(
      url: link, tags: [], playlistId: nil, downloadAfterSaving: false, settings: settings,
      client: client)
    XCTAssertEqual(shown, .notConfigured)
  }
}
