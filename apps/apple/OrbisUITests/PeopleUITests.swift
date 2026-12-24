import XCTest

/// People with Social on, and the Group Library read from each friend's Library. Opening People
/// once crashed the app as the Group Library loaded.
final class PeopleUITests: PlaylistJourney {
  func testPeopleShowsTheGroupLibrary() throws {
    let host = try LaneService()
    let friend = try LaneService.settingsPerson()
    try host.turnOnSocial()
    try friend.turnOnSocial()
    let titles = (1...3).map { unique("Group \($0)") }
    for title in titles { _ = try friend.saveSet(title: title, url: youtubeURL()) }
    var steps: [[String: Any]] = [["name": "both Persons turn Social on", "friendSets": titles]]

    let app = try launch()
    selectTab("People", in: app)
    let library = app.buttons["group-library"]
    XCTAssertTrue(
      library.waitForExistence(timeout: 30),
      "People must offer the Group Library\n\(app.debugDescription)")
    let newest = app.descendants(matching: .any)
      .matching(NSPredicate(format: "identifier BEGINSWITH %@", "group-new-")).firstMatch
    XCTAssertTrue(
      newest.waitForExistence(timeout: 30),
      "New in the Group must list the friend's Sets\n\(app.debugDescription)")
    capture("01-people")
    steps.append(["name": "People shows the Group Library"])

    // Leaving and opening People again cancels the Group Library's load midway and starts it
    // over, which is when its requests finish against a load that has moved on.
    for round in 1...8 {
      selectTab("Home", in: app)
      selectTab("People", in: app)
      XCTAssertEqual(app.state, .runningForeground, "the app must survive round \(round)")
    }
    XCTAssertTrue(library.waitForExistence(timeout: 30), "People still shows the Group Library")
    steps.append(["name": "People opens eight more times", "state": "runningForeground"])

    let people = app.scrollViews["people-list"]
    people.swipeDown()
    XCTAssertTrue(library.waitForExistence(timeout: 30), "a refresh keeps the Group Library")
    XCTAssertEqual(app.state, .runningForeground, "the app must survive a refresh")
    steps.append(["name": "a pull refreshes People"])

    tapAtCentre(of: library, in: app)
    let page = app.descendants(matching: .any)["group-library-page"]
    XCTAssertTrue(page.waitForExistence(timeout: 15), "the Group Library opens\n\(app.debugDescription)")
    for title in titles {
      let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
      XCTAssertTrue(
        row.waitForExistence(timeout: 15),
        "the Group Library lists \(title)\n\(app.debugDescription)")
    }
    capture("02-group-library")
    steps.append(["name": "the Group Library lists every friend Set"])

    XCTAssertEqual(app.state, .runningForeground)
    try record("people", steps)
  }
  /// A friend's Set that was not saved once said nothing, here and in the Group Library.
  func testASaveThatFailsOnAFriendsPageSaysSo() throws {
    let (app, host, set) = try openPeople(quietable: "friend-save")
    let person = app.buttons["person-\(try LaneService.settingsPerson().me().username)"]
    XCTAssertTrue(person.waitForExistence(timeout: 30), app.debugDescription)
    tapAtCentre(of: person, in: app)
    let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", set.title)).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 30), app.debugDescription)
    try host.silence("friend-save")

    saveFromMenu(of: row, in: app)
    readFailure(in: app, as: "friend-save-failed")
    saveFromMenu(of: row, in: app)
    readFailure(in: app, as: "friend-save-failed-again")
  }

  /// The rail on People and the page behind it share what they load, and each shows its own alert.
  func testASaveThatFailsInTheGroupLibrarySaysSo() throws {
    let (app, host, set) = try openPeople(quietable: "group-save")
    let card = app.buttons["group-new-\(set.id)"]
    XCTAssertTrue(card.waitForExistence(timeout: 30), app.debugDescription)
    try host.silence("group-save")

    saveFromMenu(of: card, in: app)
    readFailure(in: app, as: "group-rail-save-failed")

    tapAtCentre(of: app.buttons["group-library"], in: app)
    let save = app.buttons["group-save-\(set.id)"]
    XCTAssertTrue(save.waitForExistence(timeout: 15), app.debugDescription)
    save.tap()
    readFailure(in: app, as: "group-library-save-failed")
    XCTAssertTrue(save.isEnabled, "Save must be there to press again")
  }

