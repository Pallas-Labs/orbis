import OrbisDesign
import OrbisKit
import SwiftUI

/// Now Playing, laid out the way Apple Music lays out its own: the artwork, the title with its
/// menu, the seek bar and the transport, and a bottom row for the Tracklist, AirPlay and Up Next.
/// The Tracklist takes the artwork's place the way lyrics do, so the mix can be read and stepped
/// through without leaving the player. Always dark, on the artwork's colour. The screen follows
/// the player, and closes when it empties, with the last Set on it until it is gone.
///
/// Given room on both sides, as on an iPad or an unfolded iPhone Duo, the player shares the screen
/// with a panel that shows the Tracklist or Up Next: stacked when the window stands upright, side
/// by side when it lies on its side. What the panel shows is the model's, so a fold carries it to
/// the column, where the Tracklist is in the artwork's place and Up Next is a sheet.
struct NowPlayingScreen: View {
  @Bindable var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @State private var isRenaming = false
  /// The Set the page showed last, which it keeps while the sheet leaves an emptied player.
  @State private var lastSet: SavedSet?
  /// What the column showed before Up Next opened as a sheet, which closing the sheet goes back
  /// to.
  @State private var panelBeforeQueue: NowPlayingPanel?
  /// True when the window has room for the player and the panel together.
  @State private var isSplit = false
  /// True when that room lies side by side rather than stacked.
  @State private var isSideBySide = false
  /// The player column's width, which the artwork takes three quarters of in the split.
  @State private var playerWidth: CGFloat = 0
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  /// The title's first line and the first line of the Set's name under it.
  @ScaledMetric(relativeTo: .title3) private var titleHeight: CGFloat = 52

