import Foundation
import OrbisKitTesting
import SwiftUI
import XCTest

@testable import Orbis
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
    /// Counts the pictures asked for: each row that is built asks for its own.
    private final class PictureRequests: URLProtocol {
      private static let lock = NSLock()
      nonisolated(unsafe) private static var paths: Set<String> = []
      nonisolated(unsafe) static var onRequest: (@Sendable (Int) -> Void)?

      static func reset() {
        lock.withLock { paths = [] }
        onRequest = nil
      }
      override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host() == "pictures.example.test"
      }
      override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
      override func startLoading() {
        let path = request.url?.path() ?? ""
        let count = Self.lock.withLock {
          Self.paths.insert(path)
          return Self.paths.count
        }
        Self.onRequest?(count)
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
      }
      override func stopLoading() {}
    }

    /// Up Next with 300 Sets builds the rows on the screen, not all 300.
    func testUpNextBuildsOnlyTheRowsOnTheScreen() async throws {
      let sets = (0..<300).map { index in
        Fixtures.savedSet(title: "Set \(index)", tags: [], downloadState: "ready")
          .replacingOccurrences(of: "\"id\":\"1\"", with: "\"id\":\"\(index)\"")
          .replacingOccurrences(
            of: "\"artworkUrl\":null",
            with: "\"artworkUrl\":\"https://pictures.example.test/\(index)\"")
      }
      let queue = "{\"queue\":{\"activeSetId\":\"0\",\"entries\":[\(sets.joined(separator: ","))]}}"
      let model = AppModel(
        client: OrbisClient(
          address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
          session: StubProtocol.session(status: 200, body: queue)),
        settings: MemoryClientSettings())
      await model.loadQueue()

      PictureRequests.reset()
      URLProtocol.registerClass(PictureRequests.self)
      defer { URLProtocol.unregisterClass(PictureRequests.self) }
      let some = expectation(description: "the rows on the screen are built")
      some.assertForOverFulfill = false
      let most = expectation(description: "rows far below the screen are built")
      most.assertForOverFulfill = false
      most.isInverted = true
      PictureRequests.onRequest = { count in
        if count >= 3 { some.fulfill() }
        if count >= 100 { most.fulfill() }
      }
      let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 390, height: 700), styleMask: [.borderless],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(rootView: QueueScreen(model: model))
      window.orderBack(nil)
      defer { window.close() }
      await fulfillment(of: [some], timeout: 10)
      await fulfillment(of: [most], timeout: 2)
    }
  #endif
}
