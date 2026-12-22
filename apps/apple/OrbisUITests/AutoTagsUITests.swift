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
    let row = app.descendants(matching: .any)["settings-facts"]
    XCTAssertTrue(row.waitForExistence(timeout: 30), "\(app.debugDescription)")
    for _ in 0..<4 where !row.isHittable { app.swipeUp() }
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
