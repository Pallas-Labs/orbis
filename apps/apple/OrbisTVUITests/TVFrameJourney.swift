import XCTest

/// The new TV frame, behind `tv-redesign`: five tabs that stay in the bar, the one tile in each of
/// its states, Menu going back a step at a time, and Now Playing keeping the person when a Set ends.
final class TVFrameJourney: XCTestCase {
  private static let tabs = ["Home", "Library", "People", "Now Playing", "Search"]
  private var app: XCUIApplication?
  private var systemAppearance: XCUIDevice.Appearance?

  override func tearDown() {
    app?.terminate()
    app = nil
    if let systemAppearance { XCUIDevice.shared.appearance = systemAppearance }
    super.tearDown()
  }

  func testFiveTabsStayAndAnEndingSetLeavesThePersonOnNowPlaying() throws {
    let service = try LaneService.settingsPerson()
    let ending = try service.saveReadySet(
      title: "The Set that ends", url: "https://www.youtube.com/watch?v=tvframe0001")
    let portrait = try service.saveReadySet(
      title: "Solo Hour", url: "https://www.youtube.com/watch?v=laneSetPg03")
    let japanese = try service.saveReadySet(
      title: "夜行バス 東京・商店街の真ん中で朝まで続く長い夜のライブセット 第十四回",
      url: "https://www.youtube.com/watch?v=tvframe0002")
    let started = try service.saveReadySet(
      title: "Sunrise Session", url: "https://www.youtube.com/watch?v=laneSetPg01")
    let downloading = try service.saveSlowDownloadSet(
      title: "Loft closing party", url: "https://www.youtube.com/watch?v=tvframe0003")
    addTeardownBlock {
      for set in [ending, portrait, japanese, started, downloading] { _ = try? service.removeSet(set.id) }
    }
    _ = try service.named(started.id)
    try service.rename(
      started.id, to: "Sunrise Session from the Far End of the Pier, the Whole Unbroken Six Hours, Part Two")
    try service.setPosition(of: started.id, to: 12)

    // A TV set to light: every capture must still be dark.
    systemAppearance = XCUIDevice.shared.appearance
    XCUIDevice.shared.appearance = .light
    let app = launchOrbis(address: service.address, token: service.token, arguments: ["-flags", "all-on"])
    self.app = app
    let remote = XCUIRemote.shared
    let bar = app.tabBars.buttons
    let screen = app.descendants(matching: .any)

    XCTAssertTrue(screen["tv-home"].waitForExistence(timeout: 30))
    let lead = app.buttons["home-lead-play"]
    let downloadTile = app.buttons["home-recent-\(downloading.id)"]
    XCTAssertTrue(waitUntil(timeout: 30) { lead.exists && lead.hasFocus }, app.debugDescription)
    XCTAssertTrue(downloadTile.waitForExistence(timeout: 10), app.debugDescription)
    XCTAssertEqual(bar.allElementsBoundByIndex.map { $0.label }, Self.tabs)
    XCTAssertTrue(moveFocus(to: bar["Home"], pressing: .menu, limit: 1), "Menu must go to the bar")
    XCTAssertTrue(waitUntilSettled(lead))
    capture("frame-tab-1-home")

    for (index, page) in ["tv-library", "tv-people", "now-playing-rest", "tv-search"].enumerated() {
      let name = Self.tabs[index + 1]
      XCTAssertTrue(pressUntil(.right, limit: 2) { bar[name].hasFocus }, "The remote must reach \(name)")
      XCTAssertTrue(screen[page].waitForExistence(timeout: 15), "\(name) must show \(page)")
      XCTAssertTrue(waitUntilSettled(screen[page]))
      XCTAssertEqual(bar.allElementsBoundByIndex.map { $0.label }, Self.tabs, "No tab moves or leaves on \(name)")
      capture("frame-tab-\(index + 2)-\(page)")
    }

    // Library: the grid under the remote.
    XCTAssertTrue(pressUntil(.left, limit: 6) { bar["Library"].hasFocus })
    let gridTile = app.buttons["library-set-\(started.id)"]
    XCTAssertTrue(gridTile.waitForExistence(timeout: 15))
    XCTAssertTrue(pressUntil(.down, limit: 4) { self.focusedTile(in: app) != nil }, "The grid must take focus")
    XCTAssertTrue(waitUntilSettled(gridTile))
    capture("frame-library-focus")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { bar["Library"].hasFocus }, "Menu must return to the bar")

