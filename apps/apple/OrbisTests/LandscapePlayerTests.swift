#if os(iOS)
  import OrbisKitTesting
  import SwiftUI
  import UIKit
  import XCTest

  @testable import Orbis
  @testable import OrbisKit

  /// The player on an iPhone on its side, read from the page as drawn: two columns, with every control
  /// whole and on the page (PAL-4546). The audio cannot be read, so the page also shows the line for
  /// that, which leaves the controls the least room. The Tracklist is read upright too (PAL-4667).
  @MainActor
  final class LandscapePlayerTests: XCTestCase {
    func testThePlayerFitsOnItsSideAtEveryWidth() async throws {
      let model = try await failedPlayer()
      // The narrowest iPhone with its display zoomed, the same without, and a tall iPhone inside its
      // safe area.
      let pages = [
        CGSize(width: 568, height: 320), CGSize(width: 667, height: 375), CGSize(width: 750, height: 381),
      ]
      let sizes: [UIContentSizeCategory] = [
        .large, .extraExtraExtraLarge, .accessibilityExtraExtraExtraLarge,
      ]
      for page in pages {
        for size in sizes {
          var playRows: [Range<Int>] = []
          for panel in [nil, NowPlayingPanel.tracklist] {
            model.nowPlayingPanel = panel
            let name = "\(Int(page.width))-\(panel?.rawValue ?? "Artwork")-\(size.rawValue)"
            let drawn = try await drawnPage(model, page: page, size: size, name: "landscape-\(name)")
            let middle = Int(page.width / 2)
            let end = Int(page.width) - 20

            let bands = drawn.bands(columns: middle + 12..<end, rows: 0..<Int(page.height))
            let first = try XCTUnwrap(bands.first, name)
            let last = try XCTUnwrap(bands.last, name)
            XCTAssertGreaterThan(first.lowerBound, 0, "\(name): cut at the top")
            XCTAssertLessThan(last.upperBound, Int(page.height), "\(name): cut at the bottom")
            let bottomRow = drawn.shapes(columns: middle + 12..<end, rows: last)
            XCTAssertEqual(bottomRow.count, 3, "\(name): Tracklist, AirPlay and Up Next")
            // On, the Tracklist button is a full disc; off, it is a bare glyph.
            XCTAssertEqual(
              try XCTUnwrap(bottomRow.first).count >= 40, panel == .tracklist, "\(name): Tracklist on")
            playRows.append(
              try XCTUnwrap(
                bands.first {
                  $0.count >= 30 && drawn.shapes(columns: middle + 12..<end, rows: $0).count == 5
                }, "\(name): the skips and Play"))

            XCTAssertFalse(
              drawn.bands(columns: 24..<68, rows: 0..<44).isEmpty, "\(name): the close button")
            if panel == nil, size == .extraExtraExtraLarge {
              // The next track is the last white line on the left, under its time.
              let nextTrack = try XCTUnwrap(
                drawn.bands(columns: 24..<middle - 12, rows: 44..<Int(page.height), from: 250).last)
              XCTAssertGreaterThanOrEqual(
                drawn.reach(columns: 24..<middle - 12, rows: nextTrack, from: 250),
                width(of: "Second Artist", .subheadline, .semibold, at: size) - 8,
                "\(name): the next track's name")
            }
            if panel == .tracklist, size == .large, page.width == 750 {
              // Three tracks, each a name over its artist, and the second name takes two lines.
              let lines = drawn.bands(columns: 24..<middle - 12, rows: 44..<Int(page.height))
              XCTAssertGreaterThanOrEqual(lines.count, 6, "\(name): lines of the Tracklist")
            }
          }
          XCTAssertEqual(playRows.first, playRows.last, "the Tracklist moves Play at \(page) \(size)")
        }
      }
    }

    /// At the largest text sizes the Tracklist opens with the first line of the playing Cue's title
    /// whole and clear of the fade, also where the Cue is taller than the Tracklist.
    func testTheTracklistOpensAtThePlayingCuesTitle() async throws {
      let model = try await failedPlayer(startAt: 300)
      XCTAssertEqual(model.audioPlayer.currentCue?.position, 1)
      model.nowPlayingPanel = .tracklist
      let pages = [
        CGSize(width: 320, height: 538), CGSize(width: 375, height: 637), CGSize(width: 568, height: 320),
      ]
      for page in pages {
        for size in [UIContentSizeCategory.accessibilityExtraLarge, .accessibilityExtraExtraExtraLarge] {
          let name = "tracklist-\(Int(page.width))-\(size.rawValue)"
          let drawn = try await drawnPage(model, page: page, size: size, name: name)
          let columns = 24..<Int(page.width > page.height ? page.width / 2 - 12 : page.width - 24)
          // White at full strength: the Set's name in the header, then the playing Cue's title.
          let lines = drawn.bands(columns: columns, rows: 44..<Int(page.height), from: 250)
          let title = try XCTUnwrap(lines.dropFirst().first, name)
          XCTAssertGreaterThanOrEqual(
            title.count, Int(font(.largeTitle, .heavy, at: size).capHeight), "\(name): the line is cut")
          // The title is "Second Cue (Extended Remix)", and each later line has another width.
          let reach = drawn.reach(columns: columns, rows: title, from: 250)
          let firstLines = ["Second", "Second Cue"].map { width(of: $0, .largeTitle, .heavy, at: size) }
          XCTAssertTrue(
            firstLines.contains { abs($0 - reach) <= 8 },
            "\(name): \(reach) points wide, the first line is one of \(firstLines)")
        }
      }
    }

    private func font(
      _ style: UIFont.TextStyle, _ weight: UIFont.Weight, at size: UIContentSizeCategory
    ) -> UIFont {
      let traits = UITraitCollection(preferredContentSizeCategory: size)
      return .systemFont(
        ofSize: UIFont.preferredFont(forTextStyle: style, compatibleWith: traits).pointSize, weight: weight)
    }

    private func width(
      of words: String, _ style: UIFont.TextStyle, _ weight: UIFont.Weight, at size: UIContentSizeCategory
    ) -> Int {
      Int((words as NSString).size(withAttributes: [.font: font(style, weight, at: size)]).width)
    }

    /// A player with three Cues whose audio did not load.
    private func failedPlayer(startAt: TimeInterval = 0) async throws -> AppModel {
      let cues =
        #"[{"position":0,"startSeconds":0,"artist":"First Artist","title":"First Cue"},"#
        + #"{"position":1,"startSeconds":300,"artist":"Second Artist","title":"Second Cue (Extended Remix)"},"#
        + #"{"position":2,"startSeconds":900,"artist":"Third Artist","title":"Third Cue"}]"#
      let set = Fixtures.savedSet(title: "Recorded set on its side", tags: [], downloadState: "ready")
        .replacingOccurrences(of: "\"downloadState\"", with: "\"tracklistState\":\"ready\",\"downloadState\"")
      let address = try XCTUnwrap(URL(string: "https://orbis.example.test"))
      let client = OrbisClient(
        address: address, token: "token",
        session: StubProtocol.session(responder: { request in
          let path = request.url?.path() ?? ""
          if path.hasSuffix("tracklist") { return (200, "{\"state\":\"ready\",\"cues\":\(cues)}") }
          return (200, "{\"sets\":[\(set)]}")
        }))
      let model = AppModel(client: client, settings: MemoryClientSettings())
      await model.loadLibrary()
      await model.loadTracklist("1")
      let player = model.audioPlayer
      player.play(
        set: try XCTUnwrap(model.savedSet("1")), baseURL: address, token: "token", startAt: startAt,
        autoplay: false)
      player.setCues(try XCTUnwrap(model.tracklists["1"]).cues)
      let failed = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          MainActor.assumeIsolated {
            if case .failed = player.state { true } else { false }
          }
        }, object: nil)
      await fulfillment(of: [failed], timeout: 30)
      return model
    }

    /// The page once three pictures of it in a row are the same.
    private func drawnPage(
      _ model: AppModel, page: CGSize, size: UIContentSizeCategory, name: String
    ) async throws -> DrawnPage {
      let host = UIHostingController(rootView: NowPlayingScreen(model: model))
      host.safeAreaRegions = []
      host.traitOverrides.preferredContentSizeCategory = size
      let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
      let window = UIWindow(windowScene: scene)
      window.frame = CGRect(origin: .zero, size: page)
      window.rootViewController = host
      window.isHidden = false
      defer { window.isHidden = true }
      window.layoutIfNeeded()
      var image = UIImage()
      var last: Data?
      var same = 0
      for _ in 0..<60 where same < 2 {
        await Task.yield()
        image = UIGraphicsImageRenderer(size: page).image { _ in
          window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let data = image.pngData()
        same = data == last ? same + 1 : 0
        last = data
      }
      let picture = XCTAttachment(image: image)
      picture.name = name
      picture.lifetime = .keepAlways
      add(picture)
      return try DrawnPage(try XCTUnwrap(image.cgImage), page: page)
    }
  }

  /// Where a page is bright, in points: the player's words and glyphs are light on a dark page.
  private struct DrawnPage {
    private let brightness: [UInt8]
    private let width: Int

    init(_ image: CGImage, page: CGSize) throws {
      width = Int(page.width)
      let height = Int(page.height)
      let scale = image.width / width
      var pixels = [UInt8](repeating: 0, count: image.width * image.height)
      let context = try XCTUnwrap(
        CGContext(
          data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8,
          bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
          bitmapInfo: CGImageAlphaInfo.none.rawValue))
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      var brightest = [UInt8](repeating: 0, count: width * height)
      for y in 0..<height * scale {
        for x in 0..<width * scale {
          let point = y / scale * width + x / scale
          brightest[point] = max(brightest[point], pixels[y * image.width + x])
        }
      }
      brightness = brightest
    }

    /// The rows with something drawn in them, as runs with an empty row between them.
    func bands(columns: Range<Int>, rows: Range<Int>, from least: UInt8 = 71) -> [Range<Int>] {
      runs(rows) { row in columns.contains { brightness[row * width + $0] >= least } }
    }

    /// How far what is drawn in a band reaches from side to side.
    func reach(columns: Range<Int>, rows: Range<Int>, from least: UInt8) -> Int {
      let drawn = columns.filter { column in
        rows.contains { brightness[$0 * width + column] >= least }
      }
      return (drawn.last ?? 0) - (drawn.first ?? 0)
    }

    /// What stands side by side in a band. Parts less than four points apart are one glyph.
    func shapes(columns: Range<Int>, rows: Range<Int>) -> [Range<Int>] {
      runs(columns) { column in rows.contains { brightness[$0 * width + column] > 70 } }
        .reduce(into: []) { shapes, part in
          if let last = shapes.last, part.lowerBound - last.upperBound < 4 {
            shapes[shapes.count - 1] = last.lowerBound..<part.upperBound
          } else {
            shapes.append(part)
          }
        }
    }

    private func runs(_ range: Range<Int>, _ isDrawn: (Int) -> Bool) -> [Range<Int>] {
      range.reduce(into: []) { runs, index in
        guard isDrawn(index) else { return }
        if let last = runs.last, last.upperBound == index {
          runs[runs.count - 1] = last.lowerBound..<index + 1
        } else {
          runs.append(index..<index + 1)
        }
      }
    }
  }
#endif
