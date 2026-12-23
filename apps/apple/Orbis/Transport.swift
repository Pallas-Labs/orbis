import OrbisDesign
import OrbisKit
import SwiftUI

/// The controls for the Set in the player: the seek bar, the clock, the skips, and Play.
///
/// Shared by the Set's page and the Now Playing screen, so the two never drift. The bar takes
/// the whole width on its own line, the way a music app lays it out: a Set runs an hour or
/// more, and every point of width is seconds of precision. The clock sits under its ends, and
/// the skips beside Play are the fine control the bar cannot give.
struct Transport: View {
  let player: AudioPlayer
  /// The Set's own length, for a bar drawn before the player has measured the audio.
  let fallbackDuration: TimeInterval?
  /// What a journey reads the controls by, so the page and Now Playing stay distinguishable.
  var identifierPrefix = "detail"
  var isCurrent = true
  var savedPosition: TimeInterval = 0
  var start: () -> Void = {}
  var leading: AnyView?
  var trailing: AnyView?
  /// Play as the tinted glass disc, or, on Now Playing, as a large plain glyph over the artwork's
  /// colour.
  var prominentPlay = true
  /// How much wider the plain glyph's round target is than the glyph.
  var playMargin: CGFloat = 28
  /// Previous and next track beside Play, the way a music player lays them out; the skips
  /// move outward. Only Now Playing asks for it.
  var showsCueSkips = false
  /// The skips and Play. Off on the Set's page, which carries its own Play and only needs the
  /// seek bar once the Set is in the player.
  var showsControls = true
  /// Where the Set's Cues start. Each one is a mark on the seek bar, so the shape of the mix
  /// is visible before it is heard.
  var cueStarts: [TimeInterval] = []

  private var isPlaying: Bool {
    isCurrent && player.shownState.wantsSound
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      PlaybackProgress(
        player: player,
        duration: (isCurrent ? player.duration : nil) ?? fallbackDuration,
        isCurrent: isCurrent,
        savedPosition: savedPosition,
        identifierPrefix: identifierPrefix,
        cueStarts: cueStarts
      )
      if showsControls {
        // The row grows no further than a toolbar's, so its five buttons never lie over each
        // other. The second is for a page too narrow for that, such as a zoomed display.
        ViewThatFits(in: .horizontal) {
          controls.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
          controls.dynamicTypeSize(...DynamicTypeSize.large)
        }
      }
      if isCurrent, case .failed(let message) = player.state {
        Text(message)
          .font(.orbis.detail)
          .modifier(ShrinksAtLargeText())
          .foregroundStyle(.secondary)
      }
    }
  }

  private var controls: some View {
    HStack {
      if showsCueSkips {
        backButton
        Spacer(minLength: 0)
        Button("Previous track", systemImage: "backward.fill") { player.skipToPreviousCue() }
          .modifier(CueSkipGlyph())
          .disabled(!isCurrent || cueStarts.isEmpty)
          .accessibilityShowsLargeContentViewer()
          .accessibilityIdentifier("\(identifierPrefix)-previous-cue")
        Spacer(minLength: 0)
        playButton
        Spacer(minLength: 0)
        Button("Next track", systemImage: "forward.fill") { player.skipToNextCue() }
          .modifier(CueSkipGlyph())
          .disabled(!isCurrent || player.nextCue == nil)
          .accessibilityShowsLargeContentViewer()
          .accessibilityIdentifier("\(identifierPrefix)-next-cue")
        Spacer(minLength: 0)
        forwardButton
      } else {
        slot(leading)
        Spacer()
        backButton
        Spacer()
        playButton
        Spacer()
        forwardButton
        Spacer()
        slot(trailing)
      }
    }
    .buttonStyle(.orbisIcon)
    .labelStyle(.iconOnly)
    .font(prominentPlay ? .title2 : .title3)
  }

  private var backButton: some View {
    Button("Back 15 seconds", systemImage: "gobackward.15") {
      player.skip(by: -AudioPlayer.skipBack)
    }
    .disabled(!isCurrent)
    .accessibilityShowsLargeContentViewer()
    .accessibilityIdentifier("\(identifierPrefix)-back")
  }

  private var forwardButton: some View {
    Button("Forward 30 seconds", systemImage: "goforward.30") {
      player.skip(by: AudioPlayer.skipAhead)
    }
    .disabled(!isCurrent)
    .accessibilityShowsLargeContentViewer()
    .accessibilityIdentifier("\(identifierPrefix)-forward")
  }

  private var playButton: some View {
    Button(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.fill" : "play.fill") {
      if !isCurrent {
        start()
      } else if isPlaying {
        player.pause()
      } else {
        player.resume()
      }
    }
    .orbisSymbolReplace()
    .playStyle(prominent: prominentPlay, margin: playMargin)
    .accessibilityShowsLargeContentViewer()
    .sensoryFeedback(.impact(weight: .medium), trigger: isPlaying)
    .accessibilityIdentifier("\(identifierPrefix)-play-toggle")
  }

  @ViewBuilder private func slot(_ control: AnyView?) -> some View {
    if let control {
      control.frame(width: 44, height: 44)
    } else {
      Color.clear.frame(width: 44, height: 44)
    }
  }
}

