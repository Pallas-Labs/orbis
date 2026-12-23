import Foundation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// The rules this device searches by are the service's. The cases for tags are those of
/// `apps/server/src/auto-tags-http.test.ts`.
@MainActor
final class LibrarySearchTests: XCTestCase {
  private func set(
    _ id: String, title: String = "Untitled", clean: String? = nil, artists: String? = nil,
    creator: String? = nil, tags: [String] = [], autoTags: [String] = []
  ) -> SavedSet {
    var set = SavedSet(
      id: id, url: "https://www.youtube.com/watch?v=video\(id)", title: title, source: .youtube,
      tags: tags, createdAt: "2026-01-01T00:00:00.000Z", releasedAt: nil, creator: creator,
      artworkUrl: nil, artworkLargeUrl: nil, durationSeconds: nil, metadataState: "enriched",
      downloadState: "none", playlistIds: [], playbackPositionSeconds: 0, listenCount: 0,
      finishCount: 0, lastListenedAt: nil)
    set.cleanTitle = clean
    set.artistLine = artists
    set.autoTags = autoTags.map {
      AutoTag(
        id: $0, facet: .sound, name: $0, state: .applied, origin: AutoTag.Origin(rawValue: "model"))
    }
    return set
  }

  private func found(_ query: String, in library: [SavedSet]) -> String {
    LibrarySearch(library).sets(query).map(\.id).joined(separator: " ")
  }

  func testEachNameOfASetFindsIt() {
    let library = [
      set("1", title: "SIDE B - full set"), set("2", clean: "Harbour Sessions"),
      set("3", artists: "Mira Vale b2b Édith"), set("4", creator: "Tape Shop"),
    ]
    XCTAssertEqual(found("side b", in: library), "1")
    XCTAssertEqual(found("harbour", in: library), "2")
    XCTAssertEqual(found("MIRA VALE", in: library), "3")
    XCTAssertEqual(found("édith", in: library), "3")
    XCTAssertEqual(found("tape shop", in: library), "4")
    XCTAssertEqual(found("watch?v=video2", in: library), "2", "a Source Link finds its Set")
    // As on the service: names keep their accents and their words' order.
    XCTAssertEqual(found("edith", in: library), "")
    XCTAssertEqual(found("vale mira", in: library), "")
    XCTAssertEqual(found("%", in: library), "")
    XCTAssertEqual(found(" ", in: library), "")
  }

  func testAnAutomaticTagMatchesFromTheStartOfAWord() {
    let library = [
      set("1", autoTags: ["Warehouse"]), set("2", autoTags: ["Deep house"]),
      set("3", title: "House music"), set("4", autoTags: ["Drum & Bass", "Édith"]),
    ]
    XCTAssertEqual(found("house", in: library), "3 2", "a name before a tag")
    XCTAssertEqual(found("deep HOUSE", in: library), "2")
    XCTAssertEqual(found("ware", in: library), "1")
    XCTAssertEqual(found("drum and b", in: library), "4")
    XCTAssertEqual(found("edith", in: library), "4", "a tag needs no accent")
  }

  func testAPersonsOwnTagFindsItsSetsLast() {
    let library = [set("1", tags: ["warehouse"]), set("2", title: "Warehouse"), set("3")]
    XCTAssertEqual(found("house", in: library), "2 1", "as the Tags above the results match")
  }

  func testOnlyACutSearchSaysSo() async throws {
    for (status, notice) in [(200, nil), (503, "Could not search the rest of your library")] {
      let body = "{\"sets\":[\(Fixtures.savedSet(title: "Night ferry", tags: []))]}"
      let model = AppModel(
        client: OrbisClient(
          address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
          session: StubProtocol.session(status: status, body: body)),
        settings: MemoryClientSettings())
      model.library = .loaded([set("1", title: "Night ferry")])
      model.searchQuery = "night"
      model.searchDevice()
      XCTAssertNil(model.searchNotice)
      XCTAssertFalse(model.hasAskedSearch)
      await model.runSearch()
      XCTAssertEqual(model.searchNotice, notice)
      XCTAssertTrue(model.hasAskedSearch)
      model.clearSearch()
      XCTAssertNil(model.searchNotice)
    }
  }
}
