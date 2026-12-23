import OrbisDesign
import OrbisKit
import SwiftUI

/// One Set's page: what it is, where it lives, and the few things a person does to it.
///
/// The page reads the Set from the model on every pass rather than holding a copy, so an edit
/// shows up here the moment the service accepts it and a removal closes the page.
struct SetDetailScreen: View {
  @Bindable var model: AppModel
  let setId: String
  /// The tab the page is in, and how many Set pages lie under it there.
  let place: Destination
  var depth = 0
  @State private var isRenaming = false
  /// Whether the mini player has shown over this page.
  @State private var hadMiniPlayer = false
  @Namespace private var railZoom
  @Environment(\.openURL) private var openURL
  @Environment(\.reducesMotion) private var reduceMotion

  var body: some View {
    Group {
      if let set = model.savedSet(setId) {
        page(set)
          .accessibilityIdentifier("set-detail")
          .task(id: setId) {
            if set.source == .appleMusic { await model.checkAppleMusicAccess() }
          }
          .task(id: model.tracklistRead(setId)) {
            if model.followsTracklist(set) { await model.loadTracklist(setId) }
          }
          // Keyed on whether the Set is downloading, so a download asked for on this page is
          // followed from the moment the service accepts it, and moving from queued to downloading
          // does not start the watch over.
          .task(id: set.isDownloading ? setId : nil) { await model.followDownload(setId) }
      } else {
        // Only a library that has arrived without the Set can say it is gone.
        switch model.library {
        case .idle, .loading:
          LoadingState()
            .accessibilityIdentifier("detail-loading")
        case .failed(let failure):
          UnavailableState(failure: failure, context: "loading the library") {
            Task { await model.loadLibrary() }
          }
          .accessibilityIdentifier("detail-load-error")
        case .loaded:
          if let link = model.openedLink, link.setId == setId {
            LinkedSetPage(model: model, state: link.state)
          } else {
            missing
          }
        }
      }
    }
    #if os(iOS)
      // The mini player goes when the last Set ends. The page keeps the room it took, or a page near
      // its end would drop by that much in one frame.
      .safeAreaPadding(
        .bottom, hadMiniPlayer && !model.showsMiniPlayer ? Self.miniPlayerRoom : 0
      )
      .onChange(of: model.showsMiniPlayer, initial: true) { _, shows in
        if shows { hadMiniPlayer = true }
      }
    #endif
    .setChangeStatus(model)
    // The rail of this page pushes the next Set from here, so Back returns to this one. It stands
    // outside the states above: a Set removed elsewhere must not take the page over it along.
    .environment(\.setZoom, SetZoom(namespace: railZoom, origin: .constant(nil)))
    .navigationDestination(item: setAbove) { id in
      SetDetailScreen(model: model, setId: id, place: place, depth: depth + 1)
        .zoomTransition(from: SetZoom.sourceID(id, place: nil), in: railZoom)
    }
  }

  private var setAbove: Binding<String?> {
    Binding(
      get: { model.setAbove(depth, in: place) },
      set: { if $0 == nil { model.closeSets(above: depth, in: place) } }
    )
  }

  /// A little more than the tab bar grows by for the mini player, about 56 points. Spare room at the
  /// end moves nothing; too little would.
  private static let miniPlayerRoom: CGFloat = 64

  /// The redesigned page on an iPhone (PAL-2060), or today's page everywhere else.
  @ViewBuilder
  private func page(_ set: SavedSet) -> some View {
    if Self.usesPageV2 {
      SetPageV2(model: model, set: set, place: place, depth: depth, isRenaming: $isRenaming) {
        audioSection(set, layout: .thumbReach)
      }
      // A link can put another Set on this page, which then opens at its top.
      .id(set.id)
    } else {
      SetDetail(
        title: set.shownName.title,
        source: set.source.label,
        creator: set.shownName.byline,
        showCreator: model.showByline(of: set),
        length: set.durationSeconds.flatMap { $0 > 0 ? SetPresentation.length($0) : nil },
        artwork: SetPresentation.pageArtwork(set),
        artworkStandIn: SetPresentation.row(set).artwork,
        failedToName: set.metadataState == "failed",
        dates: SetDetail.Dates(
          imported: SetPresentation.plainDate(set.createdAt),
          released: set.releasedAt.map(SetPresentation.plainDate),
          releaseYear: set.releasedAt.map(SetPresentation.year)
        ),
        statistics: SetDetail.Statistics(
          listenCount: set.listenCount,
          finishCount: set.finishCount,
          lastHeard: set.lastListenedAt.map(SetPresentation.day)
        ),
        sourceTitle: SetPresentation.sourceTitle(of: set),
        retryName: { Task { await model.nameAgain(set.id) } }
      ) {
        audioSection(set, layout: .today)
      } tracklist: {
        // A Tracklist that arrives after the page opened eases the facts below it down,
        // rather than pushing them in one frame.
        TracklistSection(model: model, set: set)
          .orbisAnimation(.tracklistArrived, value: model.tracklists[set.id]?.cues.count)
      } management: {
        SetManagementSection(model: model, set: set, isRenaming: $isRenaming)
      }
      .scrollEdgeEffectStyle(.soft, for: .top)
      .scrollEdgeEffectStyle(.soft, for: .bottom)
      .toolbarTitleDisplayMode(.inline)
    }
  }

