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
