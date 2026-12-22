import XCTest

/// The states of the new People, behind `tv-redesign`, that `TVPeopleJourney` does not pass
/// through: nobody sharing, a larger Group, a friend with nothing to show, one who does not load,
/// and Sign Out for real. Each test has a Person of its own.
final class TVPeopleStatesJourney: XCTestCase {
  private var app: XCUIApplication?

  override func tearDown() {
    app?.terminate()
    app = nil
    super.tearDown()
  }

  func testAGroupFillsUpAndSignOutLeavesIt() throws {
    let host = try LaneService()
    let others = [host, try LaneService.settingsPerson()]
    for other in others { try other.share(false) }
    let viewer = try join("viewer", host)
    let app = openPeople(as: viewer.service, at: viewer.service.address)
    let screen = app.descendants(matching: .any)
    let remote = XCUIRemote.shared
    let bar = app.tabBars.buttons
    XCTAssertTrue(screen["people-empty"].waitForExistence(timeout: 15), app.debugDescription)
    capture("people-nobody-else")

    let quiet = try join("quiet", host)
    let hidden = try join("a friend with rather a long name", host)
    for other in others { try other.share(true) }
    try viewer.service.see(hidden.person.id, false)
    // People is read again whenever its tab opens.
    XCTAssertTrue(moveFocus(to: bar["Library"], pressing: .left, limit: 1))
    XCTAssertTrue(moveFocus(to: bar["People"], pressing: .right, limit: 1))
    let circles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'person-'"))
    XCTAssertTrue(waitUntil(timeout: 15) { circles.count == 4 }, app.debugDescription)

    // A friend with nothing saved, then one this person turned See off for.
    for (friend, words, name) in [
      (quiet, "Nothing here yet", "people-friend-empty"),
      (hidden, "You don’t see \(hidden.person.username)", "people-friend-see-off"),
    ] {
      let circle = app.buttons["person-\(friend.person.username)"]
      XCTAssertTrue(pressUntil(.down, limit: 3) { circles.allElementsBoundByIndex.contains { $0.hasFocus } })
      XCTAssertTrue(
        moveFocus(to: circle, pressing: .left, limit: 3) || moveFocus(to: circle, pressing: .right, limit: 3),
        app.debugDescription)
      XCTAssertTrue(waitUntilSettled(circle))
      if name == "people-friend-empty" { capture("people-group-of-four") }
      remote.press(.select)
      XCTAssertTrue(app.staticTexts[words].waitForExistence(timeout: 15), app.debugDescription)
      capture(name)
      // From the tab bar, Menu would leave the app.
      remote.press(.menu)
      XCTAssertTrue(waitUntil { circle.exists && circle.hasFocus }, "Menu must return to the friend")
    }

    XCTAssertTrue(moveFocus(to: app.buttons["people-you"], pressing: .up, limit: 2), app.debugDescription)
    remote.press(.select)
    let another = app.buttons["settings-sign-in-another"]
    XCTAssertTrue(waitUntil(timeout: 15) { another.exists && another.hasFocus }, app.debugDescription)
    XCTAssertTrue(moveFocus(to: app.buttons["settings-sign-out"], pressing: .down, limit: 1))
    remote.press(.select)
    let cancel = app.buttons["Cancel"].firstMatch
    XCTAssertTrue(waitUntil { cancel.exists && cancel.hasFocus }, "Sign Out must open on Cancel")
    remote.press(.right)
    let confirm = app.buttons.matching(NSPredicate(format: "label == 'Sign Out'"))
    XCTAssertTrue(waitUntil { confirm.allElementsBoundByIndex.contains { $0.hasFocus } }, app.debugDescription)
    remote.press(.select)
    XCTAssertTrue(screen["tv-sign-in"].waitForExistence(timeout: 15), app.debugDescription)
    capture("people-signed-out")
  }

  func testPeopleAndAFriendSayWhenTheyDoNotLoad() throws {
    let host = try LaneService()
    try host.share(true)
    let friend = try host.me().username
    let viewer = try join("viewer", host)
    let address = try LaneService.quietableAddress("tv-people")
    var app = openPeople(as: viewer.service, at: address)
    let remote = XCUIRemote.shared
    let circle = app.buttons["person-\(friend)"]
    XCTAssertTrue(circle.waitForExistence(timeout: 15), app.debugDescription)
    let circles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'person-'"))
    XCTAssertTrue(pressUntil(.down, limit: 3) { circles.allElementsBoundByIndex.contains { $0.hasFocus } })
    XCTAssertTrue(
      moveFocus(to: circle, pressing: .left, limit: 3) || moveFocus(to: circle, pressing: .right, limit: 3),
      app.debugDescription)

    try host.silence("tv-people")
    remote.press(.select)
    let screen = app.descendants(matching: .any)
    XCTAssertTrue(screen["person-loading"].waitForExistence(timeout: 15), app.debugDescription)
    capture("people-friend-loading")
    // The app waits 15 s for an answer.
    let again = app.buttons["Try again"].firstMatch
    XCTAssertTrue(
      waitUntil(timeout: 120) { again.exists && again.hasFocus },
      "The remote must land on Try again\n\(app.debugDescription)")
    XCTAssertTrue(screen["person-error"].exists)
    capture("people-friend-error")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { circle.exists && circle.hasFocus }, "Menu must return to the friend")