  /// The redesigned page is for iPhone only; iPad, the Mac and the TV keep today's page.
  static var usesPageV2: Bool {
    #if os(iOS)
      UIDevice.current.userInterfaceIdiom == .phone
    #else
      false
    #endif
  }

  private var missing: some View {
    ContentUnavailableView {
      Label("This set is gone", systemImage: "questionmark.folder")
    } description: {
      Text("It was removed from your library.")
    }
    .accessibilityIdentifier("detail-missing")
  }

  /// How the controls sit. `.today` puts the seek bar under them once the Set is in the player.
  /// `.thumbReach`, the iPhone page, has no seek bar, because Now Playing has one and
  /// Resume shows the position (PAL-2293). It draws Play from Beginning and Play Next as icons,
  /// so the whole row fits one line.
  enum AudioLayout {
    case today
    case thumbReach
  }

  /// Download, progress, and playback for this Set. Each state shows exactly one
  /// control, so a Set that is downloading cannot also offer to play.
  private func audioSection(_ set: SavedSet, layout: AudioLayout) -> some View {
    // When the audio arrives the capsule grows into the player rather than being swapped for it.
    Group { audioControl(set, layout: layout) }
      .orbisAnimation(.downloadProgressed, value: set.isPlayable)
  }

  @ViewBuilder
  private func audioControl(_ set: SavedSet, layout: AudioLayout) -> some View {
    if set.source == .appleMusic, !model.appleMusicAccess.offersPlay {
      openInAppleMusic(set)
    } else if set.isPlayable {
      let isCurrent = model.audioPlayer.currentSetId == set.id
      let iconsOnly = layout == .thumbReach
      VStack(spacing: 12) {
        HStack(spacing: 12) {
          playButton(set, isCurrent: isCurrent)
          if model.canPlayFromBeginning(set) {
            playFromBeginningButton(set, iconOnly: iconsOnly)
          }
          queueActions(set, iconOnly: iconsOnly)
          // Where the sound goes, chosen here rather than only from Now Playing.
          AirPlayButton(color: Color.orbis.tint)
            .frame(width: 48, height: 48)
            .background(Color.orbis.paperRaised, in: .rect(cornerRadius: Radius.row))
        }
        .orbisAnimation(.playbackToggled, value: model.canPlayFromBeginning(set))
        if layout == .today, isCurrent {
          transport(set, isCurrent: true)
        } else if isCurrent, case .failed(let message) = model.audioPlayer.state {
          // The seek bar says this on the other layout.
          Text(message)
            .font(.orbis.detail)
            .foregroundStyle(Color.orbis.muted)
            .accessibilityIdentifier("detail-playback-failure")
        }
        if let notice = model.queueNotice {
          Text(notice)
            .font(.orbis.detail)
            .foregroundStyle(Color.orbis.muted)
            .accessibilityIdentifier("detail-queue-notice")
        }
      }
      .transition(.opacity.combined(with: .scale(0.96, anchor: .top)))
    } else if set.source.isDownloadable {
      DownloadCapsule(
        phase: model.downloadPhase(set),
        start: {
          withAnimation(OrbisMotion.downloadProgressed.curve(reduceMotion: reduceMotion).animation) {
            model.markDownloadRequested(set.id)
          }
          Task { await model.downloadAudio(set.id) }
        },
        cancel: { Task { await model.cancelAudioDownload(set.id) } }
      )
      .onChange(of: model.downloadPhase(set)) { _, phase in
        model.downloadControlShowed(phase, for: set.id)
      }
      .frame(maxWidth: .infinity)
      .transition(.opacity.combined(with: .scale(0.96, anchor: .top)))
    }
  }

