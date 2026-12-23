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
  }
#endif
