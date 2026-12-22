import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// Now Playing's one control: the whole Set as a tape, cut where its tracks begin. Left and right
  /// pick a track, a press goes there, and Menu lets go of it. A press with nothing picked moves by
  /// time instead. Without a Tracklist it is a plain bar that always moves by time.
  ///
  /// In its own view because the player publishes elapsed time twice a second, and only this view
  /// should redraw with it.
  struct TVTape: View {
    let player: AudioPlayer
    let cues: [Cue]
    let fallbackDuration: TimeInterval?
    let focus: FocusState<TVPlayerPage.Focus?>.Binding

    @State private var cursor = TapeCursor()

    private static let gap: CGFloat = 6
    private static let bubbleHeight: CGFloat = 60
    /// The height of the bar's row, and of the piece that is picked.
    private static let height: CGFloat = 98

    private var isFocused: Bool { focus.wrappedValue == .tape }
    private var duration: TimeInterval? { player.duration ?? fallbackDuration }

    var body: some View {
      let length = duration ?? 0
      let tracks = TapeTrack.tracks(cues: cues, length: length)
      VStack(spacing: 12) {
        TVBubbleLayout(fraction: length > 0 ? (cursor.pick?.seconds ?? 0) / length : 0) {
          if let pick = cursor.pick {
            bubble(at: pick.seconds, tracks: tracks)
          }
        }
        .frame(height: Self.bubbleHeight)
        Button {
          if length > 0, let target = cursor.press(elapsed: player.elapsed) { player.seek(to: target) }
        } label: {
          bar(tracks: tracks, length: length)
        }
        .buttonStyle(TVTapeButtonStyle())
        .focused(focus, equals: .tape)
        .onMoveCommand { direction in
          switch direction {
          case .left: move(.back, tracks)
          case .right: move(.ahead, tracks)
          // The system may move focus up by itself. This makes sure of it.
          case .up: focus.wrappedValue = .upNext
          default: break
          }
        }
        // With nothing picked there is no action, so Menu goes to the tab bar as on any page.
        .onExitCommand(perform: cursor.pick == nil ? nil : { cursor.cancel() })
        .accessibilityLabel("Position")
        .accessibilityValue(spokenPosition)
        .accessibilityHint("Press to choose a place in the Set")
        .accessibilityAdjustableAction { direction in
          switch direction {
          case .increment: player.skip(by: AudioPlayer.skipAhead)
          case .decrement: player.skip(by: -AudioPlayer.skipBack)
          @unknown default: break
          }
        }
        .accessibilityIdentifier("now-playing-tape")
        clock
      }
      .orbisAnimation(.pressed, value: isFocused)
      .orbisAnimation(.pressed, value: cursor)
      .onChange(of: isFocused) { _, isFocused in
        if !isFocused { cursor.cancel() }
      }
    }

    private func move(_ direction: TapeCursor.Direction, _ tracks: [TapeTrack]) {
      cursor.move(
        direction, tracks: tracks, elapsed: player.elapsed, now: ProcessInfo.processInfo.systemUptime)
    }

    private var spokenPosition: String {
      let place =
        duration.map { "\(SetPresentation.spoken(player.elapsed)) of \(SetPresentation.spoken($0))" }
        ?? SetPresentation.spoken(player.elapsed)
      return player.state.wantsSound ? place : "\(place), paused"
    }

    /// The time picked, and the track that plays there.
    private func bubble(at seconds: TimeInterval, tracks: [TapeTrack]) -> some View {
      let cue = tracks.last { $0.start <= seconds }?.cue
      return HStack(spacing: 14) {
        Text(SetPresentation.timestamp(seconds))
          .fontWeight(.bold)
          .monospacedDigit()
          .layoutPriority(1)
        if let cue {
          Text(cue.title)
          Text(cue.artist)
            .foregroundStyle(.black.opacity(0.65))
        }
      }
      .font(.body)
      .lineLimit(1)
      .foregroundStyle(.black)
      .padding(.horizontal, 28)
      .frame(height: Self.bubbleHeight)
      .background(.white, in: .capsule)
      .shadow(color: .black.opacity(0.35), radius: 16, y: 8)
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("now-playing-cursor")
    }

    private func bar(tracks: [TapeTrack], length: TimeInterval) -> some View {
      let isPlain = tracks.count < 2
      let height: CGFloat = isPlain ? 14 : (isFocused ? 72 : 56)
      return GeometryReader { proxy in
        let scale = length > 0 ? proxy.size.width / length : 0
        ZStack(alignment: .leading) {
          if tracks.isEmpty {
            Capsule().fill(.white.opacity(0.25)).frame(height: height)
          }
          ForEach(tracks) { track in
            let isLast = track.end == length
            let width = max((track.end - track.start) * scale - (isLast ? 0 : Self.gap), 2)
            let played = min(max((player.elapsed - track.start) / (track.end - track.start), 0), 1)
            let isPicked = cursor.pick == .track(track.start)
            Rectangle()
              .fill(isPicked ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.25)))
              .overlay(alignment: .leading) {
                if !isPicked {
                  Rectangle()
                    .fill(isPlain ? Color.white : Color.orbis.tint)
                    .frame(width: width * played)
                }
              }
              .clipShape(.rect(cornerRadius: isPlain ? 7 : min(8, width / 2)))
              .frame(width: width, height: isPicked ? Self.height : height)
              .shadow(color: .black.opacity(isPicked ? 0.4 : 0), radius: 12, y: 6)
              .offset(x: track.start * scale)
              .zIndex(isPicked ? 1 : 0)
          }
          if let seconds = thumb(tracks: tracks) {
            Capsule()
              .fill(.white)
              .frame(width: 8, height: isPlain ? 42 : Self.height)
              .shadow(color: .black.opacity(0.5), radius: 6)
              .offset(x: min(max(seconds * scale - 4, 0), proxy.size.width - 8))
              .zIndex(2)
          }
        }
        .frame(maxHeight: .infinity)
      }
      .frame(height: Self.height)
      .contentShape(.rect)
    }

    /// Where the upright mark stands while the remote is on the tape: the picked time, or the
    /// playhead. A picked track is its own mark.
    private func thumb(tracks: [TapeTrack]) -> TimeInterval? {
      guard isFocused, !tracks.isEmpty else { return nil }
      switch cursor.pick {
      case .track: return nil
      case .time(let seconds): return seconds
      case nil: return player.elapsed
      }
    }

    private var clock: some View {
      HStack(spacing: 14) {
        if player.state == .loading {
          ProgressView()
            .accessibilityLabel("Loading audio")
        } else if !player.state.wantsSound {
          Image(systemName: "pause.fill")
            .accessibilityLabel("Paused")
            .accessibilityIdentifier("now-playing-paused")
        }
        Text(SetPresentation.timestamp(player.elapsed))
          .accessibilityIdentifier("now-playing-elapsed")
        Spacer()
        Text(duration.map { "-\(SetPresentation.timestamp(max($0 - player.elapsed, 0)))" } ?? "--:--")
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("now-playing-remaining")
      }
      .font(.body.monospacedDigit())
      // The spinner is taller than the words, and must not move them.
      .frame(height: 44)
    }
  }

  /// The bar as it is: it draws its own focus, and the system's lift would push it off the screen's
  /// edges.
  private struct TVTapeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
      configuration.label
    }
  }

  /// Centres its one subview over a point along the width, and keeps it inside the ends.
  private struct TVBubbleLayout: Layout {
    let fraction: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
      proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(
      in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
      guard let bubble = subviews.first else { return }
      let size = ProposedViewSize(width: min(bounds.width, 1200), height: bounds.height)
      let width = bubble.sizeThatFits(size).width
      let x = min(max(bounds.width * fraction - width / 2, 0), bounds.width - width)
      bubble.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY), proposal: size)
    }
  }
#endif