  private func transport(_ set: SavedSet, isCurrent: Bool) -> some View {
    Transport(
      player: model.audioPlayer,
      fallbackDuration: set.durationSeconds.map(TimeInterval.init),
      isCurrent: isCurrent,
      savedPosition: TimeInterval(set.playbackPositionSeconds),
      showsControls: false,
      cueStarts: model.tracklists[set.id]?.cues.compactMap(\.startSeconds) ?? []
    )
  }

  /// What an Apple Music Set offers in place of Play when this device cannot play it: the album in
  /// Apple Music, and why. The Tracklist below still shows what the mix holds.
  private func openInAppleMusic(_ set: SavedSet) -> some View {
    VStack(spacing: 8) {
      Button {
        if let url = SetPresentation.sourceURL(set) { openURL(url) }
      } label: {
        Label("Open in Apple Music", systemImage: SetPresentation.sourceSymbol(set.source))
          .albumButton()
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("detail-open-apple-music")
      Text(
        model.appleMusicAccess == .noSubscription
          ? "Playing this Set in Orbis needs an Apple Music subscription."
          : "Orbis needs access to Apple Music to play this Set. You can allow it in Settings."
      )
      .font(.orbis.detail)
      .foregroundStyle(Color.orbis.muted)
      .multilineTextAlignment(.center)
      .accessibilityIdentifier("detail-apple-music-note")
    }
    .transition(.opacity.combined(with: .scale(0.96, anchor: .top)))
  }

  /// Play, the way an album page offers it: one wide button that starts the Set, resumes it, or
  /// pauses it when it is the one playing.
  private func playButton(_ set: SavedSet, isCurrent: Bool) -> some View {
    let isPlaying = model.playbackWantsSound(for: set.id)
    let isLoading = model.isPlaybackLoading(for: set.id)
    let resumes = !isCurrent && set.playbackPositionSeconds > 0
    let word = isPlaying ? "Pause" : resumes ? "Resume" : "Play"
    let left = resumes ? SetPresentation.timeLeft(set) : nil
    let progress = resumes ? SetPresentation.progress(set) : nil
    return Button {
      model.togglePlayback(set.id)
    } label: {
      // The time left rides in the button it describes; it gives way first when space is short.
      ViewThatFits(in: .horizontal) {
        playLabel(word, isPlaying: isPlaying, isLoading: isLoading, left: left)
        playLabel(word, isPlaying: isPlaying, isLoading: isLoading, left: nil)
      }
      .albumButton()
      .overlay(alignment: .bottom) {
        if let progress { ResumeProgress(fraction: progress) }
      }
    }
    .buttonStyle(.plain)
    .accessibilityLabel(word)
    .accessibilityValue(isLoading ? "Loading audio" : left ?? "")
    .sensoryFeedback(.impact(weight: .medium), trigger: isPlaying)
    .accessibilityIdentifier("detail-play-toggle")
  }

  private func playLabel(
    _ word: String, isPlaying: Bool, isLoading: Bool, left: String?
  ) -> some View {
    HStack(spacing: 8) {
      PlayLabel(word: word, isPlaying: isPlaying, isLoading: isLoading)
      if let left {
        Text(left)
          .font(.footnote.weight(.medium))
          .foregroundStyle(Color.orbis.tint.opacity(0.7))
      }
    }
    .lineLimit(1)
    .fixedSize()
  }

  /// Starts a part-played Set over, beside the Resume that would pick it up. It does not stretch,
  /// so where its share of the row cannot hold the words it is an icon and leaves Play and Play
  /// Next their width.
  private func playFromBeginningButton(_ set: SavedSet, iconOnly: Bool) -> some View {
    Button {
      Task { await model.playFromBeginning(set.id) }
    } label: {
      ViewThatFits(in: .horizontal) {
        if !iconOnly {
          Label("Play from Beginning", systemImage: "backward.end.fill").fixedSize()
        }
        Label("Play from Beginning", systemImage: "backward.end.fill").labelStyle(.iconOnly)
      }
      .albumButton(fills: false)
    }
    .buttonStyle(.plain)
    .help("Play from Beginning")
    .accessibilityIdentifier("detail-play-from-beginning")
  }

  /// Where a Set goes when it is not the one being started now. Both actions are offered only for
  /// a Set whose audio is kept, because a Set that cannot play cannot be queued either.
  private func queueActions(_ set: SavedSet, iconOnly: Bool) -> some View {
    Menu {
      Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
        Task { await model.playNext(set.id) }
      }
      .accessibilityIdentifier("detail-play-next")
      Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") {
        Task { await model.addToQueue(set.id) }
      }
      .accessibilityIdentifier("detail-add-to-queue")
    } label: {
      ViewThatFits(in: .horizontal) {
        if !iconOnly {
          Label("Play Next", systemImage: "text.badge.plus").fixedSize()
        }
        Label("Play Next", systemImage: "text.badge.plus").labelStyle(.iconOnly)
      }
      .albumButton(fills: false)
    } primaryAction: {
      Task { await model.playNext(set.id) }
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .accessibilityHint("Hold for Add to Queue")
    .accessibilityIdentifier("detail-queue-actions")
  }
}

