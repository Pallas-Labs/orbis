import SwiftUI

/// The colours of a cover without the cover: a few soft, dark patches, placed as they are in the
/// picture. White text reads on each of them, and nobody can tell which picture it was.
nonisolated struct ArtworkLight: Equatable, Sendable {
  static let columns = 4
  static let rows = 3

  /// Row by row, from the top left.
  let patches: [Patch]

  struct Patch: Equatable, Sendable {
    let l: Double
    let a: Double
    let b: Double

    var color: Color {
      let rgb = OKLab.srgb(l: l, a: a, b: b)
      return Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b)
    }
  }

  /// The brightest a patch gets. White at 60 percent still clears 4.5 to 1 on it.
  static let maxLightness = 0.34
  private static let minLightness = 0.13
  private static let maxChroma = 0.075

  /// A page with no artwork: near black, a little lighter toward the top, the same over the width.
  static let none = ArtworkLight(
    patches: [0.18, 0.15, 0.12].flatMap { l in
      Array(repeating: Patch(l: l, a: 0.001, b: -0.008), count: columns)
    })

  private init(patches: [Patch]) { self.patches = patches }

  init(cgImage: CGImage) {
    let pixels = ArtworkField.pixels(of: cgImage, width: Self.columns, height: Self.rows)
    guard pixels.count == Self.columns * Self.rows else {
      self = .none
      return
    }
    patches = pixels.enumerated().map { index, pixel in
      let lab = OKLab.from(srgb: pixel)
      // Darker toward the bottom, where the most text is.
      let fall = 1 - 0.3 * Double(index / Self.columns) / Double(Self.rows - 1)
      let l = (Self.minLightness + (Self.maxLightness - Self.minLightness) * min(lab.l, 1)) * fall
      let hue = atan2(lab.b, lab.a) * 180 / .pi
      // Dark yellow is olive to the eye, so yellow goes toward amber and is less strong.
      let yellow = max(0, 1 - abs(hue - 100) / (hue < 100 ? 40 : 25))
      let angle = (hue - 35 * yellow) * .pi / 180
      let chroma = min((lab.a * lab.a + lab.b * lab.b).squareRoot(), Self.maxChroma * (1 - 0.4 * yellow)) * fall
      return Patch(l: l, a: chroma * cos(angle), b: chroma * sin(angle))
    }
  }
}

/// The light behind a page, from a cover or from none. It changes slowly from one to the next, and
/// keeps the last until the next one has arrived.
public struct ArtworkLightField: View {
  private let url: URL?
  @State private var light: ArtworkLight?

  public init(url: URL?) { self.url = url }

  public var body: some View {
    let shown = url == nil ? .none : url.flatMap(ArtworkLightCache.shared.light(for:)) ?? light ?? .none
    MeshGradient(
      width: ArtworkLight.columns, height: ArtworkLight.rows, points: Self.points,
      colors: shown.patches.map(\.color), smoothsColors: true
    )
    // Not a movement, so Reduce Motion keeps it.
    .animation(.easeInOut(duration: 0.9), value: shown)
    .overlay { Self.grain.resizable(resizingMode: .tile) }
    .ignoresSafeArea()
    .accessibilityHidden(true)
    .task(id: url) {
      guard let url, let loaded = await ArtworkLightCache.shared.load(url), !Task.isCancelled else { return }
      light = loaded
    }
  }

  private static let points: [SIMD2<Float>] = (0..<ArtworkLight.rows).flatMap { row in
    (0..<ArtworkLight.columns).map { column in
      SIMD2(
        Float(column) / Float(ArtworkLight.columns - 1), Float(row) / Float(ArtworkLight.rows - 1))
    }
  }

  /// White specks of at most 2 percent, which break up the bands a dark gradient shows on a TV.
  private static let grain: Image = {
    let side = 256
    var random = SystemRandomNumberGenerator()
    // Premultiplied, so one value is both the white and its alpha.
    let bytes = (0..<side * side).flatMap { _ in
      Array(repeating: UInt8.random(in: 0...5, using: &random), count: 4)
    }
    guard let provider = CGDataProvider(data: Data(bytes) as CFData),
      let image = CGImage(
        width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { return Image(decorative: "") }
    return Image(decorative: image, scale: 2)
  }()
}

@MainActor private final class ArtworkLightCache {
  static let shared = ArtworkLightCache()
  private var lights: [URL: ArtworkLight] = [:]

  func light(for url: URL) -> ArtworkLight? { lights[url] }

  /// Nil when the image could not be read, so the next page that shows it tries again.
  func load(_ url: URL) async -> ArtworkLight? {
    if let known = lights[url] { return known }
    let light = await Self.read(url)
    lights[url] = light
    return light
  }

  @concurrent private static func read(_ url: URL) async -> ArtworkLight? {
    guard let (data, _) = try? await URLSession.shared.data(from: url),
      let image = ArtworkField.thumbnail(of: data)
    else { return nil }
    return ArtworkLight(cgImage: image)
  }
}
