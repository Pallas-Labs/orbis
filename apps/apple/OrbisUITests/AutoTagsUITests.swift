import UIKit
import XCTest

/// Automatic Tags and clean titles (PAL-4325), launched with every flag on: a Set wears its clean
/// name everywhere, its tags leave the Tracklist on the first screen, and the Host answers a
/// suggestion with one tap and takes the answer back with another.
final class AutoTagsUITests: LibraryJourney {
  private func launchWithFlagsOn(_ service: LaneService) -> XCUIApplication {
    launchOrbis(address: service.address, token: service.token, arguments: ["-flags", "all-on"])
  }

  /// A number no other run on the lane's service gives a Set, so its clean title is its own.
  private func episode() -> String { String(Int.random(in: 1000...999_999)) }

  private func openSet(_ id: String, in app: XCUIApplication) {
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60), "\(app.debugDescription)")
    tapAtCentre(of: row, in: app)
    XCTAssertTrue(app.staticTexts["detail-title"].waitForExistence(timeout: 30))
  }

  /// Waits until the service holds what the screen already shows.
  private func waitForService(_ matches: @escaping () throws -> Bool) -> Bool {
    let held = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in (try? matches()) ?? false }, object: nil)
    return XCTWaiter.wait(for: [held], timeout: 15) == .completed
  }

  private func waitForTags(
    of id: String, on service: LaneService, _ matches: @escaping (LaneService.SetTags) -> Bool
  ) -> Bool {
    waitForService { matches(try service.autoTags(of: id)) }
  }

  func testATaggedSetSaysWhatItIsAndAsksWhatElse() throws {
    guard UIDevice.current.userInterfaceIdiom == .phone else {
      throw XCTSkip("the Set page with tags is an iPhone page")
    }
    let service = try LaneService()
    let own = try saveOwnSet("Tagged")
    addTeardownBlock { _ = try? service.removeSet(own.set.id) }
    let id = own.set.id
    let episode = episode()
    let name = "Harbour Sessions \(episode)"
    try service.seedAutoTags(
      id,
      .init(
        accepted: ["nightdrive", "ukgarage", "breakbeat"], suggested: ["bassline", "warehouse"],
        episode: episode, title: "MIRA VALE B2B ODD TIDE | Harbour Sessions #\(episode) [4K]"))
    try service.seedTracklist(id)

    let app = launchWithFlagsOn(service)
    openSet(id, in: app)

    // The clean name, and the source's own title at the foot.
    XCTAssertTrue(app.staticTexts["detail-title"].label.hasPrefix(name))
    XCTAssertTrue(app.staticTexts["Mira Vale b2b Odd Tide"].exists, "\(app.debugDescription)")

    let bassline = app.buttons["detail-suggested-bassline"]
    let warehouse = app.buttons["detail-suggested-warehouse"]
    XCTAssertTrue(bassline.waitForExistence(timeout: 15), "\(app.debugDescription)")
    XCTAssertEqual(app.buttons["detail-auto-tag-nightdrive"].label, "Vibe, Night drive")
    capture("auto-tags-01-set-page")
    let refuse = app.buttons["detail-refuse-suggested"]
    for control in [bassline, warehouse, refuse, app.buttons["detail-auto-tag-ukgarage"]] {
      XCTAssertGreaterThanOrEqual(control.frame.height, 44, control.identifier)
      XCTAssertGreaterThanOrEqual(control.frame.width, 44, control.identifier)
    }
    let tracklist = app.descendants(matching: .any)["tracklist"]
    XCTAssertTrue(tracklist.waitForExistence(timeout: 10))
    XCTAssertLessThan(
      tracklist.frame.minY, app.windows.firstMatch.frame.height * 0.85,
      "the Tracklist must start on the first screen")

    // One tap adds, in place; another takes it back.
    let places = [bassline.frame, warehouse.frame, refuse.frame, tracklist.frame]
    bassline.tap()
    XCTAssertTrue(waitUntil(bassline, NSPredicate(format: "value == 'Added'"), timeout: 5))
    XCTAssertTrue(
      waitForTags(of: id, on: service) { $0.autoTags.contains { $0.id == "bassline" } })
    XCTAssertEqual(
      [bassline.frame, warehouse.frame, refuse.frame, tracklist.frame], places, "nothing moves")
    capture("auto-tags-02-added")
    bassline.tap()
    XCTAssertTrue(
      waitForTags(of: id, on: service) { $0.suggestedAutoTags.contains { $0.id == "bassline" } })

    // Neither refuses both; Undo asks again.
    refuse.tap()
    XCTAssertTrue(waitForTags(of: id, on: service) { $0.rejectedAutoTags.count == 2 })
    XCTAssertEqual(warehouse.value as? String, "Refused")
    capture("auto-tags-03-neither")
    refuse.tap()
    XCTAssertTrue(waitForTags(of: id, on: service) { $0.rejectedAutoTags.isEmpty })

    // The rest are one tap away, and a tag opens the Library filtered by it.
    app.buttons["detail-all-tags"].tap()
    XCTAssertTrue(app.buttons["all-tags-done"].waitForExistence(timeout: 10))
    capture("auto-tags-04-all-tags")
    let breakbeat = app.buttons["all-tags-breakbeat"]
    for _ in 0..<4 where !breakbeat.isHittable { app.swipeUp() }
    breakbeat.tap()
    let row = app.descendants(matching: .any)["set-row-\(id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 15), "\(app.debugDescription)")
    XCTAssertTrue(row.label.contains(name) || app.staticTexts[name].exists)
    capture("auto-tags-05-library")
  }

  /// The element's frame once the page has stopped opening.
  private func settledFrame(of element: XCUIElement) -> CGRect {
    var frame = element.frame
    for _ in 0..<20 {
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
      let next = element.frame
      if next == frame { return frame }
      frame = next
    }
    return frame
  }

  /// The page asks from its first frame on, and nothing that comes later moves the Tracklist: the
  /// service's late answer, the Person's own, and one given on another device.
  func testNothingThatComesLaterMovesTheTracklist() throws {
    guard UIDevice.current.userInterfaceIdiom == .phone else {
      throw XCTSkip("the Set page with tags is an iPhone page")
    }
    let service = try LaneService()
    let word = { String((0..<4).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement() ?? "a" }) }
    // Tags no other Set has: a tag that enough Sets carry is applied by the service itself.
    let words = [word(), word()]
    let ids = try zip([["nightdrive"], []], words).map { accepted, word in
      let set = try saveOwnSet("Late").set
      addTeardownBlock { _ = try? service.removeSet(set.id) }
      let episode = episode()
      try service.seedAutoTags(
        set.id,
        .init(
          names: [
            ("vibe", "Dusk"), ("vibe", "Depot"), ("sound", "Bass"), ("sound", "Break"),
            ("sound", "Tech"),
          ].map { facet, name in
            .init(id: name.lowercased() + word, facet: facet, name: name + word)
          },
          accepted: accepted,
          suggested: ["dusk", "depot", "bass", "break", "tech"].map { $0 + word },
          episode: episode, title: "Harbour Sessions #\(episode)"))
      try service.seedTracklist(set.id)
      try service.seedAnalysis(set.id)
      return set.id
    }
    let name = words.joined()
    let app = launchOrbis(
      address: try LaneService.quietableAddress(name), token: service.token,
      arguments: ["-flags", "automatic-tags"])
    let tracklist = app.descendants(matching: .any)["tracklist"]

    for (index, id) in ids.enumerated() {
      let word = words[index]
      let bass = app.buttons["detail-suggested-bass\(word)"]
      try service.holdPage(of: id, name)
      openSet(id, in: app)
      XCTAssertTrue(tracklist.waitForExistence(timeout: 15), "\(app.debugDescription)")
      let place = settledFrame(of: tracklist).minY
      capture("auto-tags-1\(8 + index * 2)-before-the-answer")
      let source = app.descendants(matching: .any)["detail-source-line"]
      XCTAssertFalse(source.label.contains("BPM"), "the page's own answer is still out")
      try service.answer(name)
      XCTAssertTrue(
        waitUntil(source, NSPredicate(format: "label CONTAINS 'BPM'"), timeout: 15),
        "\(app.debugDescription)")
      XCTAssertEqual(settledFrame(of: tracklist).minY, place, "a late answer moves nothing")
      capture("auto-tags-1\(9 + index * 2)-after-the-answer")

      XCTAssertTrue(bass.exists, "\(app.debugDescription)")
      XCTAssertTrue(app.buttons["detail-suggested-dusk\(word)"].exists)
      XCTAssertTrue(app.buttons["detail-suggested-depot\(word)"].exists)
      bass.tap()
      XCTAssertTrue(
        waitForTags(of: id, on: service) { $0.autoTags.contains { $0.id == "bass\(word)" } })
      XCTAssertEqual(settledFrame(of: tracklist).minY, place, "an added tag moves nothing")
      app.buttons["detail-refuse-suggested"].tap()
      XCTAssertTrue(waitForTags(of: id, on: service) { $0.rejectedAutoTags.count == 2 })
      XCTAssertEqual(settledFrame(of: tracklist).minY, place, "a refusal moves nothing")

      if index == 0 {
        app.buttons["detail-all-tags"].tap()
        let fromSheet = app.buttons["all-suggested-break\(word)"]
        XCTAssertTrue(fromSheet.waitForExistence(timeout: 10), "\(app.debugDescription)")
        fromSheet.tap()
        XCTAssertTrue(
          waitForTags(of: id, on: service) { $0.autoTags.contains { $0.id == "break\(word)" } })
        app.buttons["all-tags-done"].tap()
        XCTAssertTrue(
          app.buttons["detail-auto-tag-break\(word)"].waitForExistence(timeout: 10),
          "\(app.debugDescription)")
        XCTAssertEqual(settledFrame(of: tracklist).minY, place, "a tag from the sheet moves nothing")
        capture("auto-tags-22-added-in-the-sheet")
      }
      app.navigationBars.buttons.firstMatch.tap()
      XCTAssertTrue(tracklist.waitForNonExistence(timeout: 10))
    }

    // One suggestion is left to ask about. It is answered elsewhere before the page opens again,
    // and this device hears of it only from the page.
    let id = ids[0]
    let last = app.buttons["detail-suggested-tech\(words[0])"]
    try service.decideTag("tech\(words[0])", "rejected", on: id)
    try service.holdPage(of: id, name)
    openSet(id, in: app)
    XCTAssertTrue(last.waitForExistence(timeout: 15), "\(app.debugDescription)")
    let place = settledFrame(of: tracklist).minY
    try service.answer(name)
    XCTAssertTrue(
      waitUntil(last, NSPredicate(format: "value == 'Refused'"), timeout: 15),
      "\(app.debugDescription)")
    XCTAssertEqual(settledFrame(of: tracklist).minY, place, "an answer from elsewhere moves nothing")
    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertTrue(tracklist.waitForNonExistence(timeout: 10))
    openSet(id, in: app)
    XCTAssertTrue(tracklist.waitForExistence(timeout: 15), "\(app.debugDescription)")
    XCTAssertFalse(last.exists, "it is not asked again")
  }

  /// The tags stay under the controls while the audio loads, and when it fails, which the mini player
  /// says.
  func testTheTagsStayUnderTheLoadingSignAndTheFailure() throws {
    guard UIDevice.current.userInterfaceIdiom == .phone else {
      throw XCTSkip("the Set page with tags is an iPhone page")
    }
    let service = try LaneService()
    let ids = try ["Held", "Gone"].map { name in
      let set = try saveOwnSet(name).set
      addTeardownBlock { _ = try? service.removeSet(set.id) }
      try service.restoreReadyAudio(set.id)
      let episode = episode()
      try service.seedAutoTags(
        set.id,
        .init(
          accepted: ["nightdrive", "ukgarage", "breakbeat"], suggested: ["bassline", "warehouse"],
          episode: episode, title: "Harbour Sessions #\(episode)"))
      try service.seedTracklist(set.id)
      try service.seedAnalysis(set.id)
      return set.id
    }
    try service.fault(ids[0], with: .heldBody)
    try service.markAudioUnavailable(ids[1])
    let app = launchOrbis(
      address: try LaneService.proxyAddress(), token: service.token,
      arguments: ["-flags", "automatic-tags"])
    let play = app.buttons["detail-play-toggle"]
    let tag = app.buttons["detail-auto-tag-nightdrive"]

    openSet(ids[0], in: app)
    XCTAssertTrue(tag.waitForExistence(timeout: 15), "\(app.debugDescription)")
    play.tap()
    XCTAssertTrue(waitUntil(play, NSPredicate(format: "value == 'Loading audio'"), timeout: 5))
    XCTAssertEqual(play.label, "Pause")
    capture("auto-tags-12-loading")
    XCTAssertGreaterThanOrEqual(tag.frame.minY, play.frame.maxY)
    app.navigationBars.buttons.firstMatch.tap()

    openSet(ids[1], in: app)
    XCTAssertTrue(tag.waitForExistence(timeout: 15), "\(app.debugDescription)")
    play.tap()
    let failure = app.buttons.matching(
      NSPredicate(
        format: "identifier == %@ AND value == %@", "mini-player", "This audio would not play.")
    ).firstMatch
    XCTAssertTrue(failure.waitForExistence(timeout: 30), "\(app.debugDescription)")
    capture("auto-tags-13-failure")
    XCTAssertGreaterThanOrEqual(tag.frame.minY, play.frame.maxY)
  }

  /// Ten playable Sets: Night drive on three, Dark on two of those, UK garage on three with one
  /// Night drive among them, Breakbeat on two more. No tag is on enough of them to count as common.
  private func seedLibrary(_ service: LaneService) throws -> [String] {
    let tags: [[String]] = [
      ["nightdrive", "ukgarage"], ["nightdrive", "dark"], ["nightdrive", "dark", "breakbeat"],
      ["ukgarage"], ["ukgarage", "euphoric"], ["breakbeat", "euphoric"], ["techno"], ["techno"],
      [], [],
    ]
    let ids = try tags.map { accepted in
      let word = String((0..<8).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement() ?? "a" })
      let set = try service.saveReadySet(
        title: word, url: "https://www.youtube.com/watch?v=\(word)tag")
      let episode = episode()
      try service.seedAutoTags(
        set.id, .init(accepted: accepted, episode: episode, title: "Harbour Sessions #\(episode)"))
      return set.id
    }
    addTeardownBlock { for id in ids { _ = try? service.removeSet(id) } }
    return ids
  }

  private func count(in app: XCUIApplication) -> Int? {
    Int(app.staticTexts["filter-count"].label.split(separator: " ").first ?? "")
  }

  func testTheFilterChangesTheListInViewAndPlaysExactlyIt() throws {
    guard UIDevice.current.userInterfaceIdiom == .phone else {
      throw XCTSkip("the filter sheet is an iPhone sheet")
    }
    let service = try LaneService()
    let ids = try seedLibrary(service)
    let app = launchWithFlagsOn(service)
    openLibrary(in: app)

    let vibe = app.buttons["library-vibe-nightdrive"]
    XCTAssertTrue(vibe.waitForExistence(timeout: 60), "\(app.debugDescription)")
    capture("auto-tags-06-library-vibes")
    app.buttons["library-filter"].tap()
    let garage = app.buttons["filter-tag-ukgarage"]
    XCTAssertTrue(garage.waitForExistence(timeout: 10), "\(app.debugDescription)")
    let everything = try XCTUnwrap(count(in: app))
    let window = app.windows.firstMatch.frame
    XCTAssertGreaterThan(garage.frame.minY, window.midY * 0.8, "the list stays in view")
    capture("auto-tags-07-sheet")

    // One facet narrows, the other narrows it further, and a second tag of it widens again.
    let night = app.buttons["filter-tag-nightdrive"]
    let breakbeat = app.buttons["filter-tag-breakbeat"]
    let places = [night.frame, garage.frame, breakbeat.frame]
    night.tap()
    let title = app.staticTexts["filter-count"]
    XCTAssertTrue(waitUntil(title, NSPredicate(format: "label != '\(everything) Sets'"), timeout: 5))
    let nights = try XCTUnwrap(count(in: app))
    garage.tap()
    XCTAssertTrue(waitUntil(title, NSPredicate(format: "label != '\(nights) Sets'"), timeout: 5))
    let both = try XCTUnwrap(count(in: app))
    breakbeat.tap()
    XCTAssertTrue(waitUntil(garage, NSPredicate(format: "selected == true"), timeout: 5))
    let wider = try XCTUnwrap(count(in: app))
    XCTAssertLessThan(both, nights)
    XCTAssertGreaterThan(wider, both)
    XCTAssertEqual([night.frame, garage.frame, breakbeat.frame], places, "no tag moves")
    capture("auto-tags-08-sheet-chosen")
    app.buttons["filter-done"].tap()

    let choice = app.buttons["library-filter-choice"]
    XCTAssertTrue(choice.waitForExistence(timeout: 10), "\(app.debugDescription)")
    XCTAssertTrue(choice.label.contains("Night drive · "), choice.label)
    let play = app.buttons["library-play-shown"]
    XCTAssertEqual(play.label, "Play \(wider) Sets")
    capture("auto-tags-09-filtered")
    play.tap()
    XCTAssertTrue(waitForService { try service.queue().ids.count == wider })
    let queued = try service.queue().ids
    // The Library lists the newest first, and the queue takes that order.
    let mine = queued.filter(ids.contains)
    XCTAssertEqual(mine, [ids[2], ids[0]], "the queue is the list")
    app.buttons["library-clear-filters"].tap()
    XCTAssertTrue(vibe.waitForExistence(timeout: 10))
  }

  /// A Person's own Tag stands in the same row as the vibes, one tap away, and leads the way to
  /// every other tag in the sheet.
  func testTheirOwnTagIsOneTapInTheLibrary() throws {
    guard UIDevice.current.userInterfaceIdiom == .phone else {
      throw XCTSkip("the filter sheet is an iPhone sheet")
    }
    let service = try LaneService()
    _ = try seedLibrary(service)
    let own = try saveOwnSet("Own")
    addTeardownBlock { _ = try? service.removeSet(own.set.id) }
    let app = launchOrbis(
      address: service.address, token: service.token, arguments: ["-flags", "automatic-tags"])
    openLibrary(in: app)
    let vibe = app.buttons["library-vibe-nightdrive"]
    XCTAssertTrue(vibe.waitForExistence(timeout: 60), "\(app.debugDescription)")
    let tag = app.buttons["library-tag-\(own.tag)"]
    XCTAssertTrue(tag.waitForExistence(timeout: 10), "\(app.debugDescription)")
    XCTAssertLessThan(vibe.frame.maxX, tag.frame.minX, "the vibes come first")
    reveal(tag, in: app)
    capture("auto-tags-16-own-tag-in-the-row")
    tag.tap()
    let choice = app.buttons["library-filter-choice"]
    XCTAssertTrue(choice.waitForExistence(timeout: 10), "\(app.debugDescription)")
    XCTAssertTrue(choice.label.contains(own.tag), choice.label)
    XCTAssertTrue(app.descendants(matching: .any)["set-row-\(own.set.id)"].exists)
    app.buttons["library-clear-filters"].tap()

    app.buttons["library-filter"].tap()
    let yours = app.buttons["filter-page-Yours"]
    XCTAssertTrue(yours.waitForExistence(timeout: 10), "\(app.debugDescription)")
    XCTAssertLessThan(yours.frame.maxX, app.buttons["filter-page-All Vibes"].frame.minX)
    capture("auto-tags-17-yours-first")
    yours.tap()
    let row = app.buttons["filter-row-own-\(own.tag)"]
    XCTAssertTrue(row.waitForExistence(timeout: 10), "\(app.debugDescription)")
    row.tap()
    XCTAssertTrue(waitUntil(row, NSPredicate(format: "selected == true"), timeout: 5))
    XCTAssertEqual(count(in: app), 1)
    app.buttons["filter-done"].tap()
    XCTAssertTrue(choice.waitForExistence(timeout: 10), "\(app.debugDescription)")
    XCTAssertTrue(choice.label.contains(own.tag), choice.label)
  }

  /// The whole element is in view. A tap also reaches one that is half under the toolbar.
  private func assertInView(
    _ element: XCUIElement, in app: XCUIApplication, line: UInt = #line
  ) {
    XCTAssertTrue(
      waitUntil(element, NSPredicate(format: "hittable == true"), timeout: 5),
      "\(app.debugDescription)", line: line)
    XCTAssertGreaterThanOrEqual(
      element.frame.minY, app.navigationBars.firstMatch.frame.maxY, element.identifier, line: line)
  }

  /// Wherever a person was in the list, a new filter shows its own line and Play, and only a new
  /// filter moves the list. At the largest text, so the filtered list is still longer than the
  /// screen.
  func testANewFilterTakesTheListToItsTop() throws {
    guard UIDevice.current.userInterfaceIdiom == .phone else {
      throw XCTSkip("the filter sheet is an iPhone sheet")
    }
    let service = try LaneService()
    let ids = try seedLibrary(service)
    let app = launchOrbis(
      address: service.address, token: service.token,
      arguments: [
        "-flags", "automatic-tags", "-UIPreferredContentSizeCategoryName",
        "UICTContentSizeCategoryAccessibilityXXXL",
      ])
    openLibrary(in: app)
    let vibe = app.buttons["library-vibe-nightdrive"]
    XCTAssertTrue(vibe.waitForExistence(timeout: 60), "\(app.debugDescription)")
    let choice = app.buttons["library-filter-choice"]
    let play = app.buttons["library-play-shown"]
    let count = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+ sets?'"))
      .firstMatch
    let isAboveTheScreen = { !count.exists || count.frame.maxY < 100 }

    // Down the list, the sheet changes it and it stays where it is; Done shows what was chosen.
    app.swipeUp()
    XCTAssertTrue(isAboveTheScreen(), "\(app.debugDescription)")
    app.buttons["library-filter"].tap()
    for tag in ["nightdrive", "dark", "euphoric"] {
      let chip = app.buttons["filter-tag-\(tag)"]
      XCTAssertTrue(chip.waitForExistence(timeout: 10), "\(app.debugDescription)")
      chip.tap()
      XCTAssertTrue(waitUntil(chip, NSPredicate(format: "selected == true"), timeout: 5))
    }
    XCTAssertTrue(isAboveTheScreen(), "the list must not move under the open sheet")
    capture("auto-tags-14-still-under-the-sheet")
    app.buttons["filter-done"].tap()
    assertInView(choice, in: app)
    assertInView(play, in: app)
    capture("auto-tags-15-top-after-done")

    // A Set opened from further down, and back: the same place.
    app.swipeUp()
    let rows = ids.map { app.descendants(matching: .any)["set-row-\($0)"] }
    let row = try XCTUnwrap(
      rows.first { $0.exists && (200...600).contains($0.frame.midY) }, "\(app.debugDescription)")
    let place = row.frame.minY
    tapAtCentre(of: row, in: app)
    XCTAssertTrue(app.staticTexts["detail-title"].waitForExistence(timeout: 30))
    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertTrue(waitUntil(row, NSPredicate(format: "hittable == true"), timeout: 10), "\(app.debugDescription)")
    XCTAssertEqual(row.frame.minY, place, accuracy: 2, "the list keeps its place")

    // Cleared in the sheet, and with one tap on a vibe and on the cross.
    app.buttons["library-filter"].tap()
    XCTAssertTrue(app.buttons["filter-clear"].waitForExistence(timeout: 10))
    app.buttons["filter-clear"].tap()
    app.buttons["filter-done"].tap()
    assertInView(vibe, in: app)
    vibe.tap()
    assertInView(choice, in: app)
    app.buttons["library-clear-filters"].tap()
    assertInView(vibe, in: app)
  }

  /// The filter reads the library this device kept, so a service that has gone quiet holds nothing
  /// up.
  func testTheFilterNeedsNoAnswerFromTheService() throws {
    guard UIDevice.current.userInterfaceIdiom == .phone else {
      throw XCTSkip("the filter sheet is an iPhone sheet")
    }
    let service = try LaneService()
    _ = try seedLibrary(service)
    let name = String((0..<8).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement() ?? "a" })
    let address = try LaneService.quietableAddress(name)
    let flags = ["-flags", "all-on"]
    let app = launchOrbis(
      address: address, token: service.token, keychain: true, arguments: flags)
    addTeardownBlock { app.terminate() }
    openLibrary(in: app)
    let vibe = app.buttons["library-vibe-nightdrive"]
    XCTAssertTrue(vibe.waitForExistence(timeout: 60), "\(app.debugDescription)")

    app.terminate()
    try service.silence(name)
    app.launchArguments = ["-orbisServiceAddress", address] + flags
    app.launch()
    openLibrary(in: app)
    XCTAssertTrue(vibe.waitForExistence(timeout: 10), "\(app.debugDescription)")
    vibe.tap()
    let play = app.buttons["library-play-shown"]
    XCTAssertTrue(play.waitForExistence(timeout: 5), "\(app.debugDescription)")
    app.buttons["library-filter-choice"].tap()
    let garage = app.buttons["filter-tag-ukgarage"]
    XCTAssertTrue(garage.waitForExistence(timeout: 5), "\(app.debugDescription)")
    garage.tap()
    XCTAssertTrue(waitUntil(garage, NSPredicate(format: "selected == true"), timeout: 5))
    capture("auto-tags-11-no-answer")
  }

  /// How light the screen is, from 0 to 1.
  @MainActor private func brightness() throws -> Double {
    let screen = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
    var pixel: UInt8 = 0
    let context = try XCTUnwrap(
      CGContext(
        data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
    context.interpolationQuality = .medium
    context.draw(screen, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    return Double(pixel) / 255
  }

  /// The same screens in the dark and at the largest text, with an artist line and a tag as long
  /// as they come.
  @MainActor
  func testLongNamesAndTheLargestText() async throws {
    guard UIDevice.current.userInterfaceIdiom == .phone else {
      throw XCTSkip("these are iPhone screens")
    }
    let service = try LaneService()
    _ = try seedLibrary(service)
    let own = try saveOwnSet("Long")
    addTeardownBlock { _ = try? service.removeSet(own.set.id) }
    let long = "The Warehouse at the End of the Harbour Road (Full Vinyl)"
    let episode = episode()
    try service.seedAutoTags(
      own.set.id,
      .init(
        names: [
          .init(id: "thewarehouseattheendoftheharbourroadfullvinyl", facet: "scene", name: long)
        ],
        accepted: [
          "nightdrive", "ukgarage", "thewarehouseattheendoftheharbourroadfullvinyl", "dark",
        ],
        suggested: ["bassline", "warehouse", "rave", "speedgarage"], episode: episode,
        title: "Long #\(episode)",
        performers: ["Interplanetary Mira Vale", "The Odd Tide Sound System", "Anouk Reyes"]))
    try service.seedTracklist(own.set.id)

    for (name, arguments) in [
      ("dark", ["-orbisAppearance", "dark"]),
      (
        "largest-text",
        ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
      ),
    ] {
      let app = launchOrbis(
        address: service.address, token: service.token,
        arguments: ["-flags", "all-on"] + arguments)
      openSet(own.set.id, in: app)
      let suggested = app.buttons["detail-suggested-bassline"]
      XCTAssertTrue(suggested.waitForExistence(timeout: 20), "\(app.debugDescription)")
      capture("auto-tags-\(name)-set-page")
      if name == "dark" {
        // The page asks about three; the fourth waits behind the dots.
        XCTAssertTrue(app.buttons["detail-suggested-rave"].exists)
        XCTAssertFalse(app.buttons["detail-suggested-speedgarage"].exists)
        app.buttons["detail-all-tags"].tap()
        let fourth = app.buttons["all-suggested-speedgarage"]
        XCTAssertTrue(fourth.waitForExistence(timeout: 10), "\(app.debugDescription)")
        for _ in 0..<4 where !fourth.isHittable { app.swipeUp() }
        capture("auto-tags-\(name)-all-tags")
        fourth.tap()
        XCTAssertTrue(
          waitForTags(of: own.set.id, on: service) {
            $0.autoTags.contains { $0.id == "speedgarage" }
          })
        app.buttons["all-tags-done"].tap()
      } else {
        // An answer, a refusal of the rest, and both taken back: the row keeps its height.
        let row = app.descendants(matching: .any)["detail-suggested-tags"]
        let refuse = app.buttons["detail-refuse-suggested"]
        for _ in 0..<4 where !refuse.isHittable { app.swipeUp() }
        let height = settledFrame(of: row).height
        for (button, sign) in [
          (suggested, "value == 'Added'"), (refuse, "label BEGINSWITH 'Undo'"),
          (refuse, "label BEGINSWITH 'Refuse'"), (suggested, "value == 'Suggested'"),
        ] {
          button.tap()
          XCTAssertTrue(
            waitUntil(button, NSPredicate(format: sign), timeout: 5), "\(app.debugDescription)")
          XCTAssertEqual(settledFrame(of: row).height, height, "\(sign) changes the row's height")
          if sign.contains("Undo") { capture("auto-tags-\(name)-refused") }
        }
      }
      let window = app.windows.firstMatch.frame
      for button in app.buttons.matching(
        NSPredicate(format: "identifier BEGINSWITH 'detail-auto-tag-'")
      ).allElementsBoundByIndex {
        XCTAssertGreaterThanOrEqual(button.frame.minX, window.minX, button.identifier)
        XCTAssertLessThanOrEqual(button.frame.maxX, window.maxX, button.identifier)
      }
      app.navigationBars.buttons.firstMatch.tap()
      let filter = app.buttons["library-filter"]
      XCTAssertTrue(filter.waitForExistence(timeout: 10))
      capture("auto-tags-\(name)-library")
      if name == "dark" {
        XCTAssertLessThan(try brightness(), 0.4, "the app must be dark")
      }
      filter.tap()
      XCTAssertTrue(app.staticTexts["filter-count"].waitForExistence(timeout: 10))
      capture("auto-tags-\(name)-sheet")
      app.buttons["filter-tag-nightdrive"].tap()
      app.buttons["filter-done"].tap()
      let clear = app.buttons["library-clear-filters"]
      XCTAssertTrue(clear.waitForExistence(timeout: 10), "\(app.debugDescription)")
      XCTAssertLessThanOrEqual(clear.frame.maxX, window.maxX)
      capture("auto-tags-\(name)-filtered")
      clear.tap()
      XCTAssertTrue(app.buttons["library-vibe-nightdrive"].waitForExistence(timeout: 10))
      app.terminate()
    }
  }

  /// The Host strikes out one tag and says the rest is right, and the service keeps both.
  func testTheHostSaysWhatAnArtistPlays() throws {
    guard UIDevice.current.userInterfaceIdiom == .phone else {
      throw XCTSkip("these are iPhone screens")
    }
    let service = try LaneService()
    let word = String((0..<6).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement() ?? "a" })
    let artist = "Mira \(word)"
    let set = try service.saveSet(
      title: word, url: "https://www.youtube.com/watch?v=\(word)facts")
    addTeardownBlock { _ = try? service.removeSet(set.id) }
    try service.seedAutoTags(
      set.id, .init(artist: .init(name: artist, plays: ["breakbeat", "ukgarage", "bassline"])))

    let app = launchWithFlagsOn(service)
    app.buttons["settings-open"].tap()
    XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30))
    // Not in the tree until it is near: another journey can let people join, which adds rows above.
    let row = app.descendants(matching: .any)["settings-facts"]
    for _ in 0..<8 where !(row.exists && row.isHittable) { app.swipeUp() }
    XCTAssertTrue(row.exists, "\(app.debugDescription)")
    row.tap()
    let question = app.staticTexts["facts-question"]
    XCTAssertTrue(question.waitForExistence(timeout: 20), "\(app.debugDescription)")
    // The service seeds artists of its own; Not Sure passes them by.
    for _ in 0..<80 where !question.label.contains(artist) { app.buttons["facts-skip"].tap() }
    XCTAssertEqual(question.label, "What does \(artist) play?")
    app.buttons["facts-tag-Bassline"].tap()
    capture("auto-tags-10-facts")
    app.buttons["facts-right"].tap()

    let id = "artist:mira\(word)"
    XCTAssertTrue(waitForService { try service.tagFacts(id).facts.allSatisfy { $0.known == "host" } })
    let facts = try service.tagFacts(id).facts
    XCTAssertEqual(
      facts.map { "\($0.name) \($0.wrong ? "wrong" : "right")" }.sorted(),
      ["Bassline wrong", "Breakbeat right", "UK garage right"])
  }
}
