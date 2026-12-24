import Foundation
import Testing

@testable import Orbis
@testable import OrbisKit

/// What the Apple TV's page of a Set says of its Tracklist and of the place in it.
///
/// Ways it could fail:
/// - Half of the page stays empty for a Tracklist that is not there, or the page jumps a moment after
///   it opens because one was known but not read yet.
/// - The page talks of a Tracklist nobody asked for, or is silent to a person who did ask.
/// - A failed Play Next hides the place, which is still true.
/// - "Added to the queue" hides the track for the rest of the Set, or a second one goes too early.
/// - A Set nobody has played names its first track as the place, or one with untimed tracks a wrong one.
struct SetPlaceTests {
  private static func cue(_ position: Int, _ start: TimeInterval?, title: String = "T") throws -> Cue {
    let start = start.map { "\($0)" } ?? "null"
    let json =
      #"{"position":\#(position),"startSeconds":\#(start),"artist":"A","title":"\#(title)","appleMusicId":null,"artworkUrl":null}"#
    return try JSONDecoder().decode(Cue.self, from: Data(json.utf8))
  }

  @Test func onlyATracklistTakesHalfOfThePage() throws {
    let cues = [try Self.cue(0, 0)]
    #expect(SetPlace.hasTracklist(nil, saved: .ready))
    for saved in [TracklistState.pending, .none, .failed] {
      #expect(!SetPlace.hasTracklist(nil, saved: saved))
    }
    #expect(!SetPlace.hasTracklist(Tracklist(state: .ready, cues: []), saved: .ready))
    #expect(!SetPlace.hasTracklist(Tracklist(state: .failed, cues: []), saved: .ready))
    // The service keeps the tracks while it looks again.
    #expect(SetPlace.hasTracklist(Tracklist(state: .pending, cues: cues), saved: .pending))
  }

  @Test func theEndOfASearchIsForThePersonWhoAsked() {
    #expect(SetPlace.note(on: .pending, isAsking: false, hasAsked: false) == "Finding Tracklist…")
    #expect(SetPlace.note(on: .none, isAsking: false, hasAsked: false) == nil)
    #expect(SetPlace.note(on: .failed, isAsking: false, hasAsked: false) == nil)
    #expect(SetPlace.note(on: .none, isAsking: true, hasAsked: true) == "Finding Tracklist…")
    #expect(SetPlace.note(on: .none, isAsking: false, hasAsked: true) == "No Tracklist found")
    #expect(SetPlace.note(on: .failed, isAsking: false, hasAsked: true) == "Could not look for a Tracklist")
  }

  @Test func onlyAFailedPlayHidesThePlace() {
    let isHidden = SetPlace.failureTakesAll
    #expect(isHidden(true, true, false))
    // Play Next failed: the place is still true, whether the Set plays or is paused.
    #expect(!isHidden(false, true, false))
    #expect(!isHidden(false, true, true))
    // The person pressed Play again.
    #expect(!isHidden(true, true, true))
    // A download that failed has no place to keep.
    #expect(isHidden(false, false, false))
  }

  @Test func thePlaceIsInTheTrackThatHasBegun() throws {
    let cues = [try Self.cue(0, 0), try Self.cue(1, 12), try Self.cue(2, nil)]
    #expect(SetPlace.cue(at: 0, in: cues) == nil)
    #expect(SetPlace.cue(at: 11.9, in: cues)?.position == 0)
    #expect(SetPlace.cue(at: 12, in: cues)?.position == 1)
    #expect(SetPlace.cue(at: 5, in: []) == nil)
  }

  @Test func voiceOverHearsThePlaceAndTheTrack() {
    let place = SetPlace(line: "Low Tide · Mira Vale", elapsed: 60, length: 120)
    #expect(place.spoken == "1 minute of 2 minutes, Low Tide · Mira Vale")
    #expect(SetPlace(elapsed: 60).spoken == "1 minute")
    #expect(SetPlace(elapsed: 0, length: 120, isStill: true).spoken.isEmpty, "It has no place yet")
    #expect(SetPlace(line: "Finding Tracklist…", elapsed: 0, isStill: true).spoken == "Finding Tracklist…")
  }
}

