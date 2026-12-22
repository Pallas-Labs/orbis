/// Judges wanted sound once a second: whether it really sounds, and when a stall has lasted long
/// enough for the player to act on its own. It counts looks and reads no clock of its own, so a
/// test can drive it through any order of events and a suspended app adds nothing to a count.
public struct PlaybackWatch: Equatable, Sendable {
  public enum Verdict: Equatable, Sendable {
    /// The player says it plays, and its media clock has not moved for `stillLooks`.
    case clockStopped
    /// A stall has lasted `windowLooks`.
    case windowEnded
  }

  /// How many looks in a row must find the clock where it was. A start over AirPlay or a change of
  /// song can hold it for a second or two.
  public static let stillLooks = 3
  /// How many looks a stall, or its reload, may last.
  public static let windowLooks = 20

  private var lastClock: Double?
  private var still = 0
  private var stoppedAt: Double?
  private var windowLeft: Int?

  public init() {}

  /// A stall began, or its reload did: the window counts from here.
  public mutating func stallBegan() { windowLeft = Self.windowLooks }

  /// The clock is about to move for another reason, such as a seek, so what was seen of it is
  /// void. A stall's window goes on.
  public mutating func clockMoves() {
    lastClock = nil
    still = 0
    stoppedAt = nil
  }

  /// Whether the clock was found still and nothing has started it since.
  public var hasStopped: Bool { stoppedAt != nil }

  /// Whether the engine's word that it plays can be taken: not while its clock stands where it was
  /// found still.
  public func canPlay(at clock: Double) -> Bool {
    guard let stoppedAt else { return true }
    return clock.isFinite && clock != stoppedAt
  }

  /// Sound started, which ends a stall.
  public mutating func played() {
    clockMoves()
    windowLeft = nil
  }

  /// One look. `playing` says the player shows playing and nothing of its own, such as a seek,
  /// holds the clock.
  public mutating func look(clock: Double, playing: Bool) -> Verdict? {
    if playing {
      // An unknown time is a clock that does not move.
      let place = clock.isFinite ? clock : -1
      if let lastClock, place != lastClock { windowLeft = nil }
      still = place == lastClock ? still + 1 : 0
      lastClock = place
      guard still >= Self.stillLooks else { return nil }
      clockMoves()
      stoppedAt = place
      stallBegan()
      return .clockStopped
    }
    lastClock = nil
    still = 0
    guard let left = windowLeft else { return nil }
    windowLeft = left > 1 ? left - 1 : nil
    return left > 1 ? nil : .windowEnded
  }
}
