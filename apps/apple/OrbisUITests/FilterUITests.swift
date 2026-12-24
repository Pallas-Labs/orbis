import XCTest

/// Filtering the Library by Tag, from the Library and from Home, and a refused address.
final class FilterUITests: LibraryJourney {
  /// A control that turns a filter off but never on looks alive while leaving the Library
  /// unfilterable, so both directions are tapped.
  func testFiltersTheLibraryByTag() throws {
    let service = try LaneService()
    // An untagged Set, so the filter has something to hide.
    let untagged = try service.saveSet(
      title: "Untagged set", url: "https://www.youtube.com/watch?v=untagged001")
    addTeardownBlock { _ = try? service.removeSet(untagged.id) }
    let own = try saveOwnSet("Filtered")
    addTeardownBlock { _ = try? service.removeSet(own.set.id) }
    try seedVibe()
    let app = try launch()
    openLibrary(in: app)

    let tag = app.buttons["library-tag-\(own.tag)"]
    XCTAssertTrue(
      tag.waitForExistence(timeout: 60),
      "the person's own Tags must stand above the rows\n\(app.debugDescription)")
    let choice = app.buttons["library-filter-choice"]
    XCTAssertFalse(choice.exists, "the Library must open unfiltered\n\(app.debugDescription)")

    reveal(tag, in: app)
    tapAtCentre(of: tag, in: app)
    XCTAssertTrue(
      choice.waitForExistence(timeout: 20),
      "pressing the Tag must turn the filter on\n\(app.debugDescription)")
    XCTAssertTrue(choice.label.contains(own.tag), choice.label)
    XCTAssertTrue(app.descendants(matching: .any)["set-row-\(own.set.id)"].exists)
    XCTAssertTrue(app.staticTexts["1 set"].exists, "only the Set with the Tag stays")
    capture("06-library-filtered")

    app.buttons["library-clear-filters"].tap()
    XCTAssertTrue(
      tag.waitForExistence(timeout: 20),
      "clearing the filter must bring the Tags back\n\(app.debugDescription)")
    XCTAssertFalse(choice.exists)
  }

  func testHomeTagOpensFilteredLibraryAfterOpeningASet() throws {
    let service = try LaneService()
    let own = try saveOwnSet("Home tag")
    addTeardownBlock { _ = try? service.removeSet(own.set.id) }
    try seedVibe()
    let app = try launch()
    openLibrary(in: app)

    let row = app.descendants(matching: .any)
      .matching(
        NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "set-row-", own.title)
      )
      .firstMatch
    XCTAssertTrue(
      row.waitForExistence(timeout: 30),
      "the seeded Set must appear in the Library\n\(app.debugDescription)")
    tapAtCentre(of: row, in: app)
    XCTAssertTrue(app.staticTexts["detail-title"].waitForExistence(timeout: 15))

    selectTab("Home", in: app, sidebarIdentifier: "sidebar-home")
    let tag = app.buttons["home-tag-\(own.tag)"]
    XCTAssertTrue(
      tag.waitForExistence(timeout: 15), "Home must show the seeded tag\n\(app.debugDescription)")
    reveal(tag, in: app)
    capture("home")
    tapAtCentre(of: tag, in: app)

    let choice = app.buttons["library-filter-choice"]
    XCTAssertTrue(choice.waitForExistence(timeout: 15), "the tag must open the Library list")
    XCTAssertTrue(choice.label.contains(own.tag), "the Library must filter by the tapped tag")
    XCTAssertFalse(app.staticTexts["detail-title"].exists, "the opened Set must be closed")
    capture("home-tag-filtered-library")
  }

  /// A filter that hides every Set is not an empty collection. The screen once said "Start your
  /// collection" about a collection that was not empty, with no filter row and no way out but a
  /// relaunch.
  ///
  /// The recovery itself is not driven here. A tap into the content of this state does not reach
  /// the app under XCUITest — the same tap, at the same point, on the same build, works when the
  /// app is driven by hand — and neither the filter pill nor the state's own action accepts one.
  /// The press that clears the filter is verified by hand and recorded in
  /// `docs/agents/ui-verification.md`; the model change it makes is `setTagFilter(nil)`, which
  /// `LibraryFilterTests.testShowsOnlySetsCarryingTheActiveTag` covers.
  func testAFilterThatAdmitsNothingIsNotAnEmptyLibrary() throws {
    try seedVibe()
    let app = try launch(filteringBy: "hardgroove")
    openLibrary(in: app)

    XCTAssertTrue(
      noResults(in: app).waitForExistence(timeout: 60),
      "a filter that hides every Set must say so\n\(app.debugDescription)")
    XCTAssertFalse(
      app.staticTexts["Start your collection"].exists,
      "an empty collection is a different state and must not wear that copy")
    XCTAssertTrue(
      app.buttons["Clear filters"].exists,
      "the state must offer the way back\n\(app.debugDescription)")
    XCTAssertTrue(
      app.buttons["library-filter-choice"].label.contains("hardgroove"),
      "the filter must stay visible where it was set")
    capture("15-library-no-matches")
  }
}