/// The seek bar and the clock for it, in their own view because the player publishes elapsed time
/// twice a second and SwiftUI redraws the body that read the value. From the page's own body that
/// was the whole page, tag chips and Playlist picker included, on every tick.
private struct PlaybackProgress: View {
  let player: AudioPlayer
  let duration: TimeInterval?
  let isCurrent: Bool
  let savedPosition: TimeInterval
  let identifierPrefix: String
  let cueStarts: [TimeInterval]

  /// Where the person's finger is on the bar while they drag. Nil is following the player.
  @State private var scrubPosition: TimeInterval?
  /// The width the thumb's centre travels, for the snap distance and the Cue marks.
  @State private var trackWidth: CGFloat = 0

  /// How far the thumb's centre sits in from each end of the bar: half the thumb's width, measured
  /// against the native tick marks on the iPhone 17 Pro simulator.
  private static let thumbInset: CGFloat = 19

  private var length: TimeInterval { duration ?? 0 }

  /// The Cues that draw a mark: the start and the end of the bar are not marks.
  private var marks: [TimeInterval] { cueStarts.filter { $0 > 0 && $0 < length } }

  /// The Cue the drag is near enough to land on. Nil away from every Cue, and when no drag is on.
  private var snappedCue: TimeInterval? {
    scrubPosition.flatMap {
      ScrubSnap.cue(near: $0, cueStarts: cueStarts, length: length, trackWidth: trackWidth)
    }
  }

  /// The bar's value: the drag, on its Cue when it is near one, or else the player's time. The
  /// setter keeps the finger's own point, so a drag past a Cue goes past it.
  private var position: Binding<TimeInterval> {
    Binding(
      get: {
        if let scrubPosition { return snappedCue ?? scrubPosition }
        return isCurrent ? player.elapsed : savedPosition
      },
      set: {
        scrubPosition = $0
        player.scrubMoved()
      }
    )
  }

