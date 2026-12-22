import Testing

@testable import OrbisKit

/// The player drives `PlaybackWatch` once a second. `PlaybackRecoveryTests` in the app checks
/// the two together; these name the counts.
struct PlaybackWatchTests {
  @Test func aClockThatStandsStillIsFoundOnTheThirdSecond() {
    var watch = PlaybackWatch()
    let verdicts = (0..<4).map { _ in watch.look(clock: 30, playing: true, online: true) }
    #expect(verdicts == [nil, nil, nil, .clockStopped])
    #expect(!watch.canPlay(at: 30))
    #expect(watch.canPlay(at: 30.5))
  }

  @Test func aClockThatMovesIsNeverFound() {
    var watch = PlaybackWatch()
    for second in 0..<100 {
      #expect(watch.look(clock: Double(second), playing: true, online: true) != .clockStopped)
    }
  }

  @Test func anUnknownClockDoesNotCountAsMoving() {
    var watch = PlaybackWatch()
    let verdicts = (0..<4).map { _ in watch.look(clock: .nan, playing: true, online: true) }
    #expect(verdicts.last == .clockStopped)
    #expect(!watch.canPlay(at: .nan))
    #expect(watch.canPlay(at: 0))
  }

  @Test func aSeekStartsTheCountAgain() {
    var watch = PlaybackWatch()
    for _ in 0..<3 { _ = watch.look(clock: 30, playing: true, online: true) }
    watch.clockMoves()
    #expect(watch.look(clock: 30, playing: true, online: true) == nil)
    #expect(watch.canPlay(at: 30))
  }

  @Test func aStallEndsItsWindowOnceAndSoundEndsTheStall() {
    var watch = PlaybackWatch()
    #expect((0..<60).allSatisfy { _ in watch.look(clock: 30, playing: false, online: true) == nil })
    watch.stallBegan()
    let verdicts = (0..<40).map { _ in watch.look(clock: 30, playing: false, online: true) }
    #expect(verdicts.firstIndex(of: .windowEnded) == PlaybackWatch.windowLooks - 1)
    #expect(verdicts.filter { $0 != nil }.count == 1)

    watch.stallBegan()
    watch.played()
    #expect((0..<40).allSatisfy { _ in watch.look(clock: 30, playing: false, online: true) == nil })
  }

  @Test func aStallAndAReloadWaitForTheNetwork() {
    var watch = PlaybackWatch()
    watch.stallBegan()
    #expect((0..<100).allSatisfy { _ in watch.look(clock: 30, playing: false, online: false) == nil })
    #expect((0..<19).allSatisfy { _ in watch.look(clock: 30, playing: false, online: true) == nil })
    #expect(watch.look(clock: 30, playing: false, online: true) == .windowEnded)

    watch.reloadSoon()
    #expect((0..<100).allSatisfy { _ in watch.look(clock: 30, playing: false, online: false) == nil })
    #expect(watch.look(clock: 30, playing: false, online: true) == nil)
    #expect(watch.look(clock: 30, playing: false, online: true) == .reload)
  }

  @Test func theWaitForTheNetworkEnds() {
    var watch = PlaybackWatch()
    watch.reloadSoon()
    let verdicts = (0..<400).map { _ in watch.look(clock: 30, playing: false, online: false) }
    #expect(verdicts.firstIndex(of: .networkGone) == PlaybackWatch.offlineLooks - 1)
    #expect(verdicts.filter { $0 != nil }.count == 1)
  }

  @Test func soundThatHoldsIsSteadyOnce() {
    var watch = PlaybackWatch()
    let verdicts = (0..<100).map { watch.look(clock: Double($0), playing: true, online: true) }
    #expect(verdicts.firstIndex(of: .steady) == PlaybackWatch.steadyLooks)
    #expect(verdicts.filter { $0 != nil }.count == 1)
  }
}
