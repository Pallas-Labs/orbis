import OrbisDesign
import OrbisKit
import SwiftUI

/// The Playlists destination: every Playlist the library holds, and the ordered Sets inside
/// one when it is opened. Creation, renaming, deletion, membership, and reordering all live
/// here rather than behind the Library filter.
struct PlaylistsDestination: View {
  @Bindable var model: AppModel
  @State private var isCreating = false
  @State private var isImporting = false
  @State private var isCreatingCollection = false
  @State private var draftName = ""
  @State private var renamingPlaylist: Playlist?
  @State private var renameDraft = ""
  @State private var deletingPlaylist: Playlist?
  @State private var playlistQuery = ""
  /// A Playlist's page zooms out of the folder that opened it.
  @Environment(\.setZoom) private var zoom

  /// The Playlist shown in place of the grid. The Mac's sidebar picks a Playlist as a page of its
  /// own, so the grid gives way to it; iOS pushes the page out of its folder instead.
  private var inlinePlaylist: Playlist? {
    #if os(iOS)
      nil
    #else
      model.openedPlaylistId.flatMap(model.playlist)
    #endif
  }

  var body: some View {
    Group {
      if let playlist = inlinePlaylist {
        PlaylistDetailView(model: model, playlist: playlist)
      } else {
        playlistList
      }
    }
    .sidebarPageTitle(inlinePlaylist == nil ? "Playlists" : "")
    .toolbar {
      if inlinePlaylist == nil {
        ToolbarItem {
          Button("New playlist", systemImage: "plus") { beginCreate() }
            .tint(Color.orbis.tint)
            .accessibilityIdentifier("playlist-create")
        }
        ToolbarItem {
          Menu {
            Button("New collection", systemImage: "rectangle.stack.badge.plus") {
              isCreatingCollection = true
            }
            .accessibilityIdentifier("collection-create")
            Button("Import Playlist", systemImage: "square.and.arrow.down") { isImporting = true }
              .accessibilityIdentifier("playlist-import")
          } label: {
            Label("More", systemImage: "ellipsis.circle")
          }
          .accessibilityIdentifier("playlists-more")
        }
      }
    }
    .playlistChangeStatus(model)
    .sheet(isPresented: $isCreating) { createSheet }
    .sheet(isPresented: $isImporting) { PlaylistImportSheet(model: model) }
    #if !os(tvOS)
      .sheet(isPresented: $isCreatingCollection) {
        CollectionEditor(model: model, editing: nil) { collection in
          model.openCollection(.saved(collection.id), in: .playlists)
        }
      }
    #endif
    .alert("Rename playlist", isPresented: renameBinding) {
      TextField("Name", text: $renameDraft)
      Button("Save") {
        guard let playlist = renamingPlaylist else { return }
        let name = renameDraft
        Task { await model.renamePlaylist(playlist.id, to: name) }
      }
      Button("Cancel", role: .cancel) {}
    }
    .confirmationDialog(
      "Delete this playlist?", isPresented: deleteBinding, titleVisibility: .visible
    ) {
      Button("Delete playlist", role: .destructive) {
        guard let playlist = deletingPlaylist else { return }
        Task { await model.deletePlaylist(playlist.id) }
      }
      Button("Keep it", role: .cancel) {}
    } message: {
      Text("The Sets stay in your Library. Only this playlist and its order are removed.")
    }
    .task { await model.readPlaylistsPage() }
  }

