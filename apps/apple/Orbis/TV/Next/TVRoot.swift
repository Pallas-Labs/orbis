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
    @State private var stage = TVStage()
    @State private var tab: TVRootTab
    /// The half of Library last on screen, `.library` or `.playlists`, which the tab returns to.
    @State private var libraryPlace: Destination
    /// Whether Home may move the remote onto its first content when that arrives. Not once the person
    /// has gone to another tab, however long the Library takes.
    @State private var homeTakesFocus = true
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
      if destination == .library, libraryPlace == .playlists {
        // A tag pressed on a page above the Playlists: they show their first page the next time.
        model.closePlaylist()
        if model.openedCollection?.place == .playlists { model.closeCollection() }
        model.openedSets[.playlists] = nil
      }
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
            }
          } label: {
            Text(tab.rawValue)
          }
        }
      }
      .background { TVBackground(stage: stage) }
      .environment(stage)
      .preferredColorScheme(.dark)
      .onChange(of: model.destination) { _, destination in follow(destination) }
      .fullScreenCover(isPresented: $isShowingQueue) { TVUpNext(model: model, stage: stage) }
      .task(id: model.client?.token) { await people.load() }
      // Read again whenever People opens, so Social turned on from a phone shows here too.
      .onChange(of: tab) { _, next in
        homeTakesFocus = false
        if next == .people { Task { await people.load() } }
      }
      .task(id: PresenceKey(token: model.client?.token, isSocial: people.isSocial)) {
        await people.watchPresence()
      }
      .onPlayPauseCommand {
        stage.asked.ask(model.audioPlayer.currentSetId, from: .remote, on: stage.top)
        model.togglePlayback()
      }
      .onChange(of: model.setFailure) { _, failure in
        guard let failure else { return stage.asked.cleared() }
        stage.asked.failed(failure.message, mayRetry: model.retryFailedPlay != nil, on: stage.top)
        let said = stage.asked.line(above: stage.top) ?? failure.message
        AccessibilityNotification.Announcement(said).post()
      }
      .onChange(of: model.queueNotice) { _, notice in
        guard let notice else { return }
        // The remote goes back to its button as the menu closes, and its name must not cut this off.
        var words = AttributedString(notice)
        words.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(words).post()
      }
      .task(id: stage.queueWords.turn) { await stage.queueWords.end() }
    }

    @ViewBuilder private func page(_ tab: TVRootTab) -> some View {
      switch tab {
      case .home:
        TVHomePage(model: model, people: people, takesFocus: $homeTakesFocus)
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

  private enum TVRoute: Hashable {
    case set(String)
    case collection(CollectionKind)
  }

  private struct TVHoldsFocus: ViewModifier {
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
      content
        .focusable()
        .focused($isFocused)
        .onAppear { isFocused = true }
    }
  }

  extension View {
    /// Pushes the Set that `model.openSet` opened on `place`'s stack.
    func tvSetDetail(_ model: AppModel, in place: Destination) -> some View {
      navigationDestination(item: openedSet(model, place)) { id in
        TVSetDetail(model: model, setId: id).id(id)
      }
    }

    /// The same for a page that opens collections too. One rule pushes either, because a Set opened
    /// from a collection is that page's to push: two rules here would both answer it, and the Set
    /// would take the collection's place.
    func tvSetOrCollectionDetail(_ model: AppModel, in place: Destination) -> some View {
      let set = openedSet(model, place)
      let route = Binding<TVRoute?>(
        get: {
          if let collection = model.openedCollection, collection.place == place { return .collection(collection.kind) }
          return set.wrappedValue.map(TVRoute.set)
        },
        set: { route in
          guard route == nil else { return }
          if model.openedCollection?.place == place { model.closeCollection() }
          set.wrappedValue = nil
        })
      return navigationDestination(item: route) { route in
        switch route {
        case .set(let id): TVSetDetail(model: model, setId: id).id(id)
        case .collection(let kind): TVCollectionDetail(model: model, kind: kind, place: place)
        }
      }
    }

    /// Says in the margin above a page that the library on it may be old. Drawn over the page and not
    /// in it, so nothing moves under the remote when it comes or goes.
    func tvNotice(_ notice: String?) -> some View {
      overlay(alignment: .topLeading) {
        if let notice {
          Label(notice, systemImage: "icloud.slash")
            .font(.callout)
            .foregroundStyle(.white.opacity(0.7))
            .shadow(color: .black.opacity(0.6), radius: 8)
            // Between the tab bar and the page, clear of both.
            .offset(y: -14)
            .accessibilityIdentifier("library-notice")
        }
      }
    }

    /// Keeps the remote on a pushed page that has nothing to press. On the tab bar, Menu would leave
    /// the app rather than go back.
    func tvHoldsFocus() -> some View { modifier(TVHoldsFocus()) }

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
