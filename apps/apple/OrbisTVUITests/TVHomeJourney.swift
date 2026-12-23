import XCTest

/// The new Home, behind `tv-redesign`: it opens with Resume under the remote, the Set it leads with
/// is on no Continue Listening tile, its page and its playback are one press away, and a Tag that
/// enough Sets carry has a shelf.
final class TVHomeJourney: XCTestCase {
  private var app: XCUIApplication?

  override func tearDown() {
    app?.terminate()
    app = nil
    super.tearDown()
  }

  func testHomeOpensOnResumeAndItsShelvesFollow() throws {
    let service = try LaneService.settingsPerson()
    let sets = try (1...6).map { index in
      try service.saveReadySet(
        title: "Night \(index) at the Harbour", url: "https://www.youtube.com/watch?v=tvhomepag0\(index)",
        tags: index == 1 ? ["harbour", "rare"] : ["harbour"])
    }
    addTeardownBlock { for set in sets { _ = try? service.removeSet(set.id) } }
    let started = [sets[1], sets[2]]
    for set in started { try service.setPosition(of: set.id, to: 12) }

    let app = launch(service)
    let remote = XCUIRemote.shared
    let play = app.buttons["home-lead-play"]
    let title = app.staticTexts["home-lead-title"]
    XCTAssertTrue(
      waitUntil(timeout: 30) { play.exists && play.hasFocus }, "Home must open on Resume\n\(app.debugDescription)")
    XCTAssertEqual(play.label, "Resume")
    // A stored position is not listening, so either of the two may lead.
    let lead = try XCTUnwrap(started.first { $0.title == title.label })
    let other = try XCTUnwrap(started.first { $0.id != lead.id })
    let next = app.buttons["home-continue-\(other.id)"]
    XCTAssertTrue(next.exists)
    XCTAssertFalse(app.buttons["home-continue-\(lead.id)"].exists, "The lead must not repeat in the shelf under it")
    XCTAssertTrue(waitUntilSettled(play))
    let top = title.frame
    capture("home-lead")

    // Down through the shelves, and back up to a whole first screen.
    XCTAssertTrue(moveFocus(to: next, pressing: .down, limit: 1), "Down must reach Continue Listening")
    XCTAssertTrue(waitUntilSettled(next))
    capture("home-continue")
    let tagged = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'home-tag-harbour-'"))
    XCTAssertTrue(
      pressUntil(.down, limit: 4) { tagged.allElementsBoundByIndex.contains { $0.hasFocus } },
      "Six Sets give a Tag its shelf\n\(app.debugDescription)")
    XCTAssertTrue(waitUntilSettled(tagged.firstMatch))
    capture("home-tag-shelf")
    XCTAssertFalse(app.buttons["home-tag-rare-all"].exists, "One Set gives a Tag no shelf")
    XCTAssertTrue(moveFocus(to: next, pressing: .up, limit: 4))
    XCTAssertTrue(
      moveFocus(to: play, pressing: .up, limit: 1), "Up must return to Resume\n\(app.debugDescription)")
    XCTAssertTrue(waitUntilSettled(title))
    XCTAssertEqual(title.frame.minY, top.minY, accuracy: 2, "The first screen must come back whole")
    capture("home-lead-again")

    // Go to Set, and Menu back to the same button.
    let open = app.buttons["home-lead-open"]
    XCTAssertTrue(moveFocus(to: open, pressing: .right, limit: 1))
    remote.press(.select)
    XCTAssertTrue(app.descendants(matching: .any)["tv-set-page"].waitForExistence(timeout: 15))
    XCTAssertEqual(app.staticTexts["detail-title"].label, lead.title)
    remote.press(.menu)
    XCTAssertTrue(waitUntil { open.exists && open.hasFocus }, "Menu must return to Go to Set")

    XCTAssertTrue(moveFocus(to: play, pressing: .left, limit: 1))
    remote.press(.select)
    XCTAssertTrue(waitUntil(timeout: 20) { play.label == "Pause" }, "Resume must play the Set")
    XCTAssertTrue(play.hasFocus)
  }

  func testAPlayThatWaitsShowsAsLoadingAndAPressTakesItBack() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(
      title: "Unanswered play", url: "https://www.youtube.com/watch?v=tvhomepag12")
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    try service.setPosition(of: set.id, to: 12)
    let name = "tv-play-waits"
    let app = launchOrbis(
      address: try LaneService.quietableAddress(name), token: service.token, arguments: ["-flags", "all-on"])
    self.app = app
    let remote = XCUIRemote.shared
    let lead = app.buttons["home-lead-play"]
    XCTAssertTrue(waitUntil(timeout: 30) { lead.exists && lead.hasFocus }, app.debugDescription)
    XCTAssertEqual(lead.label, "Resume")
    XCTAssertTrue(waitUntilSettled(lead))
    let size = lead.frame.height
    try service.silence(name)

