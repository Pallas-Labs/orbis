import XCTest

/// Driving the TV with the Siri Remote, shared by the TV's journeys.
extension XCTestCase {
  func moveFocus(to element: XCUIElement, pressing button: XCUIRemote.Button, limit: Int) -> Bool {
    pressUntil(button, limit: limit) { element.exists && element.hasFocus }
  }

  func pressUntil(_ button: XCUIRemote.Button, limit: Int, _ reached: () -> Bool) -> Bool {
    for _ in 0..<limit {
      if reached() { return true }
      XCUIRemote.shared.press(button)
      usleep(600_000)
    }
    return reached()
  }

  func waitUntil(timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) -> Bool {
    let met = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
    return XCTWaiter.wait(for: [met], timeout: timeout) == .completed
  }

  /// Waits until the element is in the same place on two reads in a row, so a capture shows the
  /// screen at rest and not partway through a transition.
  func waitUntilSettled(_ element: XCUIElement) -> Bool {
    var last = CGRect.null
    return waitUntil {
      let frame = element.frame
      defer { last = frame }
      return !frame.isEmpty && frame == last
    }
  }

  /// Holds the remote on the tile that has it, and waits for a menu with these entries in this order.
  func holdForMenu(_ entries: [String], in app: XCUIApplication) {
    XCUIRemote.shared.press(.select, forDuration: 1.5)
    let rows = entries.map { app.descendants(matching: .any)[$0].firstMatch }
    XCTAssertTrue(rows.last?.waitForExistence(timeout: 10) == true, "\(entries)\n\(app.debugDescription)")
    XCTAssertTrue(rows.allSatisfy { $0.exists }, "\(entries)\n\(app.debugDescription)")
    XCTAssertTrue(rows.last.map { waitUntilSettled($0) } == true)
    let tops = rows.map { $0.frame.minY }
    XCTAssertEqual(tops, tops.sorted(), "\(entries)")
  }

  /// Presses one entry of the open menu, which has the remote on its first.
  func press(_ entry: String, of entries: [String]) {
    for _ in 0..<(entries.firstIndex(of: entry) ?? 0) { XCUIRemote.shared.press(.down) }
    XCUIRemote.shared.press(.select)
  }

  func record(_ name: String, _ values: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: values, options: [.prettyPrinted, .sortedKeys])
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
    attachment.name = "\(name).json"
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
