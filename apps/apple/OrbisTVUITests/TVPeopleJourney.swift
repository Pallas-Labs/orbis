import XCTest

/// The new People, behind `tv-redesign`: from the invite to a friend's Set playing on this TV and
/// saved, and You, which holds Settings.
final class TVPeopleJourney: XCTestCase {
  private var app: XCUIApplication?

  override func tearDown() {
    app?.terminate()
    app = nil
    super.tearDown()
  }

  func testAnInviteLeadsToAFriendsSetPlayingHere() throws {
    let host = try LaneService()
    let person = try LaneService.settingsPerson()
    let friend = try host.me().username
    let own = try person.saveReadySet(
      title: "My own Set", url: "https://www.youtube.com/watch?v=tvpeople001")
    let heard = try host.saveReadySet(
      title: "Heard next door", url: "https://www.youtube.com/watch?v=tvpeople002")
    let bare = try host.saveSet(
      title: "Not on the service", url: "https://www.youtube.com/watch?v=tvpeople003")
    let playlist = try host.createPlaylist(named: "A friend's evenings")
    try host.setMembers(of: playlist.id, to: [bare.id, heard.id])
    addTeardownBlock {
      try? host.deletePlaylist(playlist.id)
      for set in [heard, bare] { _ = try? host.removeSet(set.id) }
      for set in [own, heard, bare] { _ = try? person.removeSet(set.id) }
    }
    try host.turnOnSocial()
    // A play the friend started and left, which they are not listening to now.
    _ = try host.play(heard.id)

    let app = openPeople(as: person)
    let remote = XCUIRemote.shared
    let screen = app.descendants(matching: .any)

    // One sentence and one button, and nobody made up.
    let invite = screen["social-invite"]
    let turnOn = app.buttons["social-turn-on"]
    XCTAssertTrue(invite.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(moveFocus(to: turnOn, pressing: .down, limit: 2), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(turnOn))
    capture("people-invite")
    remote.press(.select)
    let circle = app.buttons["person-\(friend)"]
    XCTAssertTrue(circle.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertFalse(invite.exists)

    // A friend who is not listening: the remote waits on the page, then takes its first Set. On the
    // tab bar, Menu would leave the app.
    XCTAssertTrue(moveFocus(to: circle, pressing: .down, limit: 3), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(circle))
    capture("people-group")
    remote.press(.select)
    XCTAssertTrue(screen["person-page"].waitForExistence(timeout: 15))
    let tiles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'friend-'"))
    let played = app.buttons["friend-recent-\(heard.id)"]
    XCTAssertTrue(
      waitUntil(timeout: 20) { played.exists && played.hasFocus },
      "The remote must land on the friend's first Set\n\(app.debugDescription)")
    XCTAssertTrue(app.staticTexts["Played Lately"].exists, app.debugDescription)
    capture("people-friend")

    // A Set with no audio can be reached, says so, and is offered to save.
    let offered = app.buttons["friend-\(playlist.id)-\(bare.id)"]
    XCTAssertTrue(
      pressUntil(.down, limit: 4) {
        tiles.allElementsBoundByIndex.contains { $0.hasFocus && $0.identifier.hasPrefix("friend-\(playlist.id)-") }
      }, app.debugDescription)
    XCTAssertTrue(moveFocus(to: offered, pressing: .left, limit: 2))
    XCTAssertTrue(offered.label.contains("Not downloaded"), offered.label)
    remote.press(.select)
    // A dialog's button holds another of the same name.
    let save = app.buttons["Save to Library"].firstMatch
    XCTAssertTrue(save.waitForExistence(timeout: 10), app.debugDescription)
    capture("people-friend-offer")
    XCTAssertTrue(moveFocus(to: save, pressing: .right, limit: 1))
    remote.press(.select)
    XCTAssertTrue(
      waitUntil(timeout: 20) { (try? person.library().contains { $0.url == bare.url }) ?? false },
      "The Set must be in the person's own Library")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { circle.exists && circle.hasFocus }, "Menu must return to the friend")

    // The friend plays a Set on another device, which saves its position as it goes.
    _ = try host.play(heard.id)
    let playing = Listener(host, heard.id)
    defer { playing.stop() }
    let listening = app.buttons["listening-\(friend)"]
    XCTAssertTrue(listening.waitForExistence(timeout: 30), app.debugDescription)
    XCTAssertTrue(circle.hasFocus, "A shelf that arrives must not move the remote")
    XCTAssertTrue(moveFocus(to: listening, pressing: .up, limit: 2))
    XCTAssertTrue(waitUntilSettled(listening))
    capture("people-listening")
    remote.press(.select)
    let play = app.buttons["person-play-now"]
    XCTAssertTrue(waitUntil(timeout: 15) { play.exists && play.hasFocus }, app.debugDescription)
    XCTAssertTrue(waitUntilSettled(play))
    capture("people-friend-listening")
    remote.press(.select)
    XCTAssertTrue(waitUntil(timeout: 20) { play.label == "Pause" }, "The friend's Set must play here")

    // Saving keeps the remote on the button, which then opens the Set.
    let saveNow = app.buttons["person-save-now"]
    XCTAssertTrue(moveFocus(to: saveNow, pressing: .right, limit: 1))
    XCTAssertEqual(saveNow.label, "Save to Library")
    remote.press(.select)
    XCTAssertTrue(waitUntil(timeout: 20) { saveNow.label == "Open Set" }, saveNow.label)
    XCTAssertTrue(saveNow.hasFocus)
    remote.press(.select)
    XCTAssertTrue(screen["tv-set-page"].waitForExistence(timeout: 15), app.debugDescription)
    remote.press(.menu)
    XCTAssertTrue(waitUntil { saveNow.exists && saveNow.hasFocus }, "Menu must return to the friend's page")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { listening.exists && listening.hasFocus }, "Menu must return to People")
  }

