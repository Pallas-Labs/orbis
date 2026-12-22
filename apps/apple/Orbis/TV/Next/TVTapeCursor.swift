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
/// Left and right pick a track. A press first picks the playhead instead, and left and right then
/// move by time, which is how a place inside a long track is reached. A Set with no tracks to step
/// between always moves by time.
struct TapeCursor: Equatable {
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
  private var run = 0
  private var lastMove: (direction: Direction, at: TimeInterval)?

  /// How far one move by time goes. Holding the remote's edge repeats the move, and a long run goes
  /// further each time, so the end of a six-hour Set is seconds away.
  static func step(afterRun run: Int) -> TimeInterval {
    switch run {
    case ..<5: 10
    case ..<10: 30
    case ..<15: 60
    default: 300
    }
  }

  /// Two moves the same way within this many seconds belong to one run.
  static let runGap: TimeInterval = 0.5

  mutating func move(
    _ direction: Direction, tracks: [TapeTrack], elapsed: TimeInterval, now: TimeInterval
  ) {
    guard let length = tracks.last?.end else { return }
    if let lastMove, lastMove.direction == direction, now - lastMove.at < Self.runGap {
      run += 1
    } else {
      run = 0
    }
    lastMove = (direction, now)

    var isByTime = tracks.count < 2
    if case .time = pick { isByTime = true }
    if isByTime {
      moveByTime(direction, from: pick?.seconds ?? elapsed, length: length)
    } else {
      moveByTrack(direction, tracks: tracks, elapsed: elapsed)
    }
  }

  private mutating func moveByTime(_ direction: Direction, from: TimeInterval, length: TimeInterval) {
    let step = Self.step(afterRun: run)
    let target = from + (direction == .ahead ? step : -step)
    // A second short of the end, so a press there does not finish the Set.
    pick = .time(min(max(target, 0), max(length - 1, 0)))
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
      return nil
    }
    let target = hasMoved ? pick.seconds : nil
    cancel()
    return target
  }

  mutating func cancel() {
    self = TapeCursor()
  }

  static func == (left: TapeCursor, right: TapeCursor) -> Bool { left.pick == right.pick }
}