/// The page an Orbis Link opens on a Set outside this Library (ADR 0023): the Set's shared facts
/// on the Set page's own header, with Save in place of Play.
private struct LinkedSetPage: View {
  let model: AppModel
  let state: AppModel.OpenedLink.State

  var body: some View {
    switch state {
    case .awaitingSignIn, .opening:
      LoadingState()
        .accessibilityIdentifier("detail-loading")
    case .shared(let set):
      let artwork = set.artworkUrl.flatMap(URL.init(string:))
      SetDetail(
        title: set.title,
        source: set.source.label,
        creator: set.creator,
        artwork: artwork,
        artworkStandIn: artwork,
        transport: {
          Button {
            Task { await model.saveOpenedLink() }
          } label: {
            Label("Save", systemImage: "plus").albumButton()
          }
          .buttonStyle(.plain)
          .disabled(model.isWorkingOnSet)
          .accessibilityHint("Saves this set to your library")
          .accessibilityIdentifier("linked-save")
        },
        management: { EmptyView() }
      )
      .toolbarTitleDisplayMode(.inline)
      .accessibilityIdentifier("linked-set")
    case .unavailable:
      ContentUnavailableView {
        Label("This set is not available", systemImage: "link")
      } description: {
        Text("Orbis has no set at this link.")
      }
      .accessibilityIdentifier("linked-unavailable")
    case .failed(let failure):
      UnavailableState(failure: failure, context: "opening a shared set") {
        Task { await model.retryOpenedLink() }
      }
      .accessibilityIdentifier("linked-error")
    }
  }
}

/// How far a paused Set got, drawn as a hairline along the foot of its Resume button.
private struct ResumeProgress: View {
  let fraction: Double

  var body: some View {
    Capsule()
      .fill(Color.orbis.tint.opacity(0.18))
      .overlay(alignment: .leading) {
        GeometryReader { proxy in
          Capsule()
            .fill(Color.orbis.tint)
            .frame(width: max(proxy.size.width * fraction, 3))
        }
      }
      .frame(height: 3)
      .padding(.horizontal, 18)
      .padding(.bottom, 7)
      .accessibilityHidden(true)
  }
}

extension View {
  /// The grey button an album page lays side by side with others, its words in the tint. One
  /// that does not fill is only as wide as its label.
  fileprivate func albumButton(fills: Bool = true) -> some View {
    font(.body.weight(.semibold))
      .foregroundStyle(Color.orbis.tint)
      // Inset, so a label that only just fits gives way to its shorter form rather than
      // running to the button's edges.
      .padding(.horizontal, 12)
      .frame(minWidth: 48, maxWidth: fills ? .infinity : nil, minHeight: 48)
      .background(Color.orbis.paperRaised, in: .rect(cornerRadius: Radius.row))
      .contentShape(.rect(cornerRadius: Radius.row))
  }
}

struct TracklistSection: View {
  @Bindable var model: AppModel
  let set: SavedSet
  /// The iPhone page says nothing for a Set with no Tracklist; its More menu offers Find
  /// Tracklist instead.
  var hidesNone = false

