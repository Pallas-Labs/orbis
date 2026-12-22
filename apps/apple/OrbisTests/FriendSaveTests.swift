import Foundation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// Each place that saves someone else's Set says why when it could not.
@MainActor
final class FriendSaveTests: XCTestCase {
  func testAFriendsPageSaysWhyAndTheNextSaveClearsIt() async throws {
    let friend = FriendModel(app: try refusingApp(), personId: "friend")
    let set = try someonesSet()

    await friend.save(set)
    XCTAssertEqual(friend.saveFailure?.message, "Orbis does not know that address.")
    XCTAssertFalse(friend.savedIds.contains(set.id), "The button must still offer to save")

    StubProtocol.responder = { _ in (200, Fixtures.savedSet(title: "Night session", tags: [])) }
    await friend.save(set)
    XCTAssertNil(friend.saveFailure)
    XCTAssertTrue(friend.savedIds.contains(set.id))
  }

  func testTheGroupLibrarySaysWhyAndTheNextSaveClearsIt() async throws {
    let group = GroupLibraryModel(app: try refusingApp())
    let set = try someonesSet()

    await group.save(set)
    XCTAssertEqual(group.saveFailure?.message, "Orbis does not know that address.")
    XCTAssertFalse(group.isInLibrary(set), "The button must still offer to save")

    StubProtocol.responder = { _ in (200, Fixtures.savedSet(title: "Night session", tags: [])) }
    await group.save(set)
    XCTAssertNil(group.saveFailure)
    XCTAssertTrue(group.isInLibrary(set))
  }

  private func refusingApp() throws -> AppModel {
    let client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
      session: StubProtocol.session { _ in (400, #"{"message":"Orbis does not know that address."}"#) })
    return AppModel(client: client, settings: MemoryClientSettings())
  }

  private func someonesSet() throws -> SavedSet {
    try JSONDecoder().decode(
      SavedSet.self, from: Data(Fixtures.savedSet(title: "Night session", tags: []).utf8))
  }
}
