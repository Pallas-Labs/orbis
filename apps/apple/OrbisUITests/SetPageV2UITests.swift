import UIKit
import XCTest

/// The iPhone Set page (PAL-2060), launched with every flag on. The journey
/// proves the controls sit directly under the words on the first screen (PAL-2293), and that the
/// sections below arrive on scroll in their order, each only when the Set has something to show.
final class SetPageV2UITests: LibraryJourney {
  private func launchWithFlagsOn() throws -> XCUIApplication {
    let service = try LaneService()
    return launchOrbis(
      address: service.address, token: service.token, arguments: ["-flags", "all-on"])
  }

  private func openSet(_ id: String, in app: XCUIApplication) {
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(id)"]
    XCTAssertTrue(
      row.waitForExistence(timeout: 60), "the seeded Set must be listed\n\(app.debugDescription)")
    tapAtCentre(of: row, in: app)
    XCTAssertTrue(
      app.staticTexts["detail-title"].waitForExistence(timeout: 30),
      "pressing a row must open the Set's page\n\(app.debugDescription)")
  }

  /// Only an iPhone draws the redesigned page; an iPad keeps today's.
  private func skipUnlessPhone() throws {
    guard UIDevice.current.userInterfaceIdiom == .phone else {
      throw XCTSkip("the redesigned Set page is an iPhone page")
    }
  }

  /// The controls start just under the source line, with no empty band and no seek bar between
  /// them: Now Playing has the seek bar, and Resume shows the position.
  private func assertControlsFollowTheWords(
    play: XCUIElement, sourceLine: XCUIElement, in app: XCUIApplication,
    file: StaticString = #filePath, line: UInt = #line
  ) {
    let gap = play.frame.minY - sourceLine.frame.maxY
    XCTAssertGreaterThan(gap, 0, "Play sits below the source line", file: file, line: line)
    XCTAssertLessThan(gap, 48, "no empty band above Play: gap \(gap)", file: file, line: line)
    XCTAssertFalse(app.sliders["detail-seek"].exists, "no seek bar", file: file, line: line)
  }