  private var playlistList: some View {
    Group {
      switch model.playlists {
      case .idle, .loading:
        loadingGrid
      case .loaded where model.isWaitingForCollections:
        loadingGrid
          .task { await model.waitForCollections() }
      case .failed(let failure):
        UnavailableState(failure: failure, context: "loading playlists") {
          Task { await model.loadPlaylists() }
        }
        .accessibilityIdentifier("playlists-error")
      case .loaded(let items):
        if items.isEmpty, model.collectionItems.isEmpty {
          NoPlaylistsState {
            beginCreate()
          }
          .accessibilityIdentifier("playlists-empty")
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .overlay(alignment: .topLeading) {
            MacPageTitle.slot("Playlists")?.padding()
          }
        } else {
          playlistGrid(matchingPlaylists(items))
            .task(id: items.map(\.id)) { await model.prefetchPlaylistMembers() }
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      ArtworkGlow(url: model.libraryLead.flatMap(SetPresentation.pageArtwork), reach: 0.55)
    }
    .largeTitleOnIOS()
    .macPageSearch(text: $playlistQuery, prompt: "Find in Playlists")
    .macSearchToolbarBackground(isSearching: !playlistQuery.isEmpty)
  }

  /// The grid before the Playlists arrive, in the places they will take.
  private var loadingGrid: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        MacPageTitle.slot("Playlists")
        CardGrid(spacing: 22) {
          ForEach(0..<6, id: \.self) { _ in
            PlaylistSleeve(name: "A Playlist", count: 10, covers: [], category: .indigo)
          }
        }
        .redacted(reason: .placeholder)
      }
      .padding()
    }
    .scrollDisabled(true)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(LoadingState.announcement)
    .accessibilityIdentifier("playlists-loading")
  }

  /// Every Playlist as a card of its Sets' artwork, and a last tile that starts a new one.
  private func playlistGrid(_ items: [Playlist]) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        MacPageTitle.slot("Playlists")
        CardGrid(spacing: 22) {
          Button {
            model.openHeavyRotation(in: .playlists)
          } label: {
            CollectionSleeve(model: model, kind: .heavyRotation)
          }
          .buttonStyle(.orbisPressable)
          .accessibilityIdentifier("rotation-folder")
          ForEach(model.collectionItems) { collection in
            Button {
              model.openCollection(.saved(collection.id), in: .playlists)
            } label: {
              CollectionSleeve(model: model, kind: .saved(collection.id))
            }
            .buttonStyle(.orbisPressable)
            .accessibilityIdentifier("collection-folder-\(collection.name)")
            .task { await model.loadCollectionSets(collection.id) }
          }
          ForEach(items) { playlist in
            Button {
              model.openPlaylist(playlist.id)
            } label: {
              // An import says how far it is in the count's place, so the grid keeps still.
              let progress =
                model.playlistImport.importingPlaylistId == playlist.id
                ? model.playlistImport.progress : nil
              PlaylistSleeve(
                name: playlist.name,
                count: playlist.setCount,
                covers: model.covers(ofPlaylist: playlist.id),
                category: SetPresentation.category(for: playlist.name),
                detail: progress,
                detailIdentifier: "playlist-import-progress"
              )
              .playlistZoomSource(playlist.id, in: zoom)
            }
            .buttonStyle(.orbisPressable)
            .accessibilityIdentifier("playlist-row-\(playlist.name)")
            .contextMenu {
              Button("Rename", systemImage: "pencil") {
                renamingPlaylist = playlist
                renameDraft = playlist.name
              }
              Button("Delete", systemImage: "trash", role: .destructive) {
                deletingPlaylist = playlist
              }
            }
          }
          Button(action: beginCreate) {
            VStack(alignment: .leading, spacing: 8) {
              SleeveStack(covers: [], symbol: "plus")
                .foregroundStyle(Color.orbis.tint, Color.orbis.tint)
              Text("New playlist")
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
          }
          .buttonStyle(.orbisPressable)
          .accessibilityIdentifier("playlist-create-tile")
        }
      }
      .padding()
    }
    .scrollEdgeEffectStyle(.soft, for: .top)
    .accessibilityIdentifier("playlists-list")
  }

  private func matchingPlaylists(_ items: [Playlist]) -> [Playlist] {
    guard !playlistQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return items
    }
    return items.filter { $0.name.localizedCaseInsensitiveContains(playlistQuery) }
  }

  private func beginCreate() {
    draftName = ""
    model.playlistFailure = nil
    isCreating = true
  }

  private var createSheet: some View {
    NavigationStack {
      Form {
        PlaylistNameField(name: $draftName)
        // The sheet covers the screen's own status, so a refused Create is said here.
        if model.playlistFailure != nil {
          Section {
            FailureRows(
              failure: model.playlistFailure, context: "creating a playlist",
              identifier: "playlist-create-error")
          }
        }
      }
      .formStyle(.grouped)
      .formSheet()
      .navigationTitle("New playlist")
      .toolbarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close", systemImage: "xmark", role: .close) { isCreating = false }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Create") {
            let name = draftName
            Task {
              if await model.createPlaylist(named: name) != nil {
                isCreating = false
              }
            }
          }
          .disabled(
            model.isWorkingOnPlaylist || draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          )
          .accessibilityIdentifier("playlist-create-save")
        }
      }
    }
    .presentationDetents([.medium, .large])
    .interactiveDismissDisabled(model.isWorkingOnPlaylist)
  }

  private var renameBinding: Binding<Bool> {
    Binding(
      get: { renamingPlaylist != nil },
      set: { if !$0 { renamingPlaylist = nil } }
    )
  }

  private var deleteBinding: Binding<Bool> {
    Binding(
      get: { deletingPlaylist != nil },
      set: { if !$0 { deletingPlaylist = nil } }
    )
  }
}