    // The app waits 15 s for an answer, so each look comes soon after the press.
    remote.press(.select)
    XCTAssertTrue(waitUntil(timeout: 5) { lead.label == "Pause" }, "The press must show at once")
    XCTAssertEqual(lead.value as? String, "Loading audio")
    XCTAssertEqual(lead.frame.height, size, accuracy: 1, "The spinner must not change the button's size")
    XCTAssertTrue(lead.hasFocus, "The remote must stay on the button")
    capture("home-play-waits")
    remote.press(.select)
    XCTAssertTrue(waitUntil(timeout: 5) { lead.label == "Resume" }, "A press must take the play back")
    remote.press(.select)
    XCTAssertTrue(waitUntil(timeout: 5) { lead.label == "Pause" })

    // The Set's page shows the same wait, and why it ended.
    XCTAssertTrue(moveFocus(to: app.buttons["home-lead-open"], pressing: .right, limit: 1))
    remote.press(.select)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 5), app.debugDescription)
    XCTAssertEqual(play.label, "Pause")
    XCTAssertEqual(play.value as? String, "Loading audio")
    capture("set-page-play-waits")
    XCTAssertTrue(app.staticTexts["detail-error"].waitForExistence(timeout: 40), app.debugDescription)
    XCTAssertNotEqual(play.label, "Pause", "Play must be offered again")
    capture("set-page-play-failed")
  }

  /// The reason comes beside the button that was pressed, which becomes Try Again under the remote.
  func testAPlayThatFailsSaysWhyAndOffersToTryAgain() throws {
    let service = try LaneService.settingsPerson()
    // Covers, because the words must be readable over a bright one.
    let sets = try service.saveDressedLibrary("tvpf")
    addTeardownBlock { for set in sets { _ = try? service.removeSet(set.id) } }
    try service.setPosition(of: sets[0].id, to: 600)
    let name = "tv-play-fails"
    let app = launchOrbis(
      address: try LaneService.quietableAddress(name), token: service.token, arguments: ["-flags", "all-on"])
    self.app = app
    let remote = XCUIRemote.shared
    let play = app.buttons["home-lead-play"]
    let open = app.buttons["home-lead-open"]
    XCTAssertTrue(waitUntil(timeout: 30) { play.exists && play.hasFocus }, app.debugDescription)
    XCTAssertEqual(play.label, "Resume")
    XCTAssertTrue(waitUntilSettled(open))
    let place = open.frame
    let title = app.staticTexts["home-lead-title"].frame
    capture("home-play-before")
    try service.silence(name)

    remote.press(.select)
    XCTAssertTrue(waitUntil(timeout: 5) { play.label == "Pause" }, "The press must show at once")
    XCTAssertEqual(open.frame, place, "Pause must not move the next button")
    let reason = app.descendants(matching: .any)["play-failure"].firstMatch
    // The app waits 15 s for an answer.
    XCTAssertTrue(reason.waitForExistence(timeout: 40), "Home must say why\n\(app.debugDescription)")
    XCTAssertEqual(play.label, "Try Again")
    XCTAssertTrue(play.hasFocus, "The remote must stay on the button")
    XCTAssertEqual(open.frame, place, "Try Again must not move the next button")
    XCTAssertEqual(app.staticTexts["home-lead-title"].frame, title, "The reason must not move the page")
    XCTAssertGreaterThan(reason.frame.minX, open.frame.maxX, "The reason stands beside the buttons")
    capture("home-play-failed")

    remote.press(.select)
    XCTAssertTrue(waitUntil(timeout: 5) { play.label == "Pause" }, "Try Again must ask again")
    XCTAssertFalse(reason.exists, "The reason goes when the next play starts")
    XCTAssertTrue(play.hasFocus)
  }

  /// The bar has the remote while the Library loads, and Home takes it when the Library arrives. The
  /// label then took the app's purple on about half the launches, so this opens the app three times.
  func testTheSelectedTabStaysWhiteWhenTheLibraryIsLate() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(title: "Pier 26", url: "https://www.youtube.com/watch?v=tvhomelate1")
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    for launch in 1...3 {
      let app = launchOrbis(
        address: "\(try LaneService.proxyAddress())-late", token: service.token, arguments: ["-flags", "all-on"])
      self.app = app
      let home = app.tabBars.buttons["Home"]
      let lead = app.buttons["home-lead-play"]
      XCTAssertTrue(waitUntil(timeout: 15) { home.exists && home.hasFocus }, app.debugDescription)
      XCTAssertTrue(waitUntil(timeout: 30) { lead.exists && lead.hasFocus }, app.debugDescription)
      // The label fades to its new colour.
      XCTAssertFalse(waitUntil(timeout: 2.5) { Self.isColoured(home) }, "Home must stay white, launch \(launch)")
      capture("home-tab-late-\(launch)")
      app.terminate()
    }
  }

  /// Whether the element shows more than greys.
  private static func isColoured(_ element: XCUIElement) -> Bool {
    guard let image = element.screenshot().image.cgImage else { return false }
    var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let isDrawn = pixels.withUnsafeMutableBytes { bytes in
      let context = CGContext(
        data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
        bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      return context != nil
    }
    let coloured = stride(from: 0, to: pixels.count, by: 4).count { start in
      let channels = pixels[start..<start + 3]
      return (channels.max() ?? 0) - (channels.min() ?? 0) > 80
    }
    return isDrawn && coloured > 100
  }

  func testATypedTagNamedLikeAnAutomaticOneHasNoShelfOfItsOwn() throws {
    let service = try LaneService.settingsPerson()
    // A tag that near half the Library carries has no shelf, so most Sets have none.
    let sets = try (10...25).map { index in
      try service.saveReadySet(
        title: "Pier \(index)", url: "https://www.youtube.com/watch?v=tvhomepag\(index + 10)",
        tags: index < 16 ? ["uk garage", "harbour"] : [])
    }
    addTeardownBlock { for set in sets { _ = try? service.removeSet(set.id) } }
    for set in sets.prefix(6) { try service.seedAutoTags(set.id, .init(accepted: ["ukgarage"])) }

    let app = launch(service)
    func shelf(_ id: String) -> XCUIElementQuery {
      app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home-tag-\(id)-"))
    }
    let automatic = shelf("auto-ukgarage")
    XCTAssertTrue(waitUntil(timeout: 30) { automatic.count > 0 }, app.debugDescription)
    XCTAssertGreaterThan(shelf("harbour").count, 0, "Another typed Tag keeps its shelf")
    XCTAssertEqual(shelf("uk garage").count, 0, "The same name must not have two shelves")
    XCTAssertTrue(
      pressUntil(.down, limit: 5) { automatic.allElementsBoundByIndex.contains { $0.hasFocus } }, app.debugDescription)
    XCTAssertTrue(waitUntilSettled(automatic.firstMatch))
    capture("home-automatic-shelf")
  }

  func testWithNothingStartedHomeLeadsWithTheNewestSet() throws {
    let service = try LaneService.settingsPerson()
    let set = try service.saveReadySet(
      title: "Fresh from the kitchen", url: "https://www.youtube.com/watch?v=tvhomepag11")
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    let app = launch(service)
    let play = app.buttons["home-lead-play"]
    XCTAssertTrue(waitUntil(timeout: 30) { play.exists && play.hasFocus }, app.debugDescription)
    XCTAssertEqual(play.label, "Play")
    XCTAssertEqual(app.staticTexts["home-lead-title"].label, set.title)
    XCTAssertFalse(app.staticTexts["Continue Listening"].exists)
    capture("home-newest")
  }

  func testWithNoServiceHomeSaysSoAndOffersToTryAgain() throws {
    let app = try launchUnanswered("tv-home-error")
    let screen = app.descendants(matching: .any)
    XCTAssertTrue(screen["home-loading"].waitForExistence(timeout: 15), app.debugDescription)
    capture("home-loading")
    let again = app.buttons["Try again"]
    // The app waits 15 s for an answer.
    XCTAssertTrue(waitUntil(timeout: 120) { again.exists && again.hasFocus }, app.debugDescription)
    XCTAssertTrue(screen["home-error"].exists)
    XCTAssertTrue(app.staticTexts["Cannot reach your library"].exists, app.debugDescription)
    capture("home-error")
    XCUIRemote.shared.press(.select)
    XCTAssertTrue(waitUntil { screen["home-loading"].exists }, "Try again must read the Library again")
  }

  func testAPersonWhoLeftHomeKeepsTheRemoteWhenTheLoadEnds() throws {
    let app = try launchUnanswered("tv-home-left")
    let screen = app.descendants(matching: .any)
    let bar = app.tabBars.buttons
    XCTAssertTrue(screen["home-loading"].waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertTrue(moveFocus(to: bar["Library"], pressing: .right, limit: 2))
    XCTAssertTrue(screen["library-error"].waitForExistence(timeout: 120), app.debugDescription)
    XCTAssertFalse(
      waitUntil(timeout: 3) { !bar["Library"].hasFocus },
      "Home must not take the remote from another tab\n\(app.debugDescription)")
    XCTAssertTrue(moveFocus(to: bar["Home"], pressing: .left, limit: 1))
    XCTAssertTrue(screen["home-error"].waitForExistence(timeout: 15), app.debugDescription)
    XCTAssertFalse(
      waitUntil(timeout: 3) { !bar["Home"].hasFocus },
      "Passing along the bar must stay on the bar\n\(app.debugDescription)")
    XCTAssertTrue(moveFocus(to: app.buttons["Try again"], pressing: .down, limit: 1))
  }

  /// Opens the app on a service that takes each request and never answers. One that refuses them
  /// ends the load at once, so its loading screen is gone before a test can look.
  private func launchUnanswered(_ name: String) throws -> XCUIApplication {
    let address = try LaneService.quietableAddress(name)
    try LaneService.settingsPerson().silence(name)
    let app = launchOrbis(address: address, token: "none", arguments: ["-flags", "all-on"])
    self.app = app
    return app
  }

  private func launch(_ service: LaneService) -> XCUIApplication {
    let app = launchOrbis(address: service.address, token: service.token, arguments: ["-flags", "all-on"])
    self.app = app
    return app
  }
}
