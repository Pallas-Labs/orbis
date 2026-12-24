import XCTest

/// The new Set page, behind `tv-redesign`: Resume and Start Over, the More menu, the tag line, and a
/// Tracklist that opens where the person stopped. Also the page of an Apple Music Set this TV cannot
/// play.
final class TVSetDetailJourney: XCTestCase {
  private var app: XCUIApplication?

  override func tearDown() {
    app?.terminate()
    app = nil
    super.tearDown()
  }

  func testASetResumesQueuesAndPlaysFromATrack() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(
      title: "Night boat to the islands", url: "https://www.youtube.com/watch?v=tvsetpage01",
      tags: ["house", "uk garage"])
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    try service.seedTracklist(set.id)
    try service.setPosition(of: set.id, to: 14)
    let app = open(set, on: service)
    let remote = XCUIRemote.shared
    let play = app.buttons["detail-play-toggle"]
    let stopped = track("Second Cue", in: app)

    XCTAssertTrue(waitUntil { play.hasFocus }, "The page must open on Play\n\(app.debugDescription)")
    XCTAssertEqual(play.label, "Resume from 0:14")
    XCTAssertTrue(app.buttons["detail-tag-house"].exists)
    XCTAssertEqual(app.buttons["detail-tag-uk garage"].label, "Tag, uk garage")
    XCTAssertTrue(stopped.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(stopped.label.hasSuffix("You stopped here"), stopped.label)
    XCTAssertTrue(waitUntilSettled(play))
    let place = app.descendants(matching: .any)["detail-place"].firstMatch
    XCTAssertEqual(place.value as? String, "14 seconds of 30 seconds, Second Cue · Second Artist")
    // Not Play, which focus makes larger. Start Over stands after it and moves when its width changes.
    let startOver = app.buttons["detail-play-from-beginning"]
    let frames = [startOver.frame, place.frame, stopped.frame]
    capture("set-page-resume")

    // More, after Start Over, holds the queue actions. A menu's button does not say it has focus.
    XCTAssertTrue(moveFocus(to: startOver, pressing: .right, limit: 1))
    remote.press(.right)
    remote.press(.select)
    let queue = app.descendants(matching: .any)["detail-add-to-queue"]
    XCTAssertTrue(queue.waitForExistence(timeout: 10), app.debugDescription)
    capture("set-page-more")
    remote.press(.down)
    remote.press(.select)
    XCTAssertTrue(
      waitUntil { place.value as? String == "14 seconds of 30 seconds, Added to the queue" }, "\(place.value ?? "")")
    XCTAssertTrue(
      waitUntil(timeout: 15) { place.value as? String == "14 seconds of 30 seconds, Second Cue · Second Artist" },
      "The track's name must come back\n\(place.value ?? "")")
    // Other journeys leave Sets in this Person's queue.
    XCTAssertEqual(try service.queue().ids.last, set.id)

    // The remote lands on the track the person stopped in, and can pass one that has no time.
    XCTAssertTrue(moveFocus(to: stopped, pressing: .right, limit: 3), app.debugDescription)
    XCTAssertTrue(waitUntilSettled(stopped))
    capture("set-page-tracklist")
    // Which view inside the untimed row has focus is the system's, so its stop shows by the way back.
    remote.press(.down)
    XCTAssertTrue(waitUntil { !stopped.hasFocus }, "An untimed track must take focus")
    XCTAssertTrue(moveFocus(to: stopped, pressing: .up, limit: 1))
    let first = track("First Cue", in: app)
    XCTAssertTrue(moveFocus(to: first, pressing: .up, limit: 1))
    XCTAssertTrue(waitUntilSettled(first))
    capture("set-page-first-track")
    remote.press(.select)
    XCTAssertTrue(waitUntil(timeout: 20) { play.label == "Pause" }, "A press on a track must play it")
    XCTAssertTrue(waitUntil { first.label.hasSuffix("Playing") }, first.label)
    XCTAssertEqual(
      [startOver.frame, place.frame, stopped.frame], frames, "Nothing may move when the sound starts")
    let started = place.value as? String
    XCTAssertTrue(waitUntil { place.value as? String != started }, "The place must follow the player")
    XCTAssertTrue((place.value as? String)?.contains("First Cue") == true, "\(place.value ?? "")")
    capture("set-page-playing")

    remote.press(.menu)
    XCTAssertTrue(waitUntil { app.buttons["home-recent-\(set.id)"].hasFocus }, "Menu must return to the tile")
  }

  func testASetWithNoTracklistIsOneGroup() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(
      title: "One take at the kitchen table", url: "https://www.youtube.com/watch?v=tvsetpage02")
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    try service.seedNoTracklist(set.id)
    let app = open(set, on: service)
    let play = app.buttons["detail-play-toggle"]