  /// People reads itself again when a friend's page closes. With no answer it once lost everything.
  func testComingBackOnAWeakSignalKeepsPeople() throws {
    let (app, host, set) = try openPeople(quietable: "people-back")
    let card = app.buttons["group-new-\(set.id)"]
    XCTAssertTrue(card.waitForExistence(timeout: 30), app.debugDescription)
    let person = app.buttons["person-\(try LaneService.settingsPerson().me().username)"]
    XCTAssertTrue(person.waitForExistence(timeout: 30), app.debugDescription)
    tapAtCentre(of: person, in: app)
    let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", set.title)).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 30), app.debugDescription)
    try host.silence("people-back")

    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertTrue(card.waitForExistence(timeout: 15), app.debugDescription)
    // The app waits 15 s for an answer.
    XCTAssertTrue(app.staticTexts["Offline"].waitForExistence(timeout: 120), app.debugDescription)
    XCTAssertTrue(person.exists)
    XCTAssertTrue(card.exists, "The Group Library must stay too")
    capture("people-offline")
  }

  /// A friend's Set can play here without being saved, so its menu in Now Playing offers only that.
  func testAFriendsSetInNowPlayingCanBeSaved() throws {
    let host = try LaneService()
    let friend = try LaneService.settingsPerson()
    try host.turnOnSocial()
    try friend.turnOnSocial()
    let set = try friend.saveReadySet(title: unique("Theirs"), url: youtubeURL())
    addTeardownBlock {
      _ = try? host.removeSet(set.id)
      _ = try? friend.removeSet(set.id)
    }
    let app = try launch()
    selectTab("People", in: app)
    let card = app.buttons["group-new-\(set.id)"]
    XCTAssertTrue(card.waitForExistence(timeout: 30), app.debugDescription)
    tapAtCentre(of: card, in: app)
    let miniPlayer = app.buttons.matching(
      NSPredicate(
        format: "identifier == %@ AND label == %@", "mini-player", "Now playing, \(set.title)")
    ).firstMatch
    XCTAssertTrue(miniPlayer.waitForExistence(timeout: 30), app.debugDescription)
    miniPlayer.tap()

    let actions = app.buttons["detail-actions"]
    XCTAssertTrue(actions.waitForExistence(timeout: 10), app.debugDescription)
    actions.tap()
    let save = app.buttons["detail-save"]
    XCTAssertTrue(save.waitForExistence(timeout: 10), app.debugDescription)
    for hidden in ["detail-playlist", "detail-edit-tags", "detail-rename-action", "detail-remove"] {
      XCTAssertFalse(app.buttons[hidden].exists, "\(hidden) is for a Set in the Library")
    }
    capture("now-playing-menu-outside-library")
    save.tap()

    XCTAssertTrue(save.waitForNonExistence(timeout: 10), app.debugDescription)
    let saved = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in (try? host.set(id: set.id)) != nil }, object: nil)
    XCTAssertEqual(
      XCTWaiter.wait(for: [saved], timeout: 30), .completed, "the Set must be in this Library")
  }

  /// People as the host sees it, with one new Set from a friend.
  private func openPeople(
    quietable name: String
  ) throws -> (app: XCUIApplication, host: LaneService, set: LaneService.Set) {
    let host = try LaneService()
    let friend = try LaneService.settingsPerson()
    try host.turnOnSocial()
    try friend.turnOnSocial()
    let set = try friend.saveSet(title: unique("Theirs"), url: youtubeURL())
    addTeardownBlock { _ = try? friend.removeSet(set.id) }
    let app = launchOrbis(address: try LaneService.quietableAddress(name), token: host.token)
    selectTab("People", in: app)
    return (app, host, set)
  }

  private func saveFromMenu(of set: XCUIElement, in app: XCUIApplication) {
    set.press(forDuration: 1)
    let save = app.buttons["Save to Library"]
    XCTAssertTrue(save.waitForExistence(timeout: 10), app.debugDescription)
    save.tap()
  }

  /// The app waits 15 s for an answer.
  private func readFailure(in app: XCUIApplication, as name: String) {
    let alert = app.alerts["Orbis could not save this Set"]
    XCTAssertTrue(alert.waitForExistence(timeout: 120), app.debugDescription)
    capture(name)
    alert.buttons["OK"].tap()
    XCTAssertTrue(alert.waitForNonExistence(timeout: 5), app.debugDescription)
  }
}
