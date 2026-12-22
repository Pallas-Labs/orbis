import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// Which page is on screen and what the one background shows for it. A page names its scene with
  /// `tvPage` and draws nothing behind itself, so no background moves with a page.
  @Observable final class TVStage {
    struct Scene: Equatable {
      /// The small artwork, for the light.
      var light: URL?
      /// The page artwork, sharp over the light, on a page that leads with it.
      var picture: URL?
      var isSquare = false
      /// Whether the picture goes as the page scrolls.
      var scrolls = false
    }

    /// The pages that have appeared and not gone yet, the newest last. During a transition there are
    /// two, in either order of coming and going.
    private var pages: [(id: UUID, scene: Scene)] = []
    private(set) var scene = Scene()
    /// How much of the picture Home shows, from 1 at the top of its page to 0.
    var homePicture = 1.0

    var top: UUID? { pages.last?.id }

    func show(_ id: UUID, _ scene: Scene) {
      pages.removeAll { $0.id == id }
      pages.append((id, scene))
      self.scene = scene
    }

    /// The same page shows something else. A page that is covered says so when it is back.
    func change(_ id: UUID, to scene: Scene) {
      guard let index = pages.firstIndex(where: { $0.id == id }) else { return }
      pages[index].scene = scene
      if top == id { self.scene = scene }
    }

    func hide(_ id: UUID) {
      pages.removeAll { $0.id == id }
      // With none left, the light stays as it was until the next page comes.
      if let last = pages.last { scene = last.scene }
    }
  }

  /// The background itself, which `TVRoot` puts under the tabs and Up Next puts under its list.
  struct TVBackground: View {
    let stage: TVStage
    /// Up Next is a list over the player, so it takes the light alone.
    var showsPicture = true
    /// The last light that arrived, which stays until the next one has.
    @State private var light = ArtworkLight.plain

    var body: some View {
      let scene = stage.scene
      let shown = scene.light.map { ArtworkLightCache.shared.light(for: $0) ?? light } ?? .plain
      ZStack {
        ArtworkLightField(shown)
          // Not a movement, so Reduce Motion keeps it.
          .animation(.easeInOut(duration: 0.9), value: shown)
        if showsPicture, let picture = scene.picture {
          TVLeadPicture(stage: stage, url: picture, isSquare: scene.isSquare)
            .id(picture)
            .transition(.opacity)
        }
      }
      .animation(.easeInOut(duration: 0.6), value: scene)
      .task(id: scene.light) {
        guard let url = scene.light, let loaded = await ArtworkLightCache.shared.load(url), !Task.isCancelled
        else { return }
        light = loaded
      }
      .ignoresSafeArea()
      .accessibilityHidden(true)
    }
  }

  /// A Set's artwork, sharp from the top of the screen, gone into the light where the words begin.
  /// Square artwork is shown whole, at the right.
  private struct TVLeadPicture: View {
    let stage: TVStage
    let url: URL
    let isSquare: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var opacity: Double {
      guard stage.scene.scrolls else { return 1 }
      return reduceMotion ? stage.homePicture.rounded() : stage.homePicture
    }

    var body: some View {
      CachedImage(url: url) { image in
        if isSquare {
          image.resizable().aspectRatio(contentMode: .fit)
            .clipShape(.rect(cornerRadius: Radius.cover))
            .frame(width: 400, height: 400)
            .padding(.top, 140)
            .padding(.trailing, 80)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        } else {
          Color.clear
            .overlay { image.resizable().aspectRatio(contentMode: .fill) }
            .clipped()
            // For the tab bar.
            .overlay { LinearGradient(colors: [.black.opacity(0.45), .clear], startPoint: .top, endPoint: .center) }
            // Gone where the words are, at the lower left: a cover often has large words of its own.
            .mask {
              LinearGradient(
                stops: [.init(color: .black, location: 0.28), .init(color: .clear, location: 0.68)],
                startPoint: .top, endPoint: .bottom)
            }
            .mask {
              EllipticalGradient(
                stops: [.init(color: .black, location: 0.3), .init(color: .clear, location: 0.82)],
                center: UnitPoint(x: 0.72, y: 0.05), startRadiusFraction: 0, endRadiusFraction: 1)
            }
        }
      } placeholder: {
        Color.clear
      }
      .opacity(opacity)
      // The remote scrolls in steps, and a step of the scroll must not be one of the picture.
      .animation(.easeOut(duration: 0.3), value: opacity)
    }
  }

  private struct TVPage: ViewModifier {
    let scene: TVStage.Scene
    @Environment(TVStage.self) private var stage
    @State private var id = UUID()

    func body(content: Content) -> some View {
      let isTop = stage.top == id
      content
        // The system fades two pages over each other, and their words with them. So the old page goes
        // first and the new one comes after it. Not to 0, which would take the remote off a page.
        .animation(isTop ? .easeOut(duration: 0.2).delay(0.12) : .easeIn(duration: 0.12)) {
          // Only this, or the page would slide its contents into place as it comes.
          $0.opacity(isTop ? 1 : 0.01)
        }
        .onAppear { stage.show(id, scene) }
        .onDisappear { stage.hide(id) }
        .onChange(of: scene) { stage.change(id, to: scene) }
    }
  }

  extension View {
    /// Makes this a page of the TV: it comes after the page before it has gone, and while it is on
    /// screen the background has the light of this Set's artwork, or of none, and the artwork itself
    /// where the page leads with it.
    func tvPage(_ set: SavedSet?, leads: Bool = false, scrolls: Bool = false) -> some View {
      modifier(
        TVPage(
          scene: TVStage.Scene(
            light: set.flatMap { ($0.artworkUrl ?? $0.artworkLargeUrl).flatMap(URL.init(string:)) },
            picture: leads ? set.flatMap(SetPresentation.pageArtwork) : nil,
            isSquare: set?.hasSquareArtwork ?? false,
            scrolls: scrolls)))
    }
  }
#endif
