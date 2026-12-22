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
}
