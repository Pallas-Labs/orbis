import OrbisKit

#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// Home: the Set to go back to, its artwork sharp across the screen and Resume under the remote,
  /// then shelves.
  struct TVHomePage: View {
    /// A Tag has a shelf once this many Sets carry it, and only the first few Tags have one, so
    /// automatic Tags cannot fill the page.
    private static let tagShelfMinimum = 6
    private static let tagShelfLimit = 3
    /// How far the page scrolls until the picture is gone, which is before the second shelf shows.
    private static let pictureScroll = 180.0

    @Bindable var model: AppModel
    let people: PeopleModel
    /// Whether the remote goes to Resume, or to Try again, when it appears.
    @Binding var takesFocus: Bool
    @State private var scroll = ScrollPosition(edge: .top)
    @Environment(TVStage.self) private var stage
    @FocusState private var isOnFailure: Bool

    private var library: [SavedSet] {
      if case .loaded(let sets) = model.library { sets } else { [] }
    }

    private var home: HomeSelection {
      var visible: [SavedSet] = []
      if case .loaded(let sets) = model.visibleSets { visible = sets }
      return HomeSelection(library: library, visible: visible, heavyRotation: model.heavyRotation)
    }

    private struct TagShelf: Identifiable {
      let id: String
      let name: String
      let sets: [SavedSet]
      let showAll: () -> Void
    }

    /// Automatic Tags first, then the Tags a person typed that are not one of them by another case.
    private var tagShelves: [TagShelf] {
      let automatic = TVTags.isAutomatic ? model.tagOptions.leading(each: 2, atLeast: Self.tagShelfMinimum) : []
      let named = automatic.compactMap { option -> TagShelf? in
        let sets = library.filter { $0.autoTags.contains { $0.id == option.id } }
        guard let tag = TVTags.automatic(option.id, in: sets) else { return nil }
        return TagShelf(id: "auto-\(tag.id)", name: tag.name, sets: sets) { model.showAutoTags([tag]) }
      }
      let taken = Set(named.map { $0.name.lowercased() })
      let typed = model.availableTags
        .filter { model.tagCounts[$0, default: 0] >= Self.tagShelfMinimum && !taken.contains($0.lowercased()) }
        .map { tag in
          TagShelf(id: tag, name: tag, sets: library.filter { $0.tags.contains(tag) }) { model.showTag(tag) }
        }
      return Array((named + typed).prefix(Self.tagShelfLimit))
    }

    var body: some View {
      let home = home
      ScrollView {
        VStack(alignment: .leading, spacing: TVSpace.controls) {
          switch model.library {
          case .idle, .loading:
            TVPageState { TVLoading().accessibilityIdentifier("home-loading") }
          case .failed(let failure):
            TVPageState {
              UnavailableState(failure: failure, context: "loading the library") {
                takesFocus = true
                Task { await model.loadLibrary() }
              }
              .focused($isOnFailure)
              // Try again is all there is to do here.
              .onAppear { if takesFocus { isOnFailure = true } }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("home-error")
          case .loaded(let sets):
            if sets.isEmpty { TVPageState { TVEmptyLibrary() } }
          }
          if let lead = home.lead {
            TVHomeLead(model: model, set: lead, isResume: home.isResume, takesFocus: $takesFocus) {
              // The system scrolls only until the buttons show, which would cut the title off.
              withAnimation { scroll.scrollTo(edge: .top) }
            }
          }
          VStack(alignment: .leading, spacing: TVSpace.shelf) { shelves(home) }
            .padding(.bottom, TVSpace.controls)
        }
        .tvNotice(model.libraryNotice)
      }
      .scrollPosition($scroll)
      .scrollClipDisabled()
      .onScrollGeometryChange(for: Double.self) { geometry in
        let scrolled = geometry.contentOffset.y + geometry.contentInsets.top
        return 1 - min(max(scrolled / Self.pictureScroll, 0), 1)
      } action: { _, left in
        stage.homePicture = left
      }
      .tvPage(home.lead, leads: true, scrolls: true)
      .tvSetOrCollectionDetail(model, in: .home)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tv-home")
    }

    @ViewBuilder private func shelves(_ home: HomeSelection) -> some View {
      if !home.continueRail.isEmpty {
        TVShelf(title: "Continue Listening") {
          ForEach(home.continueRail) { set in
            TVSetLockup(model: model, set: set, detail: SetPresentation.timeLeft(set))
              .accessibilityIdentifier("home-continue-\(set.id)")
          }
        }
      }
      if !people.listening.isEmpty {
        TVShelf(title: "Listening Now") {
          ForEach(people.listening, id: \.personId) { presence in
            // Not `TVSetLockup`, whose progress and download are this person's own.
            TVLockup(
              title: presence.set.shownName.title, detail: presence.username,
              artwork: presence.set.artworkUrl.flatMap(URL.init(string:)),
              isSquare: presence.set.hasSquareArtwork
            ) { model.destination = .people }
            .accessibilityIdentifier("home-listening-\(presence.username)")
          }
        }
      }
      if !home.recentlyFiled.isEmpty {
        TVShelf(title: "Recently Filed") {
          ForEach(home.recentlyFiled) { set in
            TVSetLockup(model: model, set: set)
              .accessibilityIdentifier("home-recent-\(set.id)")
          }
        }
      }
      if !home.heavyRotation.isEmpty {
        TVShelf(title: "Heavy Rotation") {
          ForEach(home.heavyRotation) { set in
            TVSetLockup(model: model, set: set)
              .accessibilityIdentifier("home-rotation-\(set.id)")
          }
          TVLockup(title: "See All", nameplate: "Heavy Rotation") {
            model.openHeavyRotation(in: .home)
          }
          .accessibilityIdentifier("home-rotation-all")
        }
      }
      ForEach(tagShelves) { shelf in
        TVShelf(title: shelf.name) {
          ForEach(shelf.sets.prefix(HomeSelection.recentLimit)) { set in
            TVSetLockup(model: model, set: set)
              .accessibilityIdentifier("home-tag-\(shelf.id)-\(set.id)")
          }
          TVLockup(title: "See All", nameplate: shelf.name, action: shelf.showAll)
            .accessibilityIdentifier("home-tag-\(shelf.id)-all")
        }
      }
    }
  }

  /// The words and buttons of the Set Home leads with. They fill the first screen down to the first
  /// shelf, over the artwork the page draws behind them.
  private struct TVHomeLead: View {
    private enum Focus {
      case play, open
    }

    let model: AppModel
    let set: SavedSet
    let isResume: Bool
    @Binding var takesFocus: Bool
    /// The remote came onto the buttons.
    let onFocus: () -> Void
    @FocusState private var focus: Focus?

    private var offersPlay: Bool {
      self.set.isPlayable && (self.set.source != .appleMusic || model.appleMusicAccess.offersPlay)
    }

    private var detail: String? {
      guard isResume else { return SetPresentation.subtitle(self.set) }
      let creator = self.set.shownName.byline.flatMap { $0.isEmpty ? nil : $0 }
      return [creator, SetPresentation.timeLeft(self.set)].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
      VStack(alignment: .leading, spacing: TVSpace.controls) {
        VStack(alignment: .leading, spacing: TVSpace.words) {
          Text(self.set.shownName.title)
            .font(.orbis.largeTitle)
            .lineLimit(2)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("home-lead-title")
          Text(detail ?? self.set.source.label)
            .font(.title3)
            .foregroundStyle(.white.opacity(0.7))
            .lineLimit(1)
        }
        .frame(maxWidth: 1200, alignment: .leading)
        HStack(spacing: TVSpace.heading) {
          if offersPlay {
            TVPlayButton(model: model, setId: self.set.id, word: isResume ? "Resume" : "Play") {
              model.togglePlayback(self.set.id)
            }
            .focused($focus, equals: .play)
            .accessibilityIdentifier("home-lead-play")
          }
          Button("Go to Set") { model.openSet(self.set.id) }
            .focused($focus, equals: .open)
            .accessibilityIdentifier("home-lead-open")
          TVPlayFailurePlace(keys: [self.set.id])
        }
        .buttonBorderShape(.capsule)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .containerRelativeFrame(.vertical, alignment: .bottomLeading) { height, _ in height * 0.77 }
      .focusSection()
      // Up from a shelf too, where Go to Set may be the nearer button.
      .defaultFocus($focus, offersPlay ? .play : .open, priority: .userInitiated)
      .onAppear {
        // Orbis opens with Resume under the remote, not the tab bar. Only then: later the remote
        // stays where the person left it.
        guard takesFocus else { return }
        takesFocus = false
        focus = offersPlay ? .play : .open
      }
      .onChange(of: focus) { old, new in
        if old == nil, new != nil { onFocus() }
      }
    }
  }
#endif
