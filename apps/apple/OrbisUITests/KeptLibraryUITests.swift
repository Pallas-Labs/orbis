import XCTest

/// Opening on the library this device kept. The first launch reads the library through the lane's
/// proxy; then the proxy goes silent, as a weak signal does in a car, and the next launch may wait
/// for nothing it showed before.
final class KeptLibraryUITests: LibraryJourney {
  func testAWeakSignalHoldsUpNothingSeenBefore() throws {
    let service = try LaneService()
    let own = try saveOwnSet("Kept")
    let playlist = try service.createPlaylist(named: "Kept \(own.word)")
    try service.setMembers(of: playlist.id, to: [own.set.id])
    // The copy lives beside the key, so the key has to outlive the launch too.
    let address = try LaneService.quietableAddress(own.word)
    let app = launchOrbis(address: address, token: service.token, keychain: true)
    // The journeys share one Person, and a Playlist left behind pushes another's row off screen.
    addTeardownBlock {
      app.terminate()
      try? service.deletePlaylist(playlist.id)
      _ = try? service.removeSet(own.set.id)
    }
    openLibrary(in: app)
    XCTAssertTrue(
      row(own, in: app).waitForExistence(timeout: 30),
      "the first launch reads the library\n\(app.debugDescription)")
    openPlaylist(playlist.name, in: app)
    XCTAssertTrue(
      member(own, in: app).waitForExistence(timeout: 30),
      "the first launch reads the Playlist\n\(app.debugDescription)")

    app.terminate()
    try service.silence(own.word)
    app.launchArguments = ["-orbisServiceAddress", address]
    app.launch()

    openLibrary(in: app)
    XCTAssertTrue(
      row(own, in: app).waitForExistence(timeout: 10),
      "the kept library must not wait for an answer\n\(app.debugDescription)")
    assertOneNamedButton(for: own, in: app)
    capture("kept-library-weak-signal")

    openPlaylist(playlist.name, in: app)
    XCTAssertTrue(
      member(own, in: app).waitForExistence(timeout: 10),
      "a Playlist seen before must open on its Sets\n\(app.debugDescription)")
    XCTAssertFalse(app.descendants(matching: .any)["playlist-members-loading"].exists)
    assertOneNamedButton(for: own, in: app)
    capture("kept-playlist-weak-signal")
  }

  /// A Set's row is one button named after the Set, so VoiceOver stops on it once (PAL-4452).
  private func assertOneNamedButton(
    for own: OwnSet, in app: XCUIApplication, line: UInt = #line
  ) {
    XCTAssertEqual(
      app.buttons.matching(NSPredicate(format: "label == ''")).count, 0,
      "every button must have a name\n\(app.debugDescription)", line: line)
    XCTAssertEqual(
      app.buttons.matching(NSPredicate(format: "label CONTAINS %@", own.title)).count, 1,
      "a Set's row must be one button\n\(app.debugDescription)", line: line)
  }

  private func row(_ own: OwnSet, in app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any)["set-row-\(own.set.id)"]
  }

  private func member(_ own: OwnSet, in app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any)["playlist-member-\(own.set.id)"]
  }

  private func openPlaylist(_ name: String, in app: XCUIApplication) {
    selectTab("Playlists", in: app, sidebarIdentifier: "sidebar-playlists")
    let folder = app.descendants(matching: .any)["playlist-row-\(name)"].firstMatch
    XCTAssertTrue(
      folder.waitForExistence(timeout: 15), "the Playlist must be listed\n\(app.debugDescription)")
    tapAtCentre(of: folder, in: app)
  }
}
