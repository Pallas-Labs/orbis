import Foundation
import Testing

@testable import OrbisKit

/// Where a drag on the seek bar lands (PAL-3541).
///
/// Ways it could fail:
/// - The bar jumps to the nearest Cue from anywhere, so the middle of a long gap is out of reach.
/// - A drag that ends near a Cue lands beside it, so the Cue's first second is missed.
/// - The snap distance ignores the screen, so on a short Set it takes a large part of the bar.
struct ScrubSnapTests {
  /// A two-hour Set on a phone-width bar: 12 points is 240 s, so the 10 s limit applies.
  static let length: TimeInterval = 7_200
  static let width: Double = 360
  /// Cues at 10 and 30 minutes, and a 20-minute gap with none between them.
  static let cues: [TimeInterval] = [0, 600, 1_800, 3_000]

  /// One drag that starts at the start of the Set and moves one second at a time to `target`,
  /// so it passes every Cue before the target. Returns each point the bar showed and where it
  /// landed.
  static func drag(to target: TimeInterval) -> (shown: [TimeInterval], landed: TimeInterval) {
    let shown = stride(from: 0, through: target, by: 1).map {
      ScrubSnap.position($0, cueStarts: cues, length: length, trackWidth: width)
    }
    return (shown, ScrubSnap.position(target, cueStarts: cues, length: length, trackWidth: width))
  }

  @Test func aDragAcrossALongGapLandsWhereItEnds() {
    let reach = ScrubSnap.distance(length: Self.length, trackWidth: Self.width)
    #expect(reach == 10)
    // Every whole second of the gap beyond the snap distance of its two Cues.
    for target in stride(from: 600 + reach + 1, through: 1_800 - reach - 1, by: 1) {
      let (shown, landed) = Self.drag(to: target)
      #expect(abs(landed - target) <= 5, "a drag to \(target) landed at \(landed)")
      #expect(landed == target)
      // Passing the Cue at 10 minutes does not hold the bar there.
      #expect(shown.last == target)
    }
  }

  @Test func aDragThatEndsWithinTheSnapDistanceLandsOnTheCue() {
    for offset in [-10, -6, -0.5, 0, 0.5, 6, 10] as [TimeInterval] {
      #expect(
        ScrubSnap.position(1_800 + offset, cueStarts: Self.cues, length: Self.length, trackWidth: Self.width)
          == 1_800
      )
    }
  }

  @Test func aDragThatEndsOutsideTheSnapDistanceLandsWhereItEnded() {
    for target in [1_789.5, 1_810.5, 1_200, 4_000] as [TimeInterval] {
      #expect(
        ScrubSnap.position(target, cueStarts: Self.cues, length: Self.length, trackWidth: Self.width)
          == target
      )
    }
  }

  @Test func onAShortSetTwelvePointsIsTheSnapDistance() {
    // Two minutes over 360 points: 12 points is 4 s, less than 10 s.
    let reach = ScrubSnap.distance(length: 120, trackWidth: 360)
    #expect(reach == 4)
    #expect(ScrubSnap.position(63.5, cueStarts: [60], length: 120, trackWidth: 360) == 60)
    #expect(ScrubSnap.position(66, cueStarts: [60], length: 120, trackWidth: 360) == 66)
  }

  @Test func theNearestCueWins() {
    #expect(ScrubSnap.cue(near: 104, cueStarts: [100, 106], length: 7_200, trackWidth: 360) == 106)
    #expect(ScrubSnap.cue(near: 102, cueStarts: [100, 106], length: 7_200, trackWidth: 360) == 100)
  }

  @Test func theEndsOfTheBarAndAnUnmeasuredBarDoNotSnap() {
    // The start and the end are not Cues on the bar, as the bar draws no mark there.
    #expect(ScrubSnap.cue(near: 3, cueStarts: [0, 7_200], length: 7_200, trackWidth: 360) == nil)
    #expect(ScrubSnap.cue(near: 7_197, cueStarts: [0, 7_200], length: 7_200, trackWidth: 360) == nil)
    // No length yet: nothing to snap to.
    #expect(ScrubSnap.cue(near: 5, cueStarts: [6], length: 0, trackWidth: 360) == nil)
    // No width yet: the 10 s limit alone.
    #expect(ScrubSnap.distance(length: 7_200, trackWidth: 0) == 10)
  }
}
