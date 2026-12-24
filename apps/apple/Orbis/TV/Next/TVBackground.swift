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
      /// Where the page's words begin, as a part of the screen's height. The picture goes into the
      /// light behind them.
      var words = 0.44
      /// Whether the picture goes as the page scrolls.
      var scrolls = false
    }

    /// The page that leaves goes at once, and the system brings the next one in. The system would let the
    /// old one go more slowly, and two titles would lie over each other.
    static let going = Animation.easeIn(duration: 0.12)
    /// What the background does beside the system's fade of the new page.
    static let coming = Animation.easeOut(duration: 0.3)
    /// The opacity of something nobody should see but the remote must still reach. UIKit passes over a
    /// view below 0.01, and 0.01 itself is a little less than that once a layer holds it as a `Float`.
    static let unseen = 0.02

    struct Picture {
      let url: URL
      let scene: Scene
      let isShown: Bool
    }

    private struct Page {
      let id: UUID
      var scene: Scene
      var isGone = false
    }

    /// The pages that have appeared, the newest last. During a transition there are two, in either order
    /// of coming and going. The last to go stays in the list until the next change, so that its picture
    /// can fade.
    private var pages: [Page] = []
    private(set) var top: UUID?
    private(set) var scene = Scene()
    let asked = TVAskedPlay()
    /// How a change of the queue from a tile ended, for the line above the page.
    let queueWords: BriefWords
    /// How much of the picture Home shows, from 1 at the top of its page to 0.
    var homePicture = 1.0

    @MainActor init() { queueWords = BriefWords() }

    /// Each picture, and whether it belongs to the page on screen. One that two pages lead with is one
    /// picture, which stays.
    var pictures: [Picture] {
      pages.reduce(into: []) { pictures, page in
        guard let url = page.scene.picture else { return }
        let isShown = page.id == top
        if let same = pictures.firstIndex(where: { $0.url == url }) {
          if isShown { pictures[same] = Picture(url: url, scene: page.scene, isShown: true) }
        } else {
          pictures.append(Picture(url: url, scene: page.scene, isShown: isShown))
        }
      }
    }

    func show(_ id: UUID, _ scene: Scene) {
      pages.removeAll { $0.id == id || ($0.isGone && $0.id != top) }
      pages.append(Page(id: id, scene: scene))
      settle()
    }

    /// The same page shows something else. A page that is covered says so when it is back.
    func change(_ id: UUID, to scene: Scene) {
      guard let index = pages.firstIndex(where: { $0.id == id }) else { return }
      withAnimation(.easeInOut(duration: 0.6)) { pages[index].scene = scene }
      settle()
    }

    func hide(_ id: UUID) {
      guard let index = pages.firstIndex(where: { $0.id == id }) else { return }
      pages[index].isGone = true
      settle()
    }

    private func settle() {
      // With none left, all stays as it was until the next page comes.
      guard let last = pages.last(where: { !$0.isGone }) else { return }
      top = last.id
      scene = last.scene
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
      let url = stage.scene.light
      let shown = url.map { ArtworkLightCache.shared.light(for: $0) ?? light } ?? .plain
      ZStack {
        ArtworkLightField(shown)
          // As long as the change of pages, or one page would lie in the light of the other. Not a
          // movement, so Reduce Motion keeps it.
          .animation(TVStage.coming, value: shown)
        if showsPicture {
          ForEach(stage.pictures, id: \.url) { picture in
            TVLeadPicture(
              url: picture.url, isSquare: picture.scene.isSquare, words: picture.scene.words,
              left: picture.scene.scrolls ? stage.homePicture : 1
            )
            .modifier(TVPictureFade(isShown: picture.isShown))
          }
        }
      }
      .task(id: url) {
        guard let url, let loaded = await ArtworkLightCache.shared.load(url), !Task.isCancelled
        else { return }
        light = loaded
      }
      .ignoresSafeArea()
      .accessibilityHidden(true)
    }
  }

  /// A Set's artwork: soft behind the tab bar, sharp under it, gone into the light behind the words.
  /// Square artwork is shown whole, at the right.
  private struct TVLeadPicture: View {
    let url: URL
    let isSquare: Bool
    let words: Double
    /// How much the scroll of its page leaves of it, from 0 to 1.
    let left: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var opacity: Double { reduceMotion ? left.rounded() : left }

    /// Where the picture is sharp: under the tab bar. A cover often has large words of its own, and
    /// nobody should read them cut in half behind the tabs.
    private static let sharp = LinearGradient(
      stops: [
        .init(color: .clear, location: 0.15),
        .init(color: .black.opacity(0.1), location: 0.18),
        .init(color: .black.opacity(0.45), location: 0.22),
        .init(color: .black.opacity(0.82), location: 0.27),
        .init(color: .black, location: 0.32),
      ],
      startPoint: .top, endPoint: .bottom)

    /// How strong the picture is over the light: less behind the tabs, less to the left, where the
    /// words are, and gone soon after they begin. Long slopes, so it has no edge anywhere.
    private var strength: some View {
      LinearGradient(
        stops: [
          .init(color: .black.opacity(0.38), location: 0),
          .init(color: .black.opacity(0.46), location: 0.1),
          .init(color: .black.opacity(0.6), location: 0.2),
          .init(color: .black.opacity(0.74), location: 0.28),
          .init(color: .black.opacity(0.8), location: 0.36),
        ],
        startPoint: .top, endPoint: .bottom
      )
      .mask {
        LinearGradient(
          stops: [
            .init(color: .black, location: 0),
            .init(color: .black.opacity(0.85), location: 0.33),
            .init(color: .black.opacity(0.35), location: 0.68),
            .init(color: .clear, location: 1),
          ],
          startPoint: UnitPoint(x: 0.5, y: words - 0.16), endPoint: UnitPoint(x: 0.5, y: words + 0.24))
      }
      .mask {
        EllipticalGradient(
          colors: [.black, .clear], center: UnitPoint(x: 0.72, y: 0.05),
          startRadiusFraction: 0.3, endRadiusFraction: 0.82)
      }
      // From Home to Now Playing the same picture stays, and only its end moves.
      .animation(TVStage.coming, value: words)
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
          ZStack {
            // Drawn small and once, so that a fade of the page moves a finished picture.
            image.resizable().aspectRatio(contentMode: .fill)
              .frame(width: 320, height: 180)
              .clipped()
              .blur(radius: 15, opaque: true)
              .drawingGroup()
              .scaleEffect(6)
            Color.clear
              .overlay { image.resizable().aspectRatio(contentMode: .fill) }
              .clipped()
              .mask { Self.sharp }
          }
          .mask { strength }
        }
      } placeholder: {
        Color.clear
      }
      .opacity(opacity)
      // The remote scrolls in steps, and a step of the scroll must not be one of the picture.
      .animation(.easeOut(duration: 0.3), value: opacity)
    }
  }

  /// A picture comes and goes with the words of its page.
  private struct TVPictureFade: ViewModifier {
    let isShown: Bool
    @State private var hasAppeared = false

    func body(content: Content) -> some View {
      let isVisible = isShown && hasAppeared
      content
        .opacity(isVisible ? 1 : 0)
        .animation(isVisible ? TVStage.coming : TVStage.going, value: isVisible)
        .onAppear { hasAppeared = true }
    }
  }

  private struct TVPage: ViewModifier {
    let scene: TVStage.Scene
    let saysFailure: Bool
    @Environment(TVStage.self) private var stage
    @State private var id = UUID()

    func body(content: Content) -> some View {
      let isTop = stage.top == id
      content
        .overlay(alignment: .topTrailing) {
          // On the page and not in what scrolls, so it is there wherever the remote is.
          if saysFailure, isTop, let words = stage.queueWords.words {
            TVPageLine(words: words, symbol: "checkmark.circle.fill")
              .offset(y: -20)
              .accessibilityIdentifier("queue-words")
          } else if saysFailure, let reason = stage.asked.line(above: id) {
            TVPlayFailure(reason: reason)
              .offset(y: -20)
          }
        }
        .animation(isTop ? nil : TVStage.going) {
          // Only this, or the page would slide its contents into place as it comes. Never 0: a press of
          // the remote right after a change of tabs would find nothing to go to.
          $0.opacity(isTop ? 1 : TVStage.unseen)
        }
        .onAppear { stage.show(id, scene) }
        .onDisappear { stage.hide(id) }
        .onChange(of: scene) { stage.change(id, to: scene) }
    }
  }

  extension View {
    /// Makes this a page of the TV: the page before it goes as it comes, and while it is on
    /// screen the background has the light of this Set's artwork, or of none, and the artwork itself
    /// where the page leads with it. `saysFailure` is false on a page with a place of its own for the
    /// reason a play failed.
    func tvPage(
      _ set: SavedSet?, leads: Bool = false, words: Double = 0.44, scrolls: Bool = false,
      saysFailure: Bool = true
    ) -> some View {
      modifier(
        TVPage(
          scene: TVStage.Scene(
            light: set.flatMap { ($0.artworkUrl ?? $0.artworkLargeUrl).flatMap(URL.init(string:)) },
            picture: leads ? set.flatMap(SetPresentation.pageArtwork) : nil,
            isSquare: set?.hasSquareArtwork ?? false,
            words: words,
            scrolls: scrolls),
          saysFailure: saysFailure))
    }
  }
#endif