  var body: some View {
    let player = model.audioPlayer
    let set = model.playingSet ?? lastSet
    Group {
      if let set {
        // An emptied player's page leaves with the look it had, and nothing on it acts.
        content(set)
          .allowsHitTesting(player.currentSetId != nil)
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("now-playing")
          .accessibilityHidden(player.currentSetId == nil)
      } else {
        ContentUnavailableView {
          Label("Nothing playing", systemImage: "play.slash")
        } description: {
          Text("Play a set from your library.")
        }
        .accessibilityIdentifier("now-playing-empty")
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background { NowPlayingBackground(set: set) }
    #if os(iOS)
      .onGeometryChange(for: CGSize.self) {
        $0.size
      } action: {
        resize(to: $0)
      }
    #endif
    .setChangeStatus(model)
    .sheet(isPresented: isShowingQueue) {
      // Dark like the player it opens over, not the light of the app behind.
      QueueScreen(model: model).preferredColorScheme(.dark)
    }
    #if os(iOS)
      // The swipe down is invisible, so the chevron where a grabber would sit is the way out
      // anyone can see.
      // Side by side, the middle of the window is the fold, so the chevron tops the player.
      .overlay(alignment: isSideBySide ? .topLeading : .top) {
        closeButton(systemImage: "chevron.down").padding(.leading, isSideBySide ? 24 : 0)
      }
    #elseif os(macOS)
      // A Mac sheet has no grabber to pull down and no swipe, so Now Playing closes from a button
      // and from Escape.
      .overlay(alignment: .topLeading) { closeButton(systemImage: "xmark").padding(12) }
    #endif
    // Below the overlays, so the close button is as light as the rest when the phone is not dark.
    .environment(\.colorScheme, .dark)
    .accessibilityAction(.escape) { dismiss() }
    .onChange(of: model.playingSet, initial: true) { _, set in
      if let set { lastSet = set }
    }
    .onChange(of: player.currentSetId) { _, id in
      if id == nil { dismiss() }
    }
  }

  /// The height the close button takes at the top, which the column starts below.
  private static let closeClearance: CGFloat = 44
  /// The artwork's widest in the column: about three quarters of a phone's width. At the column's
  /// full width a 16:9 picture crowds the page.
  private static let columnArtworkWidth: CGFloat = 296
  /// The space between the artwork, the title and the next track at the largest text sizes.
  private static let largeTextSpacing: CGFloat = 16
  /// The widest the player gets beside its panel, and the widest its artwork gets.
  private static let splitPlayerWidth: CGFloat = 420
  /// The shortest side a window needs for the player and the panel together.
  private static let splitMinimum: CGFloat = 600

  /// Three quarters of the player column in the split, at most 420 points.
  private var artworkWidth: CGFloat {
    isSplit ? min(Self.splitPlayerWidth, playerWidth * 0.75) : Self.columnArtworkWidth
  }

  private var isStacked: Bool { isSplit && !isSideBySide }

  /// The Tracklist takes the artwork's place in the column, and stays there under Up Next.
  private var showsTracklistInPlace: Bool {
    guard !isSplit else { return false }
    let panel = model.nowPlayingPanel == .upNext ? panelBeforeQueue : model.nowPlayingPanel
    return panel == .tracklist
  }

  /// Up Next is a sheet only in the column; in the split the panel shows it. The sheet waits for
  /// the first layout, which tells the two apart.
  private var isShowingQueue: Binding<Bool> {
    Binding(
      get: { playerWidth > 0 && !isSplit && model.nowPlayingPanel == .upNext },
      set: { isShown in
        guard !isShown, !isSplit, model.nowPlayingPanel == .upNext else { return }
        model.nowPlayingPanel = panelBeforeQueue
      })
  }

  /// What the panel shows: the model's choice, or else the Tracklist when the Set has one.
  private func shownPanel(cues: [Cue]) -> NowPlayingPanel {
    model.nowPlayingPanel ?? (cues.isEmpty ? .upNext : .tracklist)
  }

  /// Chooses the column or the split from the room the window gives, not from the device. A fold
  /// changes the layout at once: the window's own resize is the only motion, and the Up Next
  /// sheet closes without animation as the panel takes it.
  private func resize(to size: CGSize) {
    let split = min(size.width, size.height) >= Self.splitMinimum
    let beside = split && size.width > size.height
    guard split != isSplit || beside != isSideBySide else { return }
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      isSplit = split
      isSideBySide = beside
    }
  }

  private func closeButton(systemImage: String) -> some View {
    Button("Close", systemImage: systemImage) { dismiss() }
      .labelStyle(.iconOnly)
      .buttonStyle(.orbisIcon)
      .font(.title3)
      // Its own frame, not the page's: a reader's focus and a UI test's tap go to the middle of
      // the frame it reports.
      .frame(width: Self.closeClearance, height: Self.closeClearance)
      .contentShape([.interaction, .accessibility], .rect)
      .keyboardShortcut(.cancelAction)
      .accessibilityIdentifier("now-playing-close")
  }

  /// On a Mac the window is wide enough for the Tracklist to sit beside the player for the whole
  /// Set, where a phone swaps it in for the artwork.
  @ViewBuilder private func content(_ set: SavedSet) -> some View {
    let cues = model.tracklists[set.id]?.cues.filter { $0.startSeconds != nil } ?? []
    #if os(macOS)
      HStack(alignment: .top, spacing: 56) {
        playerColumn(set, cues: cues, showsTracklistInPlace: false)
          .frame(maxWidth: 560)
        if !cues.isEmpty {
          LyricsTracklist(model: model, set: set, cues: cues)
            .frame(maxWidth: .infinity)
            .padding(.top, 36)
        }
      }
      .padding(.horizontal, 32)
      .padding(.top, 24)
    #else
      let layout =
        isSideBySide
        ? AnyLayout(HStackLayout(alignment: .top, spacing: 8))
        : AnyLayout(VStackLayout(spacing: 16))
      // One tree in every pose: the layout changes around the player, so a fold keeps it.
      VStack(spacing: 0) {
        layout {
          playerColumn(
            set, cues: cues,
            showsTracklistInPlace: showsTracklistInPlace,
            includesBottomRow: !isStacked
          )
          .frame(maxWidth: isSideBySide ? Self.splitPlayerWidth + 48 : .infinity)
          .fixedSize(horizontal: false, vertical: isStacked)
          if isSplit {
            panel(set, cues: cues)
              .padding(.horizontal, isSideBySide ? 0 : 24)
              .padding(.trailing, isSideBySide ? 24 : 0)
              .padding(.top, isSideBySide ? Self.closeClearance : 0)
              .padding(.bottom, 12)
          }
        }
        if isStacked {
          bottomRow(cues: cues)
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
        }
      }
    #endif
  }

  /// The panel beside or under the player in the split: the Tracklist or Up Next, chosen from
  /// its segments or from the bottom row's buttons.
  private func panel(_ set: SavedSet, cues: [Cue]) -> some View {
    let shown = shownPanel(cues: cues)
    return VStack(spacing: 8) {
      Picker(
        "Show",
        selection: Binding(get: { shown }, set: { model.nowPlayingPanel = $0 })
      ) {
        ForEach(NowPlayingPanel.allCases) { panel in
          Text(panel.rawValue).tag(panel)
        }
      }
      .pickerStyle(.segmented)
      .accessibilityIdentifier("now-playing-panel-picker")
      switch shown {
      case .tracklist:
        if cues.isEmpty {
          ContentUnavailableView {
            Label("No Tracklist", systemImage: "quote.bubble")
          } description: {
            Text("This set has no Tracklist yet.")
          }
          .frame(maxHeight: .infinity)
        } else {
          LyricsTracklist(model: model, set: set, cues: cues)
        }
      case .upNext:
        QueueList(model: model, background: .clear)
          .accessibilityIdentifier("now-playing-up-next")
      }
    }
    .padding(12)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .background(.white.opacity(0.08), in: .rect(cornerRadius: 24))
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("now-playing-panel")
  }

  /// True in the column at the largest text sizes, where the page is taller than the screen. The
  /// controls keep their place there, so Play is always in reach, and what is above them scrolls.
  private var isLargeText: Bool { dynamicTypeSize.isAccessibilitySize && !isSplit }

  /// A phone on its side is too short for both at those sizes, so the controls stand beside the rest.
  private var standsControlsBeside: Bool { isLargeText && verticalSizeClass == .compact }

  private func playerColumn(
    _ set: SavedSet, cues: [Cue], showsTracklistInPlace: Bool, includesBottomRow: Bool = true
  ) -> some View {
    Group {
      if standsControlsBeside {
        HStack(alignment: .bottom, spacing: 24) {
          VStack(spacing: 0) {
            nowPlaying(set, cues: cues, showsTracklistInPlace: showsTracklistInPlace)
          }
          .frame(maxWidth: .infinity)
          VStack(spacing: 0) {
            controls(
              set, cues: cues, showsTracklistInPlace: showsTracklistInPlace,
              includesBottomRow: includesBottomRow)
          }
          .frame(maxWidth: .infinity)
        }
      } else {
        VStack(spacing: 0) {
          nowPlaying(set, cues: cues, showsTracklistInPlace: showsTracklistInPlace)
          controls(
            set, cues: cues, showsTracklistInPlace: showsTracklistInPlace,
            includesBottomRow: includesBottomRow)
        }
      }
    }
    .padding(.horizontal, 24)
    .padding(.bottom, includesBottomRow ? 12 : 0)
    .onGeometryChange(for: CGFloat.self) {
      $0.size.width - 48
    } action: {
      playerWidth = $0
    }
    .orbisAnimation(.cueChanged, value: model.nowPlayingPanel)
    .task(id: model.tracklistRead(set.id)) {
      if model.followsTracklist(set) { await model.loadTracklist(set.id) }
    }
  }

  /// The artwork and the title, or the Tracklist in their place.
  @ViewBuilder private func nowPlaying(
    _ set: SavedSet, cues: [Cue], showsTracklistInPlace: Bool
  ) -> some View {
    if showsTracklistInPlace, !cues.isEmpty {
      Button {
        model.nowPlayingPanel = nil
      } label: {
        HStack(spacing: 12) {
          Artwork(url: SetPresentation.pageArtwork(set), seed: set.title, size: .row)
          VStack(alignment: .leading, spacing: 1) {
            Text(set.shownName.title)
              .font(.headline)
              .lineLimit(1)
            Text(cues.count == 1 ? "1 track · tap one to jump" : "\(cues.count) tracks · tap one to jump")
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .lineLimit(isLargeText ? 1 : nil)
          }
          Spacer(minLength: 0)
        }
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityHint("Shows the artwork again")
      .padding(.top, Self.closeClearance)
      LyricsTracklist(model: model, set: set, cues: cues)
    } else if isLargeText {
      ScrollView {
        VStack(spacing: Self.largeTextSpacing) {
          artwork(set)
            .containerRelativeFrame(.vertical) { height, _ in largeTextArtworkHeight(page: height) }
          titleRow(set)
          nextCueBar(set, cues: cues)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
      }
      .modifier(ControlsFade())
      // As wide as the page, so its edge does not cut the menu's circle.
      .padding(.horizontal, -24)
      .padding(.top, Self.closeClearance)
    } else {
      Spacer(minLength: Self.closeClearance)
      artwork(set)
      Spacer(minLength: 28)
      titleRow(set)
    }
  }

  /// The artwork gives way to the words at the largest text sizes: it takes what the title and the
  /// start of the Set's name leave of the page above the fade, down to a strip.
  private func largeTextArtworkHeight(page: CGFloat) -> CGFloat {
    let left = page * ControlsFade.start - Self.largeTextSpacing - titleHeight
    return min(max(left, 56), Self.columnArtworkWidth * 9 / 16)
  }

  /// The artwork sits back while the Set is paused and steps forward when it plays, the way Apple
  /// Music's does: the state of the player, read from across the room.
  private func artwork(_ set: SavedSet) -> some View {
    let isPlaying = model.audioPlayer.shownState.wantsSound
    return Artwork(url: SetPresentation.pageArtwork(set), seed: set.title, size: .header)
      .frame(maxWidth: artworkWidth)
      // One radius: a blur that changes size is redrawn every frame of the step.
      .shadow(color: .black.opacity(0.45), radius: 20, y: 12)
      .scaleEffect(isPlaying ? 1 : 0.86)
      .orbisAnimation(.playbackToggled, value: isPlaying)
  }

  private func titleRow(_ set: SavedSet) -> some View {
    HStack(alignment: .center, spacing: 12) {
      TrackTitle(player: model.audioPlayer, set: set)
        .frame(maxWidth: .infinity, alignment: .leading)
      SetManagementSection(model: model, set: set, isRenaming: $isRenaming, style: .inline)
    }
  }

  /// The bar keeps its place while the Tracklist is read and after the last Cue, so the artwork
  /// and the controls stay where they are.
  private func nextCueBar(_ set: SavedSet, cues: [Cue]) -> some View {
    let holdsBar =
      !cues.isEmpty
      || TracklistSection.isReading(model.tracklists[set.id], saved: set.tracklistState)
    return ZStack {
      NextCueBar(player: model.audioPlayer) { model.nowPlayingPanel = .tracklist }
    }
    .frame(minHeight: holdsBar ? NextCueBar.height : 0)
  }

  /// The seek bar, the transport and the bottom row.
  @ViewBuilder private func controls(
    _ set: SavedSet, cues: [Cue], showsTracklistInPlace: Bool, includesBottomRow: Bool
  ) -> some View {
    let player = model.audioPlayer
    Transport(
      player: player,
      fallbackDuration: set.durationSeconds.map(TimeInterval.init),
      identifierPrefix: "now-playing",
      prominentPlay: false,
      showsCueSkips: true,
      cueStarts: cues.compactMap(\.startSeconds)
    )
    .padding(.top, standsControlsBeside ? Self.closeClearance : 20)
    if !showsTracklistInPlace, !isLargeText {
      nextCueBar(set, cues: cues)
        .padding(.top, 16)
    }
    if includesBottomRow {
      Spacer(minLength: 20)
      bottomRow(cues: cues)
    }
  }

  /// The Tracklist, AirPlay and Up Next. In the column, the Tracklist takes the artwork's place
  /// and Up Next opens a sheet; in the split, each chooses the panel's segment.
  private func bottomRow(cues: [Cue]) -> some View {
    let shown = shownPanel(cues: cues)
    let showsTracklist = isSplit ? shown == .tracklist : showsTracklistInPlace
    return HStack {
      #if os(iOS)
        Button("Tracklist", systemImage: showsTracklist ? "quote.bubble.fill" : "quote.bubble") {
          if isSplit {
            model.nowPlayingPanel = .tracklist
          } else {
            model.nowPlayingPanel = showsTracklist ? nil : .tracklist
          }
        }
        .disabled(cues.isEmpty)
        .accessibilityShowsLargeContentViewer()
        .accessibilityIdentifier("now-playing-tracklist")
        Spacer()
      #endif
      AirPlayButton()
      Spacer()
      Button("Up Next", systemImage: "list.bullet") {
        if !isSplit { panelBeforeQueue = model.nowPlayingPanel }
        model.nowPlayingPanel = .upNext
      }
      .accessibilityShowsLargeContentViewer()
      .accessibilityAddTraits(isSplit && shown == .upNext ? .isSelected : [])
      .accessibilityIdentifier("now-playing-queue")
    }
    .labelStyle(.iconOnly)
    .buttonStyle(.orbisIcon)
    .font(.title3)
    // Grows no further than a toolbar, like the transport.
    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    .padding(.horizontal, 12)
  }
}

/// Now Playing's backdrop: the artwork's glow, darkened toward the controls.
struct NowPlayingBackground: View {
  let set: SavedSet?

  var body: some View {
    ArtworkGlow(url: set.flatMap(SetPresentation.pageArtwork))
      .overlay(LinearGradient(colors: [.clear, .black.opacity(0.4)], startPoint: .center, endPoint: .bottom))
      .environment(\.colorScheme, .dark)
      .ignoresSafeArea()
  }
}

/// The title block. The track playing inside the mix leads when the Tracklist knows it, with the
/// Set's own name under it; without one the Set leads. Its own view because the Cue follows the
/// clock, and the rest of Now Playing should not redraw twice a second with it.
private struct TrackTitle: View {
  let player: AudioPlayer
  let set: SavedSet
  /// Stays in the title once the player empties, like the Set on the page.
  @State private var lastCue: Cue?

  var body: some View {
    let cue = player.currentSetId == nil ? lastCue : player.currentCue
    ZStack(alignment: .topLeading) {
      // A Cue takes the place that the Set's own lines had, so nothing moves when one arrives.
      setLines.hidden()
      if let cue {
        VStack(alignment: .leading, spacing: 2) {
          Text(cue.title)
            .font(.title3.weight(.bold))
            .lineLimit(1)
            .accessibilityLabel("\(cue.title) · \(cue.artist)")
            .accessibilityIdentifier("now-playing-cue")
          Text(set.shownName.title)
            .font(.title3)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .accessibilityLabel(set.shownName.title)
            .accessibilityIdentifier("now-playing-title")
        }
      } else {
        setLines
      }
    }
    .orbisAnimation(.cueChanged, value: cue?.position)
    .onChange(of: player.currentCue, initial: true) { _, cue in
      if player.currentSetId != nil { lastCue = cue }
    }
  }

  private var setLines: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(set.shownName.title)
        .font(.title3.weight(.bold))
        .lineLimit(2)
        .accessibilityIdentifier("now-playing-title")
      Text(set.shownName.byline ?? set.source.label)
        .font(.title3)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
  }
}

/// The track the mix moves into next and how long until it does. Tapping it opens the Tracklist.
private struct NextCueBar: View {
  let player: AudioPlayer
  let open: () -> Void

  static let height: CGFloat = 52
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    // At the largest text sizes the time stands over the name, and the name takes the lines it
    // needs: the bar scrolls with the artwork there.
    let isLarge = dynamicTypeSize.isAccessibilitySize
    let layout =
      isLarge
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
      : AnyLayout(HStackLayout(spacing: 12))
    if let next = player.nextCue, let start = next.startSeconds {
      Button(action: open) {
        HStack(spacing: 12) {
          layout {
            Text("Next in \(SetPresentation.timestamp(max(start - player.elapsed, 0)))")
              .font(.footnote.weight(.semibold))
              .monospacedDigit()
              .foregroundStyle(.secondary)
            Text("\(next.artist) — \(next.title)")
              .font(.subheadline.weight(.semibold))
              .multilineTextAlignment(.leading)
              .lineLimit(isLarge ? nil : 1)
          }
          Spacer(minLength: 0)
          Image(systemName: "chevron.right")
            .font(.footnote.weight(.bold))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, isLarge ? 12 : 0)
        .frame(minHeight: Self.height)
        .background(.white.opacity(0.12), in: .rect(cornerRadius: Radius.field))
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("now-playing-next-cue-bar")
    }
  }
}

/// The fade of a page that scrolls behind the player's controls, so that a line cut there reads as
/// more to scroll to.
private struct ControlsFade: ViewModifier {
  /// Where the fade starts, as a part of the page's height.
  static let start: CGFloat = 0.88
  var isAtTop = false

  func body(content: Content) -> some View {
    content.mask {
      LinearGradient(
        stops: [
          .init(color: isAtTop ? .clear : .black, location: 0), .init(color: .black, location: 0.08),
          .init(color: .black, location: Self.start), .init(color: .clear, location: 1),
        ],
        startPoint: .top, endPoint: .bottom
      )
    }
  }
}

/// The Tracklist the way Apple Music shows lyrics: one large line per track, the playing one bright,
/// the ones already heard dimmed, and the view scrolled to keep the playing one in sight. Tapping a
/// line plays from it.
private struct LyricsTracklist: View {
  @Bindable var model: AppModel
  let set: SavedSet
  let cues: [Cue]
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let player = model.audioPlayer
    let current = player.currentSetId == set.id ? player.currentCue?.position : nil
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 22) {
          ForEach(cues) { cue in
            let isCurrent = cue.position == current
            let isHeard = current.map { cue.position < $0 } ?? false
            Button {
              Task { await model.playCue(cue, in: set.id) }
            } label: {
              VStack(alignment: .leading, spacing: 4) {
                Text(cue.title)
                  .font(isCurrent ? .largeTitle.weight(.heavy) : .title.weight(.heavy))
                Text(
                  isCurrent
                    ? "\(cue.artist) · playing"
                    : "\(cue.artist) · \(cue.startSeconds.map(SetPresentation.timestamp) ?? "")"
                )
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
              }
              .opacity(isCurrent ? 1 : isHeard ? 0.4 : 0.65)
              .frame(maxWidth: .infinity, alignment: .leading)
              .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isCurrent ? .isSelected : [])
            .accessibilityIdentifier("now-playing-cue-\(cue.position)")
            .id(cue.position)
          }
        }
        .padding(.vertical, 24)
      }
      .scrollIndicators(.hidden)
      .modifier(ControlsFade(isAtTop: true))
      .onAppear { if let current { proxy.scrollTo(current, anchor: .center) } }
      .onChange(of: current) { _, position in
        guard let position else { return }
        if reduceMotion {
          proxy.scrollTo(position, anchor: .center)
        } else {
          withAnimation(.smooth) { proxy.scrollTo(position, anchor: .center) }
        }
      }
    }
  }
}
