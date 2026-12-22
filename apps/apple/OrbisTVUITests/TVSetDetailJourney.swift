import XCTest

/// The new Set page, behind `tv-redesign`: Resume and Start Over, the More menu, the tag line, and a
/// Tracklist that opens where the person stopped.
final class TVSetDetailJourney: XCTestCase {
  private var app: XCUIApplication?

  override func tearDown() {
    app?.terminate()
    app = nil
    super.tearDown()
  }

  func testASetResumesQueuesAndPlaysFromATrack() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(
      title: "Night boat to the islands", url: "https://www.youtube.com/watch?v=tvsetpage01",
      tags: ["house", "uk garage"])
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    try service.seedTracklist(set.id)
    try service.setPosition(of: set.id, to: 14)
    let app = open(set, on: service)
    let remote = XCUIRemote.shared
    let play = app.buttons["detail-play-toggle"]
    let stopped = track("Second Cue", in: app)

    XCTAssertTrue(waitUntil { play.hasFocus }, "The page must open on Play\n\(app.debugDescription)")
    XCTAssertEqual(play.label, "Resume from 0:14")
    XCTAssertTrue(app.buttons["detail-tag-house"].exists)
    XCTAssertEqual(app.buttons["detail-tag-uk garage"].label, "Tag, uk garage")
    XCTAssertTrue(stopped.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(stopped.label.hasSuffix("You stopped here"), stopped.label)
    XCTAssertTrue(waitUntilSettled(play))
    capture("set-page-resume")

    // More, after Start Over, holds the queue actions. A menu's button does not say it has focus.
    XCTAssertTrue(moveFocus(to: app.buttons["detail-play-from-beginning"], pressing: .right, limit: 1))
    remote.press(.right)
    remote.press(.select)
    let queue = app.descendants(matching: .any)["detail-add-to-queue"]
    XCTAssertTrue(queue.waitForExistence(timeout: 10), app.debugDescription)
    capture("set-page-more")
    remote.press(.down)
    remote.press(.select)
    let notice = app.staticTexts["detail-queue-notice"]
    XCTAssertTrue(notice.waitForExistence(timeout: 10), app.debugDescription)
    XCTAssertEqual(notice.label, "Added to the queue")
    // Other journeys leave Sets in this Person's queue.
    XCTAssertEqual(try service.queue().ids.last, set.id)

    // The remote lands on the track the person stopped in, and can pass one that has no time.
    XCTAssertTrue(moveFocus(to: stopped, pressing: .right, limit: 3), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(stopped))
    capture("set-page-tracklist")
    // Which view inside the untimed row has focus is the system's, so its stop shows by the way back.
    remote.press(.down)
    XCTAssertTrue(waitUntil { !stopped.hasFocus }, "An untimed track must take focus")
    XCTAssertTrue(moveFocus(to: stopped, pressing: .up, limit: 1))
    let first = track("First Cue", in: app)
    XCTAssertTrue(moveFocus(to: first, pressing: .up, limit: 1))
    remote.press(.select)
    XCTAssertTrue(waitUntil(timeout: 20) { play.label == "Pause" }, "A press on a track must play it")
    XCTAssertTrue(waitUntil { first.label.hasSuffix("Playing") }, first.label)
    capture("set-page-playing")

    remote.press(.menu)
    XCTAssertTrue(waitUntil { app.buttons["home-recent-\(set.id)"].hasFocus }, "Menu must return to the tile")
  }

  func testASetWithNoTracklistOffersOnlyPlay() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(
      title: "One take at the kitchen table", url: "https://www.youtube.com/watch?v=tvsetpage02")
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    try service.seedNoTracklist(set.id)
    let app = open(set, on: service)
    let play = app.buttons["detail-play-toggle"]

    XCTAssertTrue(waitUntil { play.hasFocus }, app.debugDescription)
    XCTAssertEqual(play.label, "Play")
    XCTAssertTrue(app.staticTexts["tracklist-none"].waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertFalse(app.buttons["detail-play-from-beginning"].exists, "There is no place to start over from")
    XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'detail-tag-'")).firstMatch.exists)
    capture("set-page-no-tracklist")
  }

  /// A track's row, which has the focus and not the button inside it.
  private func track(_ title: String, in app: XCUIApplication) -> XCUIElement {
    app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
  }

  private func open(_ set: LaneService.Set, on service: LaneService) -> XCUIApplication {
    let app = launchOrbis(address: service.address, token: service.token, arguments: ["-flags", "all-on"])
    self.app = app
    let tile = app.buttons["home-recent-\(set.id)"]
    XCTAssertTrue(tile.waitForExistence(timeout: 30), app.debugDescription)
    XCTAssertTrue(moveFocus(to: tile, pressing: .down, limit: 4))
    XCUIRemote.shared.press(.select)
    XCTAssertTrue(app.buttons["detail-play-toggle"].waitForExistence(timeout: 15), app.debugDescription)
    return app
  }
}
