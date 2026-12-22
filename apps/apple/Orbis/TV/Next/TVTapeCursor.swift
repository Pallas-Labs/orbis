import Foundation
import OrbisKit

/// One piece of Now Playing's tape: a track, or a stretch the Tracklist does not name.
struct TapeTrack: Equatable, Identifiable {
  let start: TimeInterval
  let end: TimeInterval
  let cue: Cue?

  var id: TimeInterval { start }

  /// Cuts a Set into its tracks, end to end from 0 to `length`. Without a timed Tracklist that is
  /// one piece with no Cue. Nothing while the length is unknown.
  static func tracks(cues: [Cue], length: TimeInterval) -> [TapeTrack] {
    guard length > 0 else { return [] }
    var starts: [(start: TimeInterval, cue: Cue?)] = []
    let timed = cues.compactMap { cue in cue.startSeconds.map { (start: $0, cue: cue) } }
    for (start, cue) in timed.sorted(by: { $0.start < $1.start })
    where start >= 0 && start < length && start != starts.last?.start {
      starts.append((start, cue))
    }
    if starts.first?.start != 0 { starts.insert((0, nil), at: 0) }
    let ends = starts.dropFirst().map(\.start) + [length]
    return zip(starts, ends).map { TapeTrack(start: $0.start, end: $1, cue: $0.cue) }
  }
}

/// The place the remote has picked on the tape and not yet gone to. The Set plays on until a press
/// commits it.
///
/// - The left or right edge pressed once steps: to a track, or by 10 seconds in a Set with none.
/// - An edge held keeps moving and speeds up, so any place in the Set is about 4 seconds away.
/// - A swipe moves with the thumb: slowly for a place nearby, fast to cross the Set.
/// - A press with nothing picked picks the playhead, and the edges then step by 10 seconds, which is
///   how an exact place inside a long track is reached.
struct TapeCursor {
  enum Direction { case back, ahead }

  enum Pick: Equatable {
    /// The start of a track.
    case track(TimeInterval)
    case time(TimeInterval)

    var seconds: TimeInterval {
      switch self {
      case .track(let seconds), .time(let seconds): seconds
      }
    }
  }

  private(set) var pick: Pick?
  private var hasMoved = false
  private var stepsByTime = false

  /// The system player's own step.
  static let step: TimeInterval = 10

  /// How long an edge is down before it counts as held, in seconds.
  static let holdDelay: TimeInterval = 0.4

  /// How far an edge held this long has moved. It starts slow enough to stop on a minute, and
  /// crosses half the Set in 4 seconds however long the Set is. That is past the system player's top
  /// rate of 96, which takes 37 seconds to cross an hour: too slow for Sets of 2 to 3 hours.
  static func distance(heldFor seconds: TimeInterval, length: TimeInterval) -> TimeInterval {
    length / 2 * pow(max(seconds, 0) / 4, 2)
  }

  /// How far a swipe moves, as a part of the tape's width. A fast one across the whole width moves
  /// half the Set, and a slow one down to a twentieth of that.
  static func distance(swiped part: Double, speed: Double, length: TimeInterval) -> TimeInterval {
    length / 2 * part * min(max(speed / 2_000, 0.05), 1)
  }

  /// One press of an edge.
  mutating func move(_ direction: Direction, tracks: [TapeTrack], elapsed: TimeInterval) {
    guard let length = tracks.last?.end else { return }
    if stepsByTime || tracks.count < 2 {
      let from = pick?.seconds ?? elapsed
      moveTo(from + (direction == .ahead ? Self.step : -Self.step), length: length)
    } else {
      moveByTrack(direction, tracks: tracks, elapsed: elapsed)
    }
  }

  /// Picks a place by time, inside the Set.
  mutating func moveTo(_ seconds: TimeInterval, length: TimeInterval) {
    // A second short of the end, so a press there does not finish the Set.
    pick = .time(min(max(seconds, 0), max(length - 1, 0)))
    hasMoved = true
  }

  private mutating func moveByTrack(_ direction: Direction, tracks: [TapeTrack], elapsed: TimeInterval) {
    let from = pick?.seconds ?? elapsed
    let next: TimeInterval? =
      switch direction {
      case .ahead:
        tracks.first { $0.start > from }?.start
      case .back:
        // From the playhead, back means the start of this track, or the one before when this one
        // has barely begun, as `AudioPlayer.skipToPreviousCue` has it.
        tracks.last { $0.start < (pick == nil ? from - 3 : from) }?.start ?? 0
      }
    guard let next else { return }
    pick = .track(next)
    hasMoved = true
  }

  /// A press: picks the playhead when nothing is picked, or else answers the place to go to.
  mutating func press(elapsed: TimeInterval) -> TimeInterval? {
    guard let pick else {
      self.pick = .time(elapsed)
      stepsByTime = true
      return nil
    }
    let target = hasMoved ? pick.seconds : nil
    cancel()
    return target
  }

  mutating func cancel() {
    self = TapeCursor()
  }
}