enum PlaylistZoom {
  /// The place a Playlist page's rows open Sets from.
  static let place = "playlist-row"
  /// Apart from a Set's id, so a Playlist's folder and a Set's artwork can share a namespace.
  static func sourceID(_ playlistId: String) -> String { "playlist/\(playlistId)" }
}

extension View {
  /// The front artwork of a Playlist's card is where its page zooms from, on a page whose Sets
  /// zoom in `zoom`'s namespace too.
  func playlistZoomSource(_ playlistId: String, in zoom: SetZoom?) -> some View {
    environment(
      \.artworkTransition,
      zoom.map {
        ArtworkTransition(id: PlaylistZoom.sourceID(playlistId), namespace: $0.namespace)
      })
  }

  /// A row of a List drawn on the page itself, as the Library draws its rows: the page's margin,
  /// no card, and no line.
  func pageRow() -> some View {
    listRowBackground(Color.clear)
      .listRowSeparator(.hidden)
      #if os(iOS)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
      #endif
  }

  /// A Set's row on a page lit by artwork, where the system's secondary grey falls under 4.5:1.
  func pageSetRow() -> some View {
    pageRow().foregroundStyle(Color.primary, Color.orbis.muted)
  }

  /// A List whose rows are `pageRow`s, over the page's own background.
  func pageList() -> some View {
    scrollContentBackground(.hidden)
      #if os(iOS)
        .listStyle(.plain)
      #endif
      .scrollEdgeEffectStyle(.soft, for: .top)
      .scrollEdgeEffectStyle(.soft, for: .bottom)
  }

  /// A sheet's form on the raised paper, where the light well of a field still shows.
  func formSheet() -> some View {
    scrollContentBackground(.hidden)
      .background(Color.orbis.paperRaised.ignoresSafeArea())
  }

  #if os(iOS)
    /// Pushes the open Playlist's page on this stack when `place` opened it, zooming out of its
    /// folder in `namespace`. Going back closes the Playlist, as the Mac's back button does.
    ///
    /// The page pushes the Sets opened from it with `setPage`. Pushed from the stack's root
    /// instead, a Set and the Playlist under it are two pages of the root, and Back from the
    /// Set pops both.
    func playlistPage<SetPage: View>(
      _ model: AppModel, in place: Destination, zoom: SetZoom,
      @ViewBuilder setPage: @escaping (String) -> SetPage
    ) -> some View {
      let pushed = Binding<String?>(
        get: { model.playlistPlace == place ? model.openedPlaylistId : nil },
        // Another stack opening a Playlist pops this one, which must not close the new one.
        set: { if $0 == nil, model.playlistPlace == place { model.closePlaylist() } }
      )
      let openedSet = Binding<String?>(
        get: { model.openedSets[place] },
        set: { model.openedSets[place] = $0 }
      )
      return navigationDestination(item: pushed) { id in
        if let playlist = model.playlist(id) {
          PlaylistDetailView(model: model, playlist: playlist)
            // Handed down by name, so the page's rows are sources for the Sets they open.
            .environment(\.setZoom, zoom)
            .zoomTransition(from: PlaylistZoom.sourceID(id), in: zoom.namespace)
            .navigationDestination(item: openedSet, destination: setPage)
        }
      }
    }
  #endif
}

