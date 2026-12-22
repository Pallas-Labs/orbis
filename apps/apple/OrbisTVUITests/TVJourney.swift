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

  func record(_ name: String, _ values: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: values, options: [.prettyPrinted, .sortedKeys])
    let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
    attachment.name = "\(name).json"
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
