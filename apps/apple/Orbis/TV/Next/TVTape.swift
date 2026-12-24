import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// Now Playing's one control: the whole Set as a tape, cut where its tracks begin, or a plain bar
  /// without a Tracklist. The remote picks a place as `TapeCursor` says, a press goes there, and Menu
  /// lets go of it.
  ///
  /// In its own view because the player publishes elapsed time twice a second, and only this view
  /// should redraw with it.
  struct TVTape: View {
    let player: AudioPlayer
    let cues: [Cue]
    let fallbackDuration: TimeInterval?
    let focus: FocusState<TVPlayerPage.Focus?>.Binding

    @State private var cursor = TapeCursor()
    /// The remote's edge that is down.
    @State private var held: TapeCursor.Direction?
    @State private var width: CGFloat = 1

    private static let gap: CGFloat = 6
    private static let bubbleHeight: CGFloat = 60
    /// The height of the bar's row, and of the piece that is picked.
    private static let height: CGFloat = 98

    private var isFocused: Bool { focus.wrappedValue == .tape }
    private var duration: TimeInterval? { player.duration ?? fallbackDuration }
    /// Only a step between tracks is animated: a hold or a swipe draws every frame itself.
    private var pickedTrack: TimeInterval? {
      if case .track(let start) = cursor.pick { start } else { nil }
    }

    var body: some View {
      let length = duration ?? 0
      let tracks = TapeTrack.tracks(cues: cues, length: length)
      VStack(spacing: TVSpace.item) {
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
          // The system may move focus up by itself. This makes sure of it.
          if direction == .up { focus.wrappedValue = .upNext }
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = max($0, 1) }
        .task(id: held) { await moveWhileHeld() }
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
        // Outside the names above, which a view behind the button would share.
        .background {
          TVTapeRemote(isEnabled: isFocused) { direction in
            held = direction
            if let direction { cursor.move(direction, tracks: tracks, elapsed: player.elapsed) }
          } onSwipe: { points, speed in
            move(
              by: TapeCursor.distance(swiped: points / width, speed: speed, length: length),
              from: cursor.pick?.seconds ?? player.elapsed)
          }
        }
        clock
      }
      .orbisAnimation(.pressed, value: isFocused)
      .orbisAnimation(.pressed, value: pickedTrack)
      .onChange(of: isFocused) { _, isFocused in
        if !isFocused {
          held = nil
          cursor.cancel()
        }
      }
    }

    private func move(by distance: TimeInterval, from origin: TimeInterval) {
      guard let duration, duration > 0 else { return }
      cursor.moveTo(origin + distance, length: duration)
    }

    private func moveWhileHeld() async {
      guard let held, let length = duration else { return }
      try? await Task.sleep(for: .seconds(TapeCursor.holdDelay))
      let origin = cursor.pick?.seconds ?? player.elapsed
      let began = ProcessInfo.processInfo.systemUptime
      while !Task.isCancelled {
        let distance = TapeCursor.distance(
          heldFor: ProcessInfo.processInfo.systemUptime - began, length: length)
        move(by: held == .ahead ? distance : -distance, from: origin)
        try? await Task.sleep(for: .milliseconds(33))
      }
    }

    private var spokenPosition: String {
      let place =
        duration.map { "\(SetPresentation.spoken(player.elapsed)) of \(SetPresentation.spoken($0))" }
        ?? SetPresentation.spoken(player.elapsed)
      return player.shownState.wantsSound ? place : "\(place), paused"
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
          if !cue.artist.isEmpty {
            Text(cue.artist)
              .foregroundStyle(.black.opacity(0.65))
          }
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
            let isPicked = pickedTrack == track.start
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
        if player.shownState == .loading {
          ProgressView()
            .accessibilityLabel("Loading audio")
        } else if !player.shownState.wantsSound {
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
