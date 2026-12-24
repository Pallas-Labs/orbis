import Foundation
import OrbisKitTesting
import SwiftUI
import XCTest

@testable import Orbis
@testable import OrbisDesign
@testable import OrbisKit

/// What two screens draw, read from the real views (PAL-4333).
@MainActor
final class ScreenDrawingTests: XCTestCase {
  /// Now Playing is always dark, so its close button is light whatever the phone is set to.
  func testTheCloseButtonIsLightWhenThePhoneIsInLightMode() throws {
    let model = AppModel(settings: MemoryClientSettings())
    for scheme in [ColorScheme.light, .dark] {
      let renderer = ImageRenderer(
        content: NowPlayingScreen(model: model).frame(width: 390, height: 700)
          .environment(\.colorScheme, scheme))
      let image = try XCTUnwrap(renderer.cgImage)
      let strip = try XCTUnwrap(
        image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: 60)))
      XCTAssertGreaterThan(try brightest(strip), 150, "the close button is dark in \(scheme) mode")
    }
  }

  /// The brightest pixel, from 0 to 255.
  private func brightest(_ image: CGImage) throws -> UInt8 {
    var pixels = [UInt8](repeating: 0, count: image.width * image.height)
    let context = try XCTUnwrap(
      CGContext(
        data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8,
        bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue))
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return try XCTUnwrap(pixels.max())
  }

  #if os(iOS)
    /// The player's five controls stay apart at every text size, on a 375-point iPhone and on one
    /// whose display is zoomed to 320 (PAL-4381). A Mac has no text sizes to test.
    func testThePlayersControlsStayApartAtEveryTextSize() throws {
      let player = AudioPlayer(session: .init(start: { false }, end: {}))
      for page in [320.0, 375.0] {
        for size in DynamicTypeSize.allCases {
          let renderer = ImageRenderer(
            content: Transport(
              player: player, fallbackDuration: 30, prominentPlay: false, showsCueSkips: true
            )
            .frame(width: page - 48)
            .dynamicTypeSize(size))
          renderer.scale = 2
          let image = try XCTUnwrap(renderer.cgImage)
          // The row is at the bottom, and its middle is less than 60 points up.
          let row = try XCTUnwrap(
            image.cropping(
              to: CGRect(x: 0, y: image.height - 120, width: image.width, height: 120)))
          let picture = XCTAttachment(image: UIImage(cgImage: image))
          picture.name = "transport-\(Int(page))-\(size)"
          picture.lifetime = .keepAlways
          add(picture)
          XCTAssertEqual(try glyphs(row), 5, "\(size) on a page \(page) points wide")
        }
      }
    }

    /// How many shapes stand side by side with an empty column between them.
    private func glyphs(_ image: CGImage) throws -> Int {
      var alpha = [UInt8](repeating: 0, count: image.width * image.height)
      let context = try XCTUnwrap(
        CGContext(
          data: &alpha, width: image.width, height: image.height, bitsPerComponent: 8,
          bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
          bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue))
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      let isDrawn = (0..<image.width).map { x in
        (0..<image.height).contains { alpha[$0 * image.width + x] > 20 }
      }
      return isDrawn.indices.filter { isDrawn[$0] && ($0 == 0 || !isDrawn[$0 - 1]) }.count
    }
  #endif

  func testATracklistThatHasNotBeenReadIsLoadingAndNotForRefresh() {
    XCTAssertTrue(TracklistSection.isReading(nil, saved: .ready))
    XCTAssertFalse(TracklistSection.isReading(Tracklist(state: .ready, cues: []), saved: .ready))
    XCTAssertFalse(TracklistSection.isReading(nil, saved: .none))
    XCTAssertFalse(TracklistSection.isReading(nil, saved: .failed))
  }

  #if os(macOS)
    /// "Saving" is drawn only when a change takes about a second, so a quick one flashes no box
    /// (PAL-4392).
    func testSavingWaitsForASecond() throws {
      let model = AppModel(settings: MemoryClientSettings())
      let view = NSHostingView(rootView: Color.white.setChangeStatus(model))
      let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.borderless],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = view
      window.orderBack(nil)
      defer { window.close() }
      func picture() throws -> Data {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.tiffRepresentation)
      }
      RunLoop.main.run(until: .now + 0.2)
      let idle = try picture()

      model.isWorkingOnSet = true
      let start = Date.now
      var changed: TimeInterval?
      while changed == nil, Date.now.timeIntervalSince(start) < 10 {
        RunLoop.main.run(until: .now + 0.02)
        if try picture() != idle { changed = Date.now.timeIntervalSince(start) }
      }
      XCTAssertGreaterThan(try XCTUnwrap(changed, "Saving never showed"), 0.9)
    }

    /// The space at the bottom of a Set's page changes as the mini player comes and goes. For a
    /// moment it holds the mini player and the room kept for it, and a hero that shrank then moved
    /// the page by 4 points (PAL-4451). The sizes are those of an iPhone 17 Pro.
    func testASetsPageStaysPutWhenTheSpaceAtItsBottomChanges() throws {
      let probe = PageProbe()
      let window = show(probe, width: 402, height: 758)
      defer { window.close() }
      let top = try XCTUnwrap(probe.controlsTop, "the page never drew its controls")

      for bottom in [203.0, 147, 83, 139] {
        probe.bottom = bottom
        RunLoop.main.run(until: .now + 0.3)
        XCTAssertEqual(try XCTUnwrap(probe.controlsTop), top, accuracy: 0.5, "\(bottom) at the bottom")
      }
    }

    /// On an iPhone 17 Pro on its side the bars leave little height. The controls still end a margin
    /// above the mini player there (PAL-4451). The Mac's letters are smaller, so the margin counts.
    func testTheMiniPlayerClearsTheControlsOfASetsPageOnItsSide() throws {
      let probe = PageProbe()
      probe.bottom = 120
      let window = show(probe, width: 874, height: 324)
      defer { window.close() }
      let top = try XCTUnwrap(probe.controlsTop, "the page never drew its controls")
      XCTAssertLessThanOrEqual(top + ProbedPage.controlsHeight + 16, 324 - probe.bottom)
    }

    private func show(_ probe: PageProbe, width: CGFloat, height: CGFloat) -> NSWindow {
      let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(rootView: ProbedPage(probe: probe))
      window.orderBack(nil)
      RunLoop.main.run(until: .now + 0.3)
      return window
    }

    /// Up Next with 300 Sets builds the rows on the screen, not all 300. Each row that is built reads
    /// its own cover into memory, so the covers in memory count the rows.
    func testUpNextBuildsOnlyTheRowsOnTheScreen() async throws {
      let folder = FileManager.default.temporaryDirectory.appending(
        path: "up-next-\(UUID())", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: folder) }
      let covers = (0..<300).map { folder.appending(path: "\($0).png") }
      let picture = try XCTUnwrap(
        ImageRenderer(content: Color.blue.frame(width: 8, height: 8)).cgImage)
      let file = try XCTUnwrap(
        NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:]))
      for cover in covers { try file.write(to: cover) }

      let sets = covers.enumerated().map { index, cover in
        Fixtures.savedSet(title: "Set \(index)", tags: [], downloadState: "ready")
          .replacingOccurrences(of: "\"id\":\"1\"", with: "\"id\":\"\(index)\"")
          .replacingOccurrences(
            of: "\"artworkUrl\":null", with: "\"artworkUrl\":\"\(cover.absoluteString)\"")
      }
      let queue = "{\"queue\":{\"activeSetId\":\"0\",\"entries\":[\(sets.joined(separator: ","))]}}"
      let model = AppModel(
        client: OrbisClient(
          address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
          session: StubProtocol.session(status: 200, body: queue)),
        settings: MemoryClientSettings())
      await model.loadQueue()

      func built(atLeast count: Int, _ description: String) -> XCTNSPredicateExpectation {
        let rows = NSPredicate { _, _ in
          MainActor.assumeIsolated {
            covers.count { ArtworkImages.shared.image($0) != nil } >= count
          }
        }
        let expectation = XCTNSPredicateExpectation(predicate: rows, object: nil)
        expectation.expectationDescription = description
        return expectation
      }
      let some = built(atLeast: 3, "the rows on the screen are built")
      let most = built(atLeast: 100, "rows far below the screen are built")
      most.isInverted = true
      let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 390, height: 700), styleMask: [.borderless],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(rootView: QueueScreen(model: model))
      window.orderBack(nil)
      defer { window.close() }
      await fulfillment(of: [some], timeout: 10)
      await fulfillment(of: [most], timeout: 2)
      await ArtworkStore.shared.removeAll()
    }
  #endif
}

#if os(macOS)
  @MainActor @Observable
  private final class PageProbe {
    var bottom = 139.0
    @ObservationIgnored var controlsTop: CGFloat?
  }

  private struct ProbedPage: View {
    static let controlsHeight: CGFloat = 48
    let probe: PageProbe

    var body: some View {
      OrbisDesign.SetPage(title: "A long evening", source: "YouTube", creator: "Harbour") {
        Color.clear.frame(height: Self.controlsHeight)
          .onGeometryChange(for: CGFloat.self) {
            $0.frame(in: .global).minY
          } action: {
            probe.controlsTop = $0
          }
      }
      .safeAreaPadding(.bottom, probe.bottom)
    }
  }
#endif
