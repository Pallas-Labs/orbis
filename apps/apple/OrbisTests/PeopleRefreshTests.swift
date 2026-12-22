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

  /// Signed in with the key `token`. A key signed in with later is answered by the same stub.
  private func signedInApp(session: URLSession? = nil) -> AppModel {
    let settings = MemoryClientSettings()
    settings.store(deviceToken: "token")
    return AppModel(settings: settings, session: session ?? StubProtocol.session { Self.answer($0) })
  }

  /// The first Person's app, whose answers carry `status` and are held back. The expectation is met
  /// once it has asked for something.
  private func heldApp(status: Int) -> (app: AppModel, asked: XCTestExpectation) {
    let asked = expectation(description: "The first Person's request has started")
    asked.assertForOverFulfill = false
    let session = StubProtocol.session(
      responder: { request in
        guard Self.isFirst(request) else {
          // Bo has not turned Social on.
          return request.url?.path().hasSuffix("/me") == true
            ? (200, #"{"id":"bo","username":"bo","host":false,"social":false,"autoDownload":true}"#)
            : (500, "{}")
        }
        asked.fulfill()
        return status == 200 ? Self.answer(request) : (status, "{}")
      }, holding: { Self.isFirst($0) ? 1 : 0 })
    return (signedInApp(session: session), asked)
  }

  private func signInAsBo(_ app: AppModel) async {
    app.signOut()
    await app.signIn(.approved(key: "another-key", username: "bo"))
  }

  nonisolated private static func isFirst(_ request: URLRequest) -> Bool {
    request.value(forHTTPHeaderField: "Authorization") == "Bearer token"
  }

  private func fail() { StubProtocol.responder = { _ in (503, "{}") } }

  func testAFailedRefreshKeepsPeopleAndSaysSoUntilOneWorks() async throws {
    let people = PeopleModel(app: signedInApp())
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
    let people = PeopleModel(app: signedInApp())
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
    let app = signedInApp()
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

  func testALateAnswerForTheLastPersonShowsNothing() async {
    for status in [200, 503] {
      let (app, asked) = heldApp(status: status)
      let people = PeopleModel(app: app)
      let late = Task { await people.load() }
      await fulfillment(of: [asked], timeout: 10)
      await signInAsBo(app)
      await people.load()
      await late.value
      guard case .loaded(let person) = people.me else { return XCTFail("\(status): Bo's page must stay") }
      XCTAssertEqual(person.id, "bo", "\(status)")
      XCTAssertTrue(people.people.isEmpty, "\(status)")
      XCTAssertNil(people.notice, "\(status)")
    }
  }

  func testALateAnswerForTheLastPersonFillsNoFriendsPage() async {
    for status in [200, 503] {
      let (app, asked) = heldApp(status: status)
      let friend = FriendModel(app: app, personId: "ada")
      let late = Task { await friend.load() }
      await fulfillment(of: [asked], timeout: 10)
      await signInAsBo(app)
      await late.value
      XCTAssertEqual(friend.state, .loading, "\(status)")
    }
  }

  func testALateAnswerForTheLastPersonFillsNoGroupLibrary() async throws {
    let ada = try JSONDecoder().decode(PersonFilters.self, from: Data(Self.ada.utf8))
    for status in [200, 503] {
      let (app, asked) = heldApp(status: status)
      let group = GroupLibraryModel(app: app)
      let late = Task { await group.load([ada]) }
      await fulfillment(of: [asked], timeout: 10)
      await signInAsBo(app)
      await late.value
      XCTAssertEqual(group.state, .loading, "\(status)")
    }
  }

  func testAFailedRefreshKeepsAFriendsPage() async throws {
    let friend = FriendModel(app: signedInApp(), personId: "ada")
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
    let group = GroupLibraryModel(app: signedInApp())
    await group.load([ada])
    XCTAssertEqual(group.entries.count, 1)

    fail()
    await group.load([ada])
    XCTAssertEqual(group.entries.count, 1)
    guard case .loaded(let content) = group.state else { return XCTFail("The Sets must stay") }
    XCTAssertEqual(content.missing, [ada])
  }
}
