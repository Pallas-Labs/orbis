import XCTest

/// The Playlist screens, each drawn over strongly coloured artwork, and the layout they promise:
/// an empty Playlist still says its name, and the last tile clears the bars. They are drawn in the
/// simulator's own appearance, so run them once with it light and once with it dark.
final class PlaylistScreensUITests: PlaylistJourney {
  private struct Seed {
    let full: LaneService.Playlist
    let empty: LaneService.Playlist
    let playable: LaneService.Playlist
    let sets: [LaneService.Set]
  }

  @MainActor func testEveryScreen() throws {
    try walk(try seed(), in: try launch())
  }

  /// Editing offers the system's own way to take a Set out, beside the swipe.
  func testEditingTakesASetOut() throws {
    let seed = try seed()
    let app = try launch()
    openPlaylists(in: app)
    open(seed.full, in: app)
    let row = app.descendants(matching: .any)["playlist-member-\(seed.sets[3].id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 30), app.debugDescription)
    app.buttons["playlist-edit"].tap()
    settle()
    // The minus stands in the row's leading margin and has no identifier of its own.
    let window = app.windows.firstMatch
    window.coordinate(withNormalizedOffset: .zero)
      .withOffset(CGVector(dx: 32, dy: row.frame.midY - window.frame.minY)).tap()
    let remove = app.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH 'playlist-remove-' OR label IN {'Delete', 'Remove'}")
    ).firstMatch
    XCTAssertTrue(
      remove.waitForExistence(timeout: 10), "the minus must offer to remove\n\(app.debugDescription)")
    capture("editing-minus")
    remove.tap()
    XCTAssertTrue(row.waitForNonExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(
      app.descendants(matching: .any)["playlist-member-\(seed.sets[0].id)"].exists,
      "only that Set leaves\n\(app.debugDescription)")
  }

  @MainActor func testTheLargestText() throws {
    let seed = try seed()
    let service = try LaneService()
    let app = launchOrbis(
      address: service.address, token: service.token,
      arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    openPlaylists(in: app)
    let list = app.descendants(matching: .any)["playlists-list"]
    XCTAssertTrue(list.waitForExistence(timeout: 30), app.debugDescription)
    settle()
    capture("largest-list")
    open(seed.full, in: app)
    let window = app.windows.firstMatch.frame
    for button in ["playlist-play", "playlist-shuffle"].map({ app.buttons[$0] }) {
      XCTAssertTrue(button.waitForExistence(timeout: 30), app.debugDescription)
      XCTAssertGreaterThanOrEqual(button.frame.minX, window.minX)
      XCTAssertLessThanOrEqual(button.frame.maxX, window.maxX, "a button must fit the phone")
    }
    settle()
    capture("largest-page")
    let name =
      app.staticTexts.matching(NSPredicate(format: "label == %@", seed.full.name))
      .allElementsBoundByIndex.map { $0.frame.height }.max() ?? 0
    let count = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '4 sets'")).firstMatch
    XCTAssertGreaterThan(name, 1.7 * count.frame.height, "a long name wraps rather than being cut")
    app.swipeUp()
    settle()
    capture("largest-rows")
  }

  /// The Library and the Playlists take their light from the newest Set, here one of each cover,
  /// so a person can compare the two pages and measure their titles.
  func testTheListTakesTheLibrarysLight() throws {
    let service = try LaneService()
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
      settle()
      capture("light-of-\(cover)-library")
      openPlaylists(in: app)
      XCTAssertTrue(folder(playlist, in: app).waitForExistence(timeout: 30), app.debugDescription)
      settle()
      capture("light-of-\(cover)-playlists")
      app.terminate()
    }
  }

  @MainActor private func walk(_ seed: Seed, in app: XCUIApplication) throws {
    selectTab("Library", in: app)
    settle()
    capture("screens-0-library")
    openPlaylists(in: app)
    XCTAssertTrue(
      folder(seed.full, in: app).waitForExistence(timeout: 30),
      "the Playlists must be listed\n\(app.debugDescription)")
    settle()
    capture("screens-1-list")

    open(seed.full, in: app)
    let first = app.descendants(matching: .any)["playlist-member-\(seed.sets[0].id)"]
    XCTAssertTrue(first.waitForExistence(timeout: 30), app.debugDescription)
    settle()
    capture("screens-2-page")
    try audit("screens-page-audit", app)
    app.buttons["playlist-edit"].tap()
    settle()
    capture("screens-3-editing")
    app.buttons["playlist-edit"].tap()

    app.buttons["playlist-add-sets"].tap()
    XCTAssertTrue(app.navigationBars["Add Sets"].waitForExistence(timeout: 15), app.debugDescription)
    settle()
    capture("screens-4-add-sets")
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
    capture("screens-5-empty")
    back(in: app)

    app.buttons["playlist-create"].tap()
    XCTAssertTrue(app.textFields["playlist-name"].waitForExistence(timeout: 15))
    XCTAssertTrue(
      app.keyboards.firstMatch.waitForExistence(timeout: 10), "a new Playlist's name is ready to type")
    settle()
    capture("screens-6-create")
    app.buttons["Close"].firstMatch.tap()
    XCTAssertTrue(app.textFields["playlist-name"].waitForNonExistence(timeout: 10))
    chooseFromPlaylistsMenu("playlist-import", in: app)
    XCTAssertTrue(app.textFields["Paste a link"].waitForExistence(timeout: 15))
    settle()
    capture("screens-7-import")
    app.buttons["Close"].firstMatch.tap()

    // With a Set in the mini player, the last tile still scrolls clear of it.
    open(seed.playable, in: app)
    let play = app.buttons["playlist-play"]
    XCTAssertTrue(play.waitForExistence(timeout: 30), app.debugDescription)
    play.tap()
    let miniPlayer = app.buttons["mini-player"].firstMatch
    XCTAssertTrue(miniPlayer.waitForExistence(timeout: 20), app.debugDescription)
    let top = miniPlayer.frame.minY
    back(in: app)
    // The Set lasts 30 s, so it must not end, and take the mini player with it, before the picture.
    let tile = app.buttons["playlist-create-tile"]
    for _ in 0..<6 where !(tile.exists && tile.frame.maxY <= top) { app.swipeUp() }
    XCTAssertTrue(tile.exists, app.debugDescription)
    XCTAssertTrue(miniPlayer.exists, "the Set must still play\n\(app.debugDescription)")
    capture("screens-8-list-end")
    XCTAssertLessThanOrEqual(tile.frame.maxY, top, "the last tile must clear the mini player")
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

extension PlaylistJourney {
  /// Waits until two pictures in a row are the same, because artwork fades in and pages zoom. A
  /// blinking caret or a playing Set never rests, so a screen still moving after 6 s is kept too.
  func settle() {
    var last = Data()
    let still = NSPredicate { _, _ in
      let picture = XCUIScreen.main.screenshot().pngRepresentation
      defer { last = picture }
      return picture == last
    }
    let settled = XCTNSPredicateExpectation(predicate: still, object: nil)
    _ = XCTWaiter.wait(for: [settled], timeout: 6)
  }
}
