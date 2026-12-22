import OrbisKit

#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// One Set's page: its picture, its words and what a person does to it on the left, and its whole
  /// Tracklist on the right, open where they stopped. It fills the screen, so the tab bar leaves
  /// until Menu goes back.
  ///
  /// The page reads the Set from the model on every pass rather than holding a copy, so a change
  /// made on a phone shows up here on the next refresh and a removal closes the page.
  struct TVSetDetail: View {
    @Bindable var model: AppModel
    let setId: String

    var body: some View {
      Group {
        if let set = model.savedSet(setId) {
          page(set)
        } else if case .loaded = model.library, let link = model.openedLink, link.setId == setId {
          TVLinkedSet(model: model, state: link.state)
        } else if case .loaded = model.library {
          ContentUnavailableView {
            Label("This set is gone", systemImage: "questionmark.folder")
          } description: {
            Text("It was removed from your library.")
          }
          .tvHoldsFocus()
          .accessibilityIdentifier("detail-missing")
        } else {
          TVLoading()
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      // A page with nothing to press keeps the bar, or the remote would have nowhere to be.
      .toolbar(model.savedSet(setId) == nil ? .automatic : .hidden, for: .tabBar)
      .onChange(of: model.setFailure) { _, failure in
        if let failure { AccessibilityNotification.Announcement(failure.message).post() }
      }
      .onChange(of: model.queueNotice) { _, notice in
        if let notice { AccessibilityNotification.Announcement(notice).post() }
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tv-set-page")
    }

    private func page(_ set: SavedSet) -> some View {
      HStack(alignment: .top, spacing: 80) {
        VStack(alignment: .leading, spacing: 28) {
          TVPicture(
            url: SetPresentation.pageArtwork(set), isSquare: set.hasSquareArtwork,
            nameplate: set.shownName.byline.flatMap { $0.isEmpty ? nil : $0 } ?? set.shownName.title,
            progress: SetPresentation.progress(of: set)
          )
          .shadow(color: .black.opacity(0.45), radius: 36, y: 20)
          .accessibilityHidden(true)
          words(set)
          TVSetActions(model: model, set: set)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusSection()
        TVSetTracklist(model: model, set: set)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .focusSection()
      }
      .background { TVSetBackdrop(url: SetPresentation.pageArtwork(set)) }
      .task(id: setId) {
        if set.source == .appleMusic { await model.checkAppleMusicAccess() }
      }
      .task(id: model.tracklistRead(setId)) {
        if model.followsTracklist(set) { await model.loadTracklist(setId) }
      }
      // Keyed on whether the Set is downloading, so a download asked for on this page is followed
      // from the moment the service accepts it, and moving from queued to downloading does not
      // start the watch over.
      .task(id: set.isDownloading ? setId : nil) { await model.followDownload(setId) }
    }

    private func words(_ set: SavedSet) -> some View {
      VStack(alignment: .leading, spacing: 8) {
        Text(set.shownName.title)
          .font(.title3.bold())
          .lineLimit(3)
          .accessibilityAddTraits(.isHeader)
          .accessibilityIdentifier("detail-title")
        byline(set)
        tags(set)
      }
      .font(.body)
      .lineLimit(1)
    }

    /// Who plays, which opens the Library on them when Orbis knows them, and how long it runs.
    @ViewBuilder private func byline(_ set: SavedSet) -> some View {
      if let name = set.shownName.byline, !name.isEmpty, let show = model.showByline(of: set) {
        HStack(spacing: 0) {
          Button(name, action: show)
            .buttonStyle(TVWordButtonStyle(isPlain: true))
            .accessibilityHint("Shows the Library filtered by them")
            .accessibilityIdentifier("detail-byline")
          if let seconds = set.durationSeconds, seconds > 0 {
            Text("· \(SetPresentation.length(seconds))")
              .fixedSize()
          }
        }
        // The words, not the capsule around them, line up with the title.
        .padding(.leading, -TVWordButtonStyle.inset)
      } else {
        Text(SetPresentation.subtitle(set) ?? set.source.label)
      }
    }

    /// What the Set is. Each opens the Library filtered by it.
    @ViewBuilder private func tags(_ set: SavedSet) -> some View {
      let automatic = TVTags.line(of: set)
      if !automatic.isEmpty || !set.tags.isEmpty {
        ScrollView(.horizontal) {
          HStack(spacing: 12) {
            ForEach(automatic) { tag in
              let label = SetPresentation.tagLabel(tag, on: set)
              Button(label) { model.showAutoTags([tag]) }
                .accessibilityLabel("\(tag.facet.title), \(label)")
                .accessibilityIdentifier("detail-auto-tag-\(tag.id)")
            }
            ForEach(set.tags, id: \.self) { tag in
              Button(tag) { model.showTag(tag) }
                .accessibilityLabel("Tag, \(tag)")
                .accessibilityIdentifier("detail-tag-\(tag)")
            }
          }
          .buttonStyle(TVWordButtonStyle())
          .accessibilityHint("Shows the Library filtered by it")
        }
        .scrollIndicators(.hidden)
        .focusSection()
      }
    }
  }

  /// The artwork as light only, behind a page's words.
  struct TVSetBackdrop: View {
    let url: URL?

    var body: some View {
      Color.black
        .overlay {
          if let url {
            CachedImage(url: url) { image in
              image.resizable().aspectRatio(contentMode: .fill)
                .blur(radius: 80, opaque: true)
            } placeholder: {
              Color.orbis.paper
            }
            .overlay(.black.opacity(0.6))
          } else {
            TintGlow()
          }
        }
        .clipped()
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
  }

  /// Play, Start Over and More; or the download, while the audio is not kept yet. The service does
  /// the work, so the TV may ask. An Apple Music Set this TV cannot play says why instead.
  private struct TVSetActions: View {
    let model: AppModel
    let set: SavedSet
    @FocusState private var focus: Focus?

    private enum Focus {
      case play
      case cancel
    }

    var body: some View {
      VStack(alignment: .leading, spacing: 16) {
        HStack(spacing: 24) {
          if self.set.source == .appleMusic, !model.appleMusicAccess.offersPlay {
            appleMusicNote
          } else if self.set.isPlayable {
            playButton
            if model.canPlayFromBeginning(self.set) {
              Button("Start Over") { Task { await model.playFromBeginning(self.set.id) } }
                .accessibilityIdentifier("detail-play-from-beginning")
            }
            more
          } else if self.set.source.isDownloadable {
            downloadButtons
          }
        }
        .buttonBorderShape(.capsule)
        .defaultFocus($focus, isDownloading ? .cancel : .play)
        // An Orbis Link that changes tabs sends focus to the bar, which this page hides.
        .onAppear { focus = isDownloading ? .cancel : .play }
        .onChange(of: model.downloadPhase(self.set)) { _, phase in
          model.downloadControlShowed(phase, for: self.set.id)
        }
        if let failure = model.setFailure {
          Text(failure.message)
            .foregroundStyle(OrbisColor.destructive)
            .accessibilityIdentifier("detail-error")
        } else if let notice = model.queueNotice {
          Text(notice)
            .foregroundStyle(.white.opacity(0.7))
            .accessibilityIdentifier("detail-queue-notice")
        }
      }
      .font(.body)
    }

    private var isDownloading: Bool {
      switch model.downloadPhase(self.set) {
      case .queued, .downloading: true
      case .available, .failed: false
      }
    }

    private var playButton: some View {
      let isPlaying = model.playbackWantsSound(for: self.set.id)
      let resumes = model.audioPlayer.currentSetId != self.set.id && self.set.playbackPositionSeconds > 0
      let position = SetPresentation.timestamp(TimeInterval(self.set.playbackPositionSeconds))
      return Button {
        model.togglePlayback(self.set.id)
      } label: {
        Label(
          isPlaying ? "Pause" : resumes ? "Resume from \(position)" : "Play",
          systemImage: isPlaying ? "pause.fill" : "play.fill"
        )
        .monospacedDigit()
      }
      .focused($focus, equals: .play)
      .accessibilityIdentifier("detail-play-toggle")
    }

    private var more: some View {
      Menu {
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
          Task { await model.playNext(self.set.id) }
        }
        .accessibilityIdentifier("detail-play-next")
        Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") {
          Task { await model.addToQueue(self.set.id) }
        }
        .accessibilityIdentifier("detail-add-to-queue")
      } label: {
        Image(systemName: "ellipsis")
      }
      .buttonBorderShape(.circle)
      .accessibilityLabel("More")
      .accessibilityIdentifier("detail-more")
    }

    /// The TV has no browser to open the album in, so the words send the person to the Apple Music
    /// app. Focusable so that VoiceOver reaches it.
    private var appleMusicNote: some View {
      Label(
        model.appleMusicAccess == .noSubscription
          ? "Playing this Set in Orbis needs an Apple Music subscription. Open the album in the Apple Music app."
          : "Orbis needs access to Apple Music to play this Set. Allow it in Settings, or open the album in the "
            + "Apple Music app.",
        systemImage: SetPresentation.sourceSymbol(self.set.source)
      )
      .foregroundStyle(.white.opacity(0.7))
      .focusable()
      .focused($focus, equals: .play)
      .accessibilityIdentifier("detail-apple-music-note")
    }

    /// A button to start or retry, and while the service works a progress label beside Cancel.
    @ViewBuilder private var downloadButtons: some View {
      let phase = model.downloadPhase(self.set)
      let label = DownloadCapsule.label(for: phase)
      if isDownloading {
        Button("Cancel Download", systemImage: "xmark") {
          Task { await model.cancelAudioDownload(self.set.id) }
        }
        .focused($focus, equals: .cancel)
        .accessibilityIdentifier("detail-cancel-download")
        Label(label, systemImage: "arrow.down")
          .monospacedDigit()
          .accessibilityIdentifier("detail-download-progress")
      } else {
        Button(label, systemImage: phase == .failed ? "arrow.clockwise" : "arrow.down") {
          model.markDownloadRequested(self.set.id)
          Task { await model.downloadAudio(self.set.id) }
        }
        .focused($focus, equals: .play)
        .accessibilityIdentifier(phase == .failed ? "detail-retry-download" : "detail-download")
      }
    }
  }

  /// Every track as a row, open at the one that plays or the one the person stopped in, which is
  /// also where the remote lands. A press plays from that track.
  private struct TVSetTracklist: View {
    let model: AppModel
    let set: SavedSet
    @FocusState private var focus: Int?

    var body: some View {
      let tracklist = model.tracklists[self.set.id]
      let cues = tracklist?.cues ?? []
      if !cues.isEmpty {
        list(cues)
      } else {
        switch tracklist?.state ?? self.set.tracklistState {
        case .pending:
          HStack(spacing: 16) {
            ProgressView()
            Text("Finding tracklist…")
          }
          .foregroundStyle(.white.opacity(0.7))
          .accessibilityElement(children: .combine)
          .accessibilityIdentifier("tracklist-pending")
        case .none:
          Text("No tracklist found")
            .foregroundStyle(.white.opacity(0.7))
            .accessibilityIdentifier("tracklist-none")
        case .failed:
          VStack(alignment: .leading, spacing: 24) {
            Text("Tracklist unavailable")
              .foregroundStyle(.white.opacity(0.7))
            Button("Try again") { Task { await model.retryTracklist(self.set.id) } }
              .buttonBorderShape(.capsule)
          }
          .accessibilityIdentifier("tracklist-retry")
        case .ready:
          EmptyView()
        }
      }
    }

    private var isInPlayer: Bool { model.audioPlayer.currentSetId == self.set.id }

    /// The track that plays, or the one a saved position is inside.
    private func markedPosition(_ cues: [Cue]) -> Int? {
      if isInPlayer { return model.audioPlayer.currentCue?.position }
      let stopped = TimeInterval(self.set.playbackPositionSeconds)
      guard stopped > 0 else { return nil }
      return cues.last { ($0.startSeconds ?? .infinity) <= stopped }?.position
    }

    private func list(_ cues: [Cue]) -> some View {
      let marked = markedPosition(cues)
      return VStack(alignment: .leading, spacing: 12) {
        Text("Tracklist \(Text(cues.count, format: .number).foregroundStyle(.white.opacity(0.7)))")
          .font(.headline.bold())
          .accessibilityLabel(cues.count == 1 ? "Tracklist, 1 track" : "Tracklist, \(cues.count) tracks")
          .accessibilityAddTraits(.isHeader)
        ScrollViewReader { proxy in
          List(cues) { cue in
            row(cue, isMarked: cue.position == marked)
              .id(cue.position)
          }
          .listStyle(.plain)
          .defaultFocus($focus, marked ?? cues.first?.position, priority: .userInitiated)
          .onAppear {
            if let marked { proxy.scrollTo(marked, anchor: .center) }
          }
        }
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tracklist")
    }

    @ViewBuilder private func row(_ cue: Cue, isMarked: Bool) -> some View {
      let state = !isMarked ? nil : isInPlayer ? "Playing" : "You stopped here"
      Group {
        if let start = cue.startSeconds {
          Button {
            Task { await model.playCue(cue, in: self.set.id) }
          } label: {
            content(cue, state: state)
          }
          .accessibilityLabel(
            [cue.title, cue.artist, "starts at \(SetPresentation.spoken(start))", state]
              .compactMap { $0 }.joined(separator: ", "))
        } else {
          // It has no place to go to, but the remote must be able to scroll past it.
          content(cue, state: nil)
            .focusable()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(cue.title), \(cue.artist)")
        }
      }
      .focused($focus, equals: cue.position)
      .listRowBackground(
        RoundedRectangle(cornerRadius: Radius.cover).fill(.white.opacity(isMarked ? 0.14 : 0))
      )
      .accessibilityAddTraits(isMarked ? .isSelected : [])
      .accessibilityIdentifier("cue-\(cue.position)")
    }

    private func content(_ cue: Cue, state: String?) -> some View {
      HStack(spacing: 28) {
        Text(cue.startSeconds.map(SetPresentation.timestamp) ?? "")
          .monospacedDigit()
          .foregroundStyle(.secondary)
          .frame(minWidth: 110, alignment: .leading)
        VStack(alignment: .leading, spacing: 2) {
          Text(cue.title)
            .font(.body.weight(.medium))
          Text(cue.artist)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
        if let state {
          Text(state)
            .font(.caption)
            .layoutPriority(1)
        }
      }
      .font(.body)
      .lineLimit(1)
    }
  }

  /// The page an Orbis Link opens on a Set outside this Library (ADR 0023): its shared facts, with
  /// Save.
  private struct TVLinkedSet: View {
    let model: AppModel
    let state: AppModel.OpenedLink.State

    var body: some View {
      switch state {
      case .awaitingSignIn, .opening:
        TVLoading()
      case .shared(let set):
        ContentUnavailableView {
          Label(set.shownName.title, systemImage: SetPresentation.sourceSymbol(set.source))
        } description: {
          Text([set.shownName.byline, set.source.label].compactMap { $0 }.joined(separator: " · "))
        } actions: {
          Button("Save", systemImage: "plus") { Task { await model.saveOpenedLink() } }
            .disabled(model.isWorkingOnSet)
            .accessibilityIdentifier("linked-save")
          if let failure = model.setFailure {
            Text(failure.message)
              .foregroundStyle(OrbisColor.destructive)
              .accessibilityIdentifier("detail-error")
          }
        }
        .accessibilityIdentifier("linked-set")
      case .unavailable:
        ContentUnavailableView {
          Label("This set is not available", systemImage: "link")
        } description: {
          Text("Orbis has no set at this link.")
        }
        .tvHoldsFocus()
        .accessibilityIdentifier("linked-unavailable")
      case .failed(let failure):
        UnavailableState(failure: failure, context: "opening a shared set") {
          Task { await model.retryOpenedLink() }
        }
        .accessibilityIdentifier("linked-error")
      }
    }
  }
#endif
