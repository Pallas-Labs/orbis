#if os(macOS)
  import AppKit
  import XCTest

  /// The Mac app hosts these tests on a Mac that a person may be using. In front of their work it
  /// took their keys, and their Quit ended the tests, so the lane builds it as a background app
  /// (PAL-4720).
  @MainActor
  final class UnitTestHostTests: XCTestCase {
    func testTheHostStaysBehindTheAppAPersonUses() throws {
      let address = ProcessInfo.processInfo.environment["ORBIS_UI_TEST_ADDRESS"]
      guard address?.hasPrefix("http") == true else {
        throw XCTSkip("Run through native-lanes, which builds the host as a background app")
      }
      let app = NSApplication.shared
      XCTAssertEqual(app.activationPolicy(), .prohibited)
      app.activate()
      RunLoop.main.run(until: .now + 0.5)
      XCTAssertFalse(app.isActive)
      XCTAssertNotEqual(
        NSWorkspace.shared.frontmostApplication?.processIdentifier,
        ProcessInfo.processInfo.processIdentifier)
    }
  }
#endif
