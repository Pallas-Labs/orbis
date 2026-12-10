import Foundation

/// Where a drag on the seek bar lands. The bar moves freely, and lands on a Cue's start only when
/// the drag ends within the snap distance of it: 12 points on screen or 10 seconds of audio,
/// whichever is smaller (PAL-3541). A Set can run 20 minutes between two Cues, and a bar that
/// jumps to the nearest Cue cannot reach the middle of that gap.
public enum ScrubSnap {
  /// The snap distance on screen.
  public static let points: Double = 12
  /// The snap distance in the audio.
  public static let seconds: TimeInterval = 10

  /// The snap distance in seconds for a bar that shows `length` seconds over `trackWidth`
  /// points. A bar with no width yet uses the seconds alone.
  public static func distance(length: TimeInterval, trackWidth: Double) -> TimeInterval {
    guard trackWidth > 0 else { return seconds }
    return min(seconds, points * length / trackWidth)
  }

  /// The Cue start nearest `position` that is within the snap distance, or nil when none is.
  public static func cue(
    near position: TimeInterval,
    cueStarts: [TimeInterval],
    length: TimeInterval,
    trackWidth: Double
  ) -> TimeInterval? {
    guard length > 0 else { return nil }
    let reach = distance(length: length, trackWidth: trackWidth)
    return
      cueStarts
      .filter { $0 > 0 && $0 < length && abs($0 - position) <= reach }
      .min { abs($0 - position) < abs($1 - position) }
  }

  /// Where the bar shows and seeks for a drag at `position`: the Cue start it is near, or the
  /// point it is at.
  public static func position(
    _ position: TimeInterval,
    cueStarts: [TimeInterval],
    length: TimeInterval,
    trackWidth: Double
  ) -> TimeInterval {
    cue(near: position, cueStarts: cueStarts, length: length, trackWidth: trackWidth) ?? position
  }
}