  func testHoldingWhatAFriendHearsSavesItThenOpensIt() throws {
    let host = try LaneService()
    let person = try LaneService.settingsPerson()
    let friend = try host.me().username
    let own = try person.saveReadySet(title: "My own Set", url: "https://www.youtube.com/watch?v=tvpeople008")
    let heard = try host.saveReadySet(title: "Heard next door", url: "https://www.youtube.com/watch?v=tvpeople009")
    addTeardownBlock {
      _ = try? host.removeSet(heard.id)
      for set in [own, heard] { _ = try? person.removeSet(set.id) }
    }
    try host.turnOnSocial()
    try person.turnOnSocial()
    _ = try host.play(heard.id)
    let playing = Listener(host, heard.id)
    defer { playing.stop() }

    let app = openPeople(as: person)
    let screen = app.descendants(matching: .any)
    let listening = app.buttons["listening-\(friend)"]
    XCTAssertTrue(listening.waitForExistence(timeout: 30), app.debugDescription)
    XCTAssertTrue(moveFocus(to: listening, pressing: .down, limit: 3), app.debugDescription)
    let entries = ["Play Here", "Play Next", "Add to Queue", "Save to Library"]
    holdForMenu(entries, in: app)
    capture("people-hold-menu")
    press("Save to Library", of: entries)
    XCTAssertTrue(
      waitUntil(timeout: 20) { (try? person.library().contains { $0.url == heard.url }) ?? false },
      "The Set must be in the person's own Library")
    XCTAssertTrue(waitUntil { listening.hasFocus }, "The remote must be back on the tile")

    let saved = ["Play Here", "Play Next", "Add to Queue", "Go to Set"]
    holdForMenu(saved, in: app)
    press("Go to Set", of: saved)
    XCTAssertTrue(app.staticTexts["detail-title"].waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(screen["tv-set-page"].exists)
    XCUIRemote.shared.press(.menu)
    XCTAssertTrue(waitUntil { listening.exists && listening.hasFocus }, "Menu must return to the tile")
  }

  func testASaveThatFailsSaysSoAndCanBeTriedAgain() throws {
    let host = try LaneService()
    let person = try LaneService.settingsPerson()
    let friend = try host.me().username
    let own = try person.saveReadySet(
      title: "My own Set", url: "https://www.youtube.com/watch?v=tvpeople005")
    let heard = try host.saveReadySet(
      title: "Heard next door", url: "https://www.youtube.com/watch?v=tvpeople006")
    let bare = try host.saveSet(
      title: "Not on the service", url: "https://www.youtube.com/watch?v=tvpeople007")
    let playlist = try host.createPlaylist(named: "A friend's evenings")
    try host.setMembers(of: playlist.id, to: [bare.id])
    addTeardownBlock {
      try? host.deletePlaylist(playlist.id)
      for set in [heard, bare] { _ = try? host.removeSet(set.id) }
      _ = try? person.removeSet(own.id)
    }
    try host.turnOnSocial()
    try person.turnOnSocial()
    _ = try host.play(heard.id)
    let playing = Listener(host, heard.id)
    defer { playing.stop() }

    let app = openPeople(as: person, address: try LaneService.quietableAddress("tv-friend-save"))
    let remote = XCUIRemote.shared
    let listening = app.buttons["listening-\(friend)"]
    XCTAssertTrue(listening.waitForExistence(timeout: 30), app.debugDescription)
    XCTAssertTrue(moveFocus(to: listening, pressing: .down, limit: 3), app.debugDescription)
    remote.press(.select)
    let play = app.buttons["person-play-now"]
    XCTAssertTrue(waitUntil(timeout: 15) { play.exists && play.hasFocus }, app.debugDescription)
    let offered = app.buttons["friend-\(playlist.id)-\(bare.id)"]
    XCTAssertTrue(offered.waitForExistence(timeout: 15), app.debugDescription)
    try person.silence("tv-friend-save")

    let saveNow = app.buttons["person-save-now"]
    XCTAssertTrue(moveFocus(to: saveNow, pressing: .right, limit: 1))
    remote.press(.select)
    readFailure(in: app, as: "people-friend-save-failed")
    XCTAssertTrue(waitUntil { saveNow.hasFocus }, "The remote must be back on the button")
    XCTAssertEqual(saveNow.label, "Save to Library")

    // The same from the question about a Set with no audio, which closes as the save starts.
    XCTAssertTrue(pressUntil(.down, limit: 6) { offered.hasFocus }, app.debugDescription)
    remote.press(.select)
    let save = app.buttons["Save to Library"].firstMatch
    let cancel = app.buttons["Cancel"].firstMatch
    XCTAssertTrue(cancel.waitForExistence(timeout: 10), app.debugDescription)
    XCTAssertTrue(moveFocus(to: save, pressing: .right, limit: 1))
    remote.press(.select)
    readFailure(in: app, as: "people-friend-offer-failed")
    XCTAssertTrue(waitUntil { offered.hasFocus }, "The remote must be back on the Set")
  }

  /// The app waits 15 s for an answer.
  private func readFailure(in app: XCUIApplication, as name: String) {
    let alert = app.alerts["Orbis could not save this Set"]
    XCTAssertTrue(alert.waitForExistence(timeout: 120), app.debugDescription)
    // The button holds another of the same name.
    let ok = alert.buttons["OK"].firstMatch
    XCTAssertTrue(waitUntil { ok.exists && ok.hasFocus }, app.debugDescription)
    XCTAssertTrue(waitUntilSettled(ok))
    capture(name)
    XCUIRemote.shared.press(.select)
    XCTAssertTrue(waitUntil { !alert.exists }, app.debugDescription)
  }

  func testYouMakesASignInCodeAndAsksBeforeSigningOut() throws {
    let person = try LaneService.settingsPerson()
    let own = try person.saveReadySet(
      title: "My own Set", url: "https://www.youtube.com/watch?v=tvpeople004")
    addTeardownBlock { _ = try? person.removeSet(own.id) }
    let app = openPeople(as: person)
    let remote = XCUIRemote.shared
    let screen = app.descendants(matching: .any)
    let you = app.buttons["people-you"]
    XCTAssertTrue(moveFocus(to: you, pressing: .down, limit: 1), app.debugDescription)
    remote.press(.select)

    let another = app.buttons["settings-sign-in-another"]
    XCTAssertTrue(waitUntil(timeout: 15) { another.exists && another.hasFocus }, app.debugDescription)
    XCTAssertEqual(app.staticTexts["settings-username"].label, try person.me().username)
    XCTAssertTrue(app.staticTexts["settings-version"].exists)
    capture("people-you")
    remote.press(.select)
    XCTAssertTrue(screen["settings-sign-in-code"].firstMatch.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(another.hasFocus, "The remote stays on the button")
    XCTAssertEqual(another.label, "New Code")
    capture("people-you-code")

    XCTAssertTrue(moveFocus(to: app.buttons["settings-sign-out"], pressing: .down, limit: 1))
    remote.press(.select)
    let cancel = app.buttons["Cancel"].firstMatch
    XCTAssertTrue(cancel.waitForExistence(timeout: 10), app.debugDescription)
    capture("people-you-sign-out")
    XCTAssertTrue(moveFocus(to: cancel, pressing: .left, limit: 1))
    remote.press(.select)
    XCTAssertTrue(waitUntil { !cancel.exists })
    XCTAssertEqual(try person.meStatus(), 200, "Cancel must not sign out")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { you.exists && you.hasFocus }, "Menu must return to People")
  }

  /// A Person listening on another device, for as long as it saves a position now and then.
  private final class Listener {
    private let timer = DispatchSource.makeTimerSource(queue: .global())

    init(_ service: LaneService, _ setId: String) {
      let start = Date()
      timer.schedule(deadline: .now(), repeating: 5)
      timer.setEventHandler {
        try? service.setPosition(of: setId, to: Int(Date().timeIntervalSince(start)) % 20)
      }
      timer.resume()
    }

    func stop() { timer.cancel() }
  }

  private func openPeople(as person: LaneService, address: String? = nil) -> XCUIApplication {
    let app = launchOrbis(
      address: address ?? person.address, token: person.token, arguments: ["-flags", "all-on"])
    self.app = app
    let bar = app.tabBars.buttons
    let lead = app.buttons["home-lead-play"]
    XCTAssertTrue(waitUntil(timeout: 30) { lead.exists && lead.hasFocus }, app.debugDescription)
    XCTAssertTrue(moveFocus(to: bar["Home"], pressing: .menu, limit: 1))
    XCTAssertTrue(moveFocus(to: bar["People"], pressing: .right, limit: 2))
    XCTAssertTrue(app.descendants(matching: .any)["tv-people"].waitForExistence(timeout: 15))
    return app
  }
}