  var body: some View {
    let shown = position.wrappedValue
    VStack(spacing: 4) {
      // No `SliderTick`s: with them the bar takes only a tick's value, and a 20-minute gap
      // between two Cues cannot be reached (PAL-3541). The marks are drawn under it instead.
      Slider(
        value: position,
        in: 0...max(length, 1),
        label: { Text("Position") },
        onEditingChanged: { editing in
          if editing {
            player.scrubBegan()
          } else {
            player.scrubEnded()
          }
          if !editing, let scrubPosition {
            player.seek(to: snappedCue ?? scrubPosition)
            self.scrubPosition = nil
          }
        }
      )
      .background { cueMarks }
      .onGeometryChange(for: CGFloat.self) {
        $0.size.width
      } action: {
        trackWidth = max($0 - 2 * Self.thumbInset, 0)
      }
      .sensoryFeedback(.impact(weight: .light), trigger: snappedCue) { _, cue in cue != nil }
      // The label is for VoiceOver; a Mac draws it beside the bar, which neither player wants.
      .labelsHidden()
      .disabled(!isCurrent || duration == nil)
      .accessibilityIdentifier("\(identifierPrefix)-seek")
      // Spoken words, as the TV's bar says it: a timestamp is read out as a string of digits.
      .accessibilityValue(
        duration.map { "\(SetPresentation.spoken(shown)) of \(SetPresentation.spoken($0))" }
          ?? SetPresentation.spoken(shown)
      )
      // A swipe moves by the skip buttons' steps; the slider's own step is a tenth of the Set,
      // which on a two-hour mix is twelve minutes.
      .accessibilityAdjustableAction { direction in
        guard isCurrent else { return }
        switch direction {
        case .increment: player.skip(by: AudioPlayer.skipAhead)
        case .decrement: player.skip(by: -AudioPlayer.skipBack)
        @unknown default: break
        }
      }
      HStack {
        Text(SetPresentation.timestamp(shown))
        Spacer()
        if isCurrent, player.shownState == .loading {
          ProgressView()
            .controlSize(.mini)
            .accessibilityLabel("Loading audio")
        }
        Spacer()
        Text(duration.map { "-\(SetPresentation.timestamp(max($0 - shown, 0)))" } ?? "--:--")
      }
      .font(.orbis.detail)
      .monospacedDigit()
      .lineLimit(1)
      .modifier(ShrinksAtLargeText())
      .foregroundStyle(.secondary)
      .accessibilityHidden(true)
    }
  }

  /// A dot under the track at each Cue's start, where the thumb's centre sits on it, as the
  /// native tick marks drew them.
  private var cueMarks: some View {
    Canvas { context, size in
      guard length > 0 else { return }
      let travel = size.width - 2 * Self.thumbInset
      for cue in marks {
        let x = Self.thumbInset + travel * cue / length
        let dot = CGRect(x: x - 1.5, y: size.height / 2 + 7.5, width: 3, height: 3)
        context.fill(Path(ellipseIn: dot), with: .style(.secondary))
      }
    }
    .accessibilityHidden(true)
  }
}

extension View {
  @ViewBuilder fileprivate func playStyle(prominent: Bool, margin: CGFloat) -> some View {
    if prominent {
      buttonStyle(.glassProminent)
        .tint(Color.orbis.tint)
        .controlSize(.extraLarge)
    } else {
      modifier(PlainPlayGlyph(margin: margin))
    }
  }
}

/// Small text that shrinks rather than lose its end where the largest text sizes leave it too little
/// room, but never below its XXXL size. Up to that size the page gives way instead.
private struct ShrinksAtLargeText: ViewModifier {
  @ScaledMetric(relativeTo: .footnote) private var size: CGFloat = 13
  private static let xxxLargeSize: CGFloat = 19

  func body(content: Content) -> some View {
    content.minimumScaleFactor(min(1, Self.xxxLargeSize / size))
  }
}

/// The track skips' glyph, which grows with the text size of the row it is in.
private struct CueSkipGlyph: ViewModifier {
  @ScaledMetric(relativeTo: .title) private var size: CGFloat = 30

  func body(content: Content) -> some View {
    content.font(.system(size: size))
  }
}

/// Play's plain glyph and its round target, which grow with the text size of the row they are in.
private struct PlainPlayGlyph: ViewModifier {
  let margin: CGFloat
  @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 48

  func body(content: Content) -> some View {
    content.font(.system(size: size))
      .frame(width: size + margin, height: size + margin)
      .contentShape(.circle)
  }
}

/// The words of a wide play button, with a spinner for its glyph while the audio loads.
struct PlayLabel: View {
  let word: String
  let isPlaying: Bool
  let isLoading: Bool

  var body: some View {
    if isLoading {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text(word)
      }
    } else {
      Label(word, systemImage: isPlaying ? "pause.fill" : "play.fill")
        .orbisSymbolReplace()
    }
  }
}
