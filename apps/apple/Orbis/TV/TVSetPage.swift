import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// One Set's page on the TV: its artwork large on the left, its words and the few things a
  /// person does to it on the right, and its Tracklist under both.
  ///
  /// The page reads the Set from the model on every pass rather than holding a copy, so a change
  /// made on a phone shows up here on the next refresh and a removal closes the page.
  struct TVSetPage: View {
    @Bindable var model: AppModel
    let setId: String
    @FocusState private var focus: Focus?
    @Environment(\.reducesMotion) private var reduceMotion

    private enum Focus {
      case play
      case cancel
    }

    var body: some View {
      Group {
        if let set = model.savedSet(setId) {
          page(set)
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
        } else if case .loaded = model.library, let link = model.openedLink, link.setId == setId {
          linked(link.state)
        } else if case .loaded = model.library {
          ContentUnavailableView {
            Label("This set is gone", systemImage: "questionmark.folder")
          } description: {
            Text("It was removed from your library.")
          }
          .accessibilityIdentifier("detail-missing")
        } else {
          TVLoading()
        }
      }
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
      ScrollView {
        VStack(alignment: .leading, spacing: 56) {
          HStack(alignment: .center, spacing: 72) {
            Artwork(
              url: SetPresentation.pageArtwork(set), seed: set.title, size: .header,
              progress: SetPresentation.progress(of: set)
            )
            .shadow(color: .black.opacity(0.45), radius: 36, y: 20)
            .frame(maxWidth: 760)
            VStack(alignment: .leading, spacing: 18) {
              Eyebrow(set.creator ?? set.source.label)
              Text(set.title)
                .font(.orbis.largeTitle)
                .lineLimit(3)
                .accessibilityAddTraits(.isHeader)
              if let seconds = set.durationSeconds, seconds > 0 {
                Text(SetPresentation.length(seconds))
                  .font(.title3)
                  .foregroundStyle(.secondary)
              }
              if !set.tags.isEmpty {
                TVTagChips(
                  tags: set.tags, counts: [:], identifierPrefix: "detail-tag",
                  hint: "Shows the library filtered by this tag", verticalInset: 0
                ) { tag in
                  model.showTag(tag)
                }
              }
              actions(set)
                .padding(.top, 8)
              if let failure = model.setFailure {
                Text(failure.message)
                  .font(.orbis.body)
                  .foregroundStyle(OrbisColor.destructive)
                  .accessibilityIdentifier("detail-error")
              }
              if let notice = model.queueNotice {
                Text(notice)
                  .font(.orbis.body)
                  .foregroundStyle(.secondary)
                  .accessibilityIdentifier("detail-queue-notice")
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .focusSection()
          TVTracklist(model: model, set: set)
        }
        .padding(.vertical, TVLayout.liftInset)
      }
      .scrollClipDisabled()
      .background { ArtworkGlow(url: SetPresentation.pageArtwork(set)) }
      .defaultFocus($focus, isDownloading(set) ? .cancel : .play)
    }

    /// The page an Orbis Link opens on a Set outside this Library (ADR 0023): its shared facts,
    /// with Save.
    @ViewBuilder private func linked(_ state: AppModel.OpenedLink.State) -> some View {
      switch state {
      case .awaitingSignIn, .opening:
        TVLoading()
      case .shared(let set):
        ContentUnavailableView {
          Label(set.title, systemImage: SetPresentation.sourceSymbol(set.source))
        } description: {
          Text([set.creator, set.source.label].compactMap { $0 }.joined(separator: " · "))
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
        .accessibilityIdentifier("linked-unavailable")
      case .failed(let failure):
        UnavailableState(failure: failure, context: "opening a shared set") {
          Task { await model.retryOpenedLink() }
        }
        .accessibilityIdentifier("linked-error")
      }
    }

    private func isDownloading(_ set: SavedSet) -> Bool {
      switch model.downloadPhase(set) {
      case .queued, .downloading: true
      case .available, .failed: false
      }
    }

    /// Play and the queue actions, or the Download when the audio is not kept yet; the service
    /// does the work, so the TV may ask. An Apple Music Set this TV cannot play says why instead.
    @ViewBuilder private func actions(_ set: SavedSet) -> some View {
      HStack(spacing: 20) {
        if set.source == .appleMusic, !model.appleMusicAccess.offersPlay {
          appleMusicNote(set)
        } else if set.isPlayable {
          playButton(set)
          if model.canPlayFromBeginning(set) {
            Button {
              Task { await model.playFromBeginning(set.id) }
            } label: {
              Label("Play from Beginning", systemImage: "backward.end.fill")
            }
            .buttonStyle(.glass)
            .accessibilityIdentifier("detail-play-from-beginning")
          }
          Button {
            Task { await model.playNext(set.id) }
          } label: {
            Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
          }
          .buttonStyle(.glass)
          .accessibilityIdentifier("detail-play-next")
          Button {
            Task { await model.addToQueue(set.id) }
          } label: {
            Label("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward")
          }
          .buttonStyle(.glass)
          .accessibilityIdentifier("detail-add-to-queue")
        } else if set.source.isDownloadable {
          downloadButtons(set)
        }
      }
      .orbisAnimation(.downloadProgressed, value: set.isPlayable)
      .onChange(of: model.downloadPhase(set)) { _, phase in
        model.downloadControlShowed(phase, for: set.id)
      }
    }

    /// What an Apple Music Set shows in place of Play when this TV cannot play it. The TV has no
    /// browser to open the album in, so the words send the person to the Apple Music app. It is
    /// focusable so that VoiceOver reaches it.
    private func appleMusicNote(_ set: SavedSet) -> some View {
      Label(
        model.appleMusicAccess == .noSubscription
          ? "Playing this Set in Orbis needs an Apple Music subscription. Open the album in the Apple Music app."
          : "Orbis needs access to Apple Music to play this Set. Allow it in Settings, or open the album in the "
            + "Apple Music app.",
        systemImage: SetPresentation.sourceSymbol(set.source)
      )
      .font(.orbis.body)
      .foregroundStyle(.secondary)
      .focusable()
      .accessibilityIdentifier("detail-apple-music-note")
    }

    private func playButton(_ set: SavedSet) -> some View {
      let player = model.audioPlayer
      let isCurrent = player.currentSetId == set.id
      let isPlaying = model.playbackWantsSound(for: set.id)
      let resumes = !isCurrent && set.playbackPositionSeconds > 0
      return Button {
        model.togglePlayback(set.id)
      } label: {
        Label(
          isPlaying ? "Pause" : resumes ? "Resume" : "Play",
          systemImage: isPlaying ? "pause.fill" : "play.fill"
        )
        .orbisSymbolReplace()
      }
      .buttonStyle(.glassProminent)
      .tint(Color.orbis.tint)
      .focused($focus, equals: .play)
      .accessibilityIdentifier("detail-play-toggle")
    }

    /// `DownloadCapsule` answers a tap, which no remote makes, so the TV draws its phase and words
    /// itself: a button to start or retry, and while the service works a focusable progress label
    /// beside Cancel.
    @ViewBuilder private func downloadButtons(_ set: SavedSet) -> some View {
      let phase = model.downloadPhase(set)
      let label = DownloadCapsule.label(for: phase)
      if isDownloading(set) {
        Label(label, systemImage: "arrow.down")
          .monospacedDigit()
          .contentTransition(.numericText())
          .padding(.horizontal, 28)
          .padding(.vertical, 16)
          .glassEffect(.regular, in: .capsule)
          .focusable()
          .accessibilityIdentifier("detail-download")
        Button {
          Task { await model.cancelAudioDownload(set.id) }
        } label: {
          Label("Cancel Download", systemImage: "xmark")
        }
        .buttonStyle(.glass)
        .focused($focus, equals: .cancel)
        .accessibilityIdentifier("detail-cancel-download")
      } else {
        Button {
          withAnimation(OrbisMotion.downloadProgressed.curve(reduceMotion: reduceMotion).animation) {
            model.markDownloadRequested(set.id)
          }
          Task { await model.downloadAudio(set.id) }
        } label: {
          Label(label, systemImage: phase == .failed ? "arrow.clockwise" : "arrow.down")
        }
        .buttonStyle(.glassProminent)
        .tint(Color.orbis.tint)
        .focused($focus, equals: .play)
        .accessibilityIdentifier(phase == .failed ? "detail-retry-download" : "detail-download")
      }
    }
  }

  /// The Tracklist as focusable rows, the playing Cue marked with the bars.
  private struct TVTracklist: View {
    @Bindable var model: AppModel
    let set: SavedSet

    @ViewBuilder var body: some View {
      let tracklist = model.tracklists[set.id]
      let state = tracklist?.state ?? set.tracklistState
      switch state {
      case .ready:
        if let cues = tracklist?.cues, !cues.isEmpty {
          let selectedPosition =
            model.audioPlayer.currentSetId == set.id
            ? model.audioPlayer.currentCue?.position : nil
          LazyVStack(alignment: .leading, spacing: 8) {
            SectionHeading("Tracklist", subtitle: cues.count == 1 ? "1 track" : "\(cues.count) tracks")
              .padding(.bottom, 12)
            ForEach(cues) { cue in
              cueRow(cue, selected: cue.position == selectedPosition)
            }
          }
          .focusSection()
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("tracklist")
        }
      case .failed:
        HStack(spacing: 20) {
          Text("Tracklist unavailable")
            .foregroundStyle(.secondary)
          Button("Try again") { Task { await model.retryTracklist(set.id) } }
            .buttonStyle(.glass)
        }
        .font(.orbis.body)
        .accessibilityIdentifier("tracklist-retry")
      case .pending, .none:
        EmptyView()
      }
    }

    @ViewBuilder private func cueRow(_ cue: Cue, selected: Bool) -> some View {
      if let start = cue.startSeconds {
        Button {
          Task { await model.playCue(cue, in: set.id) }
        } label: {
          cueContent(cue, start: start, selected: selected)
        }
        .buttonStyle(.card)
        .accessibilityLabel(cue.spoken("starts at \(SetPresentation.spoken(start))"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("cue-\(cue.position)")
      } else {
        cueContent(cue, start: nil, selected: selected)
          .padding(.horizontal, 24)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(cue.spoken())
          .accessibilityIdentifier("cue-\(cue.position)")
      }
    }

    private func cueContent(_ cue: Cue, start: TimeInterval?, selected: Bool) -> some View {
      HStack(spacing: 24) {
        Group {
          if selected {
            EqualizerBars(isPlaying: model.audioPlayer.state == .playing)
              .frame(height: 22)
          } else {
            Text(cue.position + 1, format: .number)
              .font(.title3)
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
        }
        .frame(minWidth: 48, alignment: .trailing)
        VStack(alignment: .leading, spacing: 2) {
          Text(cue.title)
            .font(.title3.weight(selected ? .semibold : .regular))
          if !cue.artist.isEmpty {
            Text(cue.artist)
              .font(.body)
              .foregroundStyle(.secondary)
          }
        }
        .lineLimit(1)
        Spacer(minLength: 0)
        Text(start.map(SetPresentation.timestamp) ?? "")
          .font(.body)
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 24)
      .padding(.vertical, 14)
      .frame(maxWidth: .infinity)
      .orbisAnimation(.cueChanged, value: selected)
    }
  }
#endif
