import UIKit
import XCTest

/// The Playlist screens, each drawn in light and dark over strongly coloured artwork, and the
/// layout they promise: an empty Playlist still says its name, and the last tile clears the bars.
final class PlaylistScreensUITests: PlaylistJourney {
  private struct Seed {
    let full: LaneService.Playlist
    let empty: LaneService.Playlist
    let playable: LaneService.Playlist
    let sets: [LaneService.Set]
  }

  private var appearance: XCUIDevice.Appearance?

  override func tearDown() {
    if let appearance { XCUIDevice.shared.appearance = appearance }
    super.tearDown()
  }

  @MainActor func testEveryScreenInLightAndDark() throws {
    let seed = try seed()
    appearance = XCUIDevice.shared.appearance
    for (name, appearance) in [("light", XCUIDevice.Appearance.light), ("dark", .dark)] {
      XCUIDevice.shared.appearance = appearance
      let app = try launch()
      try walk(seed, in: app, named: "screens-\(name)")
      app.terminate()
    }
  }

  func testTheLargestTextInLightAndDark() throws {
    let seed = try seed()
    let service = try LaneService()
    appearance = XCUIDevice.shared.appearance
    for (name, appearance) in [("light", XCUIDevice.Appearance.light), ("dark", .dark)] {
      XCUIDevice.shared.appearance = appearance
      let app = launchOrbis(
        address: service.address, token: service.token,
        arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
      openPlaylists(in: app)
      let list = app.descendants(matching: .any)["playlists-list"]
      XCTAssertTrue(list.waitForExistence(timeout: 30), app.debugDescription)
      settle()
      capture("largest-\(name)-list")
      open(seed.full, in: app)
      let window = app.windows.firstMatch.frame
      for button in ["playlist-play", "playlist-shuffle"].map({ app.buttons[$0] }) {
        XCTAssertTrue(button.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertGreaterThanOrEqual(button.frame.minX, window.minX)
        XCTAssertLessThanOrEqual(button.frame.maxX, window.maxX, "a button must fit the phone")
      }
      settle()
      capture("largest-\(name)-page")
      app.swipeUp()
      capture("largest-\(name)-rows")
      app.terminate()
    }
  }

  /// The Library and the Playlists take their light from the newest Set, here one of each cover,
  /// so a person can compare the two pages and measure their titles.
  func testTheListTakesTheLibrarysLight() throws {
    let service = try LaneService()
    appearance = XCUIDevice.shared.appearance
    let playlist = try service.createPlaylist(named: "Under this light")
    addTeardownBlock { try? service.deletePlaylist(playlist.id) }
    for (number, cover) in [(1, "red"), (2, "yellow"), (3, "green"), (5, "white")] {
      let set = try service.saveSet(
        title: "", url: "https://www.youtube.com/watch?v=laneColor0\(number)")
      addTeardownBlock { _ = try? service.removeSet(set.id) }
      try service.setMembers(of: playlist.id, to: [set.id])
      let app = try launch()
      selectTab("Library", in: app)
      XCTAssertTrue(
        app.descendants(matching: .any)["set-row-\(set.id)"].waitForExistence(timeout: 30),
        "the newest Set must lead the Library\n\(app.debugDescription)")
      captureInBothModes("light-of-\(cover)-library")
      openPlaylists(in: app)
      XCTAssertTrue(folder(playlist, in: app).waitForExistence(timeout: 30), app.debugDescription)
      captureInBothModes("light-of-\(cover)-playlists")
      app.terminate()
    }
  }

  private func captureInBothModes(_ name: String) {
    for (mode, appearance) in [("light", XCUIDevice.Appearance.light), ("dark", .dark)] {
      XCUIDevice.shared.appearance = appearance
      settle()
      capture("\(name)-\(mode)")
    }
  }

  @MainActor private func walk(_ seed: Seed, in app: XCUIApplication, named prefix: String) throws {
    selectTab("Library", in: app)
    settle()
    capture("\(prefix)-0-library")
    openPlaylists(in: app)
    XCTAssertTrue(
      folder(seed.full, in: app).waitForExistence(timeout: 30),
      "the Playlists must be listed\n\(app.debugDescription)")
    settle()
    capture("\(prefix)-1-list")

    open(seed.full, in: app)
    let first = app.descendants(matching: .any)["playlist-member-\(seed.sets[0].id)"]
    XCTAssertTrue(first.waitForExistence(timeout: 30), app.debugDescription)
    settle()
    capture("\(prefix)-2-page")
    try audit("\(prefix)-page-audit", app)
    app.buttons["playlist-edit"].tap()
    settle()
    capture("\(prefix)-3-editing")
    app.buttons["playlist-edit"].tap()

    app.buttons["playlist-add-sets"].tap()
    XCTAssertTrue(app.navigationBars["Add Sets"].waitForExistence(timeout: 15), app.debugDescription)
    settle()
    capture("\(prefix)-4-add-sets")
    app.navigationBars["Add Sets"].buttons.firstMatch.tap()
    back(in: app)

    open(seed.empty, in: app)
    XCTAssertTrue(
      app.staticTexts["This Playlist is empty"].waitForExistence(timeout: 30), app.debugDescription)
    XCTAssertTrue(
      app.staticTexts[seed.empty.name].firstMatch.isHittable,
      "an empty Playlist must say its name\n\(app.debugDescription)")
    XCTAssertFalse(app.buttons["playlist-play"].exists, "an empty Playlist has nothing to play")
    settle()
    capture("\(prefix)-5-empty")
    back(in: app)

    app.buttons["playlist-create"].tap()
    XCTAssertTrue(app.textFields["playlist-name"].waitForExistence(timeout: 15))
    settle()
    capture("\(prefix)-6-create")
    app.buttons["Cancel"].firstMatch.tap()
    app.buttons["playlist-import"].tap()
    XCTAssertTrue(app.textFields["Paste a link"].waitForExistence(timeout: 15))
    settle()
    capture("\(prefix)-7-import")
    app.buttons["Close"].firstMatch.tap()

    // With a Set in the mini player, the last tile still scrolls clear of it.
    open(seed.playable, in: app)
    let play = app.buttons["playlist-play"]
    XCTAssertTrue(play.waitForExistence(timeout: 30), app.debugDescription)
    play.tap()
    let miniPlayer = app.buttons["mini-player"].firstMatch
    XCTAssertTrue(miniPlayer.waitForExistence(timeout: 20), app.debugDescription)
    back(in: app)
    let tile = app.buttons["playlist-create-tile"]
    for _ in 0..<8 { app.swipeUp() }
    XCTAssertTrue(tile.waitForExistence(timeout: 10), app.debugDescription)
    settle()
    capture("\(prefix)-8-list-end")
    XCTAssertLessThanOrEqual(
      tile.frame.maxY, miniPlayer.frame.minY, "the last tile must clear the mini player")
  }

  /// Playlists of three Sets, two, one and none. The Sets' artwork is strongly coloured, and one
  /// picture is square.
  private func seed() throws -> Seed {
    let service = try LaneService()
    let sets = try (1...4).map {
      try service.saveSet(title: "", url: "https://www.youtube.com/watch?v=laneColor0\($0)")
    }
    let ready = try service.saveReadySet(title: unique("Playable"), url: youtubeURL())
    let (red, yellow, green, square) = (sets[0].id, sets[1].id, sets[2].id, sets[3].id)
    let members: [(name: String, sets: [String])] = [
      ("Red, then square", [red, square, yellow, green]),
      ("Yellow with a name that runs on for more than a line", [yellow, green, square]),
      ("Two Sets", [green, red]),
      ("One square Set", [square]),
      ("No Sets yet", []),
      ("Playable", [ready.id]),
    ]
    let playlists = try members.map { name, sets in
      let playlist = try service.createPlaylist(named: name)
      try service.setMembers(of: playlist.id, to: sets)
      return playlist
    }
    addTeardownBlock {
      for playlist in playlists { try? service.deletePlaylist(playlist.id) }
      for set in sets + [ready] { _ = try? service.removeSet(set.id) }
    }
    return Seed(full: playlists[0], empty: playlists[4], playable: playlists[5], sets: sets)
  }

  private func folder(_ playlist: LaneService.Playlist, in app: XCUIApplication) -> XCUIElement {
    app.buttons["playlist-row-\(playlist.name)"].firstMatch
  }

  /// Opens a Playlist's page from the grid, which draws only the tiles near the screen.
  private func open(_ playlist: LaneService.Playlist, in app: XCUIApplication) {
    let folder = folder(playlist, in: app)
    for _ in 0..<8 where !(folder.exists && folder.isHittable) { app.swipeUp() }
    XCTAssertTrue(folder.waitForExistence(timeout: 10), app.debugDescription)
    tapAtCentre(of: folder, in: app)
  }

  private func back(in app: XCUIApplication) {
    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertTrue(app.navigationBars["Playlists"].waitForExistence(timeout: 10), app.debugDescription)
    for _ in 0..<4 { app.swipeDown() }
  }

  /// Waits until two pictures in a row are the same, because artwork fades in and pages zoom. A
  /// blinking caret or a playing Set never rests, so a screen still moving after 6 s is kept too.
  private func settle() {
    var last = Data()
    let still = NSPredicate { _, _ in
      let picture = XCUIScreen.main.screenshot().pngRepresentation
      defer { last = picture }
      return picture == last
    }
    let settled = XCTNSPredicateExpectation(predicate: still, object: nil)
    _ = XCTWaiter.wait(for: [settled], timeout: 6)
  }

  /// Keeps what the system's own audit says, for a person to read: it also names the system's bars.
  @MainActor private func audit(_ name: String, _ app: XCUIApplication) throws {
    var found: [[String: Any]] = []
    try app.performAccessibilityAudit(for: [.contrast, .hitRegion, .textClipped]) { issue in
      found.append([
        "issue": issue.compactDescription, "element": issue.element?.label ?? "",
        "identifier": issue.element?.identifier ?? "",
      ])
      return true
    }
    try record(name, found)
  }
}