    XCTAssertTrue(waitUntil { play.hasFocus }, app.debugDescription)
    XCTAssertEqual(play.label, "Play")
    XCTAssertFalse(app.buttons["detail-play-from-beginning"].exists, "There is no place to start over from")
    XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'detail-tag-'")).firstMatch.exists)
    XCTAssertFalse(app.descendants(matching: .any)["tracklist"].exists)
    let place = app.descendants(matching: .any)["detail-place"].firstMatch
    // A test still finds what is hidden from VoiceOver.
    XCTAssertEqual(place.label, "", "It was never played")
    XCTAssertEqual(place.value as? String ?? "", "", "Nobody asked for a Tracklist")
    XCTAssertTrue(waitUntilSettled(play))
    // Not the height of the place: a test sees less of it while the bar is hidden. Its room is above
    // Play and its words are in the middle of it, so another height moves Play or its top.
    let button = play.frame
    let bar = place.frame
    capture("set-page-no-tracklist")

    // Up from Play finds nothing: the bar passes the remote by.
    XCUIRemote.shared.press(.up)
    XCTAssertFalse(waitUntil(timeout: 1) { !play.hasFocus }, "The bar must take no focus")
    XCUIRemote.shared.press(.select)
    XCTAssertTrue(waitUntil(timeout: 20) { play.label == "Pause" })
    XCTAssertTrue(
      waitUntil(timeout: 20) {
        let value = place.value as? String ?? ""
        return value.hasSuffix(" of 30 seconds") && !value.hasPrefix("0 seconds")
      }, "\(place.value ?? "")")
    XCTAssertEqual(place.label, "Position")
    XCTAssertEqual(play.frame, button, "Nothing may move when the sound starts")
    XCTAssertEqual(place.frame.origin, bar.origin, "Nothing may move when the sound starts")
    XCTAssertEqual(place.frame.width, bar.width, "Nothing may move when the sound starts")
    capture("set-page-no-tracklist-playing")

