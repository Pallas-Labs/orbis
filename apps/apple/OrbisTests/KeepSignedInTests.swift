import Observation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// A device that holds a key stays signed in through a locked start: CarPlay can launch Orbis
/// before the iPhone was unlocked, when the keychain answers that the key is not readable yet.
@MainActor
final class KeepSignedInTests: XCTestCase {
  private static let oldPolicy = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
  private static let currentPolicy = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String

  private func store(_ operations: FakeKeychainOperations) -> KeychainStore {
    KeychainStore(service: "app.orbis.tests", account: "device-token", operations: operations)
  }

  private func settings(
    _ operations: FakeKeychainOperations, legacy: FakeKeychainOperations? = nil
  ) -> LiveClientSettings {
    LiveClientSettings(
      keychain: store(operations), legacy: legacy.map(store), developmentToken: { nil })
  }

  private func model(_ operations: FakeKeychainOperations) -> AppModel {
    AppModel(
      settings: settings(operations),
      session: StubProtocol.session { request in
        request.url?.path().hasSuffix("/sets") == true
          ? (200, "{\"sets\":[" + Fixtures.savedSet(title: "Night session", tags: []) + "]}")
          : request.url?.path().hasSuffix("/sign-in/code") == true
            ? (200, #"{"key":"synthetic-new-key","person":{"id":"p1","username":"ada"}}"#)
            : (500, "{}")
      })
  }

  private func titles(_ model: AppModel) -> [String]? {
    guard case .loaded(let sets) = model.library else { return nil }
    return sets.map(\.title)
  }

  func testALockedReadIsNotSignedOut() async throws {
    let link = try XCTUnwrap(URL(string: "https://www.youtube.com/watch?v=abcdefghijk"))
    for status in [errSecInteractionNotAllowed, errSecNotAvailable, errSecMissingEntitlement] {
      let operations = FakeKeychainOperations(storedToken: "synthetic-key")
      operations.readStatus = status
      let model = model(operations)

      XCTAssertFalse(model.isConfigured)
      XCTAssertTrue(model.isKeyUnreadable, "status \(status) is not the answer \"no key\"")
      let catalog = CarPlayCatalog(model: model)
      XCTAssertEqual(catalog.library, .keyNotReadable)
      XCTAssertEqual(catalog.playlistsStatus, .keyNotReadable)
      let outcome = await ShareCapture.save(
        url: link, tags: [], playlistId: nil, downloadAfterSaving: false,
        settings: settings(operations))
      XCTAssertEqual(outcome, .keyNotReadable)
      XCTAssertEqual(operations.storedToken, "synthetic-key")
    }
  }

  func testNoKeyIsSignedOut() {
    let model = model(FakeKeychainOperations())

    XCTAssertFalse(model.isKeyUnreadable)
    XCTAssertEqual(CarPlayCatalog(model: model).library, .signedOut)
  }

  func testTheKeyBecomingReadableSignsInAndLoadsTheLibrary() async {
    let operations = FakeKeychainOperations(storedToken: "synthetic-key")
    operations.readStatus = errSecInteractionNotAllowed
    let model = model(operations)

    await model.readKeyAgain()
    XCTAssertFalse(model.isConfigured, "a key that is still locked changes nothing")

    operations.readStatus = errSecSuccess
    await model.readKeyAgain()

    XCTAssertEqual(model.client?.token, "synthetic-key")
    XCTAssertFalse(model.isKeyUnreadable)
    XCTAssertEqual(titles(model), ["Night session"])
    XCTAssertEqual(CarPlayCatalog(model: model).library, .ready)
  }

  func testAKeyThatTurnsOutToBeMissingIsSignedOut() async {
    let operations = FakeKeychainOperations()
    operations.readStatus = errSecInteractionNotAllowed
    let model = model(operations)
    operations.readStatus = errSecSuccess

    await model.readKeyAgain()

    XCTAssertEqual(CarPlayCatalog(model: model).library, .signedOut)
  }

  /// Reinstalling does not clear the keychain, so a key that never becomes readable must not keep
  /// the person out.
  func testAKeyThatNeverBecomesReadableIsReplacedBySigningIn() async {
    for status in [errSecMissingEntitlement, errSecDecode] {
      let operations = FakeKeychainOperations(storedToken: "synthetic-key")
      operations.readStatus = status
      let model = model(operations)
      await model.readKeyAgain()
      XCTAssertTrue(model.isKeyUnreadable)

      await model.signIn(.code("ABCD-EFGH"))

      XCTAssertNil(model.signInFailure)
      XCTAssertEqual(model.client?.token, "synthetic-new-key")
      XCTAssertFalse(model.isKeyUnreadable)
      XCTAssertEqual(operations.storedToken, "synthetic-new-key")
      XCTAssertEqual(titles(model), ["Night session"])
    }
  }

  func testASignInTheKeychainRefusesSaysSoAndKeepsTheOldKey() async {
    for status in [errSecMissingEntitlement, errSecDecode] {
      let operations = FakeKeychainOperations(storedToken: "synthetic-key")
      operations.readStatus = status
      operations.updateStatus = status
      let model = model(operations)

      await model.signIn(.code("ABCD-EFGH"))

      XCTAssertEqual(model.signInFailure?.title, OrbisError.storageRefused.failure().title)
      XCTAssertFalse(model.isConfigured)
      XCTAssertTrue(model.isKeyUnreadable)
      XCTAssertEqual(operations.storedToken, "synthetic-key")
      XCTAssertFalse(operations.callOrder.contains("delete"))
    }
  }

  func testProtectedDataBecomingAvailableLoadsTheLibrary() async {
    let operations = FakeKeychainOperations(storedToken: "synthetic-key")
    operations.readStatus = errSecInteractionNotAllowed
    let model = model(operations)
    let unlocked = Notification.Name("app.orbis.tests.\(UUID().uuidString)")
    OrbisSession.readKeyAgain(for: model, on: unlocked)
    operations.readStatus = errSecSuccess

    // The library goes from idle to loading to loaded.
    for change in 0..<2 where titles(model) == nil {
      let changed = expectation(description: "library change \(change)")
      withObservationTracking {
        _ = model.library
      } onChange: {
        changed.fulfill()
      }
      if change == 0 { NotificationCenter.default.post(name: unlocked, object: nil) }
      await fulfillment(of: [changed], timeout: 10)
    }

    XCTAssertEqual(titles(model), ["Night session"])
  }

  func testAnOldItemIsUpgradedInPlaceOnce() {
    let operations = FakeKeychainOperations(
      storedToken: "synthetic-key", accessible: Self.oldPolicy)
    let settings = settings(operations)

    XCTAssertEqual(settings.deviceToken, "synthetic-key")
    XCTAssertEqual(operations.accessible, Self.currentPolicy)
    XCTAssertEqual(settings.deviceToken, "synthetic-key")

    XCTAssertEqual(operations.callOrder, ["read", "update", "read"])
    XCTAssertEqual(
      operations.updateCalls.first?.attributeKeys, [kSecAttrAccessible as String],
      "the upgrade never rewrites the key")
  }

  func testAFailedUpgradeKeepsTheKeyAndTriesAgain() {
    let operations = FakeKeychainOperations(
      storedToken: "synthetic-key", accessible: Self.oldPolicy)
    operations.updateStatus = errSecInteractionNotAllowed
    let settings = settings(operations)

    XCTAssertEqual(settings.deviceToken, "synthetic-key")
    XCTAssertEqual(operations.storedToken, "synthetic-key")
    XCTAssertEqual(operations.callOrder, ["read", "update"])

    operations.updateStatus = errSecSuccess
    XCTAssertEqual(settings.deviceToken, "synthetic-key")
    XCTAssertEqual(operations.accessible, Self.currentPolicy)
  }

  func testANewKeyIsStoredReadableAfterTheFirstUnlock() {
    let operations = FakeKeychainOperations(accessible: Self.oldPolicy)
    operations.updateStatus = errSecItemNotFound

    XCTAssertTrue(settings(operations).store(deviceToken: "synthetic-key"))

    XCTAssertEqual(operations.accessible, Self.currentPolicy)
  }

  func testSigningOutDeletesTheKey() {
    let shared = FakeKeychainOperations(storedToken: "synthetic-key")
    let legacy = FakeKeychainOperations(storedToken: "synthetic-early-key")
    let settings = settings(shared, legacy: legacy)
    let model = AppModel(settings: settings, session: StubProtocol.session(status: 500, body: "{}"))
    XCTAssertTrue(model.isConfigured)

    model.signOut()

    XCTAssertNil(shared.storedToken)
    XCTAssertEqual(settings.storedKey, .absent, "an early build's key must not sign back in")
    XCTAssertEqual(CarPlayCatalog(model: model).library, .signedOut)
  }

  /// On an iPhone the query without an access group finds the shared item itself. An unlock
  /// between the two reads must not make the migration delete the one copy of the key.
  func testAnUnlockDuringTheFirstReadKeepsTheKey() {
    let item = FakeKeychainOperations(storedToken: "synthetic-key")
    item.nextReadStatuses = [errSecInteractionNotAllowed]
    let settings = settings(item, legacy: item)

    XCTAssertEqual(settings.storedKey, .notReadable)

    XCTAssertEqual(item.storedToken, "synthetic-key")
    XCTAssertEqual(settings.storedKey, .key("synthetic-key"))
  }

  func testAnEarlyBuildsKeyIsCopiedAndNeverLost() {
    let shared = FakeKeychainOperations()
    shared.updateStatus = errSecItemNotFound
    let legacy = FakeKeychainOperations(storedToken: "synthetic-early-key")
    legacy.readStatus = errSecInteractionNotAllowed
    let settings = settings(shared, legacy: legacy)
    XCTAssertEqual(settings.storedKey, .notReadable, "a locked early key is not \"no key\"")

    legacy.readStatus = errSecSuccess
    shared.addStatus = errSecInteractionNotAllowed
    XCTAssertEqual(settings.storedKey, .key("synthetic-early-key"), "a failed copy still signs in")
    XCTAssertNil(shared.storedToken)

    shared.addStatus = errSecSuccess
    XCTAssertEqual(settings.storedKey, .key("synthetic-early-key"))
    XCTAssertEqual(shared.storedToken, "synthetic-early-key")
    XCTAssertEqual(legacy.storedToken, "synthetic-early-key")
  }
}
