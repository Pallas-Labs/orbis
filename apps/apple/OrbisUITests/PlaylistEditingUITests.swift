import XCTest

/// Creating, reordering, and removing Playlist members.
final class PlaylistEditingUITests: PlaylistJourney {
  func testCreatesAddsRemovesAndPreservesTheSet() throws {
    // A Set of its own: another journey may remove any other while this one adds it.
    let set = try LaneService().saveSet(title: unique("Evening"), url: youtubeURL())
    let app = try launch()

    openPlaylists(in: app)
    let create = app.buttons["playlist-create"]
    XCTAssertTrue(
      create.waitForExistence(timeout: 15),
      "Playlists must offer a way to create one\n\(app.debugDescription)"
    )
    create.tap()
    let nameField = app.textFields["playlist-name"]
    XCTAssertTrue(
      nameField.waitForExistence(timeout: 15),
      "creating a playlist must offer a name field\n\(app.debugDescription)"
    )
    nameField.tap()
    nameField.typeText("Evenings")
    app.buttons["playlist-create-save"].tap()
    capture("playlist-created")

    XCTAssertTrue(
      app.buttons["playlist-add-sets"].waitForExistence(timeout: 30),
      "a new playlist must open for membership\n\(app.debugDescription)"
    )
    app.buttons["playlist-add-sets"].tap()
    let add = app.buttons["playlist-add-\(set.id)"]
    XCTAssertTrue(
      add.waitForExistence(timeout: 30),
      "the library must offer Sets to add\n\(app.debugDescription)"
    )
    add.tap()

    let member = app.descendants(matching: .any)
      .matching(NSPredicate(format: "identifier BEGINSWITH %@", "playlist-member-")).firstMatch
    XCTAssertTrue(
      member.waitForExistence(timeout: 30),
      "the added Set must appear in playlist order\n\(app.debugDescription)"
    )
    capture("playlist-add-sets")

    member.swipeLeft()
    let remove = app.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "playlist-remove-")
    ).firstMatch
    if remove.waitForExistence(timeout: 5) {
      remove.tap()
    } else {
      app.buttons["Remove"].tap()
    }

    XCTAssertTrue(
      app.staticTexts["This Playlist is empty"].waitForExistence(timeout: 30),
      "removing membership must empty the playlist, not the library\n\(app.debugDescription)"
    )
    capture("playlist-removal-preserves-set")

    // Only the Mac draws its own back button; iOS pushes the page, and changing tabs leaves it.
    if app.buttons["playlist-back"].exists {
      app.buttons["playlist-back"].tap()
    }
    if app.tabBars.buttons["Library"].waitForExistence(timeout: 5) {
      selectTab("Library", in: app)
    } else {
      app.buttons["sidebar-library"].tap()
    }
    XCTAssertTrue(
      app.descendants(matching: .any)
        .matching(NSPredicate(format: "label CONTAINS %@", set.title)).firstMatch
        .waitForExistence(timeout: 30),
      "the Set must remain in the Library after playlist removal\n\(app.debugDescription)"
    )
  }

  /// At the largest text neither page has room for both buttons on one line, so Shuffle goes under
  /// Play, and the name wraps between the edges. The name is longer than one line.
  func testAPlaylistAndACollectionFitAtTheLargestText() throws {
    let service = try LaneService()
    let set = try service.saveSet(title: unique("Wide"), url: youtubeURL())
    let playlist = try service.createPlaylist(named: unique("Long evenings by the harbour"))
    try service.setMembers(of: playlist.id, to: [set.id])
    let app = launchOrbis(
      address: service.address, token: service.token,
      arguments: [
        "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
      ])
    openPlaylist(named: playlist.name, in: app)
    assertHeroFits(
      name: app.staticTexts.matching(identifier: playlist.name).firstMatch,
      play: app.buttons["playlist-play"], shuffle: app.buttons["playlist-shuffle"], in: app)
    capture("playlist-largest-text")

    app.navigationBars.buttons.firstMatch.tap()
    let rotation = app.buttons["rotation-folder"]
    XCTAssertTrue(rotation.waitForExistence(timeout: 15), "\(app.debugDescription)")
    tapAtCentre(of: rotation, in: app)
    assertHeroFits(
      name: app.staticTexts["collection-title"], play: app.buttons["rotation-play"],
      shuffle: app.buttons["rotation-shuffle"], in: app)
    capture("collection-largest-text")
  }

  private func assertHeroFits(
    name: XCUIElement, play: XCUIElement, shuffle: XCUIElement, in app: XCUIApplication,
    line: UInt = #line
  ) {
    XCTAssertTrue(play.waitForExistence(timeout: 30), "\(app.debugDescription)", line: line)
    let window = app.windows.firstMatch.frame
    for element in [name, play, shuffle] {
      XCTAssertGreaterThanOrEqual(element.frame.minX, window.minX, "\(element)", line: line)
      XCTAssertLessThanOrEqual(element.frame.maxX, window.maxX, "\(element)", line: line)
    }
    XCTAssertGreaterThanOrEqual(shuffle.frame.minY, play.frame.maxY, line: line)
  }

  /// Reordering and removal both rewrite the whole member list, so a one-member playlist cannot
  /// show a wrong order or a wrong Set removed. Three members can.
  func testReordersAndRemovesMembersOfAPlaylist() throws {
    let service = try LaneService()
    let sets = try ["First", "Second", "Third"].map {
      try service.saveSet(title: unique($0), url: youtubeURL())
    }
    let playlist = try service.createPlaylist(named: unique("Order"))
    try service.setMembers(of: playlist.id, to: sets.map(\.id))
    let (first, second, third) = (sets[0], sets[1], sets[2])
    var steps: [[String: Any]] = []

    let app = try launch()
    openPlaylist(named: playlist.name, in: app)
    let rows = sets.map { app.descendants(matching: .any)["playlist-member-\($0.id)"] }
    for row in rows {
      XCTAssertTrue(
        row.waitForExistence(timeout: 30), "every member must be listed\n\(app.debugDescription)")
    }
    capture("playlist-order-seeded")

    app.buttons["playlist-edit"].tap()
    let handles = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reorder"))
    XCTAssertTrue(
      handles.element(boundBy: 2).waitForExistence(timeout: 10),
      "editing must offer a reorder handle on each member\n\(app.debugDescription)")
    // The List puts the dragged row at index 0 only once its centre passes the first row's
    // centre. A drop on the first handle's centre sits on that line, so it lands at index 0 or 1.
    // Dropping at the handle's top edge, slowly and with a hold, clears the line on a busy
    // simulator too.
    let centre = CGVector(dx: 0.5, dy: 0.5)
    handles.element(boundBy: 2).coordinate(withNormalizedOffset: centre).press(
      forDuration: 0.6,
      thenDragTo: handles.element(boundBy: 0).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)),
      withVelocity: .slow, thenHoldForDuration: 0.5)
    let moved = [third.id, first.id, second.id]
    let afterMove = try storedOrder(of: playlist.id, in: service, becomes: moved)
    steps.append(["step": "move third to top", "expected": moved, "stored": afterMove])
    guard afterMove == moved else {
      try recordMiss(steps, in: app)
      XCTAssertEqual(
        afterMove, moved, "the service must store the order the drag made\n\(app.debugDescription)")
      return
    }
    app.buttons["playlist-edit"].tap()
    capture("playlist-order-moved")

    rows[0].swipeLeft()
    let remove = app.buttons["playlist-remove-\(first.id)"]
    XCTAssertTrue(
      remove.waitForExistence(timeout: 10), "a swipe must offer Remove\n\(app.debugDescription)")
    remove.tap()
    let kept = [third.id, second.id]
    let afterRemove = try storedOrder(of: playlist.id, in: service, becomes: kept)
    steps.append(["step": "remove first", "expected": kept, "stored": afterRemove])
    guard afterRemove == kept else {
      try recordMiss(steps, in: app)
      XCTAssertEqual(
        afterRemove, kept,
        "removal must drop only that Set and keep the others' order\n\(app.debugDescription)")
      return
    }
    XCTAssertFalse(rows[0].waitForExistence(timeout: 5), "the removed row must leave the playlist")
    XCTAssertLessThan(
      rows[2].frame.minY, rows[1].frame.minY, "the screen must show the order the service stored")
    capture("playlist-order-removed")

    let library = try service.library().map(\.id)
    steps.append(["step": "removed Set stays in the Library", "stored": library.contains(first.id)])
    XCTAssertTrue(library.contains(first.id), "leaving a playlist must not remove the Set")
    try record("playlist-order", steps)
  }

  /// A wrong order ends the journey: the later steps would only fail because of it. The record
  /// keeps the stored order and the screen, so the miss can be read without a rerun.
  private func recordMiss(_ steps: [[String: Any]], in app: XCUIApplication) throws {
    try record("playlist-order", steps + [["step": "screen at the miss", "hierarchy": app.debugDescription]])
    capture("playlist-order-miss")
  }
}
