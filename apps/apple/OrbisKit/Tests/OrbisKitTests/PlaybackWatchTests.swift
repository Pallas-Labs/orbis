import Testing

@testable import OrbisKit

/// The player drives `PlaybackWatch` once a second. `PlaybackRecoveryTests` in the app checks
/// the two together; these name the counts.
struct PlaybackWatchTests {
  @Test func aClockThatStandsStillIsFoundOnTheThirdSecond() {
    var watch = PlaybackWatch()
    let verdicts = (0..<4).map { _ in watch.look(clock: 30, playing: true) }
    #expect(verdicts == [nil, nil, nil, .clockStopped])
    #expect(!watch.canPlay(at: 30))
    #expect(watch.canPlay(at: 30.5))
  }

  @Test func aClockThatMovesIsNeverFound() {
    var watch = PlaybackWatch()
    for second in 0..<100 {
      #expect(watch.look(clock: Double(second), playing: true) == nil)
    }
  }

  @Test func anUnknownClockDoesNotCountAsMoving() {
    var watch = PlaybackWatch()
    let verdicts = (0..<4).map { _ in watch.look(clock: .nan, playing: true) }
    #expect(verdicts.last == .clockStopped)
    #expect(!watch.canPlay(at: .nan))
    #expect(watch.canPlay(at: 0))
  }

  @Test func aSeekStartsTheCountAgain() {
    var watch = PlaybackWatch()
    for _ in 0..<3 { _ = watch.look(clock: 30, playing: true) }
    watch.clockMoves()
    #expect(watch.look(clock: 30, playing: true) == nil)
    #expect(watch.canPlay(at: 30))
  }

  @Test func aStallEndsItsWindowOnceAndSoundEndsTheStall() {
    var watch = PlaybackWatch()
    #expect((0..<60).allSatisfy { _ in watch.look(clock: 30, playing: false) == nil })
    watch.stallBegan()
    let verdicts = (0..<40).map { _ in watch.look(clock: 30, playing: false) }
    #expect(verdicts.firstIndex(of: .windowEnded) == PlaybackWatch.windowLooks - 1)
    #expect(verdicts.filter { $0 != nil }.count == 1)

    watch.stallBegan()
    watch.played()
    #expect((0..<40).allSatisfy { _ in watch.look(clock: 30, playing: false) == nil })
  }
}
