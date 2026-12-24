#if os(iOS)
  import CarPlay
  import OrbisDesign
  import OrbisKitTesting
  import XCTest

  @testable import Orbis
  @testable import OrbisKit

  /// What a row in the car shows. The simulator has no car screen, so these read the row itself.
  @MainActor
  final class CarPlayRowTests: XCTestCase {
    private func picture() -> Data {
      UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { context in
        UIColor.blue.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
      }
    }

    /// Hands a new row its cover from a scene that has drawn nothing yet, and waits for it.
    private func deliver(_ url: URL, to item: CPListItem) async -> Bool {
      let arrived = expectation(description: "the cover arrived")
      let artwork = CarPlayArtwork()
      artwork.apply(url, size: CPListItem.maximumImageSize) { image in
        item.setImage(image)
        arrived.fulfill()
      }
      return await XCTWaiter().fulfillment(of: [arrived], timeout: 5) == .completed
    }

    /// The address is a file that is then removed, so nothing answers for it the second time.
    func testARowDrawsAKeptCoverWithNoNetwork() async throws {
      let url = FileManager.default.temporaryDirectory.appending(path: "cover-\(UUID()).png")
      try picture().write(to: url)
      _ = try await ArtworkStore.shared.data(for: url)
      try FileManager.default.removeItem(at: url)

      let item = CPListItem(text: "Night session", detailText: nil, image: CarPlayArtwork.placeholder)
      let isDrawn = await deliver(url, to: item)

      XCTAssertTrue(isDrawn, "the row kept its placeholder")
      XCTAssertFalse(item.image === CarPlayArtwork.placeholder)
      ArtworkStore.shared.empty()
    }

    func testACoverTheNetworkLostArrivesLater() async throws {
      let url = FileManager.default.temporaryDirectory.appending(path: "cover-\(UUID()).png")
      defer { try? FileManager.default.removeItem(at: url) }
      let arrived = expectation(description: "the cover arrived")
      let artwork = CarPlayArtwork()
      artwork.apply(url, size: CPListItem.maximumImageSize) { _ in arrived.fulfill() }
      do {
        _ = try await ArtworkStore.shared.data(for: url)
        XCTFail("nothing is at the address yet")
      } catch {}

      try picture().write(to: url)
      await fulfillment(of: [arrived], timeout: 15)
      ArtworkStore.shared.empty()
    }
    // MARK: Progress and the mark

    private func set(_ id: String, heard: Int = 0, title: String = "Night session") -> SavedSet {
      SavedSet(
        id: id, url: "https://www.youtube.com/watch?v=abcdefghijk", title: title, source: .youtube,
        tags: [], createdAt: "2026-01-01T00:00:00.000Z", releasedAt: nil, creator: nil,
        artworkUrl: nil, artworkLargeUrl: nil, durationSeconds: 5400, metadataState: "enriched",
        downloadState: "ready", playlistIds: [], playbackPositionSeconds: heard, listenCount: 0,
        finishCount: 0, lastListenedAt: nil)
    }

    private func show(_ sets: [SavedSet], playing: String? = nil, in template: CPListTemplate) {
      let rows = sets.map { CarPlayRow.set($0, playingSetId: playing) { _, done in done() } }
      [CarPlaySection(rows: rows)].show(in: template, CarPlayArtwork())
    }

    private func items(_ template: CPListTemplate) -> [CPListItem] {
      template.sections.flatMap(\.items).compactMap { $0 as? CPListItem }
    }

    func testAHalfHeardSetShowsHowFarItGot() {
      let template = CPListTemplate(title: "Library", sections: [])
      show([set("new"), set("half", heard: 2700), set("done", heard: 5400)], in: template)

      XCTAssertEqual(items(template).map(\.playbackProgress), [0, 0.5, 1])
    }

    /// The template's own rows are the evidence that it was not filled again, which is what would
    /// send the driver's list back to its top.
    func testRowsThatChangeLeaveTheListWhereItIs() {
      let template = CPListTemplate(title: "Library", sections: [])
      show([set("1"), set("2")], in: template)
      let shown = items(template)

      show([set("1", heard: 2700, title: "Renamed"), set("2")], playing: "2", in: template)

      XCTAssertTrue(items(template).elementsEqual(shown) { $0 === $1 }, "the list was filled again")
      XCTAssertEqual(shown.map(\.text), ["Renamed", "Night session"])
      XCTAssertEqual(shown.map(\.playbackProgress), [0.5, 0])
      XCTAssertEqual(shown.map(\.isPlaying), [false, true])

      show([set("3"), set("1"), set("2")], in: template)
      XCTAssertEqual(items(template).count, 3)
    }

    func testTheMarkMovesOnceWithANewCue() async throws {
      let cues =
        #"[{"position":1,"startSeconds":0,"artist":"","title":"One"},"#
        + #"{"position":2,"startSeconds":300,"artist":"B","title":"Two"},"#
        + #"{"position":3,"artist":"","title":"Three"}]"#
      let address = try XCTUnwrap(URL(string: "https://orbis.example.test"))
      let model = AppModel(
        client: OrbisClient(
          address: address, token: "token",
          session: StubProtocol.session { _ in (200, #"{"state":"ready","cues":\#(cues)}"#) }),
        settings: MemoryClientSettings())
      await model.loadTracklist("1")
      let player = model.audioPlayer
      player.play(set: set("1"), baseURL: address, token: "token", autoplay: false)
      player.setCues(model.tracklists["1"]?.cues ?? [])
      let template = CPListTemplate(title: "Tracklist", sections: [])
      var redraws = 0
      func draw() {
        let catalog = withObservationTracking {
          CarPlayCatalog(model: model)
        } onChange: {
          MainActor.assumeIsolated { redraws += 1 }
        }
        [CarPlaySection.tracklist(of: "1", catalog.cues, current: catalog.currentCue) { _ in { $1() } }]
          .show(in: template, CarPlayArtwork())
      }
      draw()
      let shown = items(template)
      XCTAssertEqual(shown.map(\.isPlaying), [true, false, false])
      XCTAssertEqual(
        shown.map(\.detailText), ["0:00", "B · 5:00", nil], "an unknown artist leaves no gap")

      player.seek(to: 120)
      XCTAssertEqual(redraws, 0, "the clock redrew the car")
      player.seek(to: 310)
      XCTAssertEqual(redraws, 1)
      draw()

      XCTAssertEqual(shown.map(\.isPlaying), [false, true, false])
      XCTAssertTrue(items(template).elementsEqual(shown) { $0 === $1 }, "the list was filled again")
      player.stop()
    }
  }
#endif
