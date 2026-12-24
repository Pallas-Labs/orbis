import OrbisKit

#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// Now Playing: the Set's artwork sharp across the screen, the track that plays, and the tape under
  /// it. The remote's own play/pause button plays and pauses, so no button repeats it. With nothing in
  /// the player it rests on the Set to go back to.
  struct TVPlayerPage: View {
    enum Focus {
      case tape, upNext
    }

    @Bindable var model: AppModel
    @Binding var isShowingQueue: Bool
    @FocusState private var focus: Focus?

    var body: some View {
      if let set = model.playingSet {
        playing(set)
      } else {
        resting
      }
    }

    private func playing(_ set: SavedSet) -> some View {
      let player = model.audioPlayer
      return VStack(alignment: .leading, spacing: TVSpace.heading) {
        HStack(alignment: .bottom, spacing: TVSpace.halves) {
          TVTrackWords(player: player, set: set)
          Spacer(minLength: 0)
          Button("Up Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            isShowingQueue = true
          }
          .buttonBorderShape(.capsule)
          .focused($focus, equals: .upNext)
          .accessibilityIdentifier("now-playing-queue")
        }
        TVTape(
          player: player,
          cues: model.tracklists[set.id]?.cues ?? [],
          fallbackDuration: set.durationSeconds.map(TimeInterval.init),
          focus: $focus
        )
        TVPlayerFootnote(player: player, set: set, mayRetry: model.retryFailedPlay != nil)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
      .focusSection()
      // The tape, not Up Next, which is nearer to the tab bar.
      .defaultFocus($focus, .tape, priority: .userInitiated)
      .tvPage(set, leads: true, saysFailure: !hasFailed(player))
      .task(id: model.tracklistRead(set.id)) {
        if model.followsTracklist(set) { await model.loadTracklist(set.id) }
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("now-playing")
    }

    /// The footnote says so then, and the line above the page stays away.
    private func hasFailed(_ player: AudioPlayer) -> Bool {
      if case .failed = player.shownState { true } else { false }
    }

    private var resting: some View {
      Group {
        if let lead = home.lead {
          VStack(alignment: .leading, spacing: TVSpace.controls) {
            VStack(alignment: .leading, spacing: TVSpace.words) {
              Text("Nothing playing")
                .font(.title3)
                .foregroundStyle(.secondary)
              Text(lead.shownName.title)
                .font(.orbis.largeTitle)
                .lineLimit(2)
            }
            HStack(spacing: TVSpace.heading) {
              TVPlayButton(model: model, setId: lead.id, word: home.isResume ? "Resume" : "Play") {
                model.togglePlayback(lead.id)
              }
              .buttonBorderShape(.capsule)
              .accessibilityIdentifier("now-playing-rest-play")
              TVPlayFailurePlace(keys: [lead.id])
            }
          }
          .frame(maxWidth: 1200, alignment: .leading)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
          .focusSection()
        } else {
          ContentUnavailableView {
            Label("Nothing playing", systemImage: "play.slash")
          } description: {
            Text("Play a Set from your Library.")
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .tvPage(home.lead, leads: true, words: 0.6)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("now-playing-rest")
    }

    private var home: HomeSelection {
      var playable: [SavedSet] = []
      if case .loaded(let sets) = model.library { playable = sets.filter(\.isPlayable) }
      return HomeSelection(library: playable, visible: playable)
    }
  }

  /// The track playing inside the mix and who made it, or the Set itself when no track is known.
  private struct TVTrackWords: View {
    let player: AudioPlayer
    let set: SavedSet

    var body: some View {
      let cue = player.currentCue
      let byline = cue?.artist ?? set.shownName.byline ?? set.source.label
      VStack(alignment: .leading, spacing: TVSpace.words) {
        Text(cue?.title ?? set.shownName.title)
          .font(.orbis.largeTitle)
          .lineLimit(2)
          .accessibilityIdentifier(cue == nil ? "now-playing-title" : "now-playing-cue")
        if !byline.isEmpty {
          Text(byline)
            .font(.title3)
            .foregroundStyle(.white.opacity(0.7))
            .lineLimit(1)
        }
      }
      .orbisAnimation(.cueChanged, value: cue?.position)
    }
  }

  /// Why the Set stopped, or the Set's name while a track leads the page.
  private struct TVPlayerFootnote: View {
    let player: AudioPlayer
    let set: SavedSet
    let mayRetry: Bool

    var body: some View {
      Group {
        if case .failed(let reason) = player.shownState {
          let words = mayRetry ? "\(reason) Press Play/Pause to try again." : reason
          Label(words, systemImage: "exclamationmark.triangle.fill")
            .accessibilityIdentifier("now-playing-failure")
        } else {
          Text(player.currentCue == nil ? "" : set.shownName.title)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("now-playing-set")
        }
      }
      .font(.caption)
      .lineLimit(1, reservesSpace: true)
    }
  }
#endif
