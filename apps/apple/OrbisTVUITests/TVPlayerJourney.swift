import XCTest

/// The new Now Playing, behind `tv-redesign`: the tape under the remote, the plain bar of a Set with
/// no Tracklist, Up Next, and the page at rest.
final class TVPlayerJourney: XCTestCase {
  private var app: XCUIApplication?

  override func tearDown() {
    app?.terminate()
    app = nil
    super.tearDown()
  }

  func testTheTapeGoesToATrackAndToAPlaceInsideOne() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(
      title: "All Night at the Harbour", url: "https://www.youtube.com/watch?v=laneSetPg01")
    let next = try service.saveReadySet(title: "The one after", url: "https://www.youtube.com/watch?v=tvplayer01")
    addTeardownBlock { for set in [set, next] { _ = try? service.removeSet(set.id) } }
    try service.seedTracklist(set.id)
    let app = launch(service)
    let screen = app.descendants(matching: .any)
    let remote = XCUIRemote.shared
    let tape = screen["now-playing-tape"]
    let cursor = screen["now-playing-cursor"]

    // At rest, with nothing in the player.
    openNowPlaying(in: app)
    XCTAssertTrue(app.buttons["now-playing-rest-play"].waitForExistence(timeout: 15), app.debugDescription)
    capture("player-rest")
    XCTAssertTrue(pressUntil(.left, limit: 5) { app.tabBars.buttons["Home"].hasFocus })

    play(set, in: app)
    _ = try service.addToQueue(next.id)
    openNowPlaying(in: app)
    remote.press(.down)
    XCTAssertTrue(waitUntil { tape.hasFocus }, "Down from the bar must land on the tape\n\(app.debugDescription)")
    XCTAssertTrue(waitUntil { screen["now-playing-paused"].exists }, "The page must say the Set is paused")
    XCTAssertTrue(waitUntilSettled(tape))
    capture("player-tape-focus")

