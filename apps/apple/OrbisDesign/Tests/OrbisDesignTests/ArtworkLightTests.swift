import SwiftUI
import Testing

@testable import OrbisDesign

@Suite struct ArtworkLightTests {
  @Test(arguments: [(1, 1, 1), (0, 0, 0), (1, 0.9, 0), (0, 1, 1), (1, 0, 0.4)] as [(CGFloat, CGFloat, CGFloat)])
  func `quiet white text reads on every patch of any cover`(r: CGFloat, g: CGFloat, b: CGFloat) throws {
    let light = ArtworkLight(cgImage: try Self.solid(CGColor(srgbRed: r, green: g, blue: b, alpha: 1)))
    for patch in light.patches + ArtworkLight.plain.patches {
      let color = patch.color.resolve(in: EnvironmentValues())
      let channels = [Double(color.linearRed), Double(color.linearGreen), Double(color.linearBlue)]
      let background = luma(channels)
      // White at 60 percent over the patch, mixed as the screen mixes it.
      let text = luma([color.red, color.green, color.blue].map { linear(0.6 + 0.4 * Double($0)) })
      #expect((text + 0.05) / (background + 0.05) >= 4.5)
    }
  }

  @Test func `a yellow cover gives amber, not olive`() throws {
    let light = ArtworkLight(cgImage: try Self.solid(CGColor(srgbRed: 1, green: 0.9, blue: 0, alpha: 1)))
    for patch in light.patches {
      let color = patch.color.resolve(in: EnvironmentValues())
      #expect(color.red > color.green * 1.25)
    }
  }

  private func luma(_ linear: [Double]) -> Double {
    0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
  }

  private func linear(_ value: Double) -> Double {
    value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
  }

  private static func solid(_ color: CGColor) throws -> CGImage {
    let context = try #require(
      CGContext(
        data: nil, width: 16, height: 9, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(color)
    context.fill(CGRect(x: 0, y: 0, width: 16, height: 9))
    return try #require(context.makeImage())
  }
}