    // Coming back to the tab reads People again. What it shows stays, and it says that it may be old.
    var bar = app.tabBars.buttons
    XCTAssertTrue(moveFocus(to: bar["People"], pressing: .menu, limit: 1), app.debugDescription)
    XCTAssertTrue(moveFocus(to: bar["Library"], pressing: .left, limit: 1), app.debugDescription)
    XCTAssertTrue(moveFocus(to: bar["People"], pressing: .right, limit: 1), app.debugDescription)
    let notice = screen["tv-people"].firstMatch.descendants(matching: .any)["library-notice"].firstMatch
    XCTAssertTrue(notice.waitForExistence(timeout: 120), app.debugDescription)
    XCTAssertTrue(circle.exists, "The friends must stay")
    capture("people-offline")

    app.terminate()
    app = launchOrbis(address: address, token: viewer.service.token, arguments: ["-flags", "all-on"])
    self.app = app
    bar = app.tabBars.buttons
    XCTAssertTrue(screen["home-loading"].waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(moveFocus(to: bar["People"], pressing: .right, limit: 3), app.debugDescription)
    XCTAssertTrue(screen["people-loading"].waitForExistence(timeout: 5), app.debugDescription)
    capture("people-loading")
    XCTAssertTrue(screen["people-error"].waitForExistence(timeout: 120), app.debugDescription)
    XCTAssertTrue(bar["People"].hasFocus)
    capture("people-error")
  }

  /// A new Person who shares with the Group, removed when the test ends.
  private func join(_ name: String, _ host: LaneService) throws -> (person: LaneService.Person, service: LaneService) {
    let person = try host.addPerson(name)
    addTeardownBlock { try? host.removePerson(person.id) }
    let service = try LaneService(tokenOverride: host.addKey(for: person.id))
    try service.share(true)
    return (person, service)
  }

  private func openPeople(as person: LaneService, at address: String) -> XCUIApplication {
    let app = launchOrbis(address: address, token: person.token, arguments: ["-flags", "all-on"])
    self.app = app
    let bar = app.tabBars.buttons
    XCTAssertTrue(bar["Home"].waitForExistence(timeout: 30), app.debugDescription)
    // With no Sets, Home has nothing to press, so the remote is on the bar.
    XCTAssertTrue(waitUntil(timeout: 15) { bar["Home"].hasFocus }, app.debugDescription)
    XCTAssertTrue(moveFocus(to: bar["People"], pressing: .right, limit: 2))
    XCTAssertTrue(app.descendants(matching: .any)["tv-people"].waitForExistence(timeout: 15))
    return app
  }
}

/// What only these journeys ask of the service.
extension LaneService {
  private struct Key: Decodable { let token: String }
  private struct Ignored: Decodable {}

  /// Turns Social on or off for this Person.
  fileprivate func share(_ isOn: Bool) throws {
    let _: Ignored = try ask("PATCH", "me", ["social": isOn])
  }

  fileprivate func see(_ personId: String, _ isOn: Bool) throws {
    let _: Ignored = try ask("PUT", "people/\(personId)/filters", ["see": isOn])
  }

  /// A key for another Person. Host only.
  fileprivate func addKey(for personId: String) throws -> String {
    let key: Key = try ask("POST", "admin/people/\(personId)/keys", ["label": "TV journey"])
    return key.token
  }

  fileprivate func removePerson(_ id: String) throws {
    let _: Ignored = try ask("DELETE", "admin/people/\(id)", nil)
  }

  private func ask<Answer: Decodable>(_ method: String, _ path: String, _ body: [String: Any]?) throws -> Answer {
    guard let endpoint = URL(string: "\(address)/\(path)") else { throw URLError(.badURL) }
    var request = URLRequest(url: endpoint)
    request.httpMethod = method
    request.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "content-type")
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    var result: Result<Data, Error> = .failure(URLError(.timedOut))
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: request) { data, response, error in
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      if let error {
        result = .failure(error)
      } else if !(200..<300).contains(status) {
        result = .failure(URLError(.badServerResponse, userInfo: ["status": status]))
      } else {
        result = .success(data ?? Data())
      }
      done.signal()
    }.resume()
    guard done.wait(timeout: .now() + 20) == .success else { throw URLError(.timedOut) }
    return try JSONDecoder().decode(Answer.self, from: result.get())
  }
}
