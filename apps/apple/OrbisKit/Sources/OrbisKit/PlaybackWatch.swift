/// Judges wanted sound once a second: whether it really sounds, and when a stall has lasted long
/// enough for the player to act on its own. It is told the time and reads no clock of its own, so a
/// test can drive it through any order of events.
public struct PlaybackWatch: Equatable, Sendable {
  public enum Verdict: Equatable, Sendable {
    /// The player says it plays, and its media clock has not moved for `stillLooks`.
    case clockStopped
    /// A stall has lasted `windowLooks` with a network. Told at each look until a new window begins,
    /// because the player cannot act on it at every moment, such as during a seek.
    case windowEnded
    /// The wait that `reloadSoon()` began is over.
    case reload
    /// Wanted sound has been silent for `longestSilence`.
    case gaveUp
    /// Sound has played for `steadyLooks`, so what went wrong before it is over.
    case steady
  }

  /// How many looks in a row must find the clock where it was. A start over AirPlay or a change of
  /// song can hold it for a second or two.
  public static let stillLooks = 3
  /// How many looks a stall, or its reload, may last.
  public static let windowLooks = 20
  /// How far the clock must go on from where a stall found it before sound counts as back. Less can
  /// be the clock settling, or an engine that says it plays and does not.
  static let soundAgain = 0.5
  /// How long wanted sound may be silent. Past it the person has gone on to something else, and
  /// sound that starts by itself would surprise them. Real time, not looks: a suspended app makes no
  /// looks, and may wake hours later with the network back.
  public static let longestSilence: Duration = .seconds(300)
  public static let steadyLooks = 30
  /// How many looks with a network a reload waits. A network that has just come back often refuses
  /// the first request, and the system can tell of one media reset twice.
  public static let reloadLooks = 2
  /// The longest a Set that keeps trying goes between two tries.
  public static let longestGap = 60

  private var lastClock: Double?
  private var still = 0
  private var stoppedAt: Double?
  private var windowLeft: Int?
  private var hasWindowEnded = false
  /// Where the first look after the stall found the clock.
  private var stalledAt: Double?
  private var reloadIn: Int?
  private var moved = 0
  private var lastLook: ContinuousClock.Instant
  /// When sound was last known before this silence.
  private var silentSince: ContinuousClock.Instant?
  /// The furthest place heard since the person last chose one. A reload can play the seconds before
  /// it again, and those end no silence, or a Set with no more audio would repeat them for ever.
  private var heardTo = -Double.infinity
  /// The reloads since sound last held. Each one doubles the wait for the next.
  private var tries = 0
  /// Whether the Set keeps trying through a dead stretch of the road: sound came since it was wanted,
  /// or the queue started it by itself. Any other fails soon, so a person who just pressed Play learns
  /// of it.
  public private(set) var keepsTrying = false

  /// Sound is wanted from `start`.
  public init(at start: ContinuousClock.Instant) { lastLook = start }

  /// Nobody pressed Play for this Set, so nobody waits to learn that it failed.
  public mutating func keepTrying() { keepsTrying = true }

  /// A stall began, or its reload did: the window counts from here.
  /// Another notice of the same stall gives it no more time. Only sound that goes on ends it, not a
  /// player that still shows playing.
  public mutating func stallBegan() {
    guard windowLeft == nil || hasWindowEnded else { return }
    windowLeft = gap(from: Self.windowLooks)
    hasWindowEnded = false
    stalledAt = nil
  }

  /// The Set must load again, `reloadLooks` from now or later.
  public mutating func reloadSoon() { reloadIn = gap(from: Self.reloadLooks) }

  private func gap(from first: Int) -> Int {
    keepsTrying ? min(first << min(tries, 5), Self.longestGap) : first
  }

  /// The clock is about to move for another reason, such as a seek, so what was seen of it is
  /// void. A stall's window goes on.
  public mutating func clockMoves() {
    lastClock = nil
    still = 0
    stoppedAt = nil
    stalledAt = nil
  }

  /// The person chose another place, so sound there is new.
  public mutating func placeChosen() { heardTo = -.infinity }

  /// Whether the clock was found still and nothing has started it since.
  public var hasStopped: Bool { stoppedAt != nil }

  /// Whether the engine's word that it plays can be taken: not while its clock stands where it was
  /// found still.
  public func canPlay(at clock: Double) -> Bool {
    guard let stoppedAt else { return true }
    return clock.isFinite && clock != stoppedAt
  }

  /// The engine says it plays. A stall ends once a look finds that the clock goes on.
  public mutating func played() { clockMoves() }

  /// Whether silent sound has waited so long that nothing may start it by itself.
  public func hasGivenUp(at now: ContinuousClock.Instant) -> Bool {
    now - (silentSince ?? lastLook) >= Self.longestSilence
  }

  /// One look. `playing` says the player shows playing and nothing of its own, such as a seek,
  /// holds the clock. Without a network a stall cannot end, so its window waits.
  public mutating func look(
    clock: Double, playing: Bool, online: Bool, at now: ContinuousClock.Instant
  ) -> Verdict? {
    defer { lastLook = now }
    if playing {
      // An unknown time is a clock that does not move.
      let place = clock.isFinite ? clock : -1
      lookDuringStall(at: place, online: online)
      if let lastClock, place != lastClock {
        // The looks are a second apart, so the end of the audio is known to a second.
        if place > heardTo + 1 {
          heardTo = place
          silentSince = nil
        }
        keepsTrying = true
        moved += 1
      }
      still = place == lastClock ? still + 1 : 0
      lastClock = place
      guard still >= Self.stillLooks else {
        guard moved == Self.steadyLooks else { return nil }
        tries = 0
        return .steady
      }
      clockMoves()
      stoppedAt = place
      stallBegan()
      return .clockStopped
    }
    lastClock = nil
    still = 0
    moved = 0
    silentSince = silentSince ?? lastLook
    guard !hasGivenUp(at: now) else { return .gaveUp }
    guard online else { return nil }
    if let left = reloadIn {
      reloadIn = left > 1 ? left - 1 : nil
      if left == 1 {
        tries += 1
        windowLeft = nil
      }
      return left > 1 ? nil : .reload
    }
    guard let left = windowLeft else { return nil }
    windowLeft = max(left - 1, 0)
    guard left <= 1 else { return nil }
    if !hasWindowEnded { tries += 1 }
    hasWindowEnded = true
    return .windowEnded
  }

  /// One look at a stall while the player shows playing: before it shows loading, or once the engine
  /// says it plays again.
  private mutating func lookDuringStall(at place: Double, online: Bool) {
    guard let left = windowLeft else { return }
    if place >= 0 {
      let from = stalledAt ?? place
      guard place - from < Self.soundAgain else {
        windowLeft = nil
        return
      }
      stalledAt = min(from, place)
    }
    if online { windowLeft = max(left - 1, 0) }
  }
}
