import SwiftUI

/// The artwork's own colours, blown up and blurred into a field of light behind a page.
///
/// Liquid Glass refracts what is under it, and a flat page gives it nothing to bend. The glow
/// is what the glass reads: a Set's picture, out of focus, so every control floating over it
/// takes that Set's colours. Dark is where it is strongest, the eclipse the icon draws; light
/// takes only a tint of the paper from it, and nothing from a dull cover.
public struct ArtworkGlow: View {
  public let url: URL?
  /// A smaller copy of the same picture, drawn while `url` loads. Blurred, the two look alike.
  public let standIn: URL?
  /// How much of the page the glow covers before it gives way to paper, from 0 to 1.
  public let reach: Double
  @Environment(\.colorScheme) private var colorScheme

  public init(url: URL?, standIn: URL? = nil, reach: Double = 1) {
    self.url = url
    self.standIn = standIn
    self.reach = reach
  }

  public var body: some View {
    GeometryReader { proxy in
      ZStack {
        Color.orbis.paper
        Group {
          if let url {
            CachedImage(url: url, standIn: standIn, light: colorScheme == .light ? .wash : nil) { image in
              image
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: proxy.size.width * 1.6, height: proxy.size.height * reach * 1.1)
                .blur(radius: 70, opaque: true)
                .saturation(colorScheme == .dark ? 1.5 : 1)
                .opacity(colorScheme == .dark ? 0.6 : 1)
                .frame(width: proxy.size.width, height: proxy.size.height * reach)
                .clipped()
            } placeholder: {
              Color.clear
            }
            // Each appearance holds an image of its own: the picture in dark, its wash in light.
            .id(colorScheme)
          } else {
            TintGlow()
          }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .mask {
          LinearGradient(
            stops: [
              .init(color: .black, location: 0),
              .init(color: .black, location: 0.45 * reach),
              .init(color: .clear, location: reach),
            ],
            startPoint: .top, endPoint: .bottom
          )
        }
        // A scrim the colour of the page, so text over the brightest artwork still reads.
        LinearGradient(
          colors: [Color.orbis.paper.opacity(0.15), Color.orbis.paper.opacity(0.55)],
          startPoint: .top, endPoint: .bottom
        )
      }
    }
    .ignoresSafeArea()
    .accessibilityHidden(true)
  }
}

/// A wash of the tint over the top of a page that has no artwork to take its light from, so the
/// glass on Search, Settings, or a Set without a picture still has colour to bend.
public struct TintGlow: View {
  public init() {}

  public var body: some View {
    RadialGradient(
      colors: [Color.orbis.tint.opacity(0.24), Color.orbis.tint.opacity(0.07), .clear],
      center: .top, startRadius: 0, endRadius: 440
    )
    .background(Color.orbis.paper)
    .ignoresSafeArea()
    .accessibilityHidden(true)
  }
}

#Preview("Glow and bars") {
  ZStack {
    ArtworkGlow(url: URL(string: "https://i.ytimg.com/vi/c0-hvjV2A5Y/hqdefault.jpg"), reach: 0.7)
    VStack(spacing: 20) {
      EqualizerBars(isPlaying: true).frame(height: 13)
      EqualizerBars(isPlaying: false).frame(height: 13)
      Button("Glass", systemImage: "play.fill") {}
        .buttonStyle(.glass)
    }
  }
  .preferredColorScheme(.dark)
}
