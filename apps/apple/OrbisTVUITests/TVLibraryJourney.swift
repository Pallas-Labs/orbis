import XCTest

/// The new Library, behind `tv-redesign`: one row to switch, filter and sort, then the Sets or the
/// Playlists; and the page a Playlist and a Collection share, up to what the queue holds after
/// Shuffle.
final class TVLibraryJourney: XCTestCase {
  private var app: XCUIApplication?

  override func tearDown() {
    app?.terminate()
    app = nil
    super.tearDown()
  }

  func testOneRowFiltersAndSortsTheSets() throws {
    let service = try LaneService.settingsPerson()
    let tags = [["harbour"], ["harbour", "techno"], ["techno"], [], ["rooftop"]]
    let titles = ["Cellar at noon", "Early ferry", "Attic hours", "Dockside", "Balcony late"]
    let sets = try zip(titles, tags).enumerated().map { index, set in
      try service.saveReadySet(
        title: set.0, url: "https://www.youtube.com/watch?v=tvlibrary0\(index)", tags: set.1)
    }
    addTeardownBlock { for set in sets { _ = try? service.removeSet(set.id) } }
    let app = openLibrary(on: service)
    let remote = XCUIRemote.shared
    let screen = app.descendants(matching: .any)
    let count = app.staticTexts["library-count"]
    XCTAssertTrue(waitUntil(timeout: 30) { count.exists && count.label == "5 Sets" }, app.debugDescription)

    // One row above the Sets.
    let place = app.buttons["library-place-Sets"]
    let tiles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'library-set-'"))
    remote.press(.down)
    XCTAssertTrue(moveFocus(to: place, pressing: .left, limit: 4), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(place))
    capture("library-sets")
    remote.press(.down)
    XCTAssertTrue(
      waitUntil { tiles.allElementsBoundByIndex.contains { $0.hasFocus } }, "The Sets are one press under the row")
    capture("library-grid")
    let playlists = app.buttons["library-place-Playlists"]
    remote.press(.up)
    XCTAssertTrue(waitUntil { place.hasFocus || playlists.hasFocus }, "Up must return to the row")

    // Filter, at the right, stays open for several Tags. Its button does not say it has focus.
    let menu = screen["library-filter"]
    XCTAssertTrue(moveFocus(to: playlists, pressing: .right, limit: 1))
    XCTAssertTrue(screen["tv-library"].exists, "Passing over Playlists must not open them")
    remote.press(.right)
    remote.press(.select)
    choose(["techno", "harbour"], in: app)
    XCTAssertTrue(waitUntil { count.exists && count.label == "1 Set" }, app.debugDescription)
    XCTAssertTrue(screen["library-filter-techno"].exists, "The menu must stay open")
    capture("library-filter-menu")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { !screen["library-filter-techno"].exists })
    XCTAssertEqual(menu.label, "Filter: 2 Tags")
    XCTAssertTrue(screen["library-set-\(sets[1].id)"].exists)
    capture("library-filtered")
    // Clear is the first row of the same menu, so nothing in the row above the Sets moves. The menu
    // opens on the first Tag, one row below it.
    remote.press(.select)
    XCTAssertTrue(screen["library-clear-filters"].waitForExistence(timeout: 10), app.debugDescription)
    remote.press(.up)
    remote.press(.select)
    XCTAssertTrue(waitUntil { count.label == "5 Sets" })
    XCTAssertTrue(waitUntil { !screen["library-clear-filters"].exists })

    // Two Tags no Set has both of say so, and offer the way back.
    remote.press(.select)
    choose(["rooftop", "harbour"], in: app)
    XCTAssertTrue(screen["library-no-matches"].waitForExistence(timeout: 10), app.debugDescription)
    XCTAssertTrue(app.staticTexts["No Set has all the tags you chose."].exists, app.debugDescription)
    remote.press(.menu)
    XCTAssertTrue(waitUntil { !screen["library-filter-rooftop"].exists })
    // The remote does nothing for a moment while a menu closes.
    XCTAssertTrue(moveFocus(to: app.buttons["Clear filters"], pressing: .down, limit: 5))
    capture("library-no-matches")
    remote.press(.select)
    XCTAssertTrue(waitUntil { count.exists && count.label == "5 Sets" })

