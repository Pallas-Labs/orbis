import OrbisKit

#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// One Person: what they are playing now, with the button to play it here, then what they played
  /// lately, their Playlists and their Library. Pressing a Set plays it here.
  struct TVPersonDetail: View {
    private enum Focus: Hashable {
      case play
      case save
      /// The page while its Library loads, when it has nothing to press.
      case waiting
      case retry
      case tile(String)
    }

    @Bindable var model: AppModel
    let people: PeopleModel
    let personId: String
    /// A Set with no audio on the service, while the page asks whether to save it.
    @State private var offered: SavedSet?
    @FocusState private var focus: Focus?
    /// From the wait until something else has the remote, or the person moves it. The first Set or
    /// Try again takes the remote only then. Not read from `focus`, which says `.waiting` some time
    /// after it is asked to, and a quick Library is there by then.
    @State private var isWaiting = false

    private var person: PersonFilters? { people.people.first { $0.id == personId } }
    private var friend: FriendModel { people.friend(personId) }
    private var presence: Presence? { person?.see == true ? people.presence(of: personId) : nil }

    var body: some View {
      Group {
        if let person {
          page(person)
        } else {
          ContentUnavailableView(
            "Not in your People", systemImage: "person.crop.circle.badge.questionmark",
            description: Text("They stopped sharing with the Group, or left it.")
          )
          .tvHoldsFocus()
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .task(id: person?.see) {
        if person?.see == true { await friend.load() }
      }
      .tvSetDetail(model, in: .people)
      .saveAlert(friend.saveFailure) { friend.saveFailure = nil }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("person-page")
    }

    private func page(_ person: PersonFilters) -> some View {
      ScrollView {
        VStack(alignment: .leading, spacing: 60) {
          header(person)
          if person.see {
            VStack(alignment: .leading, spacing: 60) { library(person) }
              .frame(maxWidth: .infinity, alignment: .leading)
              .overlay(alignment: .top) { waitHolder }
          } else {
            message(
              "You don’t see \(person.username)", "eye.slash",
              "Turn See on from Orbis on your iPhone or Mac to see their Library and listening here.")
          }
        }
        .padding(.vertical, 40)
        .tvNotice(friend.notice)
      }
      .scrollClipDisabled()
      .background {
        if let presence {
          TVSetBackdrop(url: SetPresentation.pageArtwork(presence.set))
        } else {
          TintGlow()
        }
      }
      .defaultFocus($focus, presence.map { $0.set.downloadState == "ready" ? .play : .save } ?? .waiting)
      .onChange(of: focus) { old, new in
        if new == .waiting {
          handOver()
        } else if new != nil || old == .waiting {
          isWaiting = false
        }
      }
      .confirmationDialog(
        offered?.shownName.title ?? "",
        isPresented: Binding(get: { offered != nil }, set: { if !$0 { offered = nil } }),
        titleVisibility: .visible, presenting: offered
      ) { set in
        Button("Save to Library") { Task { await friend.save(set) } }
        Button("Cancel", role: .cancel) {}
      } message: { _ in
        Text("Its audio is not downloaded yet. Save it to your Library to download it.")
      }
    }

    private func header(_ person: PersonFilters) -> some View {
      HStack(spacing: 60) {
        if let set = presence?.set {
          TVPicture(
            url: SetPresentation.pageArtwork(set), isSquare: set.hasSquareArtwork,
            nameplate: set.shownName.byline ?? set.shownName.title
          )
          .containerRelativeFrame(.horizontal, count: 3, spacing: 60)
          .shadow(color: .black.opacity(0.45), radius: 36, y: 20)
          .accessibilityHidden(true)
        } else {
          PersonAvatar(person.username, diameter: 220)
        }
        VStack(alignment: .leading, spacing: 32) {
          VStack(alignment: .leading, spacing: 8) {
            Text(person.username)
              .font(.orbis.largeTitle)
              .lineLimit(1)
              .accessibilityAddTraits(.isHeader)
            Text(summary(person))
              .font(.title3)
              .foregroundStyle(.white.opacity(0.7))
          }
          if let presence {
            nowPlaying(presence.set)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .focusSection()
    }

    /// What they keep, and how the two of you share, on one line.
    private func summary(_ person: PersonFilters) -> String {
      var parts: [String] = []
      if person.see, case .loaded(let content) = friend.state, !content.sets.isEmpty {
        parts.append(tvSetCount(content.sets.count))
      }
      let sharing =
        switch (person.see, person.appear) {
        case (true, true): "Sharing with each other"
        case (true, false): "They don’t see you"
        case (false, true): "They see you"
        case (false, false): "Not sharing"
        }
      parts.append(sharing)
      return parts.joined(separator: " · ")
    }

    private func nowPlaying(_ set: SavedSet) -> some View {
      let isPlaying = model.playbackWantsSound(for: set.id)
      return VStack(alignment: .leading, spacing: 24) {
        VStack(alignment: .leading, spacing: 4) {
          Text("Listening now")
            .font(.caption)
            .foregroundStyle(.white.opacity(0.7))
          Text(set.shownName.title)
            .font(.headline)
            .lineLimit(2)
        }
        HStack(spacing: 24) {
          if set.downloadState == "ready" {
            Button(isPlaying ? "Pause" : "Play Here", systemImage: isPlaying ? "pause.fill" : "play.fill") {
              model.togglePlayback(set)
            }
            .focused($focus, equals: .play)
            .accessibilityIdentifier("person-play-now")
          }
          // One button that changes, so the remote stays on it once the Set is saved.
          let isSaved = isInLibrary(set)
          Button(isSaved ? "Open Set" : "Save to Library", systemImage: isSaved ? "music.note" : "plus") {
            if isSaved { model.openSet(set.id) } else { Task { await friend.save(set) } }
          }
          .focused($focus, equals: .save)
          .accessibilityIdentifier("person-save-now")
        }
        .buttonBorderShape(.capsule)
      }
    }

    /// Has the remote while the page loads. It stays until something else takes the remote, because
    /// a view that goes away with the remote on it leaves the remote nowhere.
    @ViewBuilder private var waitHolder: some View {
      let isLoading =
        switch friend.state {
        case .idle, .loading: true
        case .loaded, .failed: false
        }
      if isLoading || isWaiting {
        Color.clear
          .frame(height: 1)
          .focusable()
          .focused($focus, equals: .waiting)
          .onAppear {
            guard presence == nil else { return }
            isWaiting = true
            focus = .waiting
          }
          .accessibilityHidden(true)
      }
    }

    /// Moves the remote off the wait, once there is something to move it to.
    private func handOver() {
      guard isWaiting else { return }
      switch friend.state {
      case .idle, .loading: return
      case .failed: focus = .retry
      case .loaded(let content):
        if let shelf = shelves(content).first, let tile = shelf.tiles.first { focus = .tile(shelf.key(tile)) }
      }
    }

    private func isInLibrary(_ set: SavedSet) -> Bool {
      model.savedSet(set.id) != nil || friend.savedIds.contains(set.id)
    }

    private struct Shelf: Identifiable {
      struct Tile {
        let set: SavedSet
        var detail: String?
      }

      static let library = "library"

      let id: String
      let title: String
      let tiles: [Tile]

      func key(_ tile: Tile) -> String { "\(id)-\(tile.set.id)" }
    }

    /// Each Set shows once above its Playlists: the one playing now leaves Played Lately, and Sets
    /// played lately leave the Library.
    private func shelves(_ content: FriendModel.Content) -> [Shelf] {
      let playingId = presence?.set.id
      let recent = content.recent.filter { $0.set.id != playingId }
      let shown = Set(recent.map(\.set.id) + [playingId].compactMap { $0 })
      let played = Shelf(
        id: "recent", title: "Played Lately",
        tiles: recent.map {
          let ago = SetPresentation.date(from: $0.startedAt).formatted(.relative(presentation: .named))
          return Shelf.Tile(set: $0.set, detail: ago)
        })
      let playlists = content.playlists.map { playlist in
        Shelf(id: playlist.id, title: playlist.name, tiles: playlist.sets.map { Shelf.Tile(set: $0) })
      }
      let library = Shelf(
        id: Shelf.library, title: "Library",
        tiles: content.sets.filter { !shown.contains($0.id) }.map { Shelf.Tile(set: $0) })
      return ([played] + playlists + [library]).filter { !$0.tiles.isEmpty }
    }

    private func tiles(_ shelf: Shelf) -> some View {
      ForEach(shelf.tiles, id: \.set.id) { tile in
        TVFriendLockup(model: model, set: tile.set, detail: tile.detail, isSaved: isInLibrary(tile.set)) {
          offered = tile.set
        } save: {
          Task { await friend.save(tile.set) }
        }
        .focused($focus, equals: .tile(shelf.key(tile)))
        .onAppear(perform: handOver)
        .accessibilityIdentifier("friend-\(shelf.key(tile))")
      }
    }

    private func message(_ title: String, _ symbol: String, _ words: String) -> some View {
      ContentUnavailableView(title, systemImage: symbol, description: Text(words))
        // As tall as its words: the remote is on it, so a taller one scrolls the name away.
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .tvHoldsFocus()
    }

    @ViewBuilder private func library(_ person: PersonFilters) -> some View {
      switch friend.state {
      case .idle, .loading:
        TVLoading()
          .frame(maxWidth: .infinity, minHeight: 300)
          .accessibilityIdentifier("person-loading")
      case .failed(let failure):
        UnavailableState(failure: failure, context: "loading \(person.username)’s Library") {
          Task { await friend.load() }
        }
        .focused($focus, equals: .retry)
        .onAppear(perform: handOver)
        // As tall as its words, like `message`: a taller one scrolls the tab bar half away.
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("person-error")
      case .loaded(let content):
        let shelves = shelves(content)
        if shelves.isEmpty, presence == nil {
          message(
            "Nothing here yet", "music.note.list", "\(person.username) hasn’t saved or played anything yet.")
        }
        ForEach(shelves) { shelf in
          if shelf.id == Shelf.library {
            VStack(alignment: .leading, spacing: 28) {
              Text(shelf.title)
                .font(.headline.bold())
                .accessibilityAddTraits(.isHeader)
              TVGrid { tiles(shelf) }
            }
          } else {
            TVShelf(title: shelf.title) { tiles(shelf) }
          }
        }
      }
    }
  }

  /// One of a friend's Sets. Pressing it plays it here; one with no audio on the service opens its
  /// page if it is saved, and is offered to save if not. A long press has the other choices.
  private struct TVFriendLockup: View {
    let model: AppModel
    let set: SavedSet
    let detail: String?
    let isSaved: Bool
    let offer: () -> Void
    let save: () -> Void

    private var isReady: Bool { self.set.downloadState == "ready" }

    private var status: TVLockup.Status? {
      if model.audioPlayer.currentSetId == set.id {
        return model.audioPlayer.state == .playing ? .playing : .paused
      }
      return isReady ? nil : .unavailable("Not downloaded")
    }

    var body: some View {
      // Not `TVSetLockup`, whose progress and download are this person's own.
      TVLockup(
        title: set.shownName.title, detail: detail ?? SetPresentation.subtitle(set),
        artwork: set.artworkUrl.flatMap(URL.init(string:)), isSquare: set.hasSquareArtwork,
        nameplate: set.shownName.byline.flatMap { $0.isEmpty ? nil : $0 }, status: status
      ) {
        if isReady {
          model.togglePlayback(set)
        } else if isSaved {
          model.openSet(set.id)
        } else {
          offer()
        }
      }
      .contextMenu {
        if isSaved {
          Button("Open Set", systemImage: "music.note") { model.openSet(set.id) }
        } else {
          Button("Save to Library", systemImage: "plus", action: save)
        }
      }
    }
  }
#endif
