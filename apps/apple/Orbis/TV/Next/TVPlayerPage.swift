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
      return VStack(alignment: .leading, spacing: 20) {
        HStack(alignment: .bottom, spacing: 80) {
          TVTrackWords(player: player, set: set)
            // Clear of square artwork, which stands at the right.
            .frame(maxWidth: 1200, alignment: .leading)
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
        TVPlayerFootnote(player: player, set: set)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
      .focusSection()
      // The tape, not Up Next, which is nearer to the tab bar.
      .defaultFocus($focus, .tape, priority: .userInitiated)
      .background { TVPlayerBackdrop(set: set) }
      .task(id: model.tracklistRead(set.id)) {
        if model.followsTracklist(set) { await model.loadTracklist(set.id) }
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("now-playing")
    }

    private var resting: some View {
      Group {
        if let lead = home.lead {
          VStack(alignment: .leading, spacing: 32) {
            VStack(alignment: .leading, spacing: 8) {
              Text("Nothing playing")
                .font(.title3)
                .foregroundStyle(.secondary)
              Text(lead.title)
                .font(.orbis.largeTitle)
                .lineLimit(2)
            }
            Button(home.isResume ? "Resume" : "Play", systemImage: "play.fill") {
              model.togglePlayback(lead.id)
            }
            .buttonBorderShape(.capsule)
            .accessibilityIdentifier("now-playing-rest-play")
          }
          .frame(maxWidth: 1200, alignment: .leading)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
          .focusSection()
          .background { TVPlayerBackdrop(set: lead) }
        } else {
          ContentUnavailableView {
            Label("Nothing playing", systemImage: "play.slash")
          } description: {
            Text("Play a Set from your Library.")
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background { TintGlow() }
        }
      }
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
      VStack(alignment: .leading, spacing: 4) {
        Text(cue?.title ?? set.title)
          .font(.orbis.largeTitle)
          .lineLimit(2)
          .accessibilityIdentifier(cue == nil ? "now-playing-title" : "now-playing-cue")
        Text(cue?.artist ?? set.creator ?? set.source.label)
          .font(.title3)
          .foregroundStyle(.white.opacity(0.7))
          .lineLimit(1)
      }
      .orbisAnimation(.cueChanged, value: cue?.position)
    }
  }

  /// Why the Set stopped, or the Set's name while a track leads the page.
  private struct TVPlayerFootnote: View {
    let player: AudioPlayer
    let set: SavedSet

    var body: some View {
      Group {
        if case .failed(let reason) = player.state {
          Label(reason, systemImage: "exclamationmark.triangle.fill")
            .accessibilityIdentifier("now-playing-failure")
        } else {
          Text(player.currentCue == nil ? "" : set.title)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("now-playing-set")
        }
      }
      .font(.caption)
      .lineLimit(1, reservesSpace: true)
    }
  }

  /// A Set's artwork, sharp to the edges of the screen, going dark and soft toward the words at the
  /// bottom. Square artwork is shown whole, on a blur of itself.
  private struct TVPlayerBackdrop: View {
    let set: SavedSet

    private var isSquare: Bool { self.set.source == .soundcloud || self.set.source == .appleMusic }

    var body: some View {
      Color.black
        .overlay {
          if let url = SetPresentation.pageArtwork(set) {
            CachedImage(url: url) { image in
              if isSquare {
                filled(image)
                  .blur(radius: 60, opaque: true)
                  .overlay(alignment: .topTrailing) {
                    image.resizable().aspectRatio(contentMode: .fit)
                      .frame(width: 400, height: 400)
                      .clipShape(.rect(cornerRadius: Radius.cover))
                      .padding(.top, 140)
                      .padding(.trailing, 80)
                  }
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