    // Settings lives in You, inside People.
    XCTAssertTrue(pressUntil(.right, limit: 2) { bar["People"].hasFocus })
    XCTAssertTrue(moveFocus(to: app.buttons["people-you"], pressing: .down, limit: 3))
    remote.press(.select)
    XCTAssertTrue(app.staticTexts["settings-version"].waitForExistence(timeout: 15))
    capture("frame-settings")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { app.buttons["people-you"].hasFocus }, "Menu must return to People")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { bar["People"].hasFocus })

    // Home: the focused tile, then a Set that starts downloading and shows it on its tile.
    XCTAssertTrue(pressUntil(.left, limit: 4) { bar["Home"].hasFocus })
    XCTAssertTrue(moveFocus(to: lead, pressing: .down, limit: 1))
    XCTAssertTrue(waitUntilSettled(lead))
    capture("frame-home-focus")
    XCTAssertTrue(moveFocus(to: downloadTile, pressing: .down, limit: 3))
    remote.press(.select)
    let download = app.buttons["detail-download"]
    XCTAssertTrue(download.waitForExistence(timeout: 15))
    XCTAssertTrue(moveFocus(to: download, pressing: .down, limit: 3))
    remote.press(.select)
    XCTAssertTrue(app.buttons["detail-cancel-download"].waitForExistence(timeout: 15))
    remote.press(.menu)
    XCTAssertTrue(waitUntil { downloadTile.hasFocus }, "Menu must return to the tile that opened the page")
    XCTAssertTrue(waitUntil { downloadTile.label.contains("ownload") }, downloadTile.label)
    XCTAssertTrue(waitUntilSettled(downloadTile))
    capture("frame-home-downloading")

    // Play a Set, then let it end while the remote is on Now Playing's own controls.
    let endingTile = app.buttons["home-recent-\(ending.id)"]
    XCTAssertTrue(moveFocus(to: endingTile, pressing: .right, limit: 6))
    capture("frame-home-shelf-end")
    remote.press(.select)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 15))
    XCTAssertTrue(moveFocus(to: play, pressing: .down, limit: 3))
    remote.press(.select)
    XCTAssertTrue(waitUntil(timeout: 20) { play.label == "Pause" }, "The Set must play")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { endingTile.hasFocus })
    capture("frame-home-playing")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { bar["Home"].hasFocus }, "Menu must return to the bar")
    XCTAssertTrue(pressUntil(.right, limit: 5) { bar["Now Playing"].hasFocus })
    XCTAssertTrue(screen["now-playing"].waitForExistence(timeout: 15))
    let tape = screen["now-playing-tape"]
    let paused = screen["now-playing-paused"]
    XCTAssertTrue(moveFocus(to: tape, pressing: .down, limit: 3))
    capture("frame-now-playing")

    // Paused, so the Set does not end during the next steps.
    remote.press(.playPause)
    XCTAssertTrue(waitUntil { paused.exists })

    // Up Next covers the tabs and is as dark as they are.
    XCTAssertTrue(moveFocus(to: app.buttons["now-playing-queue"], pressing: .up, limit: 2))
    remote.press(.select)
    let queue = screen["queue-screen"]
    XCTAssertTrue(app.buttons["queue-entry-\(ending.id)"].waitForExistence(timeout: 15))
    XCTAssertTrue(waitUntilSettled(queue))
    capture("frame-up-next")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { !queue.exists }, "Menu must close Up Next")

    // A jump out of Now Playing to the tab the person came from, which is the last destination the
    // model had: an Orbis Link opens on Home.
    // The system opens it in the running app; `app.open` would relaunch, with nothing in the player.
    XCUIDevice.shared.system.open(try XCTUnwrap(URL(string: "orbis://s/\(portrait.id)")))
    XCTAssertTrue(screen["tv-set-page"].waitForExistence(timeout: 15), "The link must leave Now Playing")
    let linkedPlay = app.buttons["detail-play-toggle"]
    XCTAssertTrue(
      waitUntil { linkedPlay.exists && linkedPlay.hasFocus }, "The remote must be on the page\n\(app.debugDescription)")
    capture("frame-link-from-now-playing")
    XCTAssertTrue(
      moveFocus(to: bar["Home"], pressing: .menu, limit: 3), "The link opens on Home\n\(app.debugDescription)")
    XCTAssertTrue(pressUntil(.right, limit: 5) { bar["Now Playing"].hasFocus })
    XCTAssertTrue(
      moveFocus(to: tape, pressing: .down, limit: 3), "The Set is still in the player\n\(app.debugDescription)")
    remote.press(.playPause)
    XCTAssertTrue(waitUntil { !paused.exists })
    XCTAssertTrue(
      waitUntil(timeout: 90) { screen["now-playing-rest"].exists }, "The Set must end and Now Playing rest")
    XCTAssertTrue(waitUntilSettled(screen["now-playing-rest"]))
    capture("frame-now-playing-ended")
    XCTAssertFalse(screen["tv-home"].exists, "Home must not come up")
    // A tab says nothing of being selected on tvOS, so Menu shows which one the page belongs to.
    remote.press(.menu)
    XCTAssertTrue(waitUntil { bar["Now Playing"].hasFocus }, "The person stays on Now Playing\n\(app.debugDescription)")
    XCTAssertEqual(bar.allElementsBoundByIndex.map { $0.label }, Self.tabs)
  }

  /// A person presses Down as soon as the page is there, before it has faded in. Earlier, while the
  /// system still shows the page before it, a press does nothing.
  func testDownRightAfterAChangeOfTabsLandsOnThePage() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(title: "Early ferry", url: "https://www.youtube.com/watch?v=tvframe0004")
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    let app = launchOrbis(address: service.address, token: service.token, arguments: ["-flags", "all-on"])
    self.app = app
    let remote = XCUIRemote.shared
    let bar = app.tabBars.buttons
    let lead = app.buttons["home-lead-play"]
    XCTAssertTrue(waitUntil(timeout: 30) { lead.exists && lead.hasFocus }, app.debugDescription)
    remote.press(.menu)
    XCTAssertTrue(waitUntil { bar["Home"].hasFocus })

    let steps: [(XCUIRemote.Button, String, String)] = [
      (.right, "Library", "tv-library"), (.right, "People", "tv-people"), (.left, "Library", "tv-library"),
      (.left, "Home", "tv-home"),
    ]
    for (direction, name, page) in steps {
      remote.press(direction)
      // Asked without a pause, because `waitForExistence` asks once a second.
      let limit = Date().addingTimeInterval(15)
      while !app.descendants(matching: .any)[page].exists, Date() < limit {}
      remote.press(.down)
      guard waitUntil({ !bar.allElementsBoundByIndex.contains { $0.hasFocus } }) else {
        // Menu on the bar would leave the app.
        return XCTFail("The first Down must leave the bar on \(name)")
      }
      remote.press(.menu)
      XCTAssertTrue(waitUntil { bar[name].hasFocus }, "Menu must return to \(name)")
    }
  }

  private func focusedTile(in app: XCUIApplication) -> XCUIElement? {
    app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'library-set-'"))
      .allElementsBoundByIndex.first { $0.hasFocus }
  }
}
