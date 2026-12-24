import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// The Library: one row that says what to show, then every Set, or every Playlist, as a tile.
  struct TVLibraryPage: View {
    @Bindable var model: AppModel
    /// `.library` for the Sets or `.playlists`.
    @Binding var place: Destination
    @FocusState private var isOnFilter: Bool
    @State private var isPastControls = false
    /// The play asked for while something else plays, held until the person confirms.
    @State private var pendingShuffle: Bool?
    @Environment(TVStage.self) private var stage

    private static let playKey = "library-play"
    private static let shuffleKey = "library-shuffle"

    var body: some View {
      ScrollView {
        VStack(alignment: .leading, spacing: TVSpace.controls) {
          controls
            // Gone rather than cut in half by the top edge. The remote can still go to it.
            .opacity(isPastControls ? TVStage.unseen : 1)
            .animation(.easeOut(duration: 0.2), value: isPastControls)
          if place == .playlists {
            TVPlaylistGrid(model: model)
          } else {
            // A stack and a focus section of its own, so Down from any part of the row reaches it.
            VStack(alignment: .leading, spacing: TVSpace.heading) { sets }
              .frame(maxWidth: .infinity, alignment: .leading)
              .focusSection()
              .tvSetDetail(model, in: .library)
          }
        }
        .padding(.top, TVSpace.controls)
        // Enough for the tab bar to leave the screen when the second row is the last.
        .padding(.bottom, TVSpace.section)
        .tvNotice(model.libraryNotice)
      }
      .scrollClipDisabled()
      .onScrollGeometryChange(for: Bool.self) { geometry in
        geometry.contentOffset.y + geometry.contentInsets.top > 150
      } action: { _, isPast in
        isPastControls = isPast
      }
      .tvPage(nil)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier(place == .playlists ? "tv-playlists" : "tv-library")
      // Here and not on the grid: a tag pressed above a Playlist closes it and shows the Sets at once,
      // and a page whose rule goes away with the grid would stay up.
      .navigationDestination(item: openedPlaylist) { id in
        TVPlaylistDetail(model: model, playlistId: id).id(id)
      }
      .tvCollectionDetail(model, in: .playlists)
    }

    /// Popping the page with Menu closes the Playlist, so its members and any failure do not wait
    /// for the next one.
    private var openedPlaylist: Binding<String?> {
      Binding(
        get: { model.openedPlaylistId },
        set: { id in
          if id == nil { model.closePlaylist() } else { model.openedPlaylistId = id }
        })
    }

    private var controls: some View {
      HStack(spacing: TVSpace.heading) {
        TVJoinedButtons(
          options: [.library, .playlists], selection: $place, title: placeTitle,
          identifier: { "library-place-\(placeTitle($0))" })
        Spacer(minLength: 0)
        if place == .library {
          // In this row, so that the Sets below stay where they are when a filter is chosen.
          if model.isFilteringLibrary, shown.contains(where: \.isPlayable) { playButtons }
          let groups = TVFilterGroup.all(in: model)
          if !groups.isEmpty {
            TVFilterMenu(groups: groups, isFiltering: model.isFilteringLibrary, clear: model.clearLibraryFilters)
              .focused($isOnFilter)
          }
          TVChoiceMenu(
            name: "Sort", symbol: "arrow.up.arrow.down", options: LibrarySort.allCases, selection: $model.librarySort,
            title: \.rawValue
          )
          .accessibilityIdentifier("library-sort")
        }
      }
      .focusSection()
    }

    /// The button pressed goes away with the filter, so the remote moves to the menu, which stays.
    private func clearFilters() {
      model.clearLibraryFilters()
      // After the button has gone, or its going would move the remote again.
      Task { isOnFilter = true }
    }

    private func placeTitle(_ place: Destination) -> String { place == .playlists ? "Playlists" : "Sets" }

    private var noMatches: String {
      let sets = model.activeCreator.map { "Set by \($0.name)" } ?? "Set"
      return "No \(sets) has all the tags you chose."
    }

    /// The Sets on the page, in their order.
    private var shown: [SavedSet] {
      guard case .loaded(let sets) = model.visibleSets else { return [] }
      return model.librarySort.ordered(sets)
    }

    /// Plays the Sets shown, in their order or shuffled.
    private var playButtons: some View {
      HStack(spacing: TVSpace.heading) {
        TVPlayListButton(key: Self.playKey, word: "Play", symbol: "play.fill") { play(shuffled: false) }
          .accessibilityIdentifier("library-play-shown")
        TVPlayListButton(key: Self.shuffleKey, word: "Shuffle", symbol: "shuffle") { play(shuffled: true) }
          .accessibilityIdentifier("library-shuffle-shown")
      }
      .font(.body)
      .buttonBorderShape(.capsule)
      .tvAsksToPlay("Play these Sets?", pending: $pendingShuffle, play: start)
    }

    private func play(shuffled: Bool) {
      if model.isPlayingNow {
        pendingShuffle = shuffled
      } else {
        Task { await start(shuffled: shuffled) }
      }
    }

    /// The row has no room for a reason, so the line above the page says it.
    private func start(shuffled: Bool) async {
      stage.asked.ask(shuffled ? Self.shuffleKey : Self.playKey, from: .button, on: stage.top)
      await model.playSets(shown, shuffled: shuffled)
    }

    @ViewBuilder private var sets: some View {
      switch model.visibleSets {
      case .idle, .loading:
        TVPageState { TVLoading() }
          .accessibilityIdentifier("library-loading")
      case .failed(let failure):
        TVPageState {
          UnavailableState(failure: failure, context: "loading the library") {
            Task { await model.loadLibrary() }
          }
        }
        .accessibilityIdentifier("library-error")
      case .loaded(let loaded):
        if !loaded.isEmpty {
          TVHeading([tvSetCount(loaded.count), model.activeCreator?.name].compactMap { $0 }.joined(separator: " by "))
            .accessibilityIdentifier("library-count")
          TVGrid {
            ForEach(shown) { set in
              TVSetLockup(model: model, set: set)
                .accessibilityIdentifier("library-set-\(set.id)")
            }
          }
        } else if model.isFilteringLibrary {
          TVPageState {
            ContentUnavailableView {
              Label("No matching Sets", systemImage: "line.3.horizontal.decrease")
            } description: {
              Text(noMatches)
            } actions: {
              Button("Clear filters", action: clearFilters)
            }
          }
          .accessibilityIdentifier("library-no-matches")
        } else {
          TVPageState { TVEmptyLibrary() }
            .accessibilityIdentifier("library-empty")
        }
      }
    }
  }

  func tvSetCount(_ count: Int) -> String { count == 1 ? "1 Set" : "\(count) Sets" }

  /// Heavy Rotation, the saved Collections, then the Playlists, each behind the picture of its
  /// first Set.
  private struct TVPlaylistGrid: View {
    let model: AppModel

    /// Each Playlist's first Set, whose cover its page shows too.
    @State private var firstSets: [String: SavedSet] = [:]

    var body: some View {
      switch model.playlists {
      case .idle, .loading:
        TVPageState { TVLoading() }
          .accessibilityIdentifier("playlists-loading")
      case .failed(let failure):
        TVPageState {
          UnavailableState(failure: failure, context: "loading playlists") {
            Task { await model.loadPlaylists() }
          }
        }
        .accessibilityIdentifier("playlists-error")
      case .loaded(let playlists):
        if playlists.isEmpty, model.collectionItems.isEmpty, model.heavyRotation.isEmpty {
          TVPageState {
            ContentUnavailableView {
              Label("No playlists yet", systemImage: "rectangle.stack")
            } description: {
              Text("Make one from Orbis on your iPhone or Mac, and it appears here.")
            }
          }
          .accessibilityIdentifier("playlists-empty")
        } else {
          grid(playlists)
        }
      }
    }

    private func grid(_ playlists: [Playlist]) -> some View {
      // Heavy Rotation alone would leave the rest of its row empty, so it leads the Playlists until a
      // Collection is saved. It is not a Playlist, so until then the heading has no count.
      let hasCollections = !model.collectionItems.isEmpty
      return VStack(alignment: .leading, spacing: TVSpace.section) {
        if hasCollections {
          section("Collections") {
            rotation
            ForEach(model.collectionItems) { collection in
              tile(collection.name, collection.summary, cover: firstSet(in: collection.id)) {
                model.openCollection(.saved(collection.id), in: .playlists)
              }
              .accessibilityIdentifier("tv-collection-\(collection.id)")
              .task { await model.loadCollectionSets(collection.id) }
            }
          }
        }
        if !hasCollections || !playlists.isEmpty {
          let count = playlists.count == 1 ? "1 Playlist" : "\(playlists.count) Playlists"
          section(hasCollections ? count : "Playlists") {
            if !hasCollections { rotation }
            ForEach(playlists) { playlist in
              tile(
                playlist.name, tvSetCount(playlist.setCount),
                cover: firstSets[playlist.id] ?? model.lastMembers(playlist.id)?.first
              ) {
                model.openPlaylist(playlist.id)
              }
              .accessibilityIdentifier("tv-playlist-\(playlist.id)")
              .task(id: playlist) {
                guard case .loaded(let sets) = await model.playlistSets(playlist.id) else { return }
                firstSets[playlist.id] = sets.first
              }
            }
          }
        }
      }
    }

    private var rotation: some View {
      tile(CollectionKind.heavyRotation.title(in: model), "Your most played", cover: model.heavyRotation.first) {
        model.openHeavyRotation(in: .playlists)
      }
      .accessibilityIdentifier("tv-rotation-folder")
    }

    private func section(_ title: String, @ViewBuilder tiles: @escaping () -> some View) -> some View {
      VStack(alignment: .leading, spacing: TVSpace.heading) {
        TVHeading(title)
          .accessibilityIdentifier("playlists-heading")
        TVGrid(items: tiles)
      }
    }

    private func firstSet(in collectionId: String) -> SavedSet? {
      if case .loaded(let sets) = model.members(of: .saved(collectionId)) { sets.first } else { nil }
    }

    private func tile(
      _ title: String, _ detail: String, cover: SavedSet?, action: @escaping () -> Void
    ) -> TVLockup {
      TVLockup(
        title: title, detail: detail,
        artwork: cover?.artworkUrl.flatMap(URL.init(string:)),
        isSquare: cover?.hasSquareArtwork ?? false, titleLines: 1, action: action)
    }
  }
#endif
