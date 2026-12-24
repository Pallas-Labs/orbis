import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// The TV's one tile: a 16:9 picture with its words under it, as one button, so the system lifts
  /// the picture on focus and moves the words out of its way. Its width is a column of
  /// `TVColumns`, in a `TVShelf` or a `TVGrid`.
  struct TVLockup: View {
    enum Status: Equatable {
      case playing
      case paused
      /// Not playable yet, and why. The words take the place of `detail`.
      case unavailable(String)
    }

    let title: String
    var detail: String?
    var artwork: URL?
    var isSquare = false
    /// The words on the tile while it has no picture. The title when nil.
    var nameplate: String?
    /// How many lines the title may take, and keeps free in each tile of a row.
    var titleLines = 2
    /// How far listening got, from 0 to 1.
    var progress: Double?
    var status: Status?
    let action: () -> Void

    private var isCurrent: Bool { status == .playing || status == .paused }

    var body: some View {
      Button(action: action) {
        // The picture and the words stay separate views of the label: the borderless style lifts
        // the first and moves the second.
        picture
          // A lazy row offers later tiles the first one's height, which would shrink the picture.
          .fixedSize(horizontal: false, vertical: true)
          .containerRelativeFrame(.horizontal, count: TVColumns.count, spacing: TVColumns.gap)
          .hoverEffect(.highlight)
          .accessibilityHidden(true)
        words
          .containerRelativeFrame(
            .horizontal, count: TVColumns.count, spacing: TVColumns.gap, alignment: .leading)
      }
      .buttonStyle(.borderless)
      .buttonBorderShape(.roundedRectangle(radius: Radius.cover))
      .accessibilityValue(spokenState)
      .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private var spokenState: String {
      switch status {
      case .playing: "Playing"
      case .paused: "Paused"
      case .unavailable, nil:
        if Artwork.showsProgress(progress), let progress {
          "\(progress.formatted(.percent.precision(.fractionLength(0)))) played"
        } else {
          ""
        }
      }
    }

    /// The detail stands right under the title, and what a short title leaves free lies below
    /// both, so the rows of a grid stay even.
    private var words: some View {
      ZStack(alignment: .topLeading) {
        words(reservesSpace: true).hidden()
        words(reservesSpace: false)
      }
    }

    private func words(reservesSpace: Bool) -> some View {
      VStack(alignment: .leading, spacing: TVSpace.words) {
        Text(title)
          .font(.body.weight(.medium))
          .lineLimit(titleLines, reservesSpace: reservesSpace)
        Group {
          if case .unavailable(let reason) = status {
            Text("\(Image(systemName: "arrow.down.circle")) \(reason)")
              .monospacedDigit()
          } else {
            Text(detail ?? "")
          }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1, reservesSpace: true)
      }
      .multilineTextAlignment(.leading)
    }

    private var picture: some View {
      TVPicture(url: artwork, isSquare: isSquare, nameplate: nameplate ?? title, progress: progress)
        .overlay(alignment: .bottomTrailing) {
          if isCurrent {
            EqualizerBars(isPlaying: status == .playing, color: .white)
              .frame(height: 20)
              .padding(12)
              .background(.black.opacity(0.6), in: .circle)
              .padding(.trailing, 12)
              .padding(.bottom, 20)
          }
        }
    }
  }

  /// A Set's picture at 16:9, as wide as it is offered: its artwork, or its nameplate, with how far
  /// listening got along the bottom edge.
  struct TVPicture: View {
    let url: URL?
    /// Shows square artwork whole, on a blur of itself, rather than cropped to 16:9.
    var isSquare = false
    let nameplate: String
    /// From 0 to 1.
    var progress: Double?

    var body: some View {
      Color.orbis.muted.opacity(0.18)
        .background(Color.orbis.paper)
        .aspectRatio(16 / 9, contentMode: .fit)
        .overlay { image }
        .overlay(alignment: .bottom) {
          if Artwork.showsProgress(progress), let progress {
            Rectangle()
              .fill(.white)
              .scaleEffect(x: progress, anchor: .leading)
              .background(.black.opacity(0.5))
              .frame(height: 8)
          }
        }
        .clipShape(.rect(cornerRadius: Radius.cover))
        .overlay {
          RoundedRectangle(cornerRadius: Radius.cover)
            .strokeBorder(.white.opacity(0.12), lineWidth: 1)
        }
    }

    @ViewBuilder private var image: some View {
      if let url {
        CachedImage(url: url) { image in
          if isSquare {
            // Overlays, which keep the picture's size. In a stack the blur, which is taller, would
            // set the size that the whole cover then fills.
            Color.clear
              .overlay { image.resizable().aspectRatio(contentMode: .fill).blur(radius: 30, opaque: true) }
              .overlay { image.resizable().aspectRatio(contentMode: .fit) }
          } else {
            image.resizable().aspectRatio(contentMode: .fill)
          }
        } placeholder: {
          plate
        }
      } else {
        plate
      }
    }

    private var plate: some View {
      Text(nameplate)
        .font(.headline.bold())
        .lineLimit(3)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(TVSpace.heading)
    }
  }

  extension TVLockup.Status {
    /// What the player does with this Set, from the press on, or nil when it has another.
    @MainActor init?(playing id: String, in model: AppModel) {
      if model.playbackWantsSound(for: id) {
        self = .playing
      } else if model.audioPlayer.currentSetId == id {
        self = .paused
      } else {
        return nil
      }
    }
  }

  /// Plays a Set, or takes the press back while the service has not answered: Pause, with a spinner
  /// for its glyph until the sound starts. After its play failed it is Try Again, where that may help.
  struct TVPlayButton: View {
    let model: AppModel
    let setId: String
    /// What it says while no sound is wanted.
    let word: String
    let action: () -> Void
    /// The first word, for the width: "Resume from 12:34" is wider than all the others.
    @State private var firstWord: String
    @Environment(TVStage.self) private var stage

    static let retry = "Try Again"

    init(model: AppModel, setId: String, word: String, action: @escaping () -> Void) {
      self.model = model
      self.setId = setId
      self.word = word
      self.action = action
      _firstWord = State(initialValue: word)
    }

    var body: some View {
      let isLoading = model.isPlaybackLoading(for: setId)
      let isPlaying = model.playbackWantsSound(for: setId)
      let shown = isPlaying ? "Pause" : stage.asked.offersRetry(setId) ? Self.retry : word
      Button {
        stage.asked.ask(setId, from: .button, on: stage.top)
        action()
      } label: {
        TVPlayLabel(
          word: shown,
          symbol: isLoading ? "progress.indicator" : isPlaying ? "pause.fill" : "play.fill",
          isLoading: isLoading,
          words: Set(["Play", "Resume", "Pause", Self.retry, firstWord]).sorted(),
          symbols: ["play.fill", "pause.fill", "progress.indicator"])
      }
      .accessibilityLabel(shown)
      .accessibilityValue(isLoading ? "Loading audio" : "")
    }
  }

  extension SavedSet {
    /// Whether its source supplies album covers rather than video thumbnails.
    var hasSquareArtwork: Bool { source == .soundcloud || source == .appleMusic }
  }

  /// A Set as a `TVLockup`, marked while it is in the player and while its audio downloads.
  /// Pressing it opens its page, unless `action` says otherwise.
  struct TVSetLockup: View {
    let model: AppModel
    let set: SavedSet
    /// The creator and length when nil.
    var detail: String?
    var action: (() -> Void)?
    @Environment(TVStage.self) private var stage

    private var status: TVLockup.Status? {
      if let status = TVLockup.Status(playing: set.id, in: model) { return status }
      guard !set.isPlayable else { return nil }
      let phase = model.downloadPhase(set)
      return switch phase {
      case .queued, .downloading: .unavailable(DownloadCapsule.label(for: phase))
      case .failed: .unavailable(SetPresentation.downloadLabel(set.downloadState) ?? "Download failed")
      case .available: nil
      }
    }

    var body: some View {
      let open = action ?? { model.openSet(set.id) }
      TVLockup(
        title: set.shownName.title,
        detail: detail ?? SetPresentation.subtitle(set),
        // The listing's image, not the page's: the image cache holds about 17 of the large ones,
        // fewer than a Library shows.
        artwork: set.artworkUrl.flatMap(URL.init(string:)),
        isSquare: set.hasSquareArtwork,
        nameplate: set.shownName.byline.flatMap { $0.isEmpty ? nil : $0 },
        progress: SetPresentation.progress(of: set),
        status: status,
        action: open
      )
      .contextMenu {
        TVSetMenu(
          model: model, set: set, stage: stage, word: set.playbackPositionSeconds > 0 ? "Resume" : "Play",
          offersPlay: model.offersPlay(set)
        ) {
          Button("Go to Set", systemImage: "music.note", action: open)
        }
      }
    }
  }
#endif