    // Sort is at the end of the row.
    remote.press(.right)
    remote.press(.select)
    let byTitle = screen["Title"].firstMatch
    XCTAssertTrue(byTitle.waitForExistence(timeout: 10), app.debugDescription)
    capture("library-sort-menu")
    remote.press(.down)
    remote.press(.select)
    let first = app.buttons["library-set-\(sets[2].id)"]
    let last = app.buttons["library-set-\(sets[1].id)"]
    XCTAssertTrue(
      waitUntil { first.frame.minX < last.frame.minX || first.frame.minY < last.frame.minY }, app.debugDescription)
    XCTAssertTrue(waitUntilSettled(first))
    let order = tiles.allElementsBoundByIndex
      .sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
      .map { String($0.identifier.dropFirst("library-set-".count)) }
    XCTAssertEqual(order, [2, 4, 0, 3, 1].map { sets[$0].id })
    capture("library-by-title")
  }

  /// With 40 Sets, covers and long titles, as a real Library has: nothing moves between the two halves,
  /// and the detail stands right under a short title as under a long one.
  func testARealLibraryKeepsOneFrame() throws {
    let service = try LaneService.settingsPerson()
    let sets = try service.saveDressedLibrary("tvlb")
    let playlist = try service.createPlaylist(named: "Late nights")
    try service.setMembers(of: playlist.id, to: sets.prefix(5).map(\.id))
    addTeardownBlock {
      try? service.deletePlaylist(playlist.id)
      for set in sets { _ = try? service.removeSet(set.id) }
    }
    let app = openLibrary(on: service)
    let remote = XCUIRemote.shared
    let count = app.staticTexts["library-count"]
    XCTAssertTrue(waitUntil(timeout: 30) { count.exists && count.label == "40 Sets" }, app.debugDescription)
    let switcher = app.buttons["library-place-Sets"]
    let tiles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'library-set-'"))
    XCTAssertTrue(waitUntilSettled(tiles.firstMatch))
    capture("library-real-sets")
    let places = (switcher.frame, count.frame.minY, tiles.firstMatch.frame.minY)

    remote.press(.down)
    let playlists = app.buttons["library-place-Playlists"]
    XCTAssertTrue(
      moveFocus(to: playlists, pressing: .left, limit: 4) || moveFocus(to: playlists, pressing: .right, limit: 1),
      app.debugDescription)
    remote.press(.select)
    let heading = app.staticTexts["playlists-heading"]
    let first = app.buttons["tv-rotation-folder"]
    XCTAssertTrue(first.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(first))
    capture("library-real-playlists")
    // Its middle, because the half that is not chosen has no fill, and its frame is only its word.
    XCTAssertEqual(switcher.frame.midX, places.0.midX, accuracy: 1)
    XCTAssertEqual(switcher.frame.midY, places.0.midY, accuracy: 1)
    XCTAssertEqual(heading.frame.minY, places.1, accuracy: 1)
    XCTAssertEqual(heading.label, "Playlists", "Heavy Rotation is not a Playlist, so a count would be wrong")
    XCTAssertEqual(first.frame.minY, places.2, accuracy: 1)

    XCTAssertTrue(moveFocus(to: switcher, pressing: .left, limit: 1))
    remote.press(.select)
    XCTAssertTrue(tiles.firstMatch.waitForExistence(timeout: 15))
    remote.press(.down)
    remote.press(.down)
    XCTAssertTrue(waitUntil { tiles.allElementsBoundByIndex.contains { $0.hasFocus } }, app.debugDescription)
    capture("library-real-second-row")
  }

  func testAPlaylistShufflesIntoTheQueue() throws {
    let service = try LaneService.settingsPerson()
    let members = try (1...5).map {
      try service.saveReadySet(title: "Late night \($0)", url: "https://www.youtube.com/watch?v=tvlibrary1\($0)")
    }
    let outsider = try service.saveReadySet(
      title: "Queued before", url: "https://www.youtube.com/watch?v=tvlibrary16")
    let playlist = try service.createPlaylist(named: "Late nights")
    let empty = try service.createPlaylist(named: "Nothing yet")
    try service.setMembers(of: playlist.id, to: members.map(\.id))
    addTeardownBlock {
      for id in [playlist.id, empty.id] { try? service.deletePlaylist(id) }
      for set in members + [outsider] { _ = try? service.removeSet(set.id) }
    }
    _ = try service.play(outsider.id)
    let app = openLibrary(on: service)
    let remote = XCUIRemote.shared
    let screen = app.descendants(matching: .any)
    let place = app.buttons["library-place-Playlists"]
    remote.press(.down)
    XCTAssertTrue(
      moveFocus(to: place, pressing: .left, limit: 4) || moveFocus(to: place, pressing: .right, limit: 1),
      app.debugDescription)
    remote.press(.select)
    let folder = app.buttons["tv-playlist-\(playlist.id)"]
    XCTAssertTrue(folder.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(place.hasFocus, "The switch keeps the remote")
    XCTAssertTrue(waitUntilSettled(folder))
    capture("library-playlists")
    remote.press(.down)
    XCTAssertTrue(
      moveFocus(to: folder, pressing: .right, limit: 3) || moveFocus(to: folder, pressing: .left, limit: 3))
    remote.press(.select)

    XCTAssertTrue(screen["tv-playlist-page"].waitForExistence(timeout: 15))
    let play = app.buttons["playlist-play"]
    XCTAssertTrue(waitUntil { play.exists && play.hasFocus }, "The page must open on Play\n\(app.debugDescription)")
    let member = app.buttons["playlist-member-\(members[0].id)"]
    XCTAssertTrue(member.waitForExistence(timeout: 15))
    XCTAssertTrue(waitUntilSettled(member))
    capture("library-playlist-page")

    // A Set opens from here and Menu comes back to its tile.
    remote.press(.down)
    XCTAssertTrue(moveFocus(to: member, pressing: .left, limit: 3))
    remote.press(.select)
    XCTAssertTrue(screen["tv-set-page"].waitForExistence(timeout: 15))
    remote.press(.menu)
    XCTAssertTrue(waitUntil { member.exists && member.hasFocus }, "Menu must return to the tile")

    let shuffle = app.buttons["playlist-shuffle"]
    XCTAssertTrue(moveFocus(to: play, pressing: .up, limit: 1), app.debugDescription)
    XCTAssertTrue(moveFocus(to: shuffle, pressing: .right, limit: 1))
    remote.press(.select)
    let replace = app.buttons["Replace the queue"]
    if replace.waitForExistence(timeout: 3) {
      XCTAssertTrue(moveFocus(to: replace, pressing: .up, limit: 3))
      remote.press(.select)
    }
    let expected = Set(members.map(\.id))
    XCTAssertTrue(
      waitUntil(timeout: 20) { (try? service.queue()).map { Set($0.ids) == expected } ?? false },
      "The queue must become the Playlist's Sets and nothing else")

    // Menu goes back to the folder, and a Playlist with no Sets says so.
    remote.press(.menu)
    XCTAssertTrue(waitUntil { folder.exists && folder.hasFocus }, "Menu must return to the folder")
    let emptyFolder = app.buttons["tv-playlist-\(empty.id)"]
    XCTAssertTrue(
      moveFocus(to: emptyFolder, pressing: .right, limit: 3) || moveFocus(to: emptyFolder, pressing: .left, limit: 3))
    remote.press(.select)
    XCTAssertTrue(screen["playlist-empty"].waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertFalse(play.exists)
    XCTAssertTrue(waitUntilSettled(screen["playlist-empty"].firstMatch))
    XCTAssertGreaterThan(
      app.staticTexts["playlist-title"].frame.minY, 100, "The page must not open scrolled down")
    capture("library-playlist-empty")
    remote.press(.menu)
    XCTAssertTrue(
      waitUntil { emptyFolder.exists && emptyFolder.hasFocus },
      "Menu must leave an empty Playlist\n\(app.debugDescription)")

    // Up Next shows the shuffled queue as the service plays it, from its first Set.
    let bar = app.tabBars.buttons
    XCTAssertTrue(moveFocus(to: bar["Library"], pressing: .menu, limit: 2), app.debugDescription)
    XCTAssertTrue(moveFocus(to: bar["Now Playing"], pressing: .right, limit: 2))
    remote.press(.down)
    XCTAssertTrue(waitUntil { screen["now-playing-tape"].hasFocus }, app.debugDescription)
    XCTAssertTrue(moveFocus(to: app.buttons["now-playing-queue"], pressing: .up, limit: 1))
    remote.press(.select)
    let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'queue-entry-'"))
    XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(rows.firstMatch))
    capture("library-playlist-queue")
    let onScreen = rows.allElementsBoundByIndex
      .sorted { $0.frame.minY < $1.frame.minY }
      .map { String($0.identifier.dropFirst("queue-entry-".count)) }
    let queue = try service.queue()
    XCTAssertEqual(Set(queue.ids), expected)
    XCTAssertEqual(queue.activeSetId, queue.ids.first, "The first shuffled Set plays")
    XCTAssertEqual(onScreen, queue.ids, "Up Next shows the queue the service plays, in order")
  }

  func testHeavyRotationOpensFromHomeAndKeepsItsPlace() throws {
    let service = try LaneService.settingsPerson()
    let sets = try (1...3).map {
      try service.saveSet(title: "Heard often \($0)", url: "https://www.youtube.com/watch?v=tvlibrary2\($0)")
    }
    addTeardownBlock { for set in sets { _ = try? service.removeSet(set.id) } }
    // Each over the two-minute floor, with room for a lost save.
    let saves = try service.listen(sets.map { ($0.id, 150) })
    try record("listening", ["saves": saves])
    let ranked = try service.heavyRotation()
    XCTAssertEqual(Set(ranked), Set(sets.map(\.id)))

    let app = launch(service)
    let remote = XCUIRemote.shared
    let screen = app.descendants(matching: .any)
    let shelf = app.buttons["home-rotation-\(ranked[0])"]
    let all = app.buttons["home-rotation-all"]
    XCTAssertTrue(shelf.waitForExistence(timeout: 30), app.debugDescription)
    let onShelf = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'home-rotation-'"))
    XCTAssertTrue(
      pressUntil(.down, limit: 5) { onShelf.allElementsBoundByIndex.contains { $0.hasFocus } }, app.debugDescription)
    XCTAssertTrue(moveFocus(to: all, pressing: .right, limit: 4))
    remote.press(.select)

    let page = screen["tv-rotation-page"]
    XCTAssertTrue(page.waitForExistence(timeout: 15))
    let play = app.buttons["rotation-play"]
    XCTAssertTrue(waitUntil { play.exists && play.hasFocus }, app.debugDescription)
    let member = app.buttons["rotation-member-\(ranked[0])"]
    XCTAssertTrue(member.waitForExistence(timeout: 15))
    XCTAssertTrue(waitUntilSettled(member))
    capture("library-heavy-rotation")

    // The range is a menu after Shuffle; the past year holds the same listening.
    XCTAssertTrue(moveFocus(to: app.buttons["rotation-shuffle"], pressing: .right, limit: 1))
    remote.press(.right)
    remote.press(.select)
    XCTAssertTrue(screen["Past year"].firstMatch.waitForExistence(timeout: 10), app.debugDescription)
    remote.press(.down)
    remote.press(.down)
    remote.press(.select)
    XCTAssertTrue(waitUntil { screen["rotation-range"].label == "Range: Past year" }, app.debugDescription)
    XCTAssertTrue(member.waitForExistence(timeout: 15))

    // A Set goes on top of this page, not in place of it.
    remote.press(.down)
    XCTAssertTrue(moveFocus(to: member, pressing: .left, limit: 3))
    remote.press(.select)
    XCTAssertTrue(screen["tv-set-page"].waitForExistence(timeout: 15))
    XCTAssertTrue(waitUntilSettled(screen["tv-set-page"]))
    capture("library-set-from-collection")
    remote.press(.menu)
    XCTAssertTrue(
      waitUntil { member.exists && member.hasFocus }, "Menu must return to the Collection\n\(app.debugDescription)")
    remote.press(.menu)
    XCTAssertTrue(waitUntil { all.exists && all.hasFocus }, "Menu must return to Home\n\(app.debugDescription)")

    // The same page from its folder among the Playlists.
    let bar = app.tabBars.buttons
    XCTAssertTrue(moveFocus(to: bar["Home"], pressing: .menu, limit: 2))
    XCTAssertTrue(moveFocus(to: bar["Library"], pressing: .right, limit: 1))
    let place = app.buttons["library-place-Playlists"]
    remote.press(.down)
    XCTAssertTrue(
      moveFocus(to: place, pressing: .left, limit: 4) || moveFocus(to: place, pressing: .right, limit: 1),
      app.debugDescription)
    remote.press(.select)
    let folder = app.buttons["tv-rotation-folder"]
    XCTAssertTrue(folder.waitForExistence(timeout: 15))
    remote.press(.down)
    XCTAssertTrue(moveFocus(to: folder, pressing: .left, limit: 3))
    remote.press(.select)
    XCTAssertTrue(waitUntil { play.exists && play.hasFocus }, app.debugDescription)
    remote.press(.down)
    XCTAssertTrue(moveFocus(to: member, pressing: .left, limit: 3))
    remote.press(.select)
    XCTAssertTrue(screen["tv-set-page"].waitForExistence(timeout: 15))
    remote.press(.menu)
    XCTAssertTrue(waitUntil { member.exists && member.hasFocus }, app.debugDescription)
    remote.press(.menu)
    XCTAssertTrue(waitUntil { folder.exists && folder.hasFocus }, app.debugDescription)
  }

  /// Checks these Tags in the open menu, which holds the remote on its first row.
  private func choose(_ names: [String], in app: XCUIApplication) {
    let rows = app.descendants(matching: .any)
      .matching(NSPredicate(format: "identifier BEGINSWITH 'library-filter-'"))
    XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 10), app.debugDescription)
    var order: [String] = []
    for row in rows.allElementsBoundByIndex.sorted(by: { $0.frame.minY < $1.frame.minY })
    where !order.contains(row.identifier) {
      order.append(row.identifier)
    }
    var current = 0
    for name in names {
      guard let next = order.firstIndex(of: "library-filter-\(name)") else {
        XCTFail("The menu must offer \(name): \(order)")
        return
      }
      for _ in 0..<abs(next - current) { XCUIRemote.shared.press(next > current ? .down : .up) }
      XCUIRemote.shared.press(.select)
      current = next
    }
  }

  private func openLibrary(on service: LaneService) -> XCUIApplication {
    let app = launch(service)
    let bar = app.tabBars.buttons
    let lead = app.buttons["home-lead-play"]
    XCTAssertTrue(waitUntil(timeout: 30) { lead.exists && lead.hasFocus }, app.debugDescription)
    XCTAssertTrue(moveFocus(to: bar["Home"], pressing: .menu, limit: 1))
    XCTAssertTrue(moveFocus(to: bar["Library"], pressing: .right, limit: 1))
    XCTAssertTrue(app.descendants(matching: .any)["tv-library"].waitForExistence(timeout: 15))
    return app
  }

  private func launch(_ service: LaneService) -> XCUIApplication {
    let app = launchOrbis(address: service.address, token: service.token, arguments: ["-flags", "all-on"])
    self.app = app
    return app
  }
}
