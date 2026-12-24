import XCTest

/// The new Search, behind `tv-redesign`: suggestions under the system's keyboard, then the Sets and
/// the tracks they lead to.
final class TVSearchJourney: XCTestCase {
  private var app: XCUIApplication?

  override func tearDown() {
    app?.terminate()
    app = nil
    super.tearDown()
  }

  func testSuggestionsAndTypingFindSetsAndTracks() throws {
    let service = try LaneService.settingsPerson()
    let sets = try [("Cellar at noon", ["harbour"]), ("Early ferry", ["harbour", "techno"]), ("Attic hours", [])]
      .enumerated().map { index, set in
        try service.saveReadySet(
          title: set.0, url: "https://www.youtube.com/watch?v=tvsearch00\(index)", tags: set.1)
      }
    addTeardownBlock { for set in sets { _ = try? service.removeSet(set.id) } }
    try service.seedTracklist(sets[2].id)
    let app = launchOrbis(address: service.address, token: service.token, arguments: ["-flags", "all-on"])
    self.app = app
    let remote = XCUIRemote.shared
    let bar = app.tabBars.buttons
    let lead = app.buttons["home-lead-play"]
    XCTAssertTrue(waitUntil(timeout: 30) { lead.exists && lead.hasFocus }, app.debugDescription)
    XCTAssertTrue(moveFocus(to: bar["Home"], pressing: .menu, limit: 1))
    XCTAssertTrue(moveFocus(to: bar["Search"], pressing: .right, limit: 5))
    let screen = app.descendants(matching: .any)
    XCTAssertTrue(screen["search-untouched"].waitForExistence(timeout: 15), app.debugDescription)

    // A Tag is offered before a letter is typed, and leads to the Sets that carry it.
    remote.press(.down)
    let tag = app.buttons["#harbour"].firstMatch
    XCTAssertTrue(tag.waitForExistence(timeout: 15), app.debugDescription)
    capture("search-suggestions")
    XCTAssertTrue(
      pressUntil(.down, limit: 2) { tag.hasFocus } || moveFocus(to: tag, pressing: .left, limit: 3),
      app.debugDescription)
    capture("search-suggestion-focused")
    remote.press(.select)
    let result = { (index: Int) in app.buttons["search-result-\(sets[index].id)"] }
    XCTAssertTrue(waitUntil(timeout: 15) { result(0).exists && result(1).exists }, app.debugDescription)
    XCTAssertFalse(result(2).exists)
    XCTAssertTrue(pressUntil(.down, limit: 4) { result(0).hasFocus || result(1).hasFocus }, app.debugDescription)
    capture("search-by-tag")

    // A Set opens from here, and Menu comes back to its tile.
    remote.press(.select)
    XCTAssertTrue(screen["tv-set-page"].waitForExistence(timeout: 15))
    remote.press(.menu)
    XCTAssertTrue(waitUntil { result(0).hasFocus || result(1).hasFocus }, "Menu must return to the tile")

    // Typing finds a track inside a Tracklist, which plays its Set from there.
    let field = app.searchFields.firstMatch
    let keyboard = app.keyboards.firstMatch
    XCTAssertTrue(pressUntil(.up, limit: 4) { keyboard.hasFocus }, app.debugDescription)
    app.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "#harbour".count))
    XCTAssertTrue(screen["search-untouched"].waitForExistence(timeout: 10), app.debugDescription)
    app.typeText("second cue")
    let track = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'search-cue-'")).firstMatch
    XCTAssertTrue(track.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(moveFocus(to: track, pressing: .down, limit: 4), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(track))
    capture("search-track")
    remote.press(.select)
    XCTAssertTrue(
      waitUntil(timeout: 20) { (try? service.queue().activeSetId) == sets[2].id }, "The track's Set must play")

    // The search that led somewhere is offered again; one that finds nothing says so and clears.
    XCTAssertTrue(pressUntil(.up, limit: 4) { keyboard.hasFocus }, app.debugDescription)
    app.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "second cue".count))
    let recent = app.buttons["second cue"].firstMatch
    XCTAssertTrue(recent.waitForExistence(timeout: 10), app.debugDescription)
    capture("search-recent")
    app.typeText("zzz")
    XCTAssertTrue(screen["search-no-results"].waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(moveFocus(to: app.buttons["Clear search"].firstMatch, pressing: .down, limit: 3))
    capture("search-no-results")
    remote.press(.select)
    XCTAssertTrue(screen["search-untouched"].waitForExistence(timeout: 10), app.debugDescription)
    XCTAssertFalse((field.value as? String ?? "").contains("zzz"), "The field must empty too")

    // A name the Library can be filtered by leads there.
    XCTAssertTrue(pressUntil(.up, limit: 4) { keyboard.hasFocus }, app.debugDescription)
    app.typeText("harb")
    let harbour = app.buttons["search-library-tag-harbour"]
    XCTAssertTrue(harbour.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(moveFocus(to: harbour, pressing: .down, limit: 4), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(harbour))
    capture("search-show-in-library")
    remote.press(.select)
    let count = app.staticTexts["library-count"]
    XCTAssertTrue(waitUntil(timeout: 15) { count.exists && count.label == "2 Sets" }, app.debugDescription)
  }

  /// A service that takes the search and never answers: the Sets this TV holds show, and one line
  /// says that they may not be all.
  func testAWeakSignalStillFindsWhatThisTVHolds() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(
      title: "Quayside at dusk", url: "https://www.youtube.com/watch?v=tvsearch010")
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    let app = launchOrbis(
      address: try LaneService.quietableAddress("tv-search"), token: service.token,
      arguments: ["-flags", "all-on"])
    self.app = app
    let bar = app.tabBars.buttons
    let lead = app.buttons["home-lead-play"]
    XCTAssertTrue(waitUntil(timeout: 30) { lead.exists && lead.hasFocus }, app.debugDescription)
    try service.silence("tv-search")
    XCTAssertTrue(moveFocus(to: bar["Home"], pressing: .menu, limit: 1))
    XCTAssertTrue(moveFocus(to: bar["Search"], pressing: .right, limit: 5))
    XCTAssertTrue(
      app.descendants(matching: .any)["search-untouched"].waitForExistence(timeout: 15), app.debugDescription)
    let keyboard = app.keyboards.firstMatch
    XCTAssertTrue(pressUntil(.down, limit: 3) { keyboard.hasFocus }, app.debugDescription)
    app.typeText("quayside")

    let result = app.buttons["search-result-\(set.id)"]
    XCTAssertTrue(result.waitForExistence(timeout: 10), app.debugDescription)
    let place = result.frame
    capture("search-weak-signal")
    let notice = app.descendants(matching: .any)["library-notice"].firstMatch
    XCTAssertTrue(notice.waitForExistence(timeout: 90), app.debugDescription)
    XCTAssertEqual(result.frame, place, "The line must not move the page")
    capture("search-weak-signal-failed")
  }

  /// A track has no word to change, so a line above the page says why its play failed.
  func testATrackThatDoesNotPlaySaysWhyAboveThePage() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(title: "Attic hours", url: "https://www.youtube.com/watch?v=tvsearch020")
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    try service.seedTracklist(set.id)
    let name = "tv-track-fails"
    let app = launchOrbis(
      address: try LaneService.quietableAddress(name), token: service.token, arguments: ["-flags", "all-on"])
    self.app = app
    let bar = app.tabBars.buttons
    let lead = app.buttons["home-lead-play"]
    XCTAssertTrue(waitUntil(timeout: 30) { lead.exists && lead.hasFocus }, app.debugDescription)
    XCTAssertTrue(moveFocus(to: bar["Home"], pressing: .menu, limit: 1))
    XCTAssertTrue(moveFocus(to: bar["Search"], pressing: .right, limit: 5))
    XCTAssertTrue(
      app.descendants(matching: .any)["search-untouched"].waitForExistence(timeout: 15), app.debugDescription)
    let keyboard = app.keyboards.firstMatch
    XCTAssertTrue(pressUntil(.down, limit: 3) { keyboard.hasFocus }, app.debugDescription)
    app.typeText("second cue")
    let track = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'search-cue-'")).firstMatch
    XCTAssertTrue(track.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(moveFocus(to: track, pressing: .down, limit: 4), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(track))
    let place = track.frame
    try service.silence(name)

    XCUIRemote.shared.press(.select)
    let reason = app.descendants(matching: .any)["play-failure"].firstMatch
    // The app waits 15 s for an answer.
    XCTAssertTrue(reason.waitForExistence(timeout: 40), app.debugDescription)
    XCTAssertTrue(reason.label.hasSuffix("Press again to try again."), reason.label)
    XCTAssertTrue(track.hasFocus, "The remote must stay on the track")
    XCTAssertEqual(track.frame, place, "The line must not move the page")
    XCTAssertFalse(reason.frame.intersects(track.frame), "The line must not cover the track")
    capture("search-track-failed")
    XCUIRemote.shared.press(.select)
    XCTAssertTrue(waitUntil(timeout: 5) { !reason.exists }, "The line goes when the next play starts")
  }
}
