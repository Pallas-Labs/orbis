/// Judges wanted sound once a second: whether it really sounds, and when a stall has lasted long
/// enough for the player to act on its own. It counts looks and reads no clock of its own, so a
/// test can drive it through any order of events and a suspended app adds nothing to a count.
public struct PlaybackWatch: Equatable, Sendable {
  public enum Verdict: Equatable, Sendable {
    /// The player says it plays, and its media clock has not moved for `stillLooks`.
    case clockStopped
    /// A stall has lasted `windowLooks` with a network.
    case windowEnded
    /// The wait that `reloadSoon()` began is over.
    case reload
    /// The network has been gone for `offlineLooks` while a stall or a reload waited for it.
    case networkGone
    /// Sound has played for `steadyLooks`, so what went wrong before it is over.
    case steady
  }

  /// How many looks in a row must find the clock where it was. A start over AirPlay or a change of
  /// song can hold it for a second or two.
  public static let stillLooks = 3
  /// How many looks a stall, or its reload, may last.
  public static let windowLooks = 20
  /// How many looks a Set waits for the network. Past it the person has gone on to something else,
  /// and sound that starts by itself would surprise them.
  public static let offlineLooks = 300
  public static let steadyLooks = 30
  /// How many looks with a network a reload waits. A network that has just come back often refuses
  /// the first request, and the system can tell of one media reset twice.
  public static let reloadLooks = 2

  private var lastClock: Double?
  private var still = 0
  private var stoppedAt: Double?
  private var windowLeft: Int?
  private var reloadIn: Int?
  private var offline = 0
  private var moved = 0

  public init() {}

  /// A stall began, or its reload did: the window counts from here.
  public mutating func stallBegan() { windowLeft = Self.windowLooks }

  /// The Set must load again, `reloadLooks` from now.
  public mutating func reloadSoon() { reloadIn = Self.reloadLooks }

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
  /// holds the clock. Without a network a stall cannot end, so its window waits.
  public mutating func look(clock: Double, playing: Bool, online: Bool) -> Verdict? {
    if playing {
      // An unknown time is a clock that does not move.
      let place = clock.isFinite ? clock : -1
      if let lastClock, place != lastClock {
        windowLeft = nil
        moved += 1
      }
      still = place == lastClock ? still + 1 : 0
      lastClock = place
      guard still >= Self.stillLooks else { return moved == Self.steadyLooks ? .steady : nil }
      clockMoves()
      stoppedAt = place
      stallBegan()
      return .clockStopped
    }
    lastClock = nil
    still = 0
    moved = 0
    guard windowLeft != nil || reloadIn != nil else { return nil }
    offline = online ? 0 : offline + 1
    guard online else { return offline == Self.offlineLooks ? .networkGone : nil }
    if let left = reloadIn {
      reloadIn = left > 1 ? left - 1 : nil
      return left > 1 ? nil : .reload
    }
    guard let left = windowLeft else { return nil }
    windowLeft = left > 1 ? left - 1 : nil
    return left > 1 ? nil : .windowEnded
  }
}
