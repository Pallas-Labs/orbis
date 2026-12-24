import OrbisKit

#if os(tvOS)
  import OrbisDesign
  import SwiftUI
  import UIKit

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
          TVLibrarySet(model: model, set: set)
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
      .tvPage(model.savedSet(setId), saysFailure: false)
      // A page with nothing to press keeps the bar, or the remote would have nowhere to be.
      .toolbar(model.savedSet(setId) == nil ? .automatic : .hidden, for: .tabBar)
      .onChange(of: model.queueNotice) { _, notice in
        guard let notice else { return }
        // The remote goes back to More as the menu closes, and its name must not cut this off.
        var words = AttributedString(notice)
        words.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(words).post()
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tv-set-page")
    }
  }

  /// The page of a Set in this Library: in two halves with a Tracklist, and one group without. The
  /// buttons are the same views in both, so the remote stays on its button when a Tracklist arrives.
  private struct TVLibrarySet: View {
    let model: AppModel
    let set: SavedSet
    /// How the page is laid out. Nil before it appears.
    @State private var isHalved: Bool?
    @State private var pageFocus = TVPageFocus()
    @State private var isAsking = false
    @State private var hasAsked = false
    /// Whether the person changed the queue from this page. The model's notice is not of one Set.
    @State private var hasQueued = false
    @State private var queueWords = BriefWords()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Artwork beside a Tracklist leaves room for the place and the buttons under it.
    private static let besideTracklist: CGFloat = 640
    private static let alone = CGSize(width: 960, height: 540)

    private var tracklist: Tracklist? { model.tracklists[self.set.id] }
    private var hasTracklist: Bool { SetPlace.hasTracklist(tracklist, saved: self.set.tracklistState) }

    var body: some View {
      let isHalved = isHalved ?? hasTracklist
      let group =
        isHalved
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: TVSpace.heading))
        : AnyLayout(HStackLayout(alignment: .center, spacing: TVSpace.halves))
      HStack(alignment: .top, spacing: TVSpace.halves) {
        group {
          artwork
            .frame(maxWidth: isHalved ? Self.besideTracklist : Self.alone.width, alignment: .leading)
            // Over the words it takes the height they leave, which is less with a long title. Beside
            // them it takes its width first.
            .layoutPriority(isHalved ? -1 : 1)
          VStack(alignment: .leading, spacing: TVSpace.heading) {
            words(self.set)
            if !isHalved { Spacer(minLength: 0) }
            TVSetProgress(model: model, set: self.set, cues: tracklist?.cues ?? [], note: note, queueWords: queueWords)
            TVSetActions(
              model: model, set: self.set, offersSearch: !hasTracklist, isSearching: isAsking || state == .pending,
              findTracklist: findTracklist, hasQueued: $hasQueued)
          }
          .frame(maxWidth: isHalved ? .infinity : nil, alignment: .leading)
          .frame(height: isHalved ? nil : Self.alone.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isHalved ? .topLeading : .leading)
        .focusSection()
        if isHalved {
          TVSetTracklist(model: model, set: self.set)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .focusSection()
            .transition(.opacity)
        }
      }
      .padding(.top, TVSpace.controls)
      .background { TVPageFocusMarker(focus: pageFocus) }
      .onAppear { arrange(isAnimated: false) }
      .onChange(of: hasTracklist) { arrange(isAnimated: true) }
      .onChange(of: model.queueNotice) { _, notice in
        if hasQueued { queueWords.say(notice) }
      }
      .task(id: queueWords.turn) { await queueWords.end() }
      // An open menu has closed, or the remote moved.
      .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { _ in
        arrange(isAnimated: true)
      }
      .task(id: self.set.id) {
        if self.set.source == .appleMusic { await model.checkAppleMusicAccess() }
      }
      .task(id: model.tracklistRead(self.set.id)) {
        if model.followsTracklist(self.set) { await model.loadTracklist(self.set.id) }
      }
      // Keyed on whether the Set is downloading, so a download asked for on this page is followed
      // from the moment the service accepts it, and moving from queued to downloading does not
      // start the watch over.
      .task(id: self.set.isDownloading ? self.set.id : nil) { await model.followDownload(self.set.id) }
    }

    private var artwork: some View {
      TVPicture(
        url: SetPresentation.pageArtwork(self.set), isSquare: self.set.hasSquareArtwork,
        nameplate: self.set.shownName.byline.flatMap { $0.isEmpty ? nil : $0 } ?? self.set.shownName.title
      )
      .shadow(color: .black.opacity(0.45), radius: 36, y: 20)
      .accessibilityHidden(true)
    }

    /// Gives the page the layout for what it has, but not under an open menu, which would lose its
    /// button.
    private func arrange(isAnimated: Bool) {
      guard isHalved != hasTracklist, isHalved == nil || !pageFocus.isElsewhere else { return }
      withAnimation(isAnimated && !reduceMotion ? .easeInOut(duration: 0.5) : nil) { isHalved = hasTracklist }
    }

    private var state: TracklistState { tracklist?.state ?? self.set.tracklistState }

    private var note: String? {
      hasTracklist ? nil : SetPlace.note(on: state, isAsking: isAsking, hasAsked: hasAsked)
    }

    private func findTracklist() {
      isAsking = true
      hasAsked = true
      Task {
        await model.retryTracklist(self.set.id)
        isAsking = false
      }
    }

    private func words(_ set: SavedSet) -> some View {
      VStack(alignment: .leading, spacing: TVSpace.words) {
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
        HStack(spacing: TVSpace.words) {
          Button(name, action: show)
            .buttonStyle(TVWordButtonStyle(isPlain: true))
            .accessibilityHint("Shows the Library filtered by them")
            .accessibilityIdentifier("detail-byline")
          if let seconds = set.durationSeconds, seconds > 0 {
            // As far from the dot as the name is, which has its capsule's inset after it.
            Text("\(Text("·").kerning(TVWordButtonStyle.inset)) \(SetPresentation.length(seconds))")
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
          HStack(spacing: TVSpace.item) {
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

  extension AppModel {
    /// Whether the Set can be played on this TV now.
    fileprivate func offersPlay(_ set: SavedSet) -> Bool {
      set.isPlayable && (set.source != .appleMusic || appleMusicAccess.offersPlay)
    }
  }

  /// The place in the Set, from the player or as it was saved, or why its play failed. In its own view,
  /// because the player publishes elapsed time twice a second and only this should redraw with it.
  private struct TVSetProgress: View {
    let model: AppModel
    let set: SavedSet
    let cues: [Cue]
    /// Said while the place has no track.
    let note: String?
    let queueWords: BriefWords
    @Environment(TVStage.self) private var stage

    var body: some View {
      let isPlayable = model.offersPlay(self.set)
      if let failure = model.setFailure,
        SetPlace.failureTakesAll(
          isFailedPlay: stage.asked.isFailedPlay, isPlayable: isPlayable,
          wantsSound: model.playbackWantsSound(for: self.set.id))
      {
        Label {
          Text(failure.message)
            .accessibilityIdentifier("detail-error")
        } icon: {
          Image(systemName: "exclamationmark.triangle.fill")
            .accessibilityHidden(true)
        }
        .font(.callout)
        .foregroundStyle(.white)
        .lineLimit(3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: TVSetPlace.height, alignment: .bottomLeading)
      } else {
        TVSetPlace(place: isPlayable ? place : nil)
      }
    }

    private var place: SetPlace {
      let player = model.audioPlayer
      let isInPlayer = player.currentSetId == self.set.id
      let elapsed = isInPlayer ? player.elapsed : TimeInterval(self.set.playbackPositionSeconds)
      let cue = isInPlayer ? player.currentCue : SetPlace.cue(at: elapsed, in: cues)
      // The title of a failure, because its message is longer than the line.
      let message = model.setFailure?.title ?? queueWords.words
      return SetPlace(
        line: message ?? cue.map(SetPlace.words) ?? note, elapsed: elapsed,
        length: (isInPlayer ? player.duration : nil) ?? self.set.durationSeconds.map(TimeInterval.init),
        cues: cues, isStill: !isInPlayer)
    }
  }

  /// Play, Start Over and More; or the download, while the audio is not kept yet. The service does
  /// the work, so the TV may ask. An Apple Music Set this TV cannot play says why instead.
  private struct TVSetActions: View {
    let model: AppModel
    let set: SavedSet
    /// Whether More has Find Tracklist, which stays there, dimmed, while Orbis looks for one: without
    /// it a Set that cannot be played yet would lose More from under the remote.
    let offersSearch: Bool
    let isSearching: Bool
    let findTracklist: () -> Void
    @Binding var hasQueued: Bool
    @FocusState private var focus: Focus?
    @Environment(TVStage.self) private var stage

    private enum Focus {
      case play
      case cancel
    }

    var body: some View {
      HStack(spacing: TVSpace.heading) {
        if self.set.source == .appleMusic, !model.appleMusicAccess.offersPlay {
          appleMusicNote
        } else if self.set.isPlayable {
          playButton
          if model.canPlayFromBeginning(self.set) {
            Button("Start Over") {
              stage.asked.ask(self.set.id, from: .button, on: stage.top)
              Task { await model.playFromBeginning(self.set.id) }
            }
            .accessibilityIdentifier("detail-play-from-beginning")
          }
        } else if self.set.source.isDownloadable {
          downloadButtons
        }
        if model.offersPlay(self.set) || offersSearch { more }
      }
      .buttonBorderShape(.capsule)
      .defaultFocus($focus, isDownloading ? .cancel : .play)
      // An Orbis Link that changes tabs sends focus to the bar, which this page hides.
      .onAppear { focus = isDownloading ? .cancel : .play }
      .onChange(of: model.downloadPhase(self.set)) { _, phase in
        model.downloadControlShowed(phase, for: self.set.id)
      }
      .font(.body)
    }

    private func changeQueue(_ change: @escaping () async -> Void) {
      hasQueued = true
      // An older failure would hide how this ends. One of a play stays until the next play.
      if !stage.asked.isFailedPlay { model.setFailure = nil }
      stage.asked.askOther()
      Task { await change() }
    }

    private var isDownloading: Bool {
      switch model.downloadPhase(self.set) {
      case .queued, .downloading: true
      case .available, .failed: false
      }
    }

    private var playButton: some View {
      let resumes = model.audioPlayer.currentSetId != self.set.id && self.set.playbackPositionSeconds > 0
      let position = SetPresentation.timestamp(TimeInterval(self.set.playbackPositionSeconds))
      return TVPlayButton(model: model, setId: self.set.id, word: resumes ? "Resume from \(position)" : "Play") {
        model.togglePlayback(self.set.id)
      }
      .focused($focus, equals: .play)
      .accessibilityIdentifier("detail-play-toggle")
    }

    private var more: some View {
      Menu {
        if model.offersPlay(self.set) {
          Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            changeQueue { await model.playNext(self.set.id) }
          }
          .accessibilityIdentifier("detail-play-next")
          Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") {
            changeQueue { await model.addToQueue(self.set.id) }
          }
          .accessibilityIdentifier("detail-add-to-queue")
        }
        if offersSearch {
          Button("Find Tracklist", systemImage: "music.note.list", action: findTracklist)
            .disabled(isSearching)
            .accessibilityIdentifier("detail-find-tracklist")
        }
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
    @Environment(TVStage.self) private var stage

    var body: some View {
      let cues = model.tracklists[self.set.id]?.cues ?? []
      if !cues.isEmpty {
        list(cues)
      } else {
        TVLoading()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }

    private var isInPlayer: Bool { model.audioPlayer.currentSetId == self.set.id }

    /// The track that plays, or the one a saved position is inside.
    private func markedPosition(_ cues: [Cue]) -> Int? {
      if isInPlayer { return model.audioPlayer.currentCue?.position }
      return SetPlace.cue(at: TimeInterval(self.set.playbackPositionSeconds), in: cues)?.position
    }

    private func list(_ cues: [Cue]) -> some View {
      let marked = markedPosition(cues)
      return VStack(alignment: .leading, spacing: TVSpace.item) {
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
          // The list cuts off a row that grows under the remote, except where it has a safe area, as it
          // has at the right. This gives it one at the other sides, and leaves the rows in place.
          .safeAreaPadding([.top, .leading], TVSpace.item)
          .padding([.top, .leading], -TVSpace.item)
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
            stage.asked.ask(self.set.id, from: .button, on: stage.top)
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
      HStack(spacing: TVSpace.heading) {
        Text(cue.startSeconds.map(SetPresentation.timestamp) ?? "")
          .monospacedDigit()
          .foregroundStyle(.secondary)
          .frame(minWidth: 110, alignment: .leading)
        VStack(alignment: .leading, spacing: TVSpace.words) {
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