  /// The colour of one point of the screen: red, green and blue from 0 to 255.
  @MainActor private func colour(at point: CGPoint, in app: XCUIApplication) throws -> [Int] {
    let screen = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
    let scale = CGFloat(screen.width) / app.windows.firstMatch.frame.width
    let spot = try XCTUnwrap(
      screen.cropping(
        to: CGRect(x: point.x * scale, y: point.y * scale, width: 1, height: 1)))
    var pixel = [UInt8](repeating: 0, count: 4)
    let context = try XCTUnwrap(
      CGContext(
        data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.draw(spot, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    return pixel.prefix(3).map(Int.init)
  }

  /// The cover has faded out where the words start, so the creator's name reads over any cover
  /// (PAL-4399). Beside the words, where no letter is, the page has its own colour.
  @MainActor func testNoCoverShinesThroughTheWords() throws {
    try skipUnlessPhone()
    let service = try LaneService()
    let set = try service.saveReadySet(
      title: "", url: "https://www.youtube.com/watch?v=laneSetPg01")
    addTeardownBlock { try? service.removeSet(set.id) }
    XCTAssertEqual(try service.named(set.id)?.creator, "Kai Moreno")
    try service.rename(set.id, to: "Sunrise Session")
    let app = try launchWithFlagsOn()
    openSet(set.id, in: app)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 15))
    let title = app.staticTexts["detail-title"].frame
    capture("set-page-v2-11-words-clear-of-the-cover")

    let page = try colour(at: CGPoint(x: 6, y: play.frame.minY - 6), in: app)
    let beside = try colour(at: CGPoint(x: 6, y: title.minY + 2), in: app)
    for (a, b) in zip(page, beside) {
      XCTAssertEqual(a, b, accuracy: 5, "the page is \(page), and \(beside) beside the title")
    }
  }

  func testFirstScreenHoldsTheControlsAndTheRestFollowsOnScroll() throws {
    try skipUnlessPhone()
    let service = try LaneService()
    // The fixture names both videos' creator Kai Moreno, so the page has more from them, and gives
    // this one landscape artwork. Each is saved untitled, because a title given at save keeps the
    // service from reading the creator.
    let set = try service.saveReadySet(
      title: "", url: "https://www.youtube.com/watch?v=laneSetPg01", tags: ["house", "sunrise"])
    let other = try service.saveSet(title: "", url: "https://www.youtube.com/watch?v=laneSetPg02")
    addTeardownBlock {
      try? service.removeSet(set.id)
      try? service.removeSet(other.id)
    }
    XCTAssertEqual(try service.named(set.id)?.creator, "Kai Moreno")
    XCTAssertEqual(try service.named(other.id)?.creator, "Kai Moreno")
    // A title that repeats the creator, as many uploads do.
    try service.rename(set.id, to: "Kai Moreno - Sunrise Session")
    try service.seedTracklist(set.id)
    // A position part-way in, so Play from Beginning is offered beside Resume.
    try service.setPosition(of: set.id, to: 600)

    let app = try launchWithFlagsOn()
    openSet(set.id, in: app)
    let window = app.windows.firstMatch.frame

    // The title drops the "<creator> - " the creator line already says.
    let title = app.staticTexts["detail-title"]
    XCTAssertTrue(title.label.hasPrefix("Sunrise Session"), "title read \(title.label)")
    XCTAssertTrue(app.buttons["detail-creator"].exists, "the creator must sit under the title")
    let sourceLine = app.staticTexts["detail-source-line"]
    XCTAssertTrue(sourceLine.exists, "the source line must show")

    // Tags is an icon in the bar, before More. On iPhone 17 Pro the bar runs across the top, so
    // Tags sits left of More. On iPhone Duo the bar runs down the trailing edge, reports no
    // navigation bar, and puts Tags above More, so the journey finds both by identifier.
    let tagsButton = app.buttons["detail-tags-button"]
    let more = app.buttons["detail-actions"]
    XCTAssertTrue(tagsButton.waitForExistence(timeout: 10), "\(app.debugDescription)")
    XCTAssertTrue(more.exists)
    let tagsFrame = tagsButton.frame
    let moreFrame = more.frame
    let frames = "Tags \(tagsFrame), More \(moreFrame)"
    if tagsFrame.minY < moreFrame.maxY && moreFrame.minY < tagsFrame.maxY {
      XCTAssertLessThan(tagsFrame.maxX, moreFrame.minX + 1, "Tags must sit before More: \(frames)")
    } else {
      XCTAssertTrue(
        tagsFrame.minX < moreFrame.maxX && moreFrame.minX < tagsFrame.maxX,
        "Tags and More must share a row or a column: \(frames)")
      XCTAssertLessThan(tagsFrame.maxY, moreFrame.minY + 1, "Tags must sit above More: \(frames)")
    }

    // Every control shows on the first screen, without scrolling.
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 15), "Resume must show")
    capture("set-page-v2-01-first-screen-landscape-artwork")
    assertControlsFollowTheWords(play: play, sourceLine: sourceLine, in: app)
    let controls = [
      play,
      app.buttons["detail-play-from-beginning"],
      app.buttons["detail-queue-actions"],
      // The route picker is a system view, so it is not reported as a button.
      app.descendants(matching: .any)["airplay"],
    ]
    for control in controls {
      XCTAssertTrue(
        control.waitForExistence(timeout: 10), "\(control) must show\n\(app.debugDescription)")
      XCTAssertTrue(control.isHittable, "\(control.identifier) must be hittable without scrolling")
      XCTAssertLessThanOrEqual(control.frame.maxY, window.maxY, "\(control.identifier) on screen")
    }
    // The tab bar covers none of them.
    let tabBar = app.tabBars.firstMatch
    if tabBar.exists {
      for control in controls {
        XCTAssertLessThanOrEqual(control.frame.maxY, tabBar.frame.minY, "\(control.identifier)")
      }
    }

    // Below, in order: the Tracklist, more from the creator, the Tags, the facts.
    let tracklist = app.descendants(matching: .any)["tracklist"]
    let moreFrom = app.descendants(matching: .any)["more-from-creator"]
    let tags = app.descendants(matching: .any)["detail-tags-section"]
    let facts = app.descendants(matching: .any)["detail-facts"]
    for _ in 0..<12 where !facts.isHittable { app.swipeUp() }
    XCTAssertTrue(facts.isHittable, "the facts must end the page\n\(app.debugDescription)")
    XCTAssertTrue(tracklist.exists, "the Tracklist must show")
    XCTAssertTrue(moreFrom.exists, "More from Kai Moreno must show")
    XCTAssertTrue(app.staticTexts["More from Kai Moreno"].exists)
    XCTAssertTrue(app.buttons["more-from-creator-see-all"].exists, "the rail must offer See All")
    XCTAssertTrue(app.buttons["more-from-creator-card-\(other.id)"].exists)
    XCTAssertFalse(app.buttons["more-from-creator-card-\(set.id)"].exists, "not the Set itself")
    XCTAssertTrue(tags.exists, "a Set with Tags shows them")
    XCTAssertTrue(app.buttons["detail-tag-house"].exists)
    XCTAssertLessThan(tracklist.frame.minY, moreFrom.frame.minY)
    XCTAssertLessThan(moreFrom.frame.minY, tags.frame.minY)
    XCTAssertLessThan(tags.frame.minY, facts.frame.minY)
    capture("set-page-v2-02-scrolled")

