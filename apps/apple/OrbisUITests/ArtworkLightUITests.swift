import XCTest

/// Every page that takes its light from a Set's artwork, drawn under one cover at a time, so a
/// person can compare them and measure the text over the light. They are drawn in the simulator's
/// own appearance, so run them once with it light and once with it dark.
final class ArtworkLightUITests: PlaylistJourney {
  @MainActor func testUnderARedCover() throws { try visit("red", url: Self.cover(1)) }
  @MainActor func testUnderAYellowCover() throws { try visit("yellow", url: Self.cover(2)) }
  @MainActor func testUnderANearWhiteCover() throws { try visit("white", url: Self.cover(5)) }

  private static func cover(_ number: Int) -> String {
    "https://www.youtube.com/watch?v=laneColor0\(number)"
  }

  @MainActor private func visit(_ cover: String, url: String) throws {
    let host = try LaneService()
    let friend = try LaneService.settingsPerson()
    try host.turnOnSocial()
    try friend.turnOnSocial()
    let theirs = try friend.saveSet(title: "", url: url)
    let set = try host.saveReadySet(title: "", url: url)
    let playlist = try host.createPlaylist(named: unique("Lit"))
    _ = try host.setMembers(of: playlist.id, to: [set.id])
    addTeardownBlock {
      try? host.deletePlaylist(playlist.id)
      _ = try? friend.removeSet(theirs.id)
      _ = try? host.removeSet(set.id)
    }
    let title = try XCTUnwrap(host.named(set.id)?.title)
    let app = try launch()

    selectTab("Home", in: app)
    try keep("\(cover)-home", app)

    selectTab("Library", in: app)
    let row = app.descendants(matching: .any)["set-row-\(set.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 30), app.debugDescription)
    try keep("\(cover)-library", app)

    // The artwork plays, so the title's side of the row opens the page.
    row.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)).tap()
    XCTAssertTrue(app.staticTexts["detail-title"].waitForExistence(timeout: 30), app.debugDescription)
    try keep("\(cover)-set", app)
    app.navigationBars.buttons.firstMatch.tap()

    openPlaylists(in: app)
    let folder = app.buttons["playlist-row-\(playlist.name)"].firstMatch
    XCTAssertTrue(folder.waitForExistence(timeout: 30), app.debugDescription)
    try keep("\(cover)-playlists", app)
    tapAtCentre(of: folder, in: app)
    XCTAssertTrue(app.buttons["playlist-play"].waitForExistence(timeout: 30), app.debugDescription)
    try keep("\(cover)-playlist", app)
    app.navigationBars.buttons.firstMatch.tap()

    app.tabBars.buttons["Search"].tap()
    let field = app.searchFields.firstMatch
    XCTAssertTrue(field.waitForExistence(timeout: 15), app.debugDescription)
    field.tap()
    field.typeText("\(title)\n")
    XCTAssertTrue(
      app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Set · '")).firstMatch
        .waitForExistence(timeout: 30), app.debugDescription)
    try keep("\(cover)-search", app)

    // A friend listens for as long as their player says where it is, so it says so just before.
    try friend.play(theirs.id)
    try friend.setPosition(of: theirs.id, to: 5)
    selectTab("People", in: app)
    app.scrollViews["people-list"].swipeDown()
    let name = try friend.me().username
    let listening = app.descendants(matching: .any)["listening-\(name)"].firstMatch
    XCTAssertTrue(listening.waitForExistence(timeout: 30), app.debugDescription)
    try keep("\(cover)-people", app)
    try friend.setPosition(of: theirs.id, to: 10)
    tapAtCentre(of: listening, in: app)
    XCTAssertTrue(
      app.descendants(matching: .any)["person-page"].waitForExistence(timeout: 15),
      app.debugDescription)
    try keep("\(cover)-person", app)
    app.navigationBars.buttons.firstMatch.tap()

    selectTab("Library", in: app)
    row.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
    let miniPlayer = app.buttons["mini-player"].firstMatch
    XCTAssertTrue(miniPlayer.waitForExistence(timeout: 20), app.debugDescription)
    miniPlayer.tap()
    XCTAssertTrue(
      app.staticTexts["now-playing-title"].waitForExistence(timeout: 15), app.debugDescription)
    try keep("\(cover)-player", app)
  }

  /// Keeps the picture, and where each text on it stands, for measuring one against the other.
  @MainActor private func keep(_ name: String, _ app: XCUIApplication) throws {
    settle()
    capture("light-\(name)")
    var texts: [[String: Any]] = []
    func walk(_ element: any XCUIElementSnapshot) {
      if element.elementType == .staticText || element.elementType == .button {
        let frame = element.frame
        texts.append([
          "label": element.label, "identifier": element.identifier,
          "kind": element.elementType == .button ? "button" : "text",
          "frame": [frame.minX, frame.minY, frame.width, frame.height].map { Double($0) },
        ])
      }
      element.children.forEach(walk)
    }
    walk(try app.snapshot())
    try record("light-\(name)-texts", texts)
  }
}
