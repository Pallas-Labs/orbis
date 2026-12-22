import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// A Set's artwork, sharp to the edges of the screen, going dark and soft toward the words at the
  /// bottom. Square artwork is shown whole, on a blur of itself.
  struct TVArtworkBackdrop: View {
    let set: SavedSet

    var body: some View {
      Color.black
        .overlay {
          if let url = SetPresentation.pageArtwork(set) {
            CachedImage(url: url) { image in
              if self.set.hasSquareArtwork {
                filled(image)
                  .blur(radius: 60, opaque: true)
              } else {
                filled(image)
                  .overlay {
                    filled(image)
                      .blur(radius: 40, opaque: true)
                      .mask {
                        LinearGradient(
                          colors: [.clear, .black],
                          startPoint: UnitPoint(x: 0.5, y: 0.42), endPoint: UnitPoint(x: 0.5, y: 0.62))
                      }
                  }
              }
            } placeholder: {
              Color.orbis.paper
            }
          } else {
            TintGlow()
          }
        }
        .overlay {
          LinearGradient(
            stops: [
              .init(color: .black.opacity(0.35), location: 0),
              .init(color: .black.opacity(0.1), location: 0.25),
              .init(color: .black.opacity(0.75), location: 0.6),
              .init(color: .black.opacity(0.85), location: 1),
            ],
            startPoint: .top, endPoint: .bottom)
        }
        // Over the shade, which is for the words.
        .overlay(alignment: .topTrailing) {
          if self.set.hasSquareArtwork, let url = SetPresentation.pageArtwork(set) {
            CachedImage(url: url) { image in
              image.resizable().aspectRatio(contentMode: .fit)
                .clipShape(.rect(cornerRadius: Radius.cover))
            } placeholder: {
              Color.clear
            }
            .frame(width: 400, height: 400)
            .padding(.top, 140)
            .padding(.trailing, 80)
          }
        }
        .clipped()
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func filled(_ image: Image) -> some View {
      Color.clear
        .overlay { image.resizable().aspectRatio(contentMode: .fill) }
        .clipped()
    }
  }
#endif