    // See All shows the creator's Sets in the Library.
    app.buttons["more-from-creator-see-all"].tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["creator-filter"].waitForExistence(timeout: 15),
      "See All must filter the Library by the creator\n\(app.debugDescription)")
    capture("set-page-v2-03-see-all")
  }

  /// PAL-4391: a Set opened from the rail lies over the one it was opened from. Back shows each page
  /// where it was left, and the last Back the Library.
  func testBackFromMoreFromThisCreatorReturnsToTheSet() throws {
    try skipUnlessPhone()
    let service = try LaneService()
    let sets = try ["laneSetPg06", "laneSetPg07", "laneSetPg08"].map {
      try service.saveReadySet(title: "", url: "https://www.youtube.com/watch?v=\($0)")
    }
    addTeardownBlock { for set in sets { _ = try? service.removeSet(set.id) } }
    for set in sets {
      XCTAssertEqual(try service.named(set.id)?.creator, "Rosa Quill")
      try service.seedTracklist(set.id)
    }

    let app = try launchWithFlagsOn()
    openSet(sets[0].id, in: app)
    XCTAssertTrue(app.buttons["detail-play-toggle"].waitForExistence(timeout: 15))
    let top = app.staticTexts["detail-title"].frame.minY
    let second = scrollToCard(sets[1].id, in: app)
    capture("set-to-set-01-first-at-its-rail")
    openCard(sets[1].id, titled: "Second Crossing", at: top, in: app)
    capture("set-to-set-02-second-at-its-top")
    let third = scrollToCard(sets[2].id, in: app)
    openCard(sets[2].id, titled: "Third Crossing", at: top, in: app)
    capture("set-to-set-03-third-at-its-top")

    goBack(toCard: sets[2].id, at: third, in: app)
    capture("set-to-set-04-back-on-second")
    goBack(toCard: sets[1].id, at: second, in: app)
    capture("set-to-set-05-back-on-first")
    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["set-row-\(sets[0].id)"].waitForExistence(timeout: 10),
      "the last Back must show the Library\n\(app.debugDescription)")
    capture("set-to-set-06-back-in-the-library")
  }

  /// Scrolls the page until the rail's card is on screen, and answers where it stands.
  private func scrollToCard(_ id: String, in app: XCUIApplication) -> CGRect {
    let card = app.buttons["more-from-creator-card-\(id)"]
    let window = app.windows.firstMatch.frame
    for _ in 0..<8 where !card.exists || card.frame.maxY > window.height * 0.8 {
      app.swipeUp(velocity: .slow)
    }
    XCTAssertTrue(card.isHittable, "the rail must show the card\n\(app.debugDescription)")
    return card.frame
  }

  /// Opens the card's Set, whose title must stand at `top`, where a page just opened has it.
  private func openCard(
    _ id: String, titled title: String, at top: CGFloat, in app: XCUIApplication
  ) {
    app.buttons["more-from-creator-card-\(id)"].tap()
    let heading = app.staticTexts.matching(
      NSPredicate(format: "identifier == 'detail-title' AND label BEGINSWITH %@", title)
    ).firstMatch
    XCTAssertTrue(heading.waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(
      waitUntil(heading, NSPredicate(format: "hittable == true"), timeout: 5), app.debugDescription)
    XCTAssertEqual(heading.frame.minY, top, accuracy: 2, "the page must open at its top")
  }

  private func goBack(toCard id: String, at place: CGRect, in app: XCUIApplication) {
    app.navigationBars.buttons.firstMatch.tap()
    let card = app.buttons["more-from-creator-card-\(id)"]
    XCTAssertTrue(
      waitUntil(card, NSPredicate(format: "hittable == true"), timeout: 10),
      "Back must show the page the Set was opened from\n\(app.debugDescription)")
    XCTAssertEqual(card.frame.minY, place.minY, accuracy: 2, "where it was left")
  }

  func testASetWithNothingMoreSaysNothingAndOffersFindTracklist() throws {
    try skipUnlessPhone()
    let service = try LaneService()
    let set = try service.saveReadySet(
      title: "", url: "https://www.youtube.com/watch?v=laneSetPg03")
    addTeardownBlock { try? service.removeSet(set.id) }
    XCTAssertEqual(try service.named(set.id)?.creator, "Lone Creator")
    try service.seedNoTracklist(set.id)
    XCTAssertEqual(try service.set(id: set.id)?.tracklistState, "none")

    let app = try launchWithFlagsOn()
    openSet(set.id, in: app)
    // The fixture gives this Set portrait artwork. The controls still follow the words.
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 15), "Play must show")
    capture("set-page-v2-06-first-screen-portrait-artwork")
    assertControlsFollowTheWords(
      play: play, sourceLine: app.staticTexts["detail-source-line"], in: app)
    XCTAssertTrue(play.isHittable, "Play must show without scrolling")
    for _ in 0..<6 { app.swipeUp() }

    // No Tracklist, no other Sets by the creator, and no Tags: the page says nothing of them.
    XCTAssertTrue(app.descendants(matching: .any)["detail-facts"].waitForExistence(timeout: 10))
    XCTAssertFalse(app.staticTexts["No tracklist found"].exists)
    XCTAssertFalse(app.buttons["tracklist-refresh"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["more-from-creator"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["detail-tags-section"].exists)
    capture("set-page-v2-04-nothing-more")

    // More asks for the Tracklist instead.
    app.buttons["detail-actions"].tap()
    let find = app.buttons["detail-find-tracklist"]
    XCTAssertTrue(find.waitForExistence(timeout: 5), "More must offer Find Tracklist")
    capture("set-page-v2-05-find-tracklist")
    find.tap()
    XCTAssertFalse(
      app.staticTexts["detail-error"].waitForExistence(timeout: 5),
      "asking for the Tracklist must not fail\n\(app.debugDescription)")
  }

  /// PAL-3282: Find Tracklist on a Set with none must follow the run until it ends. The page
  /// once read the pending answer a single time and stopped, so a Tracklist Versos found a few
  /// seconds later never showed.
  func testFindTracklistShowsTheTracklistWhenTheRunEnds() throws {
    try skipUnlessPhone()
    let service = try LaneService()
    let set = try service.saveReadySet(
      title: "", url: "https://www.youtube.com/watch?v=laneSetPg04")
    addTeardownBlock { try? service.removeSet(set.id) }
    try service.seedNoTracklist(set.id)

    let app = try launchWithFlagsOn()
    openSet(set.id, in: app)
    app.buttons["detail-actions"].tap()
    let find = app.buttons["detail-find-tracklist"]
    XCTAssertTrue(find.waitForExistence(timeout: 5), "More must offer Find Tracklist")

    // The run holds its lease, as one does while Versos scans, so Find Tracklist answers pending.
    try service.holdTracklistRun(set.id)
    find.tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["tracklist-pending"].waitForExistence(timeout: 10),
      "the page must say it is finding the Tracklist\n\(app.debugDescription)")
    capture("set-page-v2-07-finding-tracklist")

    // The run ends with Cues. The open page shows them without being opened again. The app reads
    // a pending Tracklist again at most 30 s apart.
    try service.seedTracklist(set.id)
    let firstCue = app.descendants(matching: .any)["cue-0"]
    XCTAssertTrue(
      firstCue.waitForExistence(timeout: 45),
      "the page must show the Tracklist the run found\n\(app.debugDescription)")
    capture("set-page-v2-08-found-tracklist")
  }

  /// PAL-3292: a Tracklist found after this device saw none must show once the Library lists it.
  /// The model's none outranked the Library's ready, so the page never read the Tracklist again
  /// until a relaunch.
  func testLibraryRefreshShowsATracklistFoundAfterNone() throws {
    try skipUnlessPhone()
    let service = try LaneService()
    let set = try service.saveReadySet(
      title: "", url: "https://www.youtube.com/watch?v=laneSetPg05")
    addTeardownBlock { try? service.removeSet(set.id) }
    try service.seedNoTracklist(set.id)

    let app = try launchWithFlagsOn()
    openSet(set.id, in: app)
    app.buttons["detail-actions"].tap()
    let find = app.buttons["detail-find-tracklist"]
    XCTAssertTrue(find.waitForExistence(timeout: 5), "More must offer Find Tracklist")
    try service.holdTracklistRun(set.id)
    find.tap()
    let pending = app.descendants(matching: .any)["tracklist-pending"]
    XCTAssertTrue(
      pending.waitForExistence(timeout: 10),
      "the page must say it is finding the Tracklist\n\(app.debugDescription)")

    // The run finds nothing, so the app holds none. It reads a pending Tracklist again at most
    // 30 s apart.
    try service.seedNoTracklist(set.id)
    XCTAssertTrue(
      waitUntil(pending, NSPredicate(format: "exists == false"), timeout: 45),
      "the page must stop finding once the run ends with none\n\(app.debugDescription)")
    capture("set-page-v2-09-no-tracklist")

    // Another device finds the Tracklist. Returning to the app refreshes the Library, which now
    // lists the Set as ready, and the open page shows the Cues.
    try service.seedTracklist(set.id)
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "the app must leave the screen")
    app.activate()
    let firstCue = app.descendants(matching: .any)["cue-0"]
    XCTAssertTrue(
      firstCue.waitForExistence(timeout: 30),
      "the page must show the Tracklist the Library lists\n\(app.debugDescription)")
    capture("set-page-v2-10-tracklist-found-elsewhere")
  }
}
