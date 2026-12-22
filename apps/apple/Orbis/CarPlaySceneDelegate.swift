import OrbisKit

#if os(iOS)
  import CarPlay
  import OrbisDesign
  import UIKit

  /// The car's Orbis: Home, Browse, Library, and Playlists tabs over the phone's player. The tabs are
  /// built once per connection and refilled from a `CarPlayCatalog` whenever the model changes, so
  /// the tab bar and anything pushed on it stay put while the rows update.
  @MainActor
  final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate,
    CPNowPlayingTemplateObserver
  {
    /// What a row does when it is chosen. Every handler goes through `perform`, so each
    /// action has one path whichever list the row is on.
    private enum Action {
      case playSet(String)
      case playPlaylist(String)
      case playSets([SavedSet], shuffled: Bool)
      case openTagList(CarPlayCatalog.TagList)
      case playCue(Cue, setId: String)
      case openPlaylist(Playlist)
      case openRail(String, [SavedSet])
      case openRotation
      case openRotationRange(ListeningRange)
      case playRotation(ListeningRange)
      case openCollection(ListeningCollection)
      case playCollection(String)
      case reload
    }

    private var interfaceController: CPInterfaceController?
    private let model = OrbisSession.model
    private let artwork = CarPlayArtwork()
    private var catalog: CarPlayCatalog?
    /// Which connection the observation loop serves, so a loop left from an earlier connection
    /// stops instead of redrawing beside the new one.
    private var connection = 0

    private let homeTab = CPListTemplate(title: Destination.home.rawValue, sections: [])
    private let browseTab = CPListTemplate(title: "Browse", sections: [])
    private let playlistsTab = CPListTemplate(title: Destination.playlists.rawValue, sections: [])
    private let libraryTab = CPListTemplate(title: Destination.library.rawValue, sections: [])
    /// The Tracklist pushed over Now Playing, so a Tracklist that arrives late fills it. Weak: the
    /// car's stack owns it while it is on screen.
    private weak var tracklist: CPListTemplate?

    func templateApplicationScene(
      _ templateApplicationScene: CPTemplateApplicationScene,
      didConnect interfaceController: CPInterfaceController
    ) {
      self.interfaceController = interfaceController
      PlaybackDiagnostics.isCarPlayConnected = true
      artwork.scale = interfaceController.carTraitCollection.displayScale
      // Configured on connection rather than on push: the system can show Now Playing on its
      // own, from the car's home screen, before Orbis pushes anything.
      let nowPlaying = CPNowPlayingTemplate.shared
      nowPlaying.upNextTitle = "Tracklist"
      nowPlaying.isUpNextButtonEnabled = false
      nowPlaying.add(self)

      let templates: [Destination: CPListTemplate] = [
        .home: homeTab, .library: libraryTab, .playlists: playlistsTab,
      ]
      // Ordered by `Destination`, the phone's tab order, so the car's tabs cannot drift from it.
      var tabs = Destination.allCases.compactMap { destination in
        templates[destination].map { template in
          template.tabTitle = destination.rawValue
          template.tabImage = UIImage(systemName: destination.symbol)
          return template
        }
      }
      if hasBrowseTab {
        browseTab.tabTitle = "Browse"
        browseTab.tabImage = UIImage(systemName: "square.grid.2x2")
        tabs.insert(browseTab, at: 1)
      }
      interfaceController.setRootTemplate(
        CPTabBarTemplate(templates: tabs), animated: false, completion: nil)

      catalog = nil
      connection += 1
      observeModel(connection)
      Task { await loadIfNeeded() }
    }

    func templateApplicationScene(
      _ templateApplicationScene: CPTemplateApplicationScene,
      didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
      guard self.interfaceController === interfaceController else { return }
      self.interfaceController = nil
      PlaybackDiagnostics.isCarPlayConnected = false
      tracklist = nil
      CPNowPlayingTemplate.shared.remove(self)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
      Task { await loadIfNeeded() }
    }

    nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
      MainActor.assumeIsolated { showTracklist() }
    }

    /// Whether the ready-made lists get a tab. Apple allows an audio app four today and says to
    /// ask; with fewer, the lists lead the Library.
    private var hasBrowseTab: Bool {
      Flags.client.getBooleanValue(.automaticTags) && CPTabBarTemplate.maximumTabCount >= 4
    }

    /// The most lists that lead the Library, so its Sets still show below them.
    private static let leadingTagLists = 4

    // MARK: Model to templates

    /// Reads the catalog under observation and redraws when it differs from the last one. The
    /// redraw runs outside the observed read, so building rows never subscribes the car to the
    /// player's clock.
    private func observeModel(_ connection: Int) {
      guard connection == self.connection, interfaceController != nil else { return }
      let next = withObservationTracking {
        CarPlayCatalog(model: model)
      } onChange: { [weak self] in
        Task { @MainActor in self?.observeModel(connection) }
      }
      guard next != catalog else { return }
      catalog = next
      draw(next)
    }

    private func loadIfNeeded() async {
      if model.isKeyUnreadable {
        await model.readKeyAgain()
      } else {
        await model.readFirstScreens()
      }
    }

    private func draw(_ catalog: CarPlayCatalog) {
      fill(homeTab, status: catalog.library, empty: "No sets are ready to play yet.") {
        homeSections(catalog)
      }
      fill(playlistsTab, status: catalog.playlistsStatus, empty: "No playlists yet.") {
        // Heavy Rotation and the saved Collections lead the Playlists, as their folders do on
        // the phone.
        [
          CPListSection(
            items: [rotationItem()] + catalog.collections.map(collectionItem)
              + catalog.playlists.map(playlistItem))
        ]
      }
      if hasBrowseTab {
        fill(browseTab, status: catalog.library, empty: "No tags yet.") {
          catalog.tagLists.isEmpty
            ? [] : [CPListSection(items: catalog.tagLists.map(tagListItem))]
        }
      }
      fill(libraryTab, status: catalog.library, empty: "No sets are ready to play yet.") {
        let lists = hasBrowseTab ? [] : catalog.tagLists.prefix(Self.leadingTagLists)
        return (lists.isEmpty ? [] : [CPListSection(items: lists.map(tagListItem))])
          + [CPListSection(items: setItems(catalog.sets, catalog: catalog))]
      }
      CPNowPlayingTemplate.shared.isUpNextButtonEnabled = !catalog.cues.isEmpty
      if let tracklist {
        tracklist.updateSections(cueSections(catalog))
      }
    }

    /// Fills a list for its status. A failure is a row that tries again, so the car never sends
    /// the driver to the phone to recover.
    private func fill(
      _ template: CPListTemplate, status: CarPlayCatalog.Status, empty: String,
      sections: () -> [CPListSection]
    ) {
      template.showsSpinnerWhileEmpty = status == .loading
      switch status {
      case .loading:
        template.emptyViewTitleVariants = ["Loading…"]
        template.emptyViewSubtitleVariants = []
        template.updateSections([])
      case .signedOut:
        template.emptyViewTitleVariants = ["Not signed in"]
        template.emptyViewSubtitleVariants = ["Sign in to Orbis to see your library here."]
        template.updateSections([])
      case .keyNotReadable:
        template.emptyViewTitleVariants = ["Unlock your iPhone once"]
        template.emptyViewSubtitleVariants = ["Orbis can then load your library here."]
        template.updateSections([])
      case .failed(let failure):
        template.updateSections([retrySection(failure)])
      case .ready:
        template.emptyViewTitleVariants = [empty]
        template.emptyViewSubtitleVariants = []
        template.updateSections(Self.fit(sections()))
      }
    }

    /// Home in the phone's order: the lead Set as a card, the rails, then the Playlists.
    private func homeSections(_ catalog: CarPlayCatalog) -> [CPListSection] {
      let home = catalog.home
      var sections: [CPListSection] = []
      if let lead = home.lead {
        let card = CPListImageRowItemCardElement(
          image: CarPlayArtwork.placeholder, showsImageFullHeight: true, title: lead.shownName.title,
          subtitle: home.isResume ? SetPresentation.timeLeft(lead) : lead.shownName.byline, tintColor: nil)
        artwork.apply(
          SetPresentation.pageArtwork(lead),
          size: CPListImageRowItemCardElement.maximumFullHeightImageSize
        ) { [weak card] in card?.image = $0 }
        let row = CPListImageRowItem(
          text: home.isResume ? "Continue listening" : "Fresh in your library",
          cardElements: [card], allowsMultipleLines: false)
        row.handler = handler(.playSet(lead.id))
        row.listImageRowHandler = { [weak self] _, _, completion in
          self?.perform(.playSet(lead.id), completion: completion) ?? completion()
        }
        sections.append(CPListSection(items: [row]))
      }
      let rails: [(String, [SavedSet], (SavedSet) -> String?)] = [
        ("Continue listening", home.continueRail, SetPresentation.timeLeft),
        (HeavyRotationView.title, home.heavyRotation, \.shownName.byline),
        ("Recently filed", home.recentlyFiled, \.shownName.byline),
      ]
      for (title, sets, detail) in rails where !sets.isEmpty {
        sections.append(CPListSection(items: [rail(title, sets: sets, detail: detail)]))
      }
      if !catalog.playlists.isEmpty {
        sections.append(
          CPListSection(
            items: catalog.playlists.map(playlistItem), header: Destination.playlists.rawValue,
            sectionIndexTitle: nil))
      }
      return sections
    }

    /// A rail as a row of artwork. A tap on a picture plays that Set; a tap on the title opens
    /// the rail as a list, where every Set has its full name.
    private func rail(
      _ title: String, sets: [SavedSet], detail: (SavedSet) -> String?
    ) -> CPListImageRowItem {
      let shown = Array(sets.prefix(Int(CPMaximumNumberOfGridImages)))
      let elements = shown.map { set in
        let element = CPListImageRowItemRowElement(
          image: CarPlayArtwork.placeholder, title: set.shownName.title, subtitle: detail(set))
        artwork.apply(
          set.artworkUrl.flatMap(URL.init(string:)),
          size: CPListImageRowItemRowElement.maximumImageSize
        ) { [weak element] in element?.image = $0 }
        return element
      }
      let row = CPListImageRowItem(text: title, elements: elements, allowsMultipleLines: false)
      row.handler = handler(.openRail(title, sets))
      row.listImageRowHandler = { [weak self] _, index, completion in
        guard shown.indices.contains(index) else { return completion() }
        self?.perform(.playSet(shown[index].id), completion: completion) ?? completion()
      }
      return row
    }

    private func playlistItem(_ playlist: Playlist) -> CPListItem {
      let item = CPListItem(
        text: playlist.name,
        detailText: playlist.setCount == 1 ? "1 set" : "\(playlist.setCount) sets",
        image: UIImage(systemName: Destination.playlists.symbol))
      item.accessoryType = .disclosureIndicator
      item.handler = handler(.openPlaylist(playlist))
      return item
    }

    private func tagListItem(_ list: CarPlayCatalog.TagList) -> CPListItem {
      let item = CPListItem(
        text: list.name, detailText: "\(list.sets.count) sets", image: CarPlayArtwork.placeholder)
      artwork.apply(list.artwork, size: CPListItem.maximumImageSize) { [weak item] in
        item?.setImage($0)
      }
      item.accessoryType = .disclosureIndicator
      item.handler = handler(.openTagList(list))
      return item
    }

    private func collectionItem(_ collection: ListeningCollection) -> CPListItem {
      let item = CPListItem(
        text: collection.name, detailText: collection.summary,
        image: UIImage(systemName: "line.3.horizontal.decrease.circle"))
      item.accessoryType = .disclosureIndicator
      item.handler = handler(.openCollection(collection))
      return item
    }

    private func rotationItem() -> CPListItem {
      let item = CPListItem(
        text: HeavyRotationView.title, detailText: "What you've played most",
        image: UIImage(systemName: "chart.bar"))
      item.accessoryType = .disclosureIndicator
      item.handler = handler(.openRotation)
      return item
    }

    /// Rows for as many Sets as a list can show, built before any artwork is asked for, so a
    /// long library fetches only the pictures the car will draw.
    private func setItems(_ sets: [SavedSet], catalog: CarPlayCatalog?) -> [CPListItem] {
      sets.prefix(Int(CPListTemplate.maximumItemCount)).map { set in
        let item = CPListItem(
          text: set.shownName.title, detailText: set.shownName.byline,
          image: CarPlayArtwork.placeholder)
        item.isPlaying = set.id == catalog?.playingSetId
        artwork.apply(set.artworkUrl.flatMap(URL.init(string:)), size: CPListItem.maximumImageSize) {
          [weak item] in item?.setImage($0)
        }
        item.handler = handler(.playSet(set.id))
        return item
      }
    }

    private func cueSections(_ catalog: CarPlayCatalog) -> [CPListSection] {
      guard let setId = catalog.playingSetId else { return [] }
      let current = model.audioPlayer.currentCue
      let items = catalog.cues.map { cue in
        let start = cue.startSeconds.map(SetPresentation.timestamp)
        let item = CPListItem(
          text: cue.title, detailText: [cue.artist, start].compactMap(\.self).joined(separator: " · "))
        item.isPlaying = cue == current
        // A Cue with no start time has nowhere to seek to.
        item.isEnabled = cue.startSeconds != nil
        item.handler = handler(.playCue(cue, setId: setId))
        return item
      }
      return Self.fit([CPListSection(items: items)])
    }

    private func retrySection(_ failure: OrbisFailure) -> CPListSection {
      let retry = CPListItem(
        text: "Try Again", detailText: failure.message,
        image: UIImage(systemName: "arrow.clockwise"))
      retry.handler = handler(.reload)
      return CPListSection(items: [retry], header: failure.title, sectionIndexTitle: nil)
    }

    /// Keeps a list inside the car's limits: the first sections it allows, and the first rows
    /// across them. A car that limits lists while moving lowers both.
    private static func fit(_ sections: [CPListSection]) -> [CPListSection] {
      var budget = Int(CPListTemplate.maximumItemCount)
      return sections.prefix(Int(CPListTemplate.maximumSectionCount)).compactMap { section in
        guard budget > 0 else { return nil }
        let items = Array(section.items.prefix(budget))
        budget -= items.count
        return CPListSection(items: items, header: section.header, sectionIndexTitle: nil)
      }
    }

    // MARK: Actions

    private func handler(_ action: Action) -> (any CPSelectableListItem, @escaping () -> Void) -> Void {
      { [weak self] _, completion in
        self?.perform(action, completion: completion) ?? completion()
      }
    }

    /// Runs an action and holds the row's spinner until it settles.
    private func perform(_ action: Action, completion: @escaping () -> Void) {
      Task {
        defer { completion() }
        switch action {
        case .playSet(let id):
          await model.playSet(id)
          showNowPlaying(ifPlaying: model.audioPlayer.currentSetId == id)
        case .playPlaylist(let id):
          await model.playPlaylist(id)
          showNowPlaying(ifPlaying: model.audioPlayer.currentSetId != nil)
        case .playSets(let sets, let shuffled):
          await model.playSets(sets, shuffled: shuffled)
          showNowPlaying(ifPlaying: model.audioPlayer.currentSetId != nil)
        case .openTagList(let list):
          let template = CPListTemplate(title: list.name, sections: [])
          show(
            .loaded(list.sets), in: template, empty: "Nothing here is ready to play yet.",
            play: .playSets(list.sets, shuffled: false),
            shuffle: .playSets(list.sets, shuffled: true))
          interfaceController?.pushTemplate(template, animated: true, completion: nil)
        case .playCue(let cue, let setId):
          await model.playCue(cue, in: setId)
        case .openPlaylist(let playlist):
          await openPlaylist(playlist)
        case .openRail(let title, let sets):
          let template = CPListTemplate(title: title, sections: [])
          template.updateSections(
            Self.fit([CPListSection(items: setItems(sets, catalog: catalog))]))
          interfaceController?.pushTemplate(template, animated: true, completion: nil)
        case .openRotation:
          let items = ListeningRange.allCases.map { range in
            let item = CPListItem(text: range.title, detailText: nil)
            item.accessoryType = .disclosureIndicator
            item.handler = handler(.openRotationRange(range))
            return item
          }
          let template = CPListTemplate(
            title: HeavyRotationView.title, sections: [CPListSection(items: items)])
          interfaceController?.pushTemplate(template, animated: true, completion: nil)
        case .openRotationRange(let range):
          await openRotation(range)
        case .playRotation(let range):
          await model.playHeavyRotation(range)
          showNowPlaying(ifPlaying: model.audioPlayer.currentSetId != nil)
        case .openCollection(let collection):
          await showCollection(
            title: collection.name, empty: "Nothing fits yet.",
            play: .playCollection(collection.id),
            known: model.members(of: .saved(collection.id))
          ) {
            await model.loadCollectionSets(collection.id)
            return model.members(of: .saved(collection.id))
          }
        case .playCollection(let id):
          await model.playCollection(id)
          showNowPlaying(ifPlaying: model.audioPlayer.currentSetId != nil)
        case .reload:
          await model.readFirstScreens()
        }
      }
    }

    /// A Playlist's own list: Play All, then its playable Sets in Playlist order.
    private func openPlaylist(_ playlist: Playlist) async {
      await showCollection(
        title: playlist.name, empty: "Nothing in this playlist is ready to play yet.",
        play: .playPlaylist(playlist.id),
        known: model.lastMembers(playlist.id).map(Loadable.loaded) ?? .idle
      ) {
        await model.playlistSets(playlist.id)
      }
    }

    /// Heavy Rotation over one range: Play All, then its playable Sets in rank order.
    private func openRotation(_ range: ListeningRange) async {
      await showCollection(
        title: range.title, empty: "Not enough listening yet.", play: .playRotation(range),
        known: model.rotationSets[range] ?? .idle
      ) {
        await model.loadRotation(range)
        return model.rotationSets[range] ?? .idle
      }
    }

    /// A list of Sets: Play All, then the playable ones in their own order. The Sets already
    /// `known` show at once, so a weak signal never holds up a list the car has shown before.
    private func showCollection(
      title: String, empty: String, play: Action, known: Loadable<[SavedSet]>,
      load: () async -> Loadable<[SavedSet]>
    ) async {
      let template = CPListTemplate(title: title, sections: [])
      template.showsSpinnerWhileEmpty = true
      if case .loaded = known { show(known, in: template, empty: empty, play: play) }
      interfaceController?.pushTemplate(template, animated: true, completion: nil)
      let read = await load()
      if read != known { show(read, in: template, empty: empty, play: play) }
    }

    private func show(
      _ state: Loadable<[SavedSet]>, in template: CPListTemplate, empty: String, play: Action,
      shuffle: Action? = nil
    ) {
      template.showsSpinnerWhileEmpty = false
      switch state {
      case .loaded(let sets):
        let playable = sets.filter(CarPlayCatalog.isPlayable)
        guard !playable.isEmpty else {
          template.emptyViewTitleVariants = [empty]
          template.updateSections([])
          return
        }
        let playAll = CPListItem(
          text: "Play All", detailText: nil, image: UIImage(systemName: "play.fill"))
        playAll.handler = handler(play)
        let shuffled = shuffle.map { action in
          let item = CPListItem(
            text: "Shuffle", detailText: nil, image: UIImage(systemName: "shuffle"))
          item.handler = handler(action)
          return item
        }
        template.updateSections(
          Self.fit([
            CPListSection(items: [playAll, shuffled].compactMap(\.self)),
            CPListSection(items: setItems(playable, catalog: catalog)),
          ]))
      case .failed(let failure):
        template.emptyViewTitleVariants = [failure.title]
        template.emptyViewSubtitleVariants = [failure.message]
      case .idle, .loading:
        break
      }
    }

    /// Opens Now Playing after a play, or says in the car why nothing started.
    private func showNowPlaying(ifPlaying isPlaying: Bool) {
      guard let interfaceController else { return }
      guard isPlaying else {
        let alert = CPAlertTemplate(
          titleVariants: [model.setFailure?.message ?? "Nothing here is ready to play yet."],
          actions: [
            CPAlertAction(title: "OK", style: .cancel) { [weak interfaceController] _ in
              interfaceController?.dismissTemplate(animated: true, completion: nil)
            }
          ])
        interfaceController.presentTemplate(alert, animated: true, completion: nil)
        return
      }
      guard interfaceController.topTemplate !== CPNowPlayingTemplate.shared else { return }
      interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
    }

    private func showTracklist() {
      guard let interfaceController, let catalog else { return }
      let template = CPListTemplate(title: "Tracklist", sections: cueSections(catalog))
      tracklist = template
      interfaceController.pushTemplate(template, animated: true, completion: nil)
    }
  }

  /// Artwork for the car's rows, fetched the way the player fetches its own and drawn once at
  /// the size the car asks for, so a long list does not hold full-size images.
  @MainActor
  final class CarPlayArtwork {
    static let placeholder = UIImage(systemName: "music.note") ?? UIImage()

    /// The car screen's scale, which is not the phone's.
    var scale: CGFloat = 2

    private let images = NSCache<NSString, UIImage>()
    private var waiting: [String: [(UIImage) -> Void]] = [:]

    init() {
      images.countLimit = 200
    }

    /// Hands the image to `deliver` now when it is drawn already, or when it arrives.
    func apply(_ url: URL?, size: CGSize, deliver: @escaping (UIImage) -> Void) {
      guard let url else { return }
      let key = "\(url.absoluteString)@\(size.width)x\(size.height)"
      if let image = images.object(forKey: key as NSString) {
        deliver(image)
        return
      }
      guard waiting[key] == nil else {
        waiting[key]?.append(deliver)
        return
      }
      waiting[key] = [deliver]
      let scale = scale
      Task {
        let image = await Self.fetch(url, size: size, scale: scale)
        let deliveries = waiting.removeValue(forKey: key) ?? []
        guard let image else { return }
        images.setObject(image, forKey: key as NSString)
        for deliver in deliveries { deliver(image) }
      }
    }

    @concurrent
    private nonisolated static func fetch(_ url: URL, size: CGSize, scale: CGFloat) async -> UIImage? {
      guard
        let (data, response) = try? await URLSession.shared.data(
          for: URLRequest(url: url, timeoutInterval: 15)),
        let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
        let source = UIImage(data: data), source.size.width > 0, source.size.height > 0
      else { return nil }
      let fill = max(size.width / source.size.width, size.height / source.size.height)
      let drawn = CGSize(width: source.size.width * fill, height: source.size.height * fill)
      let format = UIGraphicsImageRendererFormat()
      format.scale = scale
      return UIGraphicsImageRenderer(size: size, format: format).image { _ in
        source.draw(
          in: CGRect(
            x: (size.width - drawn.width) / 2, y: (size.height - drawn.height) / 2,
            width: drawn.width, height: drawn.height))
      }
    }
  }
#endif
