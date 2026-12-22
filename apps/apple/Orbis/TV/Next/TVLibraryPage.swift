import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// The Library: one row that says what to show, then every Set, or every Playlist, as a tile.
  struct TVLibraryPage: View {
    @Bindable var model: AppModel
    /// `.library` for the Sets or `.playlists`.
    @Binding var place: Destination
    /// The filter menu under the remote, by its group's name.
    @FocusState private var focus: String?
    /// The play asked for while something else plays, held until the person confirms.
    @State private var pendingShuffle: Bool?

    var body: some View {
      ScrollView {
        VStack(alignment: .leading, spacing: 32) {
          controls
          if place == .playlists {
            TVPlaylistGrid(model: model)
          } else {
            // A stack and a focus section of its own, so Down from any part of the row reaches it.
            VStack(alignment: .leading, spacing: 32) { sets }
              .frame(maxWidth: .infinity, alignment: .leading)
              .focusSection()
              .tvSetDetail(model, in: .library)
          }
        }
        .padding(.vertical, 40)
        .tvNotice(model.libraryNotice)
      }
      .scrollClipDisabled()
      .background { TintGlow() }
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
      HStack(spacing: 20) {
        // Two buttons, not a segmented control: that one switches as the remote moves over it, and
        // the way from Sets to the menus goes over Playlists.
        placeButton("Sets", .library)
        placeButton("Playlists", .playlists)
        if place == .library {
          ForEach(TVFilterMenu.all(in: model), id: \.name) { menu in
            menu.focused($focus, equals: menu.name)
          }
          if model.isFilteringLibrary {
            Button("Clear", action: clearFilters)
              .buttonBorderShape(.capsule)
              .accessibilityIdentifier("library-clear-filters")
          }
          Spacer(minLength: 0)
          TVChoiceMenu(
            name: "Sort", options: LibrarySort.allCases, selection: $model.librarySort, title: \.rawValue
          )
          .fixedSize()
          .accessibilityIdentifier("library-sort")
        }
      }
      .font(.body)
      .frame(maxWidth: .infinity, alignment: .leading)
      .focusSection()
    }

    private func placeButton(_ title: String, _ value: Destination) -> some View {
      Button(title) { place = value }
        .buttonBorderShape(.capsule)
        .tint(place == value ? .white : nil)
        .fixedSize()
        .accessibilityAddTraits(place == value ? .isSelected : [])
        .accessibilityIdentifier("library-place-\(title)")
    }

    /// The button pressed goes away with the filter, so the remote moves to a menu that stays.
    private func clearFilters() {
      model.clearLibraryFilters()
      // After the button has gone, or its going would move the remote again.
      Task { focus = TVFilterMenu.all(in: model).first?.name }
    }

    private var noMatches: String {
      let sets = model.activeCreator.map { "Set by \($0.name)" } ?? "Set"
      return "No \(sets) has all the tags you chose."
    }

    /// The Sets shown, in their order or shuffled.
    private func playButtons(_ shown: [SavedSet]) -> some View {
      HStack(spacing: 24) {
        Button("Play", systemImage: "play.fill") { play(shown, shuffled: false) }
          .accessibilityIdentifier("library-play-shown")
        Button("Shuffle", systemImage: "shuffle") { play(shown, shuffled: true) }
          .accessibilityIdentifier("library-shuffle-shown")
      }
      .buttonBorderShape(.capsule)
      .tvAsksToPlay("Play these Sets?", pending: $pendingShuffle) { await model.playSets(shown, shuffled: $0) }
    }

    private func play(_ shown: [SavedSet], shuffled: Bool) {
      if model.isPlayingNow {
        pendingShuffle = shuffled
      } else {
        Task { await model.playSets(shown, shuffled: shuffled) }
      }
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
          let shown = model.librarySort.ordered(loaded)
          HStack(spacing: 24) {
            if model.isFilteringLibrary, shown.contains(where: \.isPlayable) { playButtons(shown) }
            Text([tvSetCount(shown.count), model.activeCreator?.name].compactMap { $0 }.joined(separator: " by "))
              .foregroundStyle(.secondary)
              .accessibilityIdentifier("library-count")
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .focusSection()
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

    /// Each Playlist's newest Set, in one pass over the Library.
    private var covers: [String: SavedSet] {
      guard case .loaded(let sets) = model.library else { return [:] }
      return sets.reduce(into: [:]) { covers, set in
        for id in set.playlistIds where covers[id] == nil { covers[id] = set }
      }
    }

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
      let covers = covers
      return TVGrid {
        tile(CollectionKind.heavyRotation.title(in: model), "Your most played", cover: model.heavyRotation.first) {
          model.openHeavyRotation(in: .playlists)
        }
        .accessibilityIdentifier("tv-rotation-folder")
        ForEach(model.collectionItems) { collection in
          tile(collection.name, collection.summary, cover: firstSet(in: collection.id)) {
            model.openCollection(.saved(collection.id), in: .playlists)
          }
          .accessibilityIdentifier("tv-collection-\(collection.id)")
          .task { await model.loadCollectionSets(collection.id) }
        }
        ForEach(playlists) { playlist in
          tile(playlist.name, tvSetCount(playlist.setCount), cover: covers[playlist.id]) {
            model.openPlaylist(playlist.id)
          }
          .accessibilityIdentifier("tv-playlist-\(playlist.id)")
        }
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
        isSquare: cover?.hasSquareArtwork ?? false, action: action)
    }
  }
#endif
