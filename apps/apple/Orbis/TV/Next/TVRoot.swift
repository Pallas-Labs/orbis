import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// A tab in the Apple TV's bar. Library also holds Playlists, and People holds Settings, so five
  /// labels fit and none of them has to move or hide (ADR 0012).
  enum TVRootTab: String, CaseIterable, Identifiable {
    case home = "Home"
    case library = "Library"
    case people = "People"
    case nowPlaying = "Now Playing"
    case search = "Search"

    var id: Self { self }

    init(_ destination: Destination) {
      self =
        switch destination {
        case .home: .home
        case .library, .playlists: .library
        case .people: .people
        case .search: .search
        }
    }
  }

  /// The TV's root: five tabs that are always there, dark on every page. The Siri Remote's
  /// play/pause reaches the player from anywhere.
  ///
  /// The root holds People, so Home and the People tab show the same listeners from one stream.
  struct TVRoot: View {
    @Bindable var model: AppModel
    @State private var people: PeopleModel
    @State private var tab: TVRootTab
    /// The half of Library last on screen, `.library` or `.playlists`, which the tab returns to.
    @State private var libraryPlace: Destination
    /// Up Next covers the whole root, so playback ending while it is open leaves it open.
    @State private var isShowingQueue = false

    private struct PresenceKey: Equatable {
      let token: String?
      let isSocial: Bool
    }

    init(model: AppModel) {
      self.model = model
      _people = State(initialValue: PeopleModel(app: model))
      _tab = State(initialValue: TVRootTab(model.destination))
      _libraryPlace = State(initialValue: model.destination == .playlists ? .playlists : .library)
    }

    /// The bar and the model's destination move together, so a Set opened from a tab lands in that
    /// tab's own stack.
    ///
    /// Now Playing has no destination, and the bar follows a jump only when the destination changes.
    /// It takes `.people`, the one place no jump from Now Playing asks for, so a jump back to the tab
    /// the person came from is still a change, and an Orbis Link opens on Home.
    private func select(_ next: TVRootTab) {
      tab = next
      switch next {
      case .home: model.destination = .home
      case .library: model.destination = libraryPlace
      case .people: model.destination = .people
      case .search: model.destination = .search
      case .nowPlaying: model.destination = .people
      }
    }

    private func follow(_ destination: Destination) {
      if tab == .nowPlaying, destination == .people { return }
      if destination == .library || destination == .playlists { libraryPlace = destination }
      tab = TVRootTab(destination)
    }

    var body: some View {
      TabView(selection: Binding(get: { tab }, set: { select($0) })) {
        ForEach(TVRootTab.allCases) { tab in
          // Search takes no `.search` role, which would let the system draw it as a bare icon.
          Tab(value: tab) {
            NavigationStack {
              page(tab)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Behind whatever a page leaves bare, where the system shows its own grey.
                .background { Color.orbis.paper.ignoresSafeArea() }
            }
          } label: {
            Text(tab.rawValue)
          }
        }
      }
      .preferredColorScheme(.dark)
      .onChange(of: model.destination) { _, destination in follow(destination) }
      .fullScreenCover(isPresented: $isShowingQueue) { TVUpNext(model: model) }
      .task(id: model.client?.token) { await people.load() }
      // Read again whenever People opens, so Social turned on from a phone shows here too.
      .onChange(of: tab) { _, next in
        if next == .people { Task { await people.load() } }
      }
      .task(id: PresenceKey(token: model.client?.token, isSocial: people.isSocial)) {
        await people.watchPresence()
      }
      .onPlayPauseCommand { model.togglePlayback() }
    }

    @ViewBuilder private func page(_ tab: TVRootTab) -> some View {
      switch tab {
      case .home:
        TVHomePage(model: model, people: people)
      case .library:
        TVLibraryPage(
          model: model,
          place: Binding(get: { libraryPlace }, set: { model.destination = $0 }))
      case .people:
        TVPeoplePage(model: model, people: people)
      case .nowPlaying:
        TVPlayerPage(model: model, isShowingQueue: $isShowingQueue)
      case .search:
        TVSearchPage(model: model)
      }
    }
  }

  extension View {
    /// Pushes the Set that `model.openSet` opened on `place`'s stack.
    func tvSetDetail(_ model: AppModel, in place: Destination) -> some View {
      navigationDestination(item: openedSet(model, place)) { id in
        TVSetDetail(model: model, setId: id).id(id)
      }
    }

    /// Pushes the collection that `model.openCollection` opened on `place`'s stack.
    func tvCollectionDetail(_ model: AppModel, in place: Destination) -> some View {
      navigationDestination(
        isPresented: Binding(
          get: { model.openedCollection?.place == place },
          set: { if !$0, model.openedCollection?.place == place { model.closeCollection() } }
        )
      ) {
        if let kind = model.openedCollection?.kind {
          TVCollectionDetail(model: model, kind: kind, place: place)
        }
      }
    }
  }
#endif
