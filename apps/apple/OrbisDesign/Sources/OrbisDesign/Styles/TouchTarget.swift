import SwiftUI

/// The place a small control answers to: at least 44 points each way, the minimum the HIG asks of
/// one, and never smaller than the control. As a `contentShape` it changes neither how the control
/// looks nor where anything stands.
public struct TouchTarget: Shape {
  /// The point of the control that stays put as the target grows past it: `.bottom` grows upward
  /// only, away from a control below.
  let anchor: UnitPoint

  public init(growingFrom anchor: UnitPoint = .center) {
    self.anchor = anchor
  }

  public nonisolated func path(in rect: CGRect) -> Path {
    let extra = CGSize(width: max(44 - rect.width, 0), height: max(44 - rect.height, 0))
    return Path(
      CGRect(
        x: rect.minX - extra.width * anchor.x, y: rect.minY - extra.height * anchor.y,
        width: rect.width + extra.width, height: rect.height + extra.height))
  }
}