/// One Playlist's ordered members. Reorder uses the platform list, add opens the library's
/// Sets, and remove drops membership without deleting the Set.
struct PlaylistDetailView: View {
  @Bindable var model: AppModel
  let playlist: Playlist
  @State private var isAddingSets = false
  @State private var renaming = false
  @State private var renameDraft = ""
  @State private var isConfirmingDelete = false
  /// The play a person asked for while something else was playing, held until they confirm.
  @State private var pendingPlay: PlayOrder?
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(\.dynamicTypeSize) private var typeSize
  @Environment(\.setZoom) private var zoom
  /// True once the hero's title has scrolled under the bar, which then names the Playlist.
  @State private var isTitleInBar = false

  private var heroLayout: HeroLayout { HeroLayout(sizeClass) }
  /// The width of the hero's artwork, stacked over the name and beside it.
  private static let stackedArtwork: CGFloat = 240
  private static let besideArtwork: CGFloat = 260
  /// How far the list scrolls before the hero's title is under the bar: the artwork above it and
  /// one line of the title.
  private static let heroTitleDepth: CGFloat = 210

  private enum PlayOrder {
    case inOrder
    case shuffled
  }

  var body: some View {
    memberList
      // Play and Shuffle start from here, so their refusals show here.
      .setChangeStatus(model)
      // Kept for the Back button of a Set opened from here; the bar shows it only once the hero's
      // own title has gone, as Apple Music does, so the name is never on screen twice.
      .navigationTitle(playlist.name)
      // The hero says it under its own title, until that title is in the bar.
      .staleNotice(isTitleInBar ? model.playlistNotice : nil)
      .toolbarTitleDisplayMode(.inline)
      .background {
        ArtworkGlow(url: covers.first?.url, reach: 0.55)
      }
      .confirmationDialog(
        "Play this playlist?", isPresented: isConfirmingPlayBinding, titleVisibility: .visible
      ) {
        Button("Replace the queue") { startPlayback() }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("This replaces what is playing now.")
      }
      .toolbar {
        #if os(iOS)
          ToolbarItem(placement: .principal) {
            Text(playlist.name)
              .font(.headline)
              .lineLimit(1)
              .opacity(isTitleInBar ? 1 : 0)
              .animation(.easeOut(duration: 0.15), value: isTitleInBar)
              .accessibilityHidden(!isTitleInBar)
          }
        #endif
        #if !os(iOS)
          ToolbarItem(placement: .cancellationAction) {
            Button {
              model.closePlaylist()
            } label: {
              Label("Playlists", systemImage: "chevron.backward")
            }
            .accessibilityIdentifier("playlist-back")
          }
        #endif
        ToolbarItemGroup {
          #if os(iOS)
            EditButton()
              .accessibilityIdentifier("playlist-edit")
          #endif
          Button("Add Sets", systemImage: "plus") { isAddingSets = true }
            .accessibilityIdentifier("playlist-add-sets")
          Menu {
            Button("Rename", systemImage: "pencil") {
              renameDraft = playlist.name
              renaming = true
            }
            Button("Delete playlist", systemImage: "trash", role: .destructive) {
              isConfirmingDelete = true
            }
          } label: {
            Label("Playlist actions", systemImage: "ellipsis.circle")
          }
          .accessibilityIdentifier("playlist-actions")
        }
      }
      .sheet(isPresented: $isAddingSets) {
        AddSetsToPlaylistSheet(model: model, playlistId: playlist.id)
      }
      .alert("Rename playlist", isPresented: $renaming) {
        TextField("Name", text: $renameDraft)
        Button("Save") {
          let name = renameDraft
          Task { await model.renamePlaylist(playlist.id, to: name) }
        }
        Button("Cancel", role: .cancel) {}
      }
      .confirmationDialog(
        "Delete this playlist?", isPresented: $isConfirmingDelete, titleVisibility: .visible
      ) {
        Button("Delete playlist", role: .destructive) {
          Task { await model.deletePlaylist(playlist.id) }
        }
        Button("Keep it", role: .cancel) {}
      } message: {
        Text("The Sets stay in your Library. Only this playlist and its order are removed.")
      }
      .task(id: playlist.id) {
        await model.loadPlaylistMembers(playlist.id)
        // So a member's page opens with its Tracklist in place.
        await model.loadTracklists(members)
      }
  }

  private var members: [SavedSet] {
    if case .loaded(let sets) = model.playlistMembers { sets } else { [] }
  }

