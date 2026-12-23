import OrbisDesign
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

@MainActor
final class AddToPlaylistTests: XCTestCase {
  private let playlists = [
    Playlist(id: "b", name: "bass trap bangers", setCount: 3),
    Playlist(id: "a", name: "August - 26", setCount: 12),
    Playlist(id: "s", name: "September - 26", setCount: 7),
  ]

  func testNameSortsTheWayFinderDoes() {
    XCTAssertEqual(PlaylistChoices.sorted(playlists, by: .name).map(\.id), ["a", "b", "s"])
  }

  func testTheLastPlaylistAddedToLeadsTheRecentsOnce() {
    XCTAssertEqual(PlaylistChoices.remembering("s", in: ["a", "s", "b"]), ["s", "a", "b"])
    XCTAssertEqual(PlaylistChoices.remembering("n", in: []), ["n"])
    XCTAssertEqual(
      PlaylistChoices.remembering("n", in: ["a", "b", "c"], limit: 2), ["n", "a"])
  }

  /// The folder shows what its page opens on: the Playlist's own first Sets, once they are known.
  func testAFolderShowsItsFirstSetsInThePlaylistsOrder() throws {
    let sets = try (1...5).map { index in
      let json = Fixtures.savedSet(title: "Set \(index)", tags: [])
        .replacingOccurrences(of: "\"id\":\"1\"", with: "\"id\":\"\(index)\"")
        .replacingOccurrences(
          of: "\"playlistIds\":[]", with: "\"playlistIds\":\(index == 5 ? "[]" : "[\"p\"]")"
        )
        .replacingOccurrences(
          of: "\"artworkUrl\":null", with: "\"artworkUrl\":\"https://pictures.example.test/\(index)\"")
      return try JSONDecoder().decode(SavedSet.self, from: Data(json.utf8))
    }
    let shown = { (order: [String: [String]]) in
      AppModel.folderCovers(sets, order: order)["p"]?.map { $0.url?.lastPathComponent }
    }
    XCTAssertEqual(shown([:]), ["1", "2", "3"], "Library order until the members are known")
    XCTAssertEqual(shown(["p": ["4", "2", "1", "3"]]), ["4", "2", "1"])
    XCTAssertEqual(
      shown(["p": ["5", "4"]]), ["4", "1", "2"], "a Set taken out goes, and one put in elsewhere shows")
  }

  /// Without it, a Playlist whose Sets have no artwork looks like an empty one.
  func testASetWithNoArtworkGivesItsFolderTheToneOfItsRow() throws {
    let json = Fixtures.savedSet(title: "No picture", tags: [])
      .replacingOccurrences(of: "\"playlistIds\":[]", with: "\"playlistIds\":[\"p\"]")
    let set = try JSONDecoder().decode(SavedSet.self, from: Data(json.utf8))
    XCTAssertEqual(
      AppModel.folderCovers([set], order: [:])["p"],
      [Cover(url: nil, seed: SetPresentation.row(set).title)])
  }
}
