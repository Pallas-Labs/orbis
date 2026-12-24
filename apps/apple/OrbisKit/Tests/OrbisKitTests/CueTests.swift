import Foundation
import Testing

@testable import OrbisKit

/// The words for a Cue. The artist can be unknown, and is then empty.
///
/// Ways it could fail:
/// - A line starts or ends with a separator.
/// - VoiceOver reads a pause where the artist would be.
struct CueTests {
  private func cue(artist: String) throws -> Cue {
    let json = #"{"position":0,"startSeconds":182,"artist":"\#(artist)","title":"Glass Harbour"}"#
    return try JSONDecoder().decode(Cue.self, from: Data(json.utf8))
  }

  @Test func aCueSaysItsTitleAndArtist() throws {
    let cue = try cue(artist: "Mira Holt")
    #expect(Cue.line([cue.artist, "3:02"]) == "Mira Holt · 3:02")
    #expect(Cue.line([cue.artist, cue.title], separator: " — ") == "Mira Holt — Glass Harbour")
    #expect(cue.spoken("starts at 3:02", nil) == "Glass Harbour, Mira Holt, starts at 3:02")
  }

  @Test func aCueWithoutAnArtistSaysItsTitleAlone() throws {
    let cue = try cue(artist: "")
    #expect(Cue.line([cue.artist, "3:02"]) == "3:02")
    #expect(Cue.line([cue.artist, nil]).isEmpty)
    #expect(Cue.line([cue.title, cue.artist]) == "Glass Harbour")
    #expect(Cue.line([cue.artist, cue.title], separator: " — ") == "Glass Harbour")
    #expect(cue.spoken() == "Glass Harbour")
    #expect(cue.spoken("starts at 3:02", nil) == "Glass Harbour, starts at 3:02")
  }
}
