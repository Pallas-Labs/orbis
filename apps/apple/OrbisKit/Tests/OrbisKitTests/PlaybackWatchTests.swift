import Testing

@testable import OrbisKit

/// The player drives `PlaybackWatch` once a second. `PlaybackRecoveryTests` in the app checks
/// the two together; these name the counts.
struct PlaybackWatchTests {
  /// A watch and the time it is told, one second further at each look.
  private struct Looks {
    var now = ContinuousClock.now
    var watch: PlaybackWatch
    init() { watch = PlaybackWatch(at: now) }
    mutating func look(clock: Double, playing: Bool, online: Bool) -> PlaybackWatch.Verdict? {
      now += .seconds(1)
      return watch.look(clock: clock, playing: playing, online: online, at: now)
    }
  }

  @Test func aClockThatStandsStillIsFoundOnTheThirdSecond() {
    var looks = Looks()
    let verdicts = (0..<4).map { _ in looks.look(clock: 30, playing: true, online: true) }
    #expect(verdicts == [nil, nil, nil, .clockStopped])
    #expect(!looks.watch.canPlay(at: 30))
    #expect(looks.watch.canPlay(at: 30.5))
  }

  @Test func aClockThatMovesIsNeverFound() {
    var looks = Looks()
    for second in 0..<100 {
      #expect(looks.look(clock: Double(second), playing: true, online: true) != .clockStopped)
    }
  }

  @Test func anUnknownClockDoesNotCountAsMoving() {
    var looks = Looks()
    let verdicts = (0..<4).map { _ in looks.look(clock: .nan, playing: true, online: true) }
    #expect(verdicts.last == .clockStopped)
    #expect(!looks.watch.canPlay(at: .nan))
    #expect(looks.watch.canPlay(at: 0))
  }

  @Test func aSeekStartsTheCountAgain() {
    var looks = Looks()
    for _ in 0..<3 { _ = looks.look(clock: 30, playing: true, online: true) }
    looks.watch.clockMoves()
    #expect(looks.look(clock: 30, playing: true, online: true) == nil)
    #expect(looks.watch.canPlay(at: 30))
  }

  @Test func aStallEndsItsWindowOnceAndSoundEndsTheStall() {
    var looks = Looks()
    #expect((0..<60).allSatisfy { _ in looks.look(clock: 30, playing: false, online: true) == nil })
    looks.watch.stallBegan()
    let verdicts = (0..<40).map { _ in looks.look(clock: 30, playing: false, online: true) }
    #expect(verdicts.firstIndex(of: .windowEnded) == PlaybackWatch.windowLooks - 1)
    #expect(verdicts.filter { $0 != nil }.count == 1)

    looks.watch.stallBegan()
    looks.watch.played()
    #expect((0..<40).allSatisfy { _ in looks.look(clock: 30, playing: false, online: true) == nil })
  }

  @Test func aStallAndAReloadWaitForTheNetwork() {
    var looks = Looks()
    looks.watch.stallBegan()
    #expect((0..<100).allSatisfy { _ in looks.look(clock: 30, playing: false, online: false) == nil })
    #expect((0..<19).allSatisfy { _ in looks.look(clock: 30, playing: false, online: true) == nil })
    #expect(looks.look(clock: 30, playing: false, online: true) == .windowEnded)

    looks.watch.reloadSoon()
    #expect((0..<100).allSatisfy { _ in looks.look(clock: 30, playing: false, online: false) == nil })
    #expect(looks.look(clock: 30, playing: false, online: true) == nil)
    #expect(looks.look(clock: 30, playing: false, online: true) == .reload)
  }

  @Test func aSilenceEndsAfterFiveMinutes() {
    for online in [true, false] {
      var looks = Looks()
      _ = looks.look(clock: 30, playing: true, online: true)
      let verdicts = (0..<400).map { _ in looks.look(clock: 30, playing: false, online: online) }
      #expect(verdicts.firstIndex(of: .gaveUp) == 299)
    }
  }

  @Test func aSuspendedAppGivesUpAtItsFirstLook() {
    for start in [{ $0.stallBegan() }, { $0.reloadSoon() }] as [(inout PlaybackWatch) -> Void] {
      for looksBefore in [0, 1, 10] {
        var looks = Looks()
        _ = looks.look(clock: 30, playing: true, online: true)
        start(&looks.watch)
        for _ in 0..<looksBefore { _ = looks.look(clock: 30, playing: false, online: false) }
        looks.now += .seconds(10 * 3600)
        #expect(looks.watch.hasGivenUp(at: looks.now))
        #expect(looks.look(clock: 30, playing: false, online: true) == .gaveUp)
      }
    }
  }

  @Test func soundStartsTheFiveMinutesAgain() {
    var looks = Looks()
    for _ in 0..<200 { _ = looks.look(clock: 30, playing: false, online: false) }
    for second in 0..<3 { _ = looks.look(clock: Double(30 + second), playing: true, online: true) }
    #expect((0..<299).allSatisfy { _ in looks.look(clock: 32, playing: false, online: false) == nil })
  }

  @Test func theTriesOfASetThatSoundedGrowApartUntilSoundHolds() {
    var looks = Looks()
    var place = 0.0
    func gaps(_ start: (inout PlaybackWatch) -> Void) -> [Int] {
      (0..<4).map { _ in
        start(&looks.watch)
        return (1...100).first { _ in looks.look(clock: place, playing: false, online: true) != nil } ?? 0
      }
    }
    func sound(_ seconds: Int) {
      for _ in 0..<seconds {
        place += 1
        _ = looks.look(clock: place, playing: true, online: true)
      }
    }
    #expect(gaps { $0.stallBegan() } == [20, 20, 20, 20])
    sound(31)
    #expect(gaps { $0.stallBegan() } == [20, 40, 60, 60])
    // A few seconds of sound end the silence, and the next try is no sooner for them.
    sound(5)
    #expect(gaps { $0.reloadSoon() }.first == 32)
    sound(31)
    #expect(gaps { $0.reloadSoon() } == [2, 4, 8, 16])
  }

  @Test func soundThatHoldsIsSteadyOnce() {
    var looks = Looks()
    let verdicts = (0..<100).map { looks.look(clock: Double($0), playing: true, online: true) }
    #expect(verdicts.firstIndex(of: .steady) == PlaybackWatch.steadyLooks)
    #expect(verdicts.filter { $0 != nil }.count == 1)
  }

  /// A Set the queue started by itself waits longer each time, as one that has sounded does. One a
  /// person started keeps the short window, so they learn of the failure.
  @Test func aSetTheQueueStartedKeepsTryingBeforeItSounds() {
    func secondWindow(_ looks: inout Looks) -> Int? {
      looks.watch.reloadSoon()
      for _ in 0..<PlaybackWatch.reloadLooks { _ = looks.look(clock: 0, playing: false, online: true) }
      looks.watch.stallBegan()
      let verdicts = (0..<60).map { _ in looks.look(clock: 0, playing: false, online: true) }
      return verdicts.firstIndex(of: .windowEnded).map { $0 + 1 }
    }
    var person = Looks()
    var queue = Looks()
    queue.watch.keepTrying()
    #expect(!person.watch.keepsTrying && queue.watch.keepsTrying)
    #expect(secondWindow(&person) == PlaybackWatch.windowLooks)
    #expect(secondWindow(&queue) == 2 * PlaybackWatch.windowLooks)
  }
}
