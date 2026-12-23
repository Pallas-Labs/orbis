import CoreGraphics
import Foundation
import Testing

@testable import OrbisDesign

@Suite struct ArtworkWashTests {
  typealias Pixel = (r: Double, g: Double, b: Double)
  private let paper = GeneratedColor.paper.light
  private let brown: Pixel = (r: 0.40, g: 0.33, b: 0.28)
  private let grey: Pixel = (r: 0.45, g: 0.45, b: 0.46)
  private let violet: Pixel = (r: 0.53, g: 0.28, b: 0.84)
  private let yellow: Pixel = (r: 0.91, g: 0.76, b: 0.07)
  private let red: Pixel = (r: 0.83, g: 0.12, b: 0.15)
  private let nearWhite: Pixel = (r: 0.96, g: 0.95, b: 0.93)
  private let nearBlack: Pixel = (r: 0.04, g: 0.04, b: 0.05)

  @Test func `a dull cover leaves plain paper`() {
    for pixel in [brown, grey, (r: 0, g: 0, b: 0), (r: 1, g: 1, b: 1)] {
      let wash = ArtworkWash.color(pixel)
      #expect(wash == (r: paper.red, g: paper.green, b: paper.blue), "\(pixel)")
    }
  }

  @Test func `a strong cover tints the paper in its own hue`() {
    for pixel in [violet, yellow] {
      let wash = ArtworkWash.color(pixel)
      #expect(ArtworkField.angularDistance(hue(wash), hue(pixel)) < 12, "\(pixel)")
      #expect(chroma(wash) > 0.07, "\(pixel)")
      #expect(OKLab.from(srgb: wash).l > 0.84, "\(pixel)")
    }
  }

  /// The secondary text is the lightest the page draws, so black text and the status bar read too.
  @Test func `secondary text clears 4.5 to 1 on the wash of any cover`() {
    let muted = GeneratedColor.muted.light
    let text = luminance((r: muted.red, g: muted.green, b: muted.blue)) + 0.05
    let steps = stride(from: 0.0, through: 1, by: 0.1)
    for r in steps {
      for g in steps {
        for b in steps {
          let ratio = (luminance(ArtworkWash.color((r: r, g: g, b: b))) + 0.05) / text
          #expect(ratio >= 4.5, "\(r) \(g) \(b)")
        }
      }
    }
  }

  /// The quietest text on a "Listening now" card is white at 70% opacity.
  @Test func `white text clears 4.5 to 1 on the shade of any cover`() {
    let steps = stride(from: 0.0, through: 1, by: 0.1)
    let range = steps.flatMap { r in steps.flatMap { g in steps.map { b in (r: r, g: g, b: b) } } }
    for pixel in [red, yellow, nearWhite, nearBlack] + range {
      let shade = ArtworkShade.color(pixel)
      let text = mix(shade, (r: 1, g: 1, b: 1), 0.7)
      #expect((luminance(text) + 0.05) / (luminance(shade) + 0.05) >= 4.5, "\(pixel)")
    }
  }

  @Test func `a shade keeps its cover's hue, and a dark cover as it is`() {
    for pixel in [red, yellow, violet] {
      #expect(ArtworkField.angularDistance(hue(ArtworkShade.color(pixel)), hue(pixel)) < 1, "\(pixel)")
    }
    let shade = ArtworkShade.color(nearBlack)
    #expect(abs(shade.r - nearBlack.r) < 0.001 && abs(shade.b - nearBlack.b) < 0.001)
  }

  /// Measured on the iPhone: where Home's caption stands, the page is half wash and half paper,
  /// and half of the cover's shadow reaches it.
  @Test func `Home's caption clears 4.5 to 1 in the shadow of its cover`() {
    let muted = GeneratedColor.muted.light
    let text = luminance((r: muted.red, g: muted.green, b: muted.blue)) + 0.05
    let plain = (r: paper.red, g: paper.green, b: paper.blue)
    for pixel in [red, yellow, nearWhite, nearBlack] {
      let page = mix(plain, ArtworkWash.color(pixel), 0.5)
      let shaded = mix(page, (r: 0, g: 0, b: 0), HeroShadow.opacity(dark: false) / 2)
      #expect((luminance(shaded) + 0.05) / text >= 4.5, "\(pixel)")
    }
  }

  /// `ListingLabel`, such as the Library's count. In dark, 0.37 of the cover is left at its height
  /// on an iPhone.
  @Test func `a quiet line clears 4.5 to 1 on a page lit by any cover`() {
    let light = luminance(rgb(GeneratedColor.quiet.light)) + 0.05
    let dark = luminance(rgb(GeneratedColor.quiet.dark)) + 0.05
    for pixel in [red, yellow, brown, (r: 1, g: 1, b: 1), (r: 0, g: 0, b: 0)] {
      #expect((luminance(ArtworkWash.color(pixel)) + 0.05) / light >= 4.5, "\(pixel) in light")
      let page = mix(rgb(GeneratedColor.paper.dark), pixel, 0.37)
      #expect(dark / (luminance(page) + 0.05) >= 4.5, "\(pixel) in dark")
    }
  }

  @Test func `a picture's wash keeps its colours in their places`() throws {
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(
      CGContext(
        data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 160, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 0.45, green: 0.45, blue: 0.46, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
    context.setFillColor(CGColor(srgbRed: 0.53, green: 0.28, blue: 0.84, alpha: 1))
    context.fill(CGRect(x: 0, y: 20, width: 40, height: 10))
    let cover = try #require(context.makeImage())
    let wash = try #require(CoverLight.wash.image(of: cover))
    let pixels = ArtworkField.pixels(of: wash, width: 4, height: 3)
    try #require(pixels.count == 12)
    #expect(chroma(pixels[1]) > 0.07, "the violet along the top stays at the top")
    #expect(chroma(pixels[9]) < 0.01, "the grey below it is paper")
  }

  private func rgb(_ color: P3) -> Pixel { (r: color.red, g: color.green, b: color.blue) }

  private func mix(_ under: Pixel, _ over: Pixel, _ opacity: Double) -> Pixel {
    func blend(_ a: Double, _ b: Double) -> Double { a + (b - a) * opacity }
    return (r: blend(under.r, over.r), g: blend(under.g, over.g), b: blend(under.b, over.b))
  }

  private func hue(_ pixel: Pixel) -> Double {
    let lab = OKLab.from(srgb: pixel)
    return atan2(lab.b, lab.a) * 180 / .pi
  }

  private func chroma(_ pixel: Pixel) -> Double {
    let lab = OKLab.from(srgb: pixel)
    return (lab.a * lab.a + lab.b * lab.b).squareRoot()
  }

  private func luminance(_ pixel: Pixel) -> Double {
    func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    return 0.2126 * linear(pixel.r) + 0.7152 * linear(pixel.g) + 0.0722 * linear(pixel.b)
  }
}
