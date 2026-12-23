import SwiftUI
import Testing

@testable import OrbisDesign

/// A small control answers to 44 points each way, and its neighbours keep theirs.
@Suite struct TouchTargetTests {
  @Test func aSmallControlGrowsAroundItsMiddle() {
    let words = CGRect(x: 100, y: 100, width: 60, height: 18)
    #expect(TouchTarget().path(in: words).boundingRect == CGRect(x: 100, y: 87, width: 60, height: 44))
    let glyph = CGRect(x: 0, y: 0, width: 30, height: 30)
    #expect(TouchTarget().path(in: glyph).boundingRect == CGRect(x: -7, y: -7, width: 44, height: 44))
  }

  @Test func oneOverAnotherControlGrowsAwayFromIt() {
    let words = CGRect(x: 100, y: 100, width: 60, height: 24)
    #expect(
      TouchTarget(growingFrom: .bottom).path(in: words).boundingRect
        == CGRect(x: 100, y: 80, width: 60, height: 44))
  }

  @Test func aLargeControlStaysAsItIs() {
    let words = CGRect(x: 0, y: 0, width: 200, height: 60)
    #expect(TouchTarget().path(in: words).boundingRect == words)
  }
}
