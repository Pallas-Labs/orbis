import XCTest

/// The new pages, behind `tv-redesign`, on the library this TV kept while the service does not
/// answer: each says so, and nothing moves under the remote for it.
final class TVOfflineJourney: XCTestCase {
  private var app: XCUIApplication?

  override func tearDown() {
    app?.terminate()
    app = nil
    super.tearDown()
  }

  func testAKeptLibrarySaysThatItMayBeOld() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(title: "Kept on this TV", url: "https://www.youtube.com/watch?v=tvoffline01")
    let playlist = try service.createPlaylist(named: "Kept evenings")
    try service.setMembers(of: playlist.id, to: [set.id])
    addTeardownBlock {
      try? service.deletePlaylist(playlist.id)
      _ = try? service.removeSet(set.id)
    }
    // The copy lives beside the key, so the key has to outlive the launch too.
    let address = try LaneService.quietableAddress("tv-kept")
    let app = launchOrbis(address: address, token: service.token, keychain: true, arguments: ["-flags", "all-on"])
    self.app = app
    let remote = XCUIRemote.shared
    let lead = app.buttons["home-lead-play"]
    XCTAssertTrue(waitUntil(timeout: 30) { lead.exists && lead.hasFocus }, app.debugDescription)
    XCTAssertTrue(waitUntilSettled(lead))
    let place = lead.frame
    XCTAssertFalse(notice(on: "tv-home", in: app).exists, "A library just read is not old")
    openPlaylist(playlist.id, in: app)
    XCTAssertTrue(app.buttons["playlist-member-\(set.id)"].waitForExistence(timeout: 15), app.debugDescription)

    app.terminate()
    try service.silence("tv-kept")
    app.launchArguments = ["-orbisServiceAddress", address, "-flags", "all-on"]
    app.launch()
    XCTAssertTrue(waitUntil(timeout: 15) { lead.exists && lead.hasFocus }, "The kept library must not wait")
    // The app waits about a minute for an answer.
    XCTAssertTrue(waitUntil(timeout: 120) { self.notice(on: "tv-home", in: app).exists }, app.debugDescription)
    XCTAssertTrue(lead.hasFocus, "The line must not take the remote")
    XCTAssertEqual(lead.frame, place, "The line must not move the page")
    capture("offline-home")

    openPlaylist(playlist.id, in: app) {
      XCTAssertTrue(self.notice(on: "tv-library", in: app).exists, app.debugDescription)
      self.capture("offline-library")
    }
    XCTAssertTrue(notice(on: "tv-playlist-page", in: app).waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(app.buttons["playlist-member-\(set.id)"].exists)
    capture("offline-playlist")
    remote.press(.menu)

    let tile = app.buttons["tv-playlist-\(playlist.id)"]
    XCTAssertTrue(waitUntil { tile.exists && tile.hasFocus })
    XCTAssertTrue(moveFocus(to: app.buttons["tv-rotation-folder"], pressing: .left, limit: 3), app.debugDescription)
    remote.press(.select)
    XCTAssertTrue(notice(on: "tv-rotation-page", in: app).waitForExistence(timeout: 15), app.debugDescription)
    capture("offline-collection")
  }

  private func notice(on page: String, in app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any)[page].firstMatch.descendants(matching: .any)["library-notice"].firstMatch
  }

  /// From Home's lead to the Playlist's page, by way of the Library's Sets.
  private func openPlaylist(_ id: String, in app: XCUIApplication, onLibrary: () -> Void = {}) {
    let remote = XCUIRemote.shared
    let bar = app.tabBars.buttons
    XCTAssertTrue(moveFocus(to: bar["Home"], pressing: .menu, limit: 1))
    XCTAssertTrue(moveFocus(to: bar["Library"], pressing: .right, limit: 1))
    XCTAssertTrue(app.descendants(matching: .any)["tv-library"].waitForExistence(timeout: 15))
    let playlists = app.buttons["library-place-Playlists"]
    remote.press(.down)
    XCTAssertTrue(
      moveFocus(to: playlists, pressing: .left, limit: 4) || moveFocus(to: playlists, pressing: .right, limit: 1),
      app.debugDescription)
    onLibrary()
    remote.press(.select)
    let tile = app.buttons["tv-playlist-\(id)"]
    XCTAssertTrue(tile.waitForExistence(timeout: 15), app.debugDescription)
    remote.press(.down)
    XCTAssertTrue(moveFocus(to: tile, pressing: .right, limit: 3) || moveFocus(to: tile, pressing: .left, limit: 3))
    remote.press(.select)
    XCTAssertTrue(app.descendants(matching: .any)["tv-playlist-page"].waitForExistence(timeout: 15))
  }
}
