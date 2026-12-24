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
    let playShown = [app.buttons["library-play-shown"], app.buttons["library-shuffle-shown"]]
    XCTAssertTrue(playShown.allSatisfy { $0.exists }, app.debugDescription)
    capture("library-filtered")
    // Clear is the first row of the same menu, so nothing in the row above the Sets moves. The menu
    // opens on the first Tag, one row below it.
    remote.press(.select)
    XCTAssertTrue(screen["library-clear-filters"].waitForExistence(timeout: 10), app.debugDescription)
    remote.press(.up)
    remote.press(.select)
    XCTAssertTrue(waitUntil { count.label == "5 Sets" })
    XCTAssertTrue(waitUntil { !screen["library-clear-filters"].exists })
    XCTAssertTrue(waitUntil { !playShown.contains { $0.exists } }, "Play and Shuffle are for a filtered Library")

    // Clear left the remote on the menu. The menu offers nothing that would leave no Set, but the last
    // one can go elsewhere: the Library says so, and offers the way back.
    remote.press(.select)
    choose(["rooftop"], in: app)
    XCTAssertTrue(waitUntil { count.exists && count.label == "1 Set" }, app.debugDescription)
    remote.press(.menu)
    XCTAssertTrue(waitUntil { !screen["library-filter-rooftop"].exists })
    _ = try service.removeSet(sets[4].id)
    remote.press(.home)
    XCTAssertTrue(waitUntil { app.state != .runningForeground })
    app.activate()
    XCTAssertTrue(screen["library-no-matches"].waitForExistence(timeout: 20), app.debugDescription)
    XCTAssertTrue(app.staticTexts["No Set has all the tags you chose."].exists, app.debugDescription)
    // The remote does nothing for a moment while a menu closes.
    XCTAssertTrue(moveFocus(to: app.buttons["Clear filters"], pressing: .down, limit: 5))
    capture("library-no-matches")
    remote.press(.select)
    XCTAssertTrue(waitUntil { count.exists && count.label == "4 Sets" })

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
    XCTAssertEqual(order, [2, 0, 3, 1].map { sets[$0].id })
    capture("library-by-title")
  }

  func testAutomaticTagsFilterTheSetsAndPlayWhatIsShown() throws {
    let service = try LaneService.settingsPerson()
    let sets = try taggedSets(on: service)
    let app = openLibrary(on: service)
    let remote = XCUIRemote.shared
    let screen = app.descendants(matching: .any)
    let count = app.staticTexts["library-count"]
    XCTAssertTrue(waitUntil(timeout: 30) { count.exists && count.label == "6 Sets" }, app.debugDescription)
    XCTAssertFalse(app.buttons["library-play-shown"].exists, "Play is for a filtered Library")
    let playlists = app.buttons["library-place-Playlists"]
    remote.press(.down)
    XCTAssertTrue(
      moveFocus(to: playlists, pressing: .left, limit: 5) || moveFocus(to: playlists, pressing: .right, limit: 1))
    XCTAssertTrue(waitUntilSettled(playlists))
    capture("library-tag-menus")

    // Two sounds widen, and the vibe narrows both. The system gives the rows of a menu in a menu no
    // identifier, so these go by what they say.
    let filter = screen["library-filter"]
    let sort = screen["library-sort"]
    remote.press(.right)
    XCTAssertTrue(waitUntilSettled(filter))
    let places = (filter.frame, sort.frame)
    openFilter("Vibe", isFiltering: false, in: app)
    let vibe = screen["Night drive (2)"].firstMatch
    XCTAssertTrue(vibe.waitForExistence(timeout: 10), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(vibe))
    remote.press(.select)
    capture("library-vibe-menu")
    closeMenus(holding: vibe, under: screen["library-menu-Vibe"].firstMatch)
    XCTAssertTrue(waitUntil { filter.label == "Filter: Night drive" }, filter.label)
    XCTAssertTrue(waitUntilSettled(filter))
    // Play and Shuffle come, and Filter says what is chosen: the row may grow to the left only. That the
    // next press opens the menu again shows that the remote stayed on Filter.
    XCTAssertTrue(app.buttons["library-play-shown"].exists, app.debugDescription)
    XCTAssertEqual(filter.frame.maxX, places.0.maxX, accuracy: 1)
    XCTAssertEqual(filter.frame.minY, places.0.minY, accuracy: 1)
    XCTAssertEqual(filter.frame.height, places.0.height, accuracy: 1)
    XCTAssertEqual(sort.frame, places.1)
    XCTAssertLessThan(app.buttons["library-shuffle-shown"].frame.maxX, filter.frame.minX)
    openFilter("Sound", isFiltering: true, in: app)
    let sound = screen.matching(NSPredicate(format: "label BEGINSWITH 'Breakbeat ('")).firstMatch
    XCTAssertTrue(sound.waitForExistence(timeout: 10), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(sound))
    remote.press(.select)
    remote.press(.down)
    remote.press(.select)
    XCTAssertTrue(waitUntil { count.label == "2 Sets" }, app.debugDescription)
    closeMenus(holding: sound, under: screen["library-menu-Sound"].firstMatch)
    XCTAssertTrue(app.buttons["library-set-\(sets[0].id)"].exists)
    XCTAssertTrue(app.buttons["library-set-\(sets[1].id)"].exists)

    XCTAssertTrue(waitUntilSettled(filter))
    openFilter("Artist", isFiltering: true, in: app)
    let artist = screen["Mira Vale (2)"].firstMatch
    XCTAssertTrue(artist.waitForExistence(timeout: 10), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(artist))
    remote.press(.select)
    capture("library-artist-menu")
    closeMenus(holding: artist, under: screen["library-menu-Artist"].firstMatch)
    XCTAssertTrue(waitUntil { filter.label == "Filter: 4 Tags" }, filter.label)
    XCTAssertTrue(waitUntilSettled(count))
    capture("library-tags-chosen")

    // A tag that would leave no Set stays in its place, and the remote cannot go to it.
    openFilter("Yours", isFiltering: true, in: app)
    let harbour = screen["harbour (1)"].firstMatch
    XCTAssertTrue(harbour.waitForExistence(timeout: 10), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(harbour))
    XCTAssertTrue(screen["pier (0)"].firstMatch.exists, app.debugDescription)
    capture("library-empty-tag")
    remote.press(.up)
    remote.press(.select)
    XCTAssertTrue(waitUntil { count.label == "1 Set" }, "Up must pass over pier: \(count.label)")
    remote.press(.select)
    XCTAssertTrue(waitUntil { count.label == "2 Sets" }, app.debugDescription)
    closeMenus(holding: harbour, under: screen["library-menu-Yours"].firstMatch)
    XCTAssertTrue(waitUntilSettled(count))

    // Play takes exactly these, the newest first, and Shuffle asks before it takes their place.
    let play = app.buttons["library-play-shown"]
    let shuffle = app.buttons["library-shuffle-shown"]
    XCTAssertTrue(moveFocus(to: play, pressing: .left, limit: 2), app.debugDescription)
    remote.press(.select)
    XCTAssertTrue(
      waitUntil(timeout: 20) { (try? service.queue().ids) == [sets[1].id, sets[0].id] }, "The queue is the list")
    XCTAssertTrue(moveFocus(to: shuffle, pressing: .right, limit: 1))
    capture("library-shuffle-shown")
    remote.press(.select)
    let replace = app.buttons["Replace the queue"].firstMatch
    XCTAssertTrue(replace.waitForExistence(timeout: 20), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(replace))
    capture("library-replace-queue")
    // The queue as it is now holds the same two Sets, so one more in it shows that the answer replaced it.
    _ = try service.addToQueue(sets[2].id)
    XCTAssertTrue(waitUntil { (try? service.queue().ids.count) == 3 })
    XCTAssertTrue(moveFocus(to: replace, pressing: .up, limit: 3))
    remote.press(.select)
    XCTAssertTrue(
      waitUntil(timeout: 20) { (try? service.queue()).map { Set($0.ids) == [sets[0].id, sets[1].id] } ?? false },
      "One answer must shuffle these Sets into the queue")
    XCTAssertFalse(waitUntil(timeout: 3) { replace.exists }, "The question must be asked once")
  }

  func testATaggedSetLeadsToTheLibrary() throws {
    let service = try LaneService.settingsPerson()
    let sets = try taggedSets(on: service)
    let playlist = try service.createPlaylist(named: "Harbour nights")
    try service.setMembers(of: playlist.id, to: [sets[0].id])
    addTeardownBlock { try? service.deletePlaylist(playlist.id) }
    let app = openLibrary(on: service)
    let remote = XCUIRemote.shared
    let screen = app.descendants(matching: .any)
    let place = app.buttons["library-place-Playlists"]
    let folder = app.buttons["tv-playlist-\(playlist.id)"]
    remote.press(.down)
    XCTAssertTrue(moveFocus(to: place, pressing: .left, limit: 5) || moveFocus(to: place, pressing: .right, limit: 1))
    remote.press(.select)
    XCTAssertTrue(folder.waitForExistence(timeout: 15), app.debugDescription)
    remote.press(.down)
    XCTAssertTrue(moveFocus(to: folder, pressing: .right, limit: 3) || moveFocus(to: folder, pressing: .left, limit: 3))
    remote.press(.select)
    let member = app.buttons["playlist-member-\(sets[0].id)"]
    XCTAssertTrue(member.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(waitUntil { app.buttons["playlist-play"].hasFocus })
    remote.press(.down)
    XCTAssertTrue(moveFocus(to: member, pressing: .left, limit: 3))
    remote.press(.select)

    // The page wears the clean name, and says what the Set is.
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(waitUntil(timeout: 15) { play.exists && play.hasFocus }, app.debugDescription)
    XCTAssertEqual(app.staticTexts["detail-title"].label, "Harbour Sessions 1")
    let byline = app.buttons["detail-byline"]
    XCTAssertEqual(byline.label, "Mira Vale b2b Odd Tide")
    let vibe = app.buttons["detail-auto-tag-nightdrive"]
    XCTAssertEqual(vibe.label, "Vibe, Night drive")
    XCTAssertTrue(waitUntilSettled(vibe))
    capture("tagged-set-page")
    remote.press(.up)
    XCTAssertTrue(moveFocus(to: vibe, pressing: .left, limit: 3), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(vibe))
    capture("tagged-set-tag-focus")
    XCTAssertTrue(moveFocus(to: byline, pressing: .up, limit: 1), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(byline))
    capture("tagged-set-byline-focus")

    // Who plays opens every Set of theirs.
    remote.press(.select)
    let count = app.staticTexts["library-count"]
    XCTAssertTrue(waitUntil(timeout: 15) { count.exists && count.label == "2 Sets" }, app.debugDescription)
    XCTAssertFalse(play.exists, "The Set's page must give way to the Library")
    XCTAssertTrue(app.buttons["library-play-shown"].exists)
    XCTAssertTrue(waitUntilSettled(count))
    capture("library-by-artist")

    // The remote is on Sets, and the Playlists beside it are back at their first page.
    XCTAssertTrue(moveFocus(to: place, pressing: .right, limit: 1), app.debugDescription)
    remote.press(.select)
    XCTAssertTrue(folder.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertFalse(screen["tv-playlist-page"].exists)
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

  func testHoldingASetPlaysItQueuesItOrOpensIt() throws {
    let service = try LaneService.settingsPerson()
    let sets = try (0..<3).map {
      try service.saveReadySet(title: "Held \($0)", url: "https://www.youtube.com/watch?v=tvlibrary4\($0)")
    }
    addTeardownBlock { for set in sets { _ = try? service.removeSet(set.id) } }
    try service.emptyQueue(with: sets[0].id)
    let name = "tv-hold-fails"
    let app = openLibrary(on: service, address: try LaneService.quietableAddress(name))
    let remote = XCUIRemote.shared
    let screen = app.descendants(matching: .any)
    let line = screen["queue-words"].firstMatch
    // The newest is the first.
    let tiles = sets.reversed().map { app.buttons["library-set-\($0.id)"] }
    let ids = Array(sets.reversed().map(\.id))
    XCTAssertTrue(tiles[2].waitForExistence(timeout: 30), app.debugDescription)
    XCTAssertTrue(pressUntil(.down, limit: 3) { tiles.contains { $0.hasFocus } }, app.debugDescription)
    XCTAssertTrue(moveFocus(to: tiles[0], pressing: .left, limit: 3))
    XCTAssertTrue(waitUntilSettled(tiles[0]))
    let place = tiles[0].frame
    let entries = ["Play", "Play Next", "Add to Queue", "Go to Set"]

    holdForMenu(entries, in: app)
    capture("hold-menu")
    press("Play Next", of: entries)
    XCTAssertTrue(line.waitForExistence(timeout: 20), app.debugDescription)
    XCTAssertEqual(line.label, "Plays next")
    XCTAssertTrue(waitUntil { tiles[0].hasFocus }, "The remote must be back on the tile")
    XCTAssertTrue(waitUntilSettled(tiles[0]))
    XCTAssertEqual(tiles[0].frame, place, "The line must not move the page")
    XCTAssertFalse(line.frame.intersects(tiles[0].frame), "The line must not cover the tile")
    capture("hold-plays-next")
    XCTAssertEqual(try service.queue().ids, [ids[0]])
    XCTAssertTrue(waitUntil(timeout: 15) { !line.exists }, "The line goes by itself")
    XCTAssertTrue(tiles[0].hasFocus, "The remote must stay on the tile")

    XCTAssertTrue(moveFocus(to: tiles[1], pressing: .right, limit: 1))
    holdForMenu(entries, in: app)
    press("Add to Queue", of: entries)
    XCTAssertTrue(waitUntil(timeout: 20) { line.exists && line.label == "Added to the queue" }, app.debugDescription)
    XCTAssertEqual(try service.queue().ids, [ids[0], ids[1]])
    XCTAssertTrue(waitUntil { tiles[1].hasFocus })

    // The Set in the player has no place in the queue to choose.
    holdForMenu(entries, in: app)
    press("Play", of: entries)
    XCTAssertTrue(waitUntil(timeout: 20) { tiles[1].value as? String == "Playing" }, app.debugDescription)
    XCTAssertTrue(waitUntil { tiles[1].hasFocus })
    holdForMenu(["Pause", "Go to Set"], in: app)
    XCTAssertFalse(screen["Play Next"].exists)
    capture("hold-menu-playing")
    press("Pause", of: ["Pause", "Go to Set"])
    XCTAssertTrue(waitUntil { tiles[1].value as? String == "Paused" }, app.debugDescription)
    XCTAssertTrue(waitUntil { tiles[1].hasFocus })
    holdForMenu(["Resume", "Go to Set"], in: app)
    press("Go to Set", of: ["Resume", "Go to Set"])
    XCTAssertTrue(screen["tv-set-page"].waitForExistence(timeout: 15), app.debugDescription)
    remote.press(.menu)
    XCTAssertTrue(waitUntil { tiles[1].exists && tiles[1].hasFocus }, "Menu must return to the tile")

    // A play from the menu that fails says so where the press of a tile does.
    XCTAssertTrue(moveFocus(to: tiles[2], pressing: .right, limit: 1))
    try service.silence(name)
    holdForMenu(entries, in: app)
    press("Play", of: entries)
    let reason = screen["play-failure"].firstMatch
    // The app waits 15 s for an answer.
    XCTAssertTrue(reason.waitForExistence(timeout: 40), app.debugDescription)
    XCTAssertTrue(reason.label.hasSuffix("Hold the Set to try again."), reason.label)
    XCTAssertTrue(tiles[2].hasFocus, "The remote must stay on the tile")
    capture("hold-play-failed")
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
    let replace = app.buttons["Replace the queue"].firstMatch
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

  /// Six Sets: Night drive on two, UK garage and Breakbeat on two each, one artist on the first two,
  /// and a typed Tag on two. No tag is on enough of them to count as common.
  private func taggedSets(on service: LaneService) throws -> [LaneService.Set] {
    let tags = [
      ["nightdrive", "ukgarage", "miravale"], ["nightdrive", "breakbeat", "miravale"], ["ukgarage", "breakbeat"],
      [], [], [],
    ]
    let sets = try tags.enumerated().map { index, accepted in
      let set = try service.saveReadySet(
        title: "tagged upload \(index)", url: "https://www.youtube.com/watch?v=tvlibrary3\(index)",
        tags: index % 3 == 0 ? ["harbour"] : index == 4 ? ["pier"] : [])
      if !accepted.isEmpty {
        try service.seedAutoTags(
          set.id,
          .init(
            names: [.init(id: "miravale", facet: "artist", name: "Mira Vale")], accepted: accepted,
            episode: String(index + 1), title: "MIRA VALE B2B ODD TIDE | Harbour Sessions #\(index + 1) [4K]"))
      }
      return set
    }
    addTeardownBlock { for set in sets { _ = try? service.removeSet(set.id) } }
    return sets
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

  /// Opens one kind of tag from the Filter button. The menu opens on a row that depends on what is
  /// chosen, so this goes to the top first: Clear Filters, or the first kind while there is nothing to clear.
  private func openFilter(_ kind: String, isFiltering: Bool, in app: XCUIApplication) {
    let remote = XCUIRemote.shared
    let opener = app.descendants(matching: .any)["library-menu-\(kind)"].firstMatch
    remote.press(.select)
    XCTAssertTrue(opener.waitForExistence(timeout: 10), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(opener))
    if !isFiltering { capture("library-filter-kinds") }
    let kinds = app.descendants(matching: .any)
      .matching(NSPredicate(format: "identifier BEGINSWITH 'library-menu-'")).allElementsBoundByIndex
    let above = Set(kinds.filter { $0.frame.minY < opener.frame.minY }.map { $0.identifier }).count
    for _ in 0...Set(kinds.map { $0.identifier }).count { remote.press(.up) }
    for _ in 0..<(above + (isFiltering ? 1 : 0)) { remote.press(.down) }
    remote.press(.select)
  }

  /// Closes a menu and the one it opened from. Menu closes both, or first the inner one.
  private func closeMenus(holding row: XCUIElement, under opener: XCUIElement) {
    XCUIRemote.shared.press(.menu)
    XCTAssertTrue(waitUntil { !row.exists })
    // One press too many would leave the page, so the outer menu has time to go by itself first.
    if !waitUntil(timeout: 2, { !opener.exists }) { XCUIRemote.shared.press(.menu) }
    XCTAssertTrue(waitUntil { !opener.exists })
  }

  private func openLibrary(on service: LaneService, address: String? = nil) -> XCUIApplication {
    let app = launch(service, address: address)
    let bar = app.tabBars.buttons
    let lead = app.buttons["home-lead-play"]
    XCTAssertTrue(waitUntil(timeout: 30) { lead.exists && lead.hasFocus }, app.debugDescription)
    XCTAssertTrue(moveFocus(to: bar["Home"], pressing: .menu, limit: 1))
    XCTAssertTrue(moveFocus(to: bar["Library"], pressing: .right, limit: 1))
    XCTAssertTrue(app.descendants(matching: .any)["tv-library"].waitForExistence(timeout: 15))
    return app
  }

  private func launch(_ service: LaneService, address: String? = nil) -> XCUIApplication {
    let app = launchOrbis(address: address ?? service.address, token: service.token, arguments: ["-flags", "all-on"])
    self.app = app
    return app
  }
}
