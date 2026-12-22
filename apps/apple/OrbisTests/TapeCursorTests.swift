import Foundation
import Testing

@testable import Orbis
@testable import OrbisKit

/// Where the Apple TV's tape puts the remote's pick.
///
/// Ways it could fail:
/// - A track with no start time, or two at the same one, cuts a piece with no length.
/// - A press with nothing moved seeks back to where the press was, so the Set repeats a second.
/// - The middle of a long track is out of reach, because left and right only step by track.
/// - A hold or a swipe crosses a long Set too slowly, or is too fast to stop where a person wants.
/// - A press at the end finishes the Set.
struct TapeCursorTests {
  private static func cue(_ position: Int, _ start: TimeInterval?) throws -> Cue {
    let start = start.map { "\($0)" } ?? "null"
    let json =
      #"{"position":\#(position),"startSeconds":\#(start),"artist":"A","title":"T","appleMusicId":null,"artworkUrl":null}"#
    return try JSONDecoder().decode(Cue.self, from: Data(json.utf8))
  }

  private static func tracks(_ starts: [TimeInterval?], length: TimeInterval) throws -> [TapeTrack] {
    let cues = try starts.enumerated().map { try cue($0.offset, $0.element) }
    return TapeTrack.tracks(cues: cues, length: length)
  }

  private static func moves(
    _ directions: [TapeCursor.Direction], on tracks: [TapeTrack], from elapsed: TimeInterval,
    cursor: TapeCursor = TapeCursor()
  ) -> TapeCursor {
    var cursor = cursor
    for direction in directions { cursor.move(direction, tracks: tracks, elapsed: elapsed) }
    return cursor
  }

  @Test func tracksRunEndToEndAndNoneIsEmpty() throws {
    let tracks = try Self.tracks([300, 0, nil, 300, 900, 5_000], length: 1_200)
    #expect(tracks.map(\.start) == [0, 300, 900])
    #expect(tracks.map(\.end) == [300, 900, 1_200])
  }

  @Test func aStretchBeforeTheFirstTrackHasNoName() throws {
    let tracks = try Self.tracks([60, 600], length: 1_200)
    #expect(tracks.map(\.start) == [0, 60, 600])
    #expect(tracks.first?.cue == nil)
  }

  @Test func aSetWithNoTracklistIsOnePieceAndNoLengthIsNone() throws {
    #expect(try Self.tracks([], length: 60).map(\.end) == [60])
    #expect(try Self.tracks([0, 30], length: 0).isEmpty)
  }

  @Test func leftAndRightPickTracks() throws {
    let tracks = try Self.tracks([0, 300, 900], length: 1_200)
    #expect(Self.moves([.ahead], on: tracks, from: 100).pick == .track(300))
    #expect(Self.moves([.ahead, .ahead, .ahead], on: tracks, from: 100).pick == .track(900))
    #expect(Self.moves([.ahead, .back], on: tracks, from: 100).pick == .track(0))
    // Back is the start of this track, or the one before when this one has barely begun.
    #expect(Self.moves([.back], on: tracks, from: 400).pick == .track(300))
    #expect(Self.moves([.back], on: tracks, from: 302).pick == .track(0))
    #expect(Self.moves([.back], on: tracks, from: 1).pick == .track(0))
    // In the last track there is nothing ahead.
    #expect(Self.moves([.ahead], on: tracks, from: 1_000).pick == nil)
  }

  @Test func aPressGoesToThePickAndLetsGoOfIt() throws {
    let tracks = try Self.tracks([0, 300, 900], length: 1_200)
    var cursor = Self.moves([.ahead], on: tracks, from: 100)
    #expect(cursor.press(elapsed: 130) == 300)
    #expect(cursor.pick == nil)
  }

  @Test func aPressFirstReachesTheMiddleOfALongTrack() throws {
    let tracks = try Self.tracks([0, 300, 900], length: 1_200)
    var cursor = TapeCursor()
    #expect(cursor.press(elapsed: 400) == nil)
    #expect(cursor.pick == .time(400))
    cursor = Self.moves([.ahead, .ahead, .back], on: tracks, from: 405, cursor: cursor)
    #expect(cursor.pick == .time(410))
    #expect(cursor.press(elapsed: 408) == 410)
  }

  @Test func twoPressesWithNoMoveGoNowhere() {
    var cursor = TapeCursor()
    #expect(cursor.press(elapsed: 400) == nil)
    #expect(cursor.press(elapsed: 402) == nil)
    #expect(cursor.pick == nil)
  }

  @Test func withoutATracklistItMovesByTimeAndStaysInTheSet() throws {
    let tracks = try Self.tracks([], length: 60)
    #expect(Self.moves([.ahead], on: tracks, from: 20).pick == .time(30))
    #expect(Self.moves([.back, .back], on: tracks, from: 15).pick == .time(0))
    #expect(Self.moves(Array(repeating: .ahead, count: 9), on: tracks, from: 20).pick == .time(59))
  }

  @Test func aHoldReachesAnyPlaceFromTheMiddleInFiveSeconds() {
    for hours in [1.0, 2, 3, 6] {
      let length = hours * 3_600
      let held = 5 - TapeCursor.holdDelay
      #expect(TapeCursor.distance(heldFor: held, length: length) >= length / 2)
    }
  }

  @Test func aHoldStartsSlowAndSpeedsUp() {
    let length: TimeInterval = 2 * 3_600
    let places = [0, 0.5, 1, 2, 4].map { TapeCursor.distance(heldFor: $0, length: length) }
    #expect(places == [0, 56.25, 225, 900, 3_600])
  }

  @Test func aSwipeFollowsTheThumbAndAFastOneGoesFurther() {
    let length: TimeInterval = 2 * 3_600
    #expect(TapeCursor.distance(swiped: 1, speed: 4_000, length: length) == 3_600)
    #expect(TapeCursor.distance(swiped: -0.5, speed: 4_000, length: length) == -1_800)
    #expect(TapeCursor.distance(swiped: 0.1, speed: 50, length: length) == 18)
  }

  @Test func afterAHoldTheEdgesStepByTrackAgain() throws {
    let tracks = try Self.tracks([0, 300, 900], length: 1_200)
    var cursor = TapeCursor()
    cursor.moveTo(500, length: 1_200)
    #expect(Self.moves([.ahead], on: tracks, from: 100, cursor: cursor).pick == .track(900))
    #expect(Self.moves([.back], on: tracks, from: 100, cursor: cursor).pick == .track(300))
    #expect(cursor.press(elapsed: 100) == 500)
  }

  @Test func aHoldPastEitherEndStaysInTheSet() {
    var cursor = TapeCursor()
    cursor.moveTo(9_999, length: 1_200)
    #expect(cursor.pick == .time(1_199))
    cursor.moveTo(-50, length: 1_200)
    #expect(cursor.pick == .time(0))
  }
}
