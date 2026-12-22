import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// People reads itself again each time it comes back on screen, so a read that fails must not take
/// away what the person was looking at.
@MainActor
final class PeopleRefreshTests: XCTestCase {
  private static let ada = #"{"id":"ada","username":"ada","see":true,"appear":true}"#

  /// The signed-in Person, the friends they see, and one Set in each friend's Library.
  nonisolated private static func answer(_ request: URLRequest) -> (Int, String) {
    let path = request.url?.path() ?? ""
    let set = Fixtures.savedSet(title: "Night session", tags: [])
    if path.hasSuffix("/me") {
      return (200, #"{"id":"me","username":"me","host":false,"social":true,"autoDownload":true}"#)
    }
    if path.hasSuffix("/people/filters") {
      return (200, #"{"people":[{"id":"ada","username":"ada","see":true,"appear":true}]}"#)
    }
    if path.hasSuffix("/sets") { return (200, "{\"sets\":[\(set)]}") }
    if path.hasSuffix("/playlists") { return (200, #"{"playlists":[]}"#) }
    if path.hasSuffix("/listens") { return (200, #"{"listens":[],"nextCursor":null}"#) }
    return (500, "{}")
  }

  private func signedInApp() throws -> AppModel {
    let session = StubProtocol.session { Self.answer($0) }
    let client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token", session: session)
    return AppModel(client: client, settings: MemoryClientSettings())
  }

  private func fail() { StubProtocol.responder = { _ in (503, "{}") } }

  func testAFailedRefreshKeepsPeopleAndSaysSoUntilOneWorks() async throws {
    let people = PeopleModel(app: try signedInApp())
    await people.load()
    XCTAssertTrue(people.isSocial)
    XCTAssertNil(people.notice, "People just read are not old")

    fail()
    await people.load()
    XCTAssertTrue(people.isSocial, "The page must stay")
    XCTAssertEqual(people.people.map(\.id), ["ada"])
    XCTAssertNotNil(people.notice)

    StubProtocol.responder = { Self.answer($0) }
    await people.load()
    XCTAssertNil(people.notice)
  }

  func testAFirstReadThatFailsHasNothingToKeep() async throws {
    let people = PeopleModel(app: try signedInApp())
    fail()
    await people.load()
    guard case .failed = people.me else { return XCTFail("The page must say that it failed") }
    XCTAssertNil(people.notice)

    // The account answers, and who is in the Group does not.
    StubProtocol.responder = {
      $0.url?.path().hasSuffix("/me") == true ? Self.answer($0) : (503, "{}")
    }
    await people.load()
    guard case .failed = people.me else { return XCTFail("Nobody must not be read as an empty Group") }
  }

  func testAnotherPersonSeesNothingOfTheLastOne() async throws {
    let app = try signedInApp()
    let people = PeopleModel(app: app)
    await people.load()
    await people.friend("ada").load()

    app.signOut()
    fail()
    await app.signIn(.approved(key: "another-key", username: "bo"))
    await people.load()
    guard case .failed = people.me else { return XCTFail("The last Person's page must be gone") }
    XCTAssertTrue(people.people.isEmpty)
    XCTAssertNil(people.notice)
    XCTAssertEqual(people.friend("ada").state, .idle)
  }

  func testAFailedRefreshKeepsAFriendsPage() async throws {
    let friend = FriendModel(app: try signedInApp(), personId: "ada")
    await friend.load()
    guard case .loaded(let content) = friend.state else { return XCTFail("The page must load") }

    fail()
    await friend.load()
    XCTAssertEqual(friend.state, .loaded(content))
    XCTAssertNotNil(friend.notice)

    StubProtocol.responder = { Self.answer($0) }
    await friend.load()
    XCTAssertNil(friend.notice)
  }

  func testAFailedRefreshKeepsTheGroupLibraryAndNamesWhoIsMissing() async throws {
    let ada = try JSONDecoder().decode(PersonFilters.self, from: Data(Self.ada.utf8))
    let group = GroupLibraryModel(app: try signedInApp())
    await group.load([ada])
    XCTAssertEqual(group.entries.count, 1)

    fail()
    await group.load([ada])
    XCTAssertEqual(group.entries.count, 1)
    guard case .loaded(let content) = group.state else { return XCTFail("The Sets must stay") }
    XCTAssertEqual(content.missing, [ada])
  }
}
