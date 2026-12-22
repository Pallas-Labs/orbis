import XCTest

/// Home when the library cannot be read and this device has kept nothing: the words need the
/// page's width, and the way out has to be on screen at every text size.
final class HomeFailureUITests: XCTestCase {
  func testTheWayOutStaysOnScreen() throws {
    try failure(textSize: "UICTContentSizeCategoryL")
    try failure(textSize: "UICTContentSizeCategoryAccessibilityXXXL")
  }

  private func failure(textSize: String) throws {
    let app = launchOrbis(
      address: try LaneService.downAddress(), token: "none",
      arguments: ["-UIPreferredContentSizeCategoryName", textSize])
    defer { app.terminate() }
    let retry = app.buttons["Try again"]
    XCTAssertTrue(
      retry.waitForExistence(timeout: 30), "Home must say it failed\n\(app.debugDescription)")
    capture("home-failure-\(textSize)")

    let window = app.windows.firstMatch.frame
    XCTAssertTrue(app.staticTexts["Orbis Had a Problem"].exists)
    let words = app.staticTexts.matching(
      NSPredicate(format: "label BEGINSWITH %@", "The service reported")
    ).firstMatch.frame
    XCTAssertGreaterThan(words.width, window.width / 2, "the words need the page's width")
    XCTAssertEqual(words.midX, window.midX, accuracy: 2)
    XCTAssertLessThanOrEqual(
      retry.frame.maxY, app.tabBars.firstMatch.frame.minY, "the tab bar must not cover the way out")
    XCTAssertTrue(retry.isHittable)
  }
}
