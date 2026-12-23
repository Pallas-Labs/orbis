#if os(iOS)
  import OrbisKitTesting
  import SwiftUI
  import UIKit
  import XCTest

  @testable import Orbis
  @testable import OrbisKit

  /// Draws the player's page at six sizes and four text sizes, for the pictures of PAL-4381. Not for main.
  @MainActor
  final class TmpPageTests: XCTestCase {
    func testPages() async throws {
      let cues =
        #"[{"position":0,"startSeconds":0,"artist":"First Artist","title":"First Cue"},"#
        + #"{"position":1,"startSeconds":300,"artist":"Second Artist and Friends","title":"Second Cue (Extended Remix)"},"#
        + #"{"position":2,"startSeconds":900,"artist":"Third Artist","title":"Third Cue"}]"#
      let set = Fixtures.savedSet(title: "Recorded set for large text", tags: [], downloadState: "ready")
        .replacingOccurrences(of: "\"downloadState\"", with: "\"tracklistState\":\"ready\",\"downloadState\"")
      let client = OrbisClient(
        address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
        session: StubProtocol.session(responder: { request in
          let path = request.url?.path() ?? ""
          if path.hasSuffix("tracklist") { return (200, "{\"state\":\"ready\",\"cues\":\(cues)}") }
          return (200, "{\"sets\":[\(set)]}")
        }))
      let model = AppModel(client: client, settings: MemoryClientSettings())
      await model.loadLibrary()
      await model.loadTracklist("1")
      let saved = try XCTUnwrap(model.savedSet("1"))
      let pages: [(String, CGSize, UIUserInterfaceSizeClass)] = [
        ("402", CGSize(width: 402, height: 778), .regular), ("375", CGSize(width: 375, height: 637), .regular),
        ("320", CGSize(width: 320, height: 538), .regular), ("side874", CGSize(width: 750, height: 381), .compact),
        ("side667", CGSize(width: 667, height: 375), .compact), ("side568", CGSize(width: 568, height: 320), .compact),
      ]
      let sizes: [(String, UIContentSizeCategory)] = [
        ("L", .large), ("XXXL", .extraExtraExtraLarge), ("AX1", .accessibilityMedium),
        ("AX5", .accessibilityExtraExtraExtraLarge),
      ]
      model.audioPlayer.play(
        set: saved, baseURL: URL(string: "https://orbis.example.test")!, token: "t", autoplay: false)
      model.audioPlayer.setCues(model.tracklists["1"]?.cues ?? [])
      // The audio cannot be read, so every page also shows that it did not play.
      let failed = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          MainActor.assumeIsolated {
            if case .failed = model.audioPlayer.state { true } else { false }
          }
        }, object: nil)
      _ = await XCTWaiter().fulfillment(of: [failed], timeout: 30)
      for panel in [nil, NowPlayingPanel.tracklist] {
        for (page, size, height) in pages {
          for (name, category) in sizes {
            model.nowPlayingPanel = panel
            let host = UIHostingController(rootView: NowPlayingScreen(model: model))
            host.safeAreaRegions = []
            host.traitOverrides.preferredContentSizeCategory = category
            host.traitOverrides.verticalSizeClass = height
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
            window.rootViewController = host
            window.isHidden = false
            window.layoutIfNeeded()
            let image = await settled(window)
            window.isHidden = true
            let picture = XCTAttachment(image: image)
            picture.name = "page-\(page)-\(panel == nil ? "artwork" : "tracklist")-\(name)"
            picture.lifetime = .keepAlways
            add(picture)
          }
        }
      }
    }

    /// The page once three pictures of it in a row are the same.
    private func settled(_ window: UIWindow) async -> UIImage {
      var last: Data?
      var same = 0
      var image = UIImage()
      for _ in 0..<60 where same < 2 {
        await Task.yield()
        image = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
          window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let data = image.pngData()
        same = data == last ? same + 1 : 0
        last = data
      }
      return image
    }
  }
#endif
