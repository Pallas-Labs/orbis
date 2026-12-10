import OrbisDesign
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
  /// Previous and next track beside Play, the way a music player lays them out; the skips
  /// move outward. Only Now Playing asks for it.
  var showsCueSkips = false
  /// The skips and Play. Off on the Set's page, which carries its own Play and only needs the
  /// seek bar once the Set is in the player.
  var showsControls = true
  /// Where the Set's Cues start. Each one is a mark on the seek bar, so the shape of the mix
  /// is visible before it is heard.
  var cueStarts: [TimeInterval] = []

  /// The track skips and the plain Play glyph grow with the text size from these default sizes.
  @ScaledMetric(relativeTo: .title) private var cueSkipSize: CGFloat = 30
  @ScaledMetric(relativeTo: .largeTitle) private var plainPlaySize: CGFloat = 48

  private var isPlaying: Bool {
    guard isCurrent else { return false }
    switch player.state {
    case .playing, .loading: return true
    default: return false
    }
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
        HStack {
          if showsCueSkips {
            backButton
            Spacer()
            Button("Previous track", systemImage: "backward.fill") { player.skipToPreviousCue() }
              .font(.system(size: cueSkipSize))
              .disabled(!isCurrent || !player.canSkipCues)
              .accessibilityIdentifier("\(identifierPrefix)-previous-cue")
            Spacer()
            playButton
            Spacer()
            Button("Next track", systemImage: "forward.fill") { player.skipToNextCue() }
              .font(.system(size: cueSkipSize))
              .disabled(!isCurrent || player.nextCue == nil)
              .accessibilityIdentifier("\(identifierPrefix)-next-cue")
            Spacer()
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
      if isCurrent, case .failed(let message) = player.state {
        Text(message)
          .font(.orbis.detail)
          .foregroundStyle(.secondary)
      }
    }
  }

  private var backButton: some View {
    Button("Back 15 seconds", systemImage: "gobackward.15") {
      player.skip(by: -AudioPlayer.skipBack)
    }
    .disabled(!isCurrent)
    .accessibilityIdentifier("\(identifierPrefix)-back")
  }

  private var forwardButton: some View {
    Button("Forward 30 seconds", systemImage: "goforward.30") {
      player.skip(by: AudioPlayer.skipAhead)
    }
    .disabled(!isCurrent)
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
    .playStyle(prominent: prominentPlay, plainSize: plainPlaySize)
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

  /// Where the person has dragged to but not let go of. Nil is following the player.
  @State private var scrubPosition: TimeInterval?

  private var position: Binding<TimeInterval> {
    Binding(
      get: { scrubPosition ?? (isCurrent ? player.elapsed : savedPosition) },
      set: {
        scrubPosition = $0
        player.scrubMoved()
      }
    )
  }

  var body: some View {
    let shown = position.wrappedValue
    let length = duration ?? 0
    VStack(spacing: 4) {
      Slider(
        value: position,
        in: 0...max(length, 1),
        label: { Text("Position") },
        ticks: {
          SliderTickContentForEach(cueStarts.filter { $0 > 0 && $0 < length }, id: \.self) {
            SliderTick($0)
          }
        },
        onEditingChanged: { editing in
          if editing {
            player.scrubBegan()
          } else {
            player.scrubEnded()
          }
          if !editing, let position = scrubPosition {
            player.seek(to: position)
            scrubPosition = nil
          }
        }
      )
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
        if isCurrent, case .loading = player.state {
          ProgressView()
            .controlSize(.mini)
            .accessibilityLabel("Loading audio")
        }
        Spacer()
        Text(duration.map { "-\(SetPresentation.timestamp(max($0 - shown, 0)))" } ?? "--:--")
      }
      .font(.orbis.detail)
      .monospacedDigit()
      .foregroundStyle(.secondary)
      .accessibilityHidden(true)
    }
  }
}

extension View {
  @ViewBuilder fileprivate func playStyle(prominent: Bool, plainSize: CGFloat) -> some View {
    if prominent {
      buttonStyle(.glassProminent)
        .tint(Color.orbis.tint)
        .controlSize(.extraLarge)
    } else {
      font(.system(size: plainSize))
        .frame(width: plainSize + 28, height: plainSize + 28)
        .contentShape(.circle)
    }
  }
}