    // Right picks the next track without moving the Set, and Menu lets go of it.
    let before = elapsed(in: app)
    XCTAssertLessThan(before, 12, "The Set must still be in its first track")
    remote.press(.right)
    XCTAssertTrue(waitUntil { cursor.exists && cursor.label.contains("Second Cue") }, app.debugDescription)
    XCTAssertTrue(waitUntilSettled(cursor))
    capture("player-tape-track")
    XCTAssertEqual(elapsed(in: app), before, "A pick must not move the Set")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { !cursor.exists }, "Menu must let go of the pick")
    XCTAssertTrue(tape.hasFocus, "Menu must leave the remote on the tape")

    // Picked again, a press goes there.
    remote.press(.right)
    XCTAssertTrue(waitUntil { cursor.exists })
    remote.press(.select)
    XCTAssertTrue(waitUntil { (12...13).contains(self.elapsed(in: app)) }, "A press must go to the track")
    XCTAssertTrue(waitUntil { screen["now-playing-cue"].label == "Second Cue" })
    XCTAssertFalse(cursor.exists)

    // A press with nothing picked moves by time, here to a place inside the track.
    remote.press(.select)
    XCTAssertTrue(waitUntil { cursor.exists })
    remote.press(.right)
    XCTAssertTrue(waitUntil { cursor.label.contains("0:22") }, cursor.label)
    remote.press(.right)
    XCTAssertTrue(waitUntil { cursor.label.contains("0:32") }, cursor.label)
    XCTAssertTrue(waitUntilSettled(cursor))
    capture("player-tape-time")
    remote.press(.select)
    XCTAssertTrue(waitUntil { (31...33).contains(self.elapsed(in: app)) }, "A press must go to the place")

    // Up leaves the tape for Up Next, and Down comes back.
    let upNext = app.buttons["now-playing-queue"]
    remote.press(.up)
    XCTAssertTrue(waitUntil { upNext.hasFocus }, "Up must leave the tape")
    XCTAssertTrue(waitUntilSettled(upNext))
    capture("player-up-next-focus")
    remote.press(.down)
    XCTAssertTrue(waitUntil { tape.hasFocus }, "Down must return to the tape")
    remote.press(.up)
    XCTAssertTrue(waitUntil { upNext.hasFocus })
    remote.press(.select)
    let queued = app.buttons["queue-entry-\(next.id)"]
    XCTAssertTrue(queued.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(waitUntil { app.buttons["queue-entry-\(set.id)"].hasFocus }, "The list must take focus")
    XCTAssertTrue(waitUntilSettled(queued))
    capture("player-up-next")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { upNext.hasFocus }, "Menu must close Up Next onto its button")
  }

  func testASetWithNoTracklistHasAPlainBar() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(
      title: "夜行バス 東京・商店街の真ん中で朝まで続く長い夜のライブセット 第十四回",
      url: "https://www.youtube.com/watch?v=laneSetPg03")
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    try service.seedNoTracklist(set.id)
    let app = launch(service)
    let screen = app.descendants(matching: .any)
    let remote = XCUIRemote.shared
    let tape = screen["now-playing-tape"]
    let cursor = screen["now-playing-cursor"]

    play(set, in: app)
    openNowPlaying(in: app)
    remote.press(.down)
    XCTAssertTrue(waitUntil { tape.hasFocus }, app.debugDescription)
    let before = elapsed(in: app)
    remote.press(.right)
    XCTAssertTrue(waitUntil { cursor.exists })
    XCTAssertTrue(waitUntilSettled(cursor))
    capture("player-plain-bar")
    remote.press(.select)
    XCTAssertTrue(
      waitUntil { (before + 9...before + 11).contains(self.elapsed(in: app)) }, "One step must move 10 seconds")
  }

  private func launch(_ service: LaneService) -> XCUIApplication {
    let app = launchOrbis(address: service.address, token: service.token, arguments: ["-flags", "all-on"])
    self.app = app
    XCTAssertTrue(app.descendants(matching: .any)["tv-home"].waitForExistence(timeout: 30))
    return app
  }

  /// Plays a Set from its tile on Home and pauses it at once, so it stays where the test put it, and
  /// leaves the remote on Home's tab.
  private func play(_ set: LaneService.Set, in app: XCUIApplication) {
    let tile = app.buttons["home-recent-\(set.id)"]
    XCTAssertTrue(tile.waitForExistence(timeout: 30), app.debugDescription)
    XCTAssertTrue(
      pressUntil(.down, limit: 4) {
        app.buttons.matching(Self.recentTiles).allElementsBoundByIndex.contains { $0.hasFocus }
      })
    XCTAssertTrue(moveFocus(to: tile, pressing: .right, limit: 8), app.debugDescription)
    XCUIRemote.shared.press(.select)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 15))
    XCTAssertTrue(moveFocus(to: play, pressing: .down, limit: 3))
    XCUIRemote.shared.press(.select)
    XCTAssertTrue(waitUntil(timeout: 20) { play.label == "Pause" }, "The Set must play")
    XCUIRemote.shared.press(.playPause)
    XCTAssertTrue(waitUntil { play.label != "Pause" }, "The remote's button must pause")
    XCTAssertTrue(pressUntil(.menu, limit: 3) { app.tabBars.buttons["Home"].hasFocus })
  }

  private static let recentTiles = NSPredicate(format: "identifier BEGINSWITH 'home-recent-'")

  private func openNowPlaying(in app: XCUIApplication) {
    let tab = app.tabBars.buttons["Now Playing"]
    XCTAssertTrue(pressUntil(.right, limit: 5) { tab.hasFocus }, app.debugDescription)
  }

  private func elapsed(in app: XCUIApplication) -> Int {
    app.staticTexts["now-playing-elapsed"].label.split(separator: ":").compactMap { Int($0) }
      .reduce(0) { $0 * 60 + $1 }
  }
}