  /// How many Sets the Playlist holds, which its folder knew before they arrive.
  private var count: Int {
    if case .loaded(let sets) = model.playlistMembers { sets.count } else { playlist.setCount }
  }

  /// The first Sets' covers. Its folder's, until they arrive.
  private var covers: [Cover] {
    if case .loaded(let sets) = model.playlistMembers {
      SetPresentation.covers(sets)
    } else {
      model.covers(ofPlaylist: playlist.id)
    }
  }

  /// How long the Playlist's Sets are together, from the Library until they arrive, or nil when no
  /// length is known.
  private var length: String? {
    let sets: [SavedSet] =
      if case .loaded(let members) = model.playlistMembers {
        members
      } else if case .loaded(let library) = model.library {
        library.filter { $0.playlistIds.contains(playlist.id) }
      } else {
        []
      }
    let seconds = sets.compactMap(\.durationSeconds).reduce(0, +)
    return seconds > 0 ? SetPresentation.length(seconds) : nil
  }

  private var isConfirmingPlayBinding: Binding<Bool> {
    Binding(get: { pendingPlay != nil }, set: { if !$0 { pendingPlay = nil } })
  }

  /// Plays now, or asks first when something else is playing, since either way the queue is
  /// replaced.
  private func play(shuffled: Bool) {
    pendingPlay = shuffled ? .shuffled : .inOrder
    if !model.isPlayingNow { startPlayback() }
  }

  private func startPlayback() {
    let order = pendingPlay
    pendingPlay = nil
    Task { await model.playPlaylist(playlist.id, shuffled: order == .shuffled) }
  }

  /// The Playlist, large: its Sets' artwork, its name and length, and the two ways to play it.
  /// It stands from the first frame and in an empty Playlist too, so the page always says which
  /// Playlist it is and nothing moves when the Sets arrive.
  @ViewBuilder private var hero: some View {
    if heroLayout.isBeside {
      // In a wide window the artwork sits beside the name and the buttons, as Home's hero does. A
      // regular-width column can still be too narrow for the artwork and both buttons on one line,
      // as beside an unfolded iPhone Duo's sidebar; there the hero stacks, as on a phone.
      ViewThatFits(in: .horizontal) {
        heroContent(layout: heroLayout)
        heroContent(layout: HeroLayout(.compact))
      }
    } else {
      heroContent(layout: heroLayout)
    }
  }

  private func heroContent(layout: HeroLayout) -> some View {
    let sets = count == 1 ? "1 set" : "\(count) sets"
    // A notice takes the length's place: a line of its own would push the page down.
    let detail = model.playlistNotice ?? length
    let stack = layout.stack(spacing: 14)
    return stack {
      SleeveStack(covers: covers, count: count, peek: 10)
        .frame(width: layout.isBeside ? Self.besideArtwork : Self.stackedArtwork)
      VStack(alignment: layout.alignment, spacing: 14) {
        VStack(alignment: layout.alignment, spacing: 4) {
          Text(playlist.name)
            .font(layout.isBeside ? Font.orbis.largeTitle : Font.orbis.title)
            .multilineTextAlignment(layout.textAlignment)
            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
            .accessibilityAddTraits(.isHeader)
          Text(detail.map { "\(sets) · \($0)" } ?? sets)
            .font(.subheadline)
            .foregroundStyle(Color.orbis.muted)
        }
        // The artwork above can shrink, so without this the stack takes a line from the name.
        .fixedSize(horizontal: false, vertical: true)
        .frame(
          minWidth: 0, idealWidth: 0, maxWidth: .infinity,
          alignment: Alignment(horizontal: layout.alignment, vertical: .center))
        // An empty Playlist has nothing to play; its one action is Add Sets. The service knows
        // the Sets, so playing one does not wait for them here.
        if count > 0 { playButtons }
      }
      .frame(maxWidth: layout.isBeside ? CGFloat.infinity : nil, alignment: .leading)
    }
    .frame(maxWidth: .infinity, alignment: layout.frameAlignment)
    .padding(.vertical, 8)
  }

