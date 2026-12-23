import CoreGraphics
import Foundation

/// What a surface takes from a cover in place of the cover itself.
nonisolated public enum CoverLight: Sendable {
  /// `ArtworkWash`, under the dark text of a light page.
  case wash
  /// `ArtworkShade`, under the white text of a card.
  case shade

  /// The cover as twelve patches of light. That few already are its blur, so the grey a mixed
  /// cover averages to counts as dull.
  @MainActor func image(of cover: CGImage) -> CGImage? {
    let (width, height) = (4, 3)
    let pixels = ArtworkField.pixels(of: cover, width: width, height: height)
    guard !pixels.isEmpty else { return nil }
    let patches = pixels.map { self == .wash ? ArtworkWash.color($0) : ArtworkShade.color($0) }
    let bytes = patches.flatMap { pixel in
      [pixel.r, pixel.g, pixel.b, 1].map { UInt8(($0 * 255).rounded()) }
    }
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let provider = CGDataProvider(data: Data(bytes) as CFData)
    else { return nil }
    return CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
      space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }
}

/// The light a cover lends a light page: a tint of the paper in the cover's own hue, never a
/// mid-tone. A blurred cover laid over paper turns beige or grey, and dark text on it stops reading.
enum ArtworkWash {
  /// The lightness and the most chroma of the strongest tint. Every hue at both still gives the
  /// page's secondary text 4.5:1.
  static let lightness = 0.87
  static let maxChroma = 0.11
  /// Below the first chroma a colour is too dull to tint with and gives plain paper; from the
  /// second on it tints at full strength.
  static let dullness = 0.05...0.12

  static func color(_ pixel: (r: Double, g: Double, b: Double)) -> (r: Double, g: Double, b: Double) {
    let lab = OKLab.from(srgb: pixel)
    let chroma = (lab.a * lab.a + lab.b * lab.b).squareRoot()
    let reach = (chroma - dullness.lowerBound) / (dullness.upperBound - dullness.lowerBound)
    let strength = min(max(reach, 0), 1)
    let paper = GeneratedColor.paper.light
    guard strength > 0 else { return (r: paper.red, g: paper.green, b: paper.blue) }
    let paperLightness = OKLab.from(srgb: (r: paper.red, g: paper.green, b: paper.blue)).l
    let kept = strength * min(chroma, maxChroma) / chroma
    return OKLab.srgb(
      l: paperLightness + strength * (lightness - paperLightness), a: lab.a * kept, b: lab.b * kept)
  }
}

/// The light a cover lends a card that sets white text on it: the cover's own colours, darkened
/// where they are too bright for the text.
enum ArtworkShade {
  /// The lightness of the brightest shade. Every hue at it still gives white text at 70% opacity
  /// 4.5:1.
  static let lightness = 0.42

  static func color(_ pixel: (r: Double, g: Double, b: Double)) -> (r: Double, g: Double, b: Double) {
    let lab = OKLab.from(srgb: pixel)
    let kept = lightness / max(lab.l, lightness)
    return OKLab.srgb(l: lab.l * kept, a: lab.a * kept, b: lab.b * kept)
  }
}
