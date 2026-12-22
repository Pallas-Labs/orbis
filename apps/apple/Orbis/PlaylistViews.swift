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
          Button("Import Playlist", systemImage: "square.and.arrow.down") { isImporting = true }
            .tint(Color.orbis.tint)
            .help("Import Playlist")
            .accessibilityIdentifier("playlist-import")
        }
        ToolbarItem {
          Button("New collection", systemImage: "line.3.horizontal.decrease.circle") {
            isCreatingCollection = true
          }
          .tint(Color.orbis.tint)
          .help("New collection")
          .accessibilityIdentifier("collection-create")
        }
        ToolbarItem {
          Button("New playlist", systemImage: "plus") { beginCreate() }
            .tint(Color.orbis.tint)
            .accessibilityIdentifier("playlist-create")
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
    .task {
      if model.playlists == .idle {
        await model.loadPlaylists()
      }
      if model.collections == .idle {
        await model.loadCollections()
      }
      // The folders show their Sets' artwork, which the Library holds.
      if case .idle = model.library {
        await model.loadLibrary()
      }
    }
  }

  private var playlistList: some View {
    Group {
      switch model.playlists {
      case .idle, .loading:
        LoadingState()
          .accessibilityIdentifier("playlists-loading")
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
      ArtworkGlow(
        url: model.playlistItems.first.flatMap { model.artwork(ofPlaylist: $0.id).first ?? nil }, reach: 0.55)
    }
    .largeTitleOnIOS()
    .macPageSearch(text: $playlistQuery, prompt: "Find in Playlists")
    .macSearchToolbarBackground(isSearching: !playlistQuery.isEmpty)
  }

  /// Every Playlist as a folder with its Sets' artwork fanned out of it, and a last tile that
  /// starts a new one.
  private func playlistGrid(_ items: [Playlist]) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        MacPageTitle.slot("Playlists")
        Text("Your sets, sorted for the moment.")
          .font(.orbis.detail)
          .foregroundStyle(.secondary)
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
              VStack(spacing: 6) {
                PlaylistSleeve(
                  name: playlist.name,
                  count: playlist.setCount,
                  artwork: model.artwork(ofPlaylist: playlist.id),
                  category: SetPresentation.category(for: playlist.name)
                )
                .playlistZoomSource(playlist.id, in: zoom)
                if model.playlistImport.importingPlaylistId == playlist.id,
                  let progress = model.playlistImport.progress
                {
                  Text(progress)
                    .font(.orbis.detail)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .accessibilityIdentifier("playlist-import-progress")
                }
              }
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
            VStack(spacing: 8) {
              Image(systemName: "plus")
                .font(.title2.weight(.semibold))
              Text("New playlist")
                .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(Color.orbis.tint)
            .frame(maxWidth: .infinity, minHeight: 150)
            .background(
              Color.orbis.paperRaised.opacity(0.6), in: .rect(cornerRadius: 20)
            )
            .overlay {
              RoundedRectangle(cornerRadius: 20)
                .strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
            }
            .contentShape(.rect(cornerRadius: 20))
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
        TextField("Name", text: $draftName)
          .accessibilityIdentifier("playlist-name")
        // The sheet covers the screen's own status, so a refused Create is said here.
        if model.playlistFailure != nil {
          Section {
            FailureRows(
              failure: model.playlistFailure, context: "creating a playlist",
              identifier: "playlist-create-error")
          }
        }
      }
      .navigationTitle("New playlist")
      .toolbarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) { isCreating = false }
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
    .presentationDetents([.medium])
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
  /// A Playlist's folder on a page whose Sets zoom in `zoom`'s namespace, which its page zooms
  /// out of too.
  @ViewBuilder func playlistZoomSource(_ playlistId: String, in zoom: SetZoom?) -> some View {
    if let zoom {
      zoomSource(PlaylistZoom.sourceID(playlistId), in: zoom.namespace, cornerRadius: 20)
    } else {
      self
    }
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
  @Environment(\.setZoom) private var zoom
  /// True once the hero's title has scrolled under the bar, which then names the Playlist.
  @State private var isTitleInBar = false
  /// The hero's width, and its buttons' width on one line, which decide how the hero lays out.
  @State private var heroWidth: CGFloat = 0
  @State private var buttonsWidth: CGFloat = 0

  private var heroLayout: HeroLayout { HeroLayout(sizeClass) }
  /// How far the list scrolls before the hero's title is under the bar: the artwork and the
  /// eyebrow above it.
  private static let heroTitleDepth: CGFloat = 220

  private enum PlayOrder {
    case inOrder
    case shuffled
  }

  var body: some View {
    Group {
      switch model.playlistMembers {
      case .idle, .loading:
        LoadingState()
          .accessibilityIdentifier("playlist-members-loading")
      case .failed(let failure):
        UnavailableState(failure: failure, context: "loading this playlist") {
          Task { await model.loadPlaylistMembers(playlist.id) }
        }
        .accessibilityIdentifier("playlist-members-error")
      case .loaded(let sets):
        if sets.isEmpty {
          EmptyPlaylistState { isAddingSets = true }
            .accessibilityIdentifier("playlist-empty")
        } else {
          memberList(sets)
        }
      }
    }
    // Play and Shuffle start from here, so their refusals show here.
    .setChangeStatus(model)
    // Kept for the Back button of a Set opened from here; the bar shows it only once the hero's
    // own title has gone, as Apple Music does, so the name is never on screen twice.
    .navigationTitle(playlist.name)
    // The hero says it under its own title, until that title is in the bar.
    .staleNotice(isTitleInBar || members.isEmpty ? model.playlistNotice : nil)
    .toolbarTitleDisplayMode(.inline)
    .background {
      ArtworkGlow(url: members.first.map { SetPresentation.row($0).artwork } ?? nil, reach: 0.6)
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

  /// The Playlist, large: its Sets' artwork fanned out, its name and length, and the two ways to
  /// play it.
  private func hero(_ sets: [SavedSet]) -> some View {
    heroContent(sets, layout: fitsBeside ? heroLayout : HeroLayout(.compact))
      .onGeometryChange(for: CGFloat.self) {
        $0.size.width
      } action: {
        heroWidth = $0
      }
      // The buttons on one line at their own width, measured unseen.
      .background {
        HStack(spacing: 10) {
          playButton
          shuffleButton
        }
        .controlSize(.large)
        .fixedSize()
        .hidden()
        .accessibilityHidden(true)
        .onGeometryChange(for: CGFloat.self) {
          $0.size.width
        } action: {
          buttonsWidth = $0
        }
      }
  }

  /// In a wide window the fan sits beside the name and the buttons, as Home's hero does. A
  /// regular-width column can still be too narrow for the fan and both buttons on one line, as
  /// beside an unfolded iPhone Duo's sidebar; there the hero stacks, as on a phone.
  private var fitsBeside: Bool {
    heroLayout.isBeside && heroWidth >= 220 + 36 + buttonsWidth
  }

  private func heroContent(_ sets: [SavedSet], layout: HeroLayout) -> some View {
    let seconds = sets.compactMap(\.durationSeconds).reduce(0, +)
    let count = sets.count == 1 ? "1 set" : "\(sets.count) sets"
    let stack = layout.stack(spacing: 14)
    return stack {
      SleeveFan(
        seed: playlist.name,
        artwork: sets.prefix(3).map { SetPresentation.row($0).artwork },
        category: SetPresentation.category(for: playlist.name),
        width: layout.isBeside ? 220 : 200
      )
      .frame(height: layout.isBeside ? 170 : 150)
      VStack(alignment: layout.alignment, spacing: 14) {
        VStack(alignment: layout.alignment, spacing: 5) {
          Eyebrow("Playlist")
          Text(playlist.name)
            .font(layout.isBeside ? Font.orbis.largeTitle : Font.orbis.title)
            .multilineTextAlignment(layout.textAlignment)
            .accessibilityAddTraits(.isHeader)
          Text(seconds > 0 ? "\(count) · \(SetPresentation.length(seconds))" : count)
            .font(.subheadline)
            .foregroundStyle(.secondary)
          if let notice = model.playlistNotice {
            Text(notice)
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
        }
        playButtons
      }
      .frame(maxWidth: layout.isBeside ? CGFloat.infinity : nil, alignment: .leading)
    }
    // The page's width, not the buttons': with no minimum the frame grows with what it holds, and
    // the hero would think that both fit on one line.
    .frame(minWidth: 0, maxWidth: .infinity, alignment: layout.frameAlignment)
    .padding(.vertical, 8)
  }

  /// Play and Shuffle side by side, or one over the other when a large text size leaves no room,
  /// so neither label wraps.
  private var playButtons: some View {
    let layout =
      buttonsWidth > heroWidth
      ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
    return layout {
      playButton
      shuffleButton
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

  private func memberList(_ sets: [SavedSet]) -> some View {
    List {
      hero(sets)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .moveDisabled(true)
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
            isPlaying: model.audioPlayer.state == .playing),
          togglePlayback: { model.togglePlayback(set.id) },
          select: {
            zoom?.open(from: PlaylistZoom.place)
            model.openSet(set.id)
          }
        )
        // Named apart from the page under it, which can show the same Set on Home.
        .zoomsSetPage(set.id, place: PlaylistZoom.place)
        .accessibilityIdentifier("playlist-member-\(set.id)")
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
          Button("Remove", role: .destructive) {
            Task { await model.removeSetFromPlaylist(playlist.id, setId: set.id) }
          }
          .accessibilityIdentifier("playlist-remove-\(set.id)")
        }
      }
      .onMove { source, destination in
        Task { await model.movePlaylistMembers(playlist.id, from: source, to: destination) }
      }
    }
    .scrollContentBackground(.hidden)
    .onScrollGeometryChange(for: Bool.self) {
      $0.contentOffset.y + $0.contentInsets.top > Self.heroTitleDepth
    } action: { _, isUnder in
      isTitleInBar = isUnder
    }
    .scrollEdgeEffectStyle(.soft, for: .top)
    .scrollEdgeEffectStyle(.soft, for: .bottom)
    .accessibilityIdentifier("playlist-members")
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
          NoResultsState(recoverLabel: "Done", recover: { dismiss() })
        case .loaded(let sets):
          List(sets) { set in
            Button {
              Task {
                await model.addSetToPlaylist(playlistId, setId: set.id)
                // A refused add stays open, with the refusal shown, so it can be tried again.
                if model.playlistFailure == nil { dismiss() }
              }
            } label: {
              Text(set.shownName.title)
                .font(.orbis.rowTitle)
            }
            .accessibilityIdentifier("playlist-add-\(set.id)")
          }
        }
      }
      .playlistChangeStatus(model)
      .navigationTitle("Add Sets")
      .toolbarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Done", role: .close) { dismiss() }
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