    // More looks again, and the page says how that ended to the person who asked.
    openMore(from: play, in: app)
    let find = app.descendants(matching: .any)["detail-find-tracklist"].firstMatch
    XCTAssertTrue(find.waitForExistence(timeout: 10), app.debugDescription)
    capture("set-page-find-tracklist")
    for _ in 0..<2 { XCUIRemote.shared.press(.down) }
    // The lane's service has no Versos, so the test holds the search, and ends it as Versos would.
    try service.holdTracklistRun(set.id)
    XCUIRemote.shared.press(.select)
    XCTAssertTrue(
      waitUntil(timeout: 20) { (place.value as? String)?.hasSuffix("Finding Tracklist…") == true },
      "\(place.value ?? "")")
    try service.seedNoTracklist(set.id)
    // The app asks again after up to 30 s.
    XCTAssertTrue(
      waitUntil(timeout: 60) { (place.value as? String)?.hasSuffix("No Tracklist found") == true },
      "\(place.value ?? "")")
    capture("set-page-tracklist-not-found")
  }

  /// The page changes from one group to two halves under the remote, which stays on Play.
  func testATracklistThatArrivesLeavesTheRemoteOnPlay() throws {
    let (app, set, service) = try openWhileLooking("tvsetpage05")
    let play = app.buttons["detail-play-toggle"]
    let place = app.descendants(matching: .any)["detail-place"].firstMatch
    XCTAssertTrue(waitUntil { (place.value as? String)?.hasSuffix("Finding Tracklist…") == true }, app.debugDescription)
    XCTAssertTrue(waitUntilSettled(play))
    capture("set-page-looking")

    try service.seedTracklist(set.id)
    let first = track("First Cue", in: app)
    // The app asks again after up to 30 s.
    XCTAssertTrue(first.waitForExistence(timeout: 60), app.debugDescription)
    // At once, while the page still moves.
    XCUIRemote.shared.press(.select)
    XCTAssertTrue(waitUntil(timeout: 5) { play.label == "Pause" }, "The press must reach Play\n\(app.debugDescription)")
    XCTAssertTrue(play.hasFocus)
    XCTAssertTrue(waitUntilSettled(play))
    XCTAssertLessThan(play.frame.maxX, first.frame.minX, "The buttons stand beside the Tracklist")
    capture("set-page-tracklist-arrived")
  }

  /// A change under the open menu would take its button away, so the page waits until it closes.
  func testATracklistThatArrivesWaitsForAnOpenMenu() throws {
    let (app, set, service) = try openWhileLooking("tvsetpage06")
    let play = app.buttons["detail-play-toggle"]
    openMore(from: play, in: app)
    let queue = app.descendants(matching: .any)["detail-add-to-queue"].firstMatch
    XCTAssertTrue(queue.waitForExistence(timeout: 10), app.debugDescription)
    try service.seedTracklist(set.id)
    let first = track("First Cue", in: app)
    // The app asks again after up to 30 s.
    XCTAssertFalse(first.waitForExistence(timeout: 35), "The page must not change under the menu")
    XCTAssertTrue(queue.exists, "The menu must stay open")
    XCUIRemote.shared.press(.menu)
    XCTAssertTrue(first.waitForExistence(timeout: 5), app.debugDescription)
    // More does not say that it has focus, so a press shows it.
    XCUIRemote.shared.press(.select)
    XCTAssertTrue(queue.waitForExistence(timeout: 10), "The remote must stay on More\n\(app.debugDescription)")
  }

  /// Opens the page of a Set whose Tracklist the service still looks for.
  private func openWhileLooking(_ video: String) throws -> (XCUIApplication, LaneService.Set, LaneService) {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(title: "Rain on the ferry", url: "https://www.youtube.com/watch?v=\(video)")
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    try service.holdTracklistRun(set.id)
    let app = open(set, on: service)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(waitUntil { play.hasFocus }, app.debugDescription)
    return (app, set, service)
  }

  /// More stands after Play on a Set with no place to start over from, or after Start Over.
  private func openMore(from play: XCUIElement, in app: XCUIApplication) {
    let startOver = app.buttons["detail-play-from-beginning"]
    XCTAssertTrue(play.hasFocus)
    if startOver.exists { XCTAssertTrue(moveFocus(to: startOver, pressing: .right, limit: 1)) }
    XCUIRemote.shared.press(.right)
    XCUIRemote.shared.press(.select)
  }

  /// An Apple Music Set on the TV (ADR 0021). MusicKit does not play in the simulator, which has no
  /// Apple Music subscription either, so the journey proves the path a Person without access or a
  /// subscription takes: the page shows the Tracklist and Play, the first Play asks for Apple Music
  /// access, and once the answer is no, the page says to open the album in Apple Music instead of
  /// offering Play. Playing a real mix needs a device.
  func testAnAppleMusicSetAsksOnFirstPlayThenSaysToOpenAppleMusic() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveAppleMusicSet(title: "Apple Music DJ mix")
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    // Every run asks afresh, whatever an earlier run answered on this simulator.
    XCUIApplication().resetAuthorizationStatus(for: .mediaLibrary)
    let app = open(set, on: service)
    let remote = XCUIRemote.shared
    let play = app.buttons["detail-play-toggle"]
    let thirdSong = app.descendants(matching: .any)["cue-2"].firstMatch

    XCTAssertTrue(waitUntil { play.hasFocus }, "The page must open on Play\n\(app.debugDescription)")
    XCTAssertTrue(
      thirdSong.waitForExistence(timeout: 30), "The album's songs are the Tracklist\n\(app.debugDescription)")
    XCTAssertTrue(waitUntilSettled(thirdSong))
    capture("set-page-apple-music")
    XCTAssertFalse(
      app.descendants(matching: .any)["detail-download"].exists, "An Apple Music Set never offers Download")
    remote.press(.select)

    // The answer is no, as for a Person who refuses; a simulator that answers without asking reads as
    // no subscription and lands in the same place.
    var asked = false
    let refusals = [app, XCUIApplication(bundleIdentifier: "com.apple.PineBoard")].map {
      $0.alerts.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch
    }
    if waitUntil(timeout: 15, { refusals.contains { $0.exists } }) {
      asked = true
      capture("set-page-apple-music-prompt")
      let button = refusals.first { $0.exists }!
      XCTAssertTrue(
        moveFocus(to: button, pressing: .down, limit: 3) || moveFocus(to: button, pressing: .up, limit: 3),
        "Don't Allow must take focus")
      remote.press(.select)
    }

    let note = app.descendants(matching: .any)["detail-apple-music-note"].firstMatch
    XCTAssertTrue(
      note.waitForExistence(timeout: 30), "Without access the page must say so\n\(app.debugDescription)")
    XCTAssertFalse(play.exists, "Without access the page offers no Play")
    XCTAssertTrue(thirdSong.exists, "The Tracklist stays on the page")
    XCTAssertTrue(waitUntilSettled(note))
    capture("set-page-apple-music-no-access")
    try record("set-page-apple-music", ["setId": set.id, "askedForAccess": asked, "note": note.label])
  }

  /// A track's row, which has the focus and not the button inside it.
  private func track(_ title: String, in app: XCUIApplication) -> XCUIElement {
    app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
  }

  private func open(_ set: LaneService.Set, on service: LaneService) -> XCUIApplication {
    let app = launchOrbis(address: service.address, token: service.token, arguments: ["-flags", "all-on"])
    self.app = app
    let tile = app.buttons["home-recent-\(set.id)"]
    XCTAssertTrue(tile.waitForExistence(timeout: 30), app.debugDescription)
    XCTAssertTrue(moveFocus(to: tile, pressing: .down, limit: 4))
    XCUIRemote.shared.press(.select)
    XCTAssertTrue(app.buttons["detail-play-toggle"].waitForExistence(timeout: 15), app.debugDescription)
    return app
  }
}