  /// Play and Shuffle side by side, or one over the other when a large text size leaves no room,
  /// so neither label wraps.
  private var playButtons: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 10) {
        playButton
        shuffleButton
      }
      VStack(spacing: 10) {
        playButton
        shuffleButton
      }
    }
    .controlSize(.large)
  }

  private var playButton: some View {
    Button {
      play(shuffled: false)
    } label: {
      Label("Play", systemImage: "play.fill")
        .font(.headline)
        // An automatic Label measures as its icon alone, so the hero would think it fits.
        .labelStyle(.titleAndIcon)
        .fixedSize()
        .padding(.horizontal, 10)
        // A List tints a row's symbols with the accent, which is this button's own fill.
        .foregroundStyle(.white)
    }
    .buttonStyle(.glassProminent)
    .tint(Color.orbis.tint)
    .accessibilityIdentifier("playlist-play")
  }

  private var shuffleButton: some View {
    Button {
      play(shuffled: true)
    } label: {
      Label("Shuffle", systemImage: "shuffle")
        .font(.headline)
        .labelStyle(.titleAndIcon)
        .fixedSize()
        .padding(.horizontal, 6)
    }
    .buttonStyle(.glass)
    .accessibilityIdentifier("playlist-shuffle")
  }

  private var memberList: some View {
    List {
      hero
        .pageRow()
        .moveDisabled(true)
      switch model.playlistMembers {
      case .idle, .loading:
        LoadingRows(count: min(playlist.setCount, 6))
          .pageRow()
          .accessibilityIdentifier("playlist-members-loading")
      case .failed(let failure):
        UnavailableState(failure: failure, context: "loading this playlist") {
          Task { await model.loadPlaylistMembers(playlist.id) }
        }
        .pageRow()
        .accessibilityIdentifier("playlist-members-error")
      case .loaded(let sets) where sets.isEmpty:
        EmptyPlaylistState { isAddingSets = true }
          .pageRow()
          .accessibilityIdentifier("playlist-empty")
      case .loaded(let sets):
        memberRows(sets)
      }
    }
    .pageList()
    .onScrollGeometryChange(for: Bool.self) {
      $0.contentOffset.y + $0.contentInsets.top > Self.heroTitleDepth
    } action: { _, isUnder in
      isTitleInBar = isUnder
    }
    .accessibilityIdentifier("playlist-members")
  }

  private func memberRows(_ sets: [SavedSet]) -> some View {
    ForEach(sets) { set in
      let presentation = SetPresentation.row(set)
      SetRow(
        title: presentation.title,
        source: presentation.source,
        artwork: presentation.artwork,
        creator: presentation.creator,
        length: presentation.length,
        tags: presentation.tags,
        state: presentation.state,
        progress: presentation.progress,
        playback: SetPresentation.playback(
          of: set, currentSetId: model.audioPlayer.currentSetId,
          isPlaying: model.currentSetWantsSound),
        togglePlayback: { model.togglePlayback(set.id) },
        select: {
          zoom?.open(from: PlaylistZoom.place)
          model.openSet(set.id)
        }
      )
      // Named apart from the page under it, which can show the same Set on Home.
      .zoomsSetPage(set.id, place: PlaylistZoom.place)
      .accessibilityIdentifier("playlist-member-\(set.id)")
      .pageSetRow()
      .swipeActions(edge: .trailing, allowsFullSwipe: true) {
        Button("Remove", role: .destructive) {
          remove([set])
        }
        .accessibilityIdentifier("playlist-remove-\(set.id)")
      }
    }
    .onMove { source, destination in
      Task { await model.movePlaylistMembers(playlist.id, from: source, to: destination) }
    }
    .onDelete { offsets in remove(offsets.map { sets[$0] }) }
  }

  private func remove(_ sets: [SavedSet]) {
    Task {
      for set in sets { await model.removeSetFromPlaylist(playlist.id, setId: set.id) }
    }
  }
}

/// Every Set in the Library that is not already in the Playlist. Choosing one adds it at the
/// end, which is what a person expects when they are filling a playlist.
struct AddSetsToPlaylistSheet: View {
  @Bindable var model: AppModel
  let playlistId: String
  @Environment(\.dismiss) private var dismiss

  /// The Library's Sets that are not in the Playlist yet, once both have arrived. A failure of
  /// either is said with a retry for it, rather than as a library with nothing to add.
  private var choices: Loadable<[SavedSet]> {
    guard case .loaded(let library) = model.library else { return model.library }
    guard case .loaded(let members) = model.playlistMembers else { return model.playlistMembers }
    let memberIds = Set(members.map(\.id))
    return .loaded(library.filter { !memberIds.contains($0.id) })
  }