  @ViewBuilder
  var body: some View {
    let tracklist = model.tracklists[set.id]
    let state = tracklist?.state ?? set.tracklistState
    switch state {
    case .ready, .pending:
      // A refresh keeps the Cues on screen while Versos scans the Set again.
      if let cues = tracklist?.cues, !cues.isEmpty {
        let selectedPosition =
          model.audioPlayer.currentSetId == set.id
          ? model.audioPlayer.currentCue?.position : resumeCue(in: cues)
        VStack(alignment: .leading, spacing: 0) {
          Divider()
          ForEach(cues) { cue in
            cueRow(cue, selected: cue.position == selectedPosition)
            Divider().padding(.leading, 38)
          }
          HStack {
            Text(cues.count == 1 ? "1 track" : "\(cues.count) tracks")
              .font(.subheadline)
              .foregroundStyle(Color.orbis.muted)
            Spacer()
            if state == .ready { refreshButton }
          }
          .padding(.top, 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tracklist")
      } else if Self.isReading(tracklist, saved: set.tracklistState) {
        // A screen tall on the iPhone page, so what follows the Tracklist is out of sight when the
        // Cues push it down.
        let row = progressRow("Loading tracklist…")
          .accessibilityIdentifier("tracklist-loading")
        if hidesNone {
          row.containerRelativeFrame(.vertical, alignment: .top)
        } else {
          row
        }
      } else if state == .ready {
        refreshButton
      }
      if state == .pending {
        progressRow("Finding tracklist…")
          .accessibilityIdentifier("tracklist-pending")
      }
    case .none:
      if !hidesNone {
        HStack(spacing: 8) {
          Text("No tracklist found")
            .foregroundStyle(Color.orbis.muted)
          refreshButton
        }
        .font(.orbis.detail)
      }
    case .failed:
      HStack(spacing: 8) {
        Text("Tracklist unavailable")
          .foregroundStyle(Color.orbis.muted)
        Button {
          Task { await model.retryTracklist(set.id) }
        } label: {
          Text("Try again").contentShape(TouchTarget())
        }
      }
      .font(.orbis.detail)
      .accessibilityIdentifier("tracklist-retry")
    }
  }

  /// Whether the Library knows of a Tracklist that has not been read yet. Refresh is for one that
  /// has: offered before, it starts a scan nobody needs, then jumps away as the Cues arrive.
  static func isReading(_ tracklist: Tracklist?, saved: TracklistState) -> Bool {
    tracklist == nil && saved == .ready
  }

  private func progressRow(_ text: LocalizedStringKey) -> some View {
    HStack(spacing: 8) {
      ProgressView()
        .controlSize(.small)
      Text(text)
        .foregroundStyle(Color.orbis.muted)
    }
    .font(.orbis.detail)
    .accessibilityElement(children: .combine)
  }

  /// Asks Versos to scan the Set again, for a tracklist the upload gained after it was saved.
  private var refreshButton: some View {
    Button {
      Task { await model.retryTracklist(set.id) }
    } label: {
      Text("Refresh tracklist").contentShape(TouchTarget())
    }
    .font(.orbis.detail)
    .accessibilityIdentifier("tracklist-refresh")
  }

  /// The cue a paused Set will resume inside, so the page shows where the person stopped.
  private func resumeCue(in cues: [Cue]) -> Int? {
    let position = TimeInterval(set.playbackPositionSeconds)
    guard position > 0 else { return nil }
    return cues.last { ($0.startSeconds ?? .infinity) <= position }?.position
  }

  @ViewBuilder
  private func cueRow(_ cue: Cue, selected: Bool) -> some View {
    if let start = cue.startSeconds {
      Button {
        Task { await model.playCue(cue, in: set.id) }
      } label: {
        cueContent(cue, start: start, selected: selected)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(
        "\(cue.title), \(cue.artist), starts at \(SetPresentation.timestamp(start))"
      )
      .accessibilityAddTraits(selected ? .isSelected : [])
      .accessibilityIdentifier("cue-\(cue.position)")
    } else {
      cueContent(cue, start: nil, selected: selected)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(cue.title), \(cue.artist)")
        .accessibilityIdentifier("cue-\(cue.position)")
    }
  }

  /// The start time follows the artist, where it reads as a place in the mix; a trailing column
  /// would read as the track's length.
  private func cueContent(_ cue: Cue, start: TimeInterval?, selected: Bool) -> some View {
    let isCurrent = model.audioPlayer.currentSetId == set.id
    return HStack(spacing: 14) {
      Group {
        if selected {
          EqualizerBars(isPlaying: isCurrent && model.audioPlayer.state == .playing)
            .frame(height: 14)
        } else {
          Text(cue.position + 1, format: .number)
            .font(.body)
            .monospacedDigit()
            .foregroundStyle(Color.orbis.muted)
        }
      }
      .frame(width: 24)
      VStack(alignment: .leading, spacing: 1) {
        Text(cue.title)
          .font(.body.weight(selected ? .semibold : .regular))
        Text(
          [cue.artist, start.map(SetPresentation.timestamp)].compactMap { $0 }.joined(
            separator: " · ")
        )
        .font(.footnote)
        .monospacedDigit()
        .foregroundStyle(Color.orbis.muted)
      }
      .lineLimit(1)
      Spacer(minLength: 0)
    }
    .frame(minHeight: 54)
    .contentShape(.rect)
    .orbisAnimation(.cueChanged, value: selected)
  }

}