/// A confirmation's time, with a clock that moves only when the test says so.
@MainActor
struct BriefWordsTests {
  @MainActor private final class Clock {
    private(set) var asked: [Duration] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func sleep(_ time: Duration) async {
      asked.append(time)
      await withCheckedContinuation { waiting.append($0) }
    }

    /// Returns once `count` waits have begun.
    func waits(_ count: Int) async {
      while waiting.count < count { await Task.yield() }
    }

    /// Ends the wait that began as number `index`.
    func end(_ index: Int) { waiting[index].resume() }
  }

  @Test func theyGoAfterFiveSeconds() async {
    let clock = Clock()
    let brief = BriefWords(sleep: clock.sleep)
    brief.say("Plays next")
    let first = Task { await brief.end() }
    await clock.waits(1)
    #expect(clock.asked == [.seconds(5)])
    #expect(brief.words == "Plays next")
    clock.end(0)
    await first.value
    #expect(brief.words == nil)
  }

  /// As the page's `.task` does: each turn cancels the wait before it.
  @Test func newWordsStartTheTimeAgain() async {
    let clock = Clock()
    let brief = BriefWords(sleep: clock.sleep)
    brief.say("Added to the queue")
    let turn = brief.turn
    let first = Task { await brief.end() }
    await clock.waits(1)
    brief.say("Added to the queue")
    #expect(brief.turn != turn, "The same words must have a turn of their own")
    first.cancel()
    let second = Task { await brief.end() }
    await clock.waits(2)
    clock.end(0)
    await first.value
    #expect(brief.words == "Added to the queue", "The time of the first words must not end the second")
    clock.end(1)
    await second.value
    #expect(brief.words == nil)
  }
}

#if os(tvOS)
  import SwiftUI

  @MainActor
  struct SetPlaceDrawingTests {
    private func draw(_ place: SetPlace?) throws -> CGImage {
      let renderer = ImageRenderer(content: TVSetPlace(place: place).frame(width: 600).background(.black))
      renderer.scale = 1
      return try #require(renderer.cgImage)
    }

    /// The brightest grey, from 0 to 255, in a small square on the bar's middle line.
    private func brightness(_ image: CGImage, at x: Int) throws -> UInt8 {
      let part = try #require(image.cropping(to: CGRect(x: x, y: image.height / 2 - 2, width: 4, height: 4)))
      var pixels = [UInt8](repeating: 0, count: 16)
      let context = try #require(
        CGContext(
          data: &pixels, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 4,
          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
      context.draw(part, in: CGRect(x: 0, y: 0, width: 4, height: 4))
      return pixels.max() ?? 0
    }

    @Test func itsRoomIsTheSameWhateverItShows() throws {
      let places: [SetPlace?] = [
        nil, SetPlace(elapsed: 0, length: 100, isStill: true), SetPlace(elapsed: 5),
        SetPlace(line: String(repeating: "A long name ", count: 20), elapsed: 50, length: 100),
      ]
      for place in places {
        let image = try draw(place)
        #expect(image.width == 600)
        #expect(image.height == Int(TVSetPlace.height))
      }
    }

    @Test func theBarIsFullUpToThePlace() throws {
      // The bar stays where it is when words come above it.
      for line in [nil, "A track"] {
        let image = try draw(SetPlace(line: line, elapsed: 50, length: 100))
        #expect(try brightness(image, at: 150) > 200)
        #expect(try brightness(image, at: 450) < 100)
      }
      let start = try draw(SetPlace(elapsed: 0, length: 100))
      #expect(try 20..<100 ~= brightness(start, at: 150))
      let unplayed = try draw(SetPlace(elapsed: 0, length: 100, isStill: true))
      #expect(try brightness(unplayed, at: 150) == 0, "A Set that was never played has no bar")
    }
  }
#endif