  /// Why there is nothing to choose: no Set is saved yet, or the Playlist has them all.
  @ViewBuilder private var nothingToAdd: some View {
    if model.library == .loaded([]) {
      ContentUnavailableView {
        Label("Your Library Is Empty", systemImage: "music.note.list")
      } description: {
        Text("Save a Set first, then add it here.")
      }
    } else {
      ContentUnavailableView {
        Label("Nothing to Add", systemImage: "checkmark.circle")
      } description: {
        Text("Every Set in your Library is in this Playlist already.")
      }
    }
  }

  private func retry() async {
    if case .failed = model.library { await model.loadLibrary() }
    if case .failed = model.playlistMembers { await model.loadPlaylistMembers(playlistId) }
  }

  var body: some View {
    NavigationStack {
      Group {
        switch choices {
        case .idle, .loading:
          LoadingState()
            .accessibilityIdentifier("add-sets-loading")
        case .failed(let failure):
          UnavailableState(failure: failure, context: "loading Sets to add") {
            Task { await retry() }
          }
          .accessibilityIdentifier("add-sets-error")
        case .loaded(let sets) where sets.isEmpty:
          nothingToAdd
            .accessibilityIdentifier("add-sets-none")
        case .loaded(let sets):
          List(sets) { set in
            Button {
              Task {
                await model.addSetToPlaylist(playlistId, setId: set.id)
                // A refused add stays open, with the refusal shown, so it can be tried again.
                if model.playlistFailure == nil { dismiss() }
              }
            } label: {
              AddableRow(set: set)
            }
            .buttonStyle(.orbisPressable)
            .pageSetRow()
            .accessibilityIdentifier("playlist-add-\(set.id)")
          }
          .pageList()
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color.orbis.paper.ignoresSafeArea())
      .playlistChangeStatus(model)
      .navigationTitle("Add Sets")
      .toolbarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Close", systemImage: "xmark", role: .close) { dismiss() }
        }
      }
    }
    .task {
      if case .idle = model.library {
        await model.loadLibrary()
      }
    }
  }
}

/// A Set as every list shows it, with the mark that says a tap adds it. The whole row is the button.
private struct AddableRow: View {
  let set: SavedSet

  var body: some View {
    let row = SetPresentation.row(set)
    HStack(spacing: 12) {
      SetRow(
        title: row.title, source: row.source, artwork: row.artwork, creator: row.creator,
        length: row.length, tags: row.tags)
      Image(systemName: "plus.circle")
        .font(.title3)
        .foregroundStyle(Color.orbis.tint)
        .accessibilityHidden(true)
    }
    .contentShape(.rect)
  }
}

/// The new Playlist's name, ready to type. Focus is held here because the page under a sheet
/// cannot move it into the sheet.
private struct PlaylistNameField: View {
  @Binding var name: String
  @FocusState private var isFocused: Bool

  var body: some View {
    TextField("Name", text: $name)
      .focused($isFocused)
      .accessibilityIdentifier("playlist-name")
      .task { isFocused = true }
  }
}

/// What the last Playlist change left behind, shown where the action was taken.
struct PlaylistChangeStatus: ViewModifier {
  let model: AppModel

  func body(content: Content) -> some View {
    content.overlay(alignment: .bottom) {
      if let failure = model.playlistFailure {
        VStack(alignment: .leading, spacing: 6) {
          Text(failure.message)
            .font(.orbis.detail)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("playlist-error")
          CopyFailureButton(
            report: FailureReport(failure: failure, context: "changing a playlist"))
        }
        .padding()
        .orbisRaised(radius: Radius.row)
        .padding()
      } else if model.isWorkingOnPlaylist {
        HStack(spacing: 8) {
          ProgressView()
          Text("Saving")
            .font(.orbis.detail)
            .foregroundStyle(.secondary)
        }
        .padding()
        .orbisRaised(radius: Radius.row)
        .padding()
        .accessibilityIdentifier("playlist-saving")
      }
    }
  }
}

extension View {
  func playlistChangeStatus(_ model: AppModel) -> some View {
    modifier(PlaylistChangeStatus(model: model))
  }
}
