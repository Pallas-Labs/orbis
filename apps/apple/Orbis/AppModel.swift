import CryptoKit
import Foundation
import Observation
import OrbisDesign
import OrbisKit

#if canImport(UIKit)
  import UIKit
#endif

/// What a screen is showing. Keeps loading, failure, and the two distinct empty cases
/// explicit instead of inferring them from a list being empty.
enum Loadable<Value: Equatable>: Equatable {
  case idle
  case loading
  case loaded(Value)
  case failed(OrbisFailure)

  /// Whether the answer has arrived, in either form. A failure is settled: it has something to
  /// say, and a splash covering it would only delay the sentence and its retry.
  var isSettled: Bool {
    switch self {
    case .idle, .loading: false
    case .loaded, .failed: true
    }
  }

  var isLoaded: Bool {
    if case .loaded = self { true } else { false }
  }
}

@MainActor
@Observable
final class AppModel {
  private(set) var client: OrbisClient?

  /// The service this device signs in to (ADR 0020).
  let serviceAddress: URL

  var isSigningIn = false
  /// Why the last sign-in failed, when the person cannot fix it by trying another code.
  var signInFailure: OrbisFailure?
  /// What to do about a code the service refused: a wrong, expired, or used Sign-in Code, or a
  /// Group Passcode that no longer opens the Group. Said in one line under the code.
  var refusedCode: String?
  /// The greeting over the library while it loads, after a new Person joins or another device
  /// approves this one. Cleared once the greeting has faded.
  var welcome: String?

  /// iOS presents Settings as a sheet from the gear on Home and Library. The Mac has a Settings
  /// scene instead.
  var isShowingSettings = false
  /// What Settings showed last, so it opens on that. Gone at sign-out, with the Person it names.
  @ObservationIgnored var keptSettings: SettingsModel?
  /// The rows Settings had when this device last read them. Nil until it has.
  var settingsLayout: SettingsLayout? {
    get {
      recentStore?.data(forKey: Self.settingsLayoutKey)
        .flatMap { try? JSONDecoder().decode(SettingsLayout.self, from: $0) }
    }
    set { recentStore?.set(try? JSONEncoder().encode(newValue), forKey: Self.settingsLayoutKey) }
  }

  /// Another device this Person was asked to approve (ADR 0022), from a link or a typed code.
  var approval: Approval?
  /// The Group Passcode a Join Link carried to this signed-out device. Join Your Group holds it
  /// and asks only for a username.
  var joinPasscode: String?
  /// What a link could not do on this device, said once over whatever is on screen.
  var linkNotice: String?

  var library: Loadable<[SavedSet]> = .idle {
    didSet {
      refreshDerivedState()
      refreshPlaylistCovers()
      refreshCueMatches()
      // Whatever brought a running download into the list, a read, a download asked for here, or
      // an import, the Library watch follows it from here.
      watchDownloads()
      // One Playlist's Sets are not the Library, so a filtered list is never kept.
      if case .loaded(let sets) = library, selectedPlaylistId == nil { keep { $0.sets = sets } }
    }
  }
  var playlists: Loadable<[Playlist]> = .idle {
    didSet {
      guard case .loaded(let items) = playlists else { return }
      keep { copy in
        copy.playlists = items
        // A deleted Playlist's members go with it.
        copy.playlistMembers = copy.playlistMembers?.filter { id, _ in
          items.contains { $0.id == id }
        }
      }
    }
  }
  /// The one Listening Queue's state and the rules that keep it true. It lives in OrbisKit, where
  /// `swift test` covers it with no simulator.
  @ObservationIgnored let queueStore = ListeningQueueStore()
  /// The one Listening Queue. It is where the active Set and the Playback Position live, so the
  /// mini player and the Set page read playback state from it rather than tracking their own.
  var queue: Loadable<ListeningQueue> {
    switch queueStore.state {
    case .idle: .idle
    case .loaded(let loaded): .loaded(loaded)
    case .failed(let error, let address): .failed(error.failure(at: address))
    }
  }
  /// What the last queue action did, said where the action was taken.
  var queueNotice: String? {
    get { queueStore.notice }
    set { queueStore.notice = newValue }
  }
  private(set) var tracklists: [String: Tracklist] = [:] {
    didSet { refreshCueMatches() }
  }
  /// Each Set's tempo and loudness, by Set, once the audio node has measured it. A Set the node
  /// has not measured has no entry.
  private(set) var analyses: [String: SetAnalysis] = [:]
  /// Each Set's suggested Automatic Tags that this Person may decide on, once its page was read.
  private(set) var suggestedTags: [String: [AutoTag]] = [:]
  /// The ids of each Set's refused Automatic Tags, once its page was read.
  private(set) var refusedTags: [String: Set<String>] = [:]
  /// Whether the Host is signed in here, who decides on the Group's Automatic Tags. Nil until the
  /// service says.
  private(set) var isHost: Bool?
  /// Decisions on tags go out one at a time, so the last answer holds them all. These wait their
  /// turn.
  private var isDecidingTags = false
  @ObservationIgnored private var waitingDecisions: [CheckedContinuation<Void, Never>] = []
  /// The playlist the Library is showing. Nil is everything the library holds.
  var selectedPlaylistId: String?
  var searchQuery = ""
  var search: Loadable<[SavedSet]> = .idle

  /// The query the loaded search results answer. Held beside the results rather than read
  /// back from the field, so the heading never names results with a query that was typed
  /// but not submitted.
  private(set) var searchResultsFor: String? {
    // New words wait for `runSearch`: this reads every Cue, which is too slow for each key press.
    didSet { if searchResultsFor == nil { refreshCueMatches() } }
  }
  /// How far the search on screen got: this device's matches show first, then the service's join
  /// them.
  private(set) var searchReach = SearchReach.device

  enum SearchReach { case device, asking, service, failed }

  /// What the Library is filtered by, and this device's recent Tags and filters. The recent
  /// ones are written to the device as they change.
  private(set) var libraryFilter = LibraryFilter() {
    didSet {
      if libraryFilter.recentTags != oldValue.recentTags {
        recentStore?.set(libraryFilter.recentTags, forKey: Self.recentTagsKey)
      }
      if libraryFilter.recentTagFilters != oldValue.recentTagFilters {
        recentStore?.set(libraryFilter.recentTagFilters, forKey: Self.recentTagFiltersKey)
      }
      refreshDerivedState()
    }
  }
  var activeTags: [String] {
    get { libraryFilter.activeTags }
    set { libraryFilter.activeTags = newValue }
  }
  var activeCreator: CreatorFilter? {
    get { libraryFilter.activeCreator }
    set { libraryFilter.activeCreator = newValue }
  }
  var recentTags: [String] { libraryFilter.recentTags }
  var recentTagFilters: [[String]] { libraryFilter.recentTagFilters }

  /// What the Library shows for the filter. Held rather than derived on demand, because every
  /// list body reads it on every render.
  private(set) var libraryView = LibraryFilter.Derived()
  var availableTags: [String] { libraryView.availableTags }
  var tagCounts: [String: Int] { libraryView.tagCounts }
  var visibleSets: Loadable<[SavedSet]> { libraryView.visibleSets }
  var tagOptions: TagFilter.Options { libraryView.options }

  /// The Sets on Home's Heavy Rotation shelf, ranked by the service. Empty hides the shelf.
  private(set) var heavyRotation: [SavedSet] = [] {
    didSet { keep { $0.heavyRotation = heavyRotation } }
  }

  /// The Heavy Rotation collection's Sets for each range it has shown.
  private(set) var rotationSets: [ListeningRange: Loadable<[SavedSet]>] = [:]
  /// The range the collection shows. It stays when the collection closes, so the collection
  /// opens on the range last chosen.
  var rotationRange: ListeningRange = .month
  /// The collection open on a stack, and the destination whose stack shows it; nil when none is.
  var openedCollection: OpenedCollection?

  /// The Collections this Person saved, by name.
  var collections: Loadable<[ListeningCollection]> = .idle {
    didSet { if case .loaded(let items) = collections { keep { $0.collections = items } } }
  }
  var collectionItems: [ListeningCollection] {
    if case .loaded(let items) = collections { items } else { [] }
  }
  /// Whether the Playlists show without the Collections: this device kept them, or they have
  /// waited long enough.
  private var showsPlaylistsAlone = false
  /// Whether the Playlists wait for the Collections drawn before them, which would push every
  /// Playlist along.
  var isWaitingForCollections: Bool { !showsPlaylistsAlone && collections == .loading }

  /// Lets the Playlists wait one second for the Collections, and no longer on a weak signal.
  func waitForCollections() async {
    guard (try? await sleep(.seconds(1))) != nil else { return }
    showsPlaylistsAlone = true
  }

  /// Reads what the Playlists page shows and has not read yet, all at once: the folders show their
  /// Sets' artwork, which the Library holds.
  func readPlaylistsPage() async {
    let unread = (playlists == .idle, collections == .idle, library == .idle)
    async let playlists: Void = unread.0 ? loadPlaylists() : ()
    async let collections: Void = unread.1 ? loadCollections() : ()
    async let library: Void = unread.2 ? loadLibrary() : ()
    _ = await (playlists, collections, library)
  }

  /// Each saved Collection's Sets, read when its page shows it.
  private(set) var collectionMembers: [String: Loadable<[SavedSet]>] = [:]
  /// What the last Collection change refused, kept where the change was asked for.
  var collectionFailure: OrbisFailure?
  var isWorkingOnCollection = false

  /// Nil outside the running app, so a test never reads or writes this device's habits.
  private let recentStore: UserDefaults?
  private static let recentTagsKey = "orbis.recentTags"
  private static let recentTagFiltersKey = "orbis.recentTagFilters"
  /// Where Search and the Add to Playlist sheet keep their recent entries.
  static let recentSearchesKey = "orbis.recentSearches"
  static let recentPlaylistIdsKey = "orbis.recentPlaylistIds"
  private static let settingsLayoutKey = "orbis.settingsLayout"

  /// How the Library orders the Sets the filter admits. Held here rather than on the screen, so
  /// leaving the tab and coming back keeps the order a person chose.
  var librarySort: LibrarySort = .newest

  /// The Set at the top of the Library as it is ordered and filtered now. The Library and the
  /// Playlists take their light from it, so the page keeps its colour from one tab to the other.
  var libraryLead: SavedSet? {
    guard case .loaded(let sets) = visibleSets else { return nil }
    return librarySort.ordered(sets).first
  }

  /// Every change to the library or the filter lands here, so the Library cannot drift from it.
  private func refreshDerivedState() {
    libraryView = libraryFilter.derive(from: library)
  }

  /// The covers of the first three Sets in each Playlist, keyed by Playlist: in the Playlist's own
  /// order once its members are known, as its page shows them, and in Library order until then.
  /// Built once per change, because every Playlist folder on screen reads it.
  private(set) var playlistCovers: [String: [Cover]] = [:]

  private func refreshPlaylistCovers() {
    guard case .loaded(let sets) = library else {
      playlistCovers = [:]
      return
    }
    let order = (kept.playlistMembers ?? [:])
      .merging(lastPlaylistMembers.mapValues { $0.map(\.id) }) { $1 }
    let covers = Self.folderCovers(sets, order: order)
    if covers != playlistCovers { playlistCovers = covers }
  }

  static func folderCovers(_ sets: [SavedSet], order: [String: [String]]) -> [String: [Cover]] {
    let byId = Dictionary(sets.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
    var leads = order.reduce(into: [String: [SavedSet]]()) { leads, playlist in
      // The Library is read more often than each Playlist, so it says which Sets are still in one.
      leads[playlist.key] = Array(
        playlist.value.lazy.compactMap { byId[$0] }
          .filter { $0.playlistIds.contains(playlist.key) }.prefix(3))
    }
    for set in sets {
      for id in set.playlistIds {
        let known = leads[id, default: []]
        guard known.count < 3, !known.contains(where: { $0.id == set.id }) else { continue }
        leads[id, default: []].append(set)
      }
    }
    return leads.mapValues { SetPresentation.covers($0) }
  }

  func covers(ofPlaylist id: String) -> [Cover] {
    playlistCovers[id] ?? []
  }

  /// The covers as the Apple TV's pages draw them, without their tones.
  func artwork(ofPlaylist id: String) -> [URL?] {
    covers(ofPlaylist: id).map(\.url)
  }

  /// How many times a cancelled load has been restarted without a success in between.
  private var reloadsAfterCancellation = 0

  /// Which request each stream is on. Every start moves its stream's generation on, so a
  /// response that arrives after a newer one began cannot publish over it.
  private var libraryGeneration = 0
  private var searchGeneration = 0
  private var playlistGeneration = 0
  private var tracklistGeneration = 0
  /// Plays the queue starts: a Set, a Playlist, or the entry after one finishes. Kept apart from
  /// the queue store's counters, because a refresh of the queue must not drop a play asked for.
  private var playGeneration = 0
  private struct PendingActivation {
    let setId: String?
    var wantsSound: Bool
    var startAt: TimeInterval? = nil
    let requestedAt: TimeInterval
  }
  private var pendingActivation: PendingActivation? {
    didSet { audioPlayer.waitingPlayWantsSound = pendingActivation?.wantsSound }
  }

  /// What the person has pasted but not filed yet, and what the last filing said.
  var linkToFile = ""
  var isFiling = false
  /// What the clipboard had to say when it held nothing Orbis takes. Said beside the button rather
  /// than written into the field, so a paste that cannot be filed changes nothing.
  var pasteNotice: String?
  var fileConfirmation: String?
  /// What the last filing refused, kept as the error so the field can tell an address Orbis
  /// does not know from one the library already holds.
  var fileFailure: OrbisError?

  var playlistImport: PlaylistImport = .idle
  private var importFollow: Task<Void, Never>?

  /// The Find on Apple Music field in Add Set, and what its last search found.
  var appleMusicWords = ""
  var appleMusicSearch: AppleMusicSearch = .idle
  var showsAllAlbums = false
  /// What refused the last album chosen from the results, said beside them.
  var appleMusicSaveFailure: String?
  /// While the event stream is open it brings the import's progress, so the poll stands down.
  private var isImportStreamOpen = false
  private static let importPollInterval: Duration = .seconds(2)

  /// The Set filed moments ago, whose title and Tags the service read from the link. This is
  /// the person's chance to overrule that reading, and it closes without a change.
  struct Reveal: Equatable {
    let set: SavedSet
    var title: String
    var tags: [String]

    /// The title to send, or nil when there is nothing to send: an empty field means "leave the
    /// title that came with the Set", which is what a failed enrichment leaves behind, and an
    /// unchanged one is not worth a request.
    var renamedTitle: String? {
      let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)
      guard !trimmed.isEmpty, String(trimmed) != set.title else { return nil }
      return String(trimmed)
    }

    /// True while the title is still whatever arrived with the Set, including the placeholder
    /// a failed enrichment leaves, so a later retry may replace it.
    var titleUntouched: Bool {
      title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title == set.title
    }

    var hasChanges: Bool { renamedTitle != nil || tags != set.tags }
  }

  var reveal: Reveal?
  var isSavingReveal = false
  var revealFailure: OrbisFailure?

  /// The latest download progress the service reported, by Set, for the Set pages that follow
  /// it. Terminal states reload the library instead, so this only holds a download that is still
  /// running.
  var audioStates: [String: AudioState] = [:]

  /// The one watch on the downloads that are still running, which reads the library rather than
  /// each Set. Held by the model rather than by a page, because a person who starts a download and
  /// leaves still needs its result in the Library. Each watch has its own id, so a stopped watch
  /// that ends late cannot remove a newer one.
  @ObservationIgnored private var downloadsWatch: (watch: UUID, task: Task<Void, Never>)?

  /// The longest wait, in seconds, between two reads of an answer that does not change. A read
  /// that changes the answer brings the wait back to one second, and each one that does not
  /// doubles it up to this.
  private static let longestWait = 30

  /// How the model waits between two reads of a download or a Tracklist. A test runs it faster,
  /// so a ten-minute timeline takes a second.
  @ObservationIgnored var sleep: @Sendable (Duration) async throws -> Void = {
    try await Task.sleep(for: $0)
  }

  var destination: Destination = .home
  /// Whether Now Playing is open over the shell. Held here, not in a view, so a fold or a resize
  /// that lays the shell out again leaves the player open.
  var isNowPlayingOpen = false
  /// What Now Playing shows besides the player: in a narrow window the Tracklist in the
  /// artwork's place or Up Next as a sheet, and in a wide one the panel's segment. Nil is the
  /// artwork alone, and in a wide window the panel's own choice.
  var nowPlayingPanel: NowPlayingPanel?
  /// Counts taps on the Search tab while Search is already open. Each one focuses the field, the
  /// way a second tap on Search does in Apple Music.
  var searchFocusRequests = 0
  /// Counts second taps on the People tab. People holds the open Person itself, so it closes the
  /// page on each one.
  var peopleRootRequests = 0

  /// Where this model keeps the key. Held per model, so a test hands a model a store of its
  /// own instead of writing the device's real one.
  private let settings: any ClientSettingsStore
  /// The keys of finished sign-outs that the service has not revoked yet.
  let signedOutKeys: SignedOutKeys

  /// Follows the player and reports where playback has reached. One of these exists at a time,
  /// because one Set plays at a time.
  private var positionReporter: Task<Void, Never>?
  /// What `positionReporter` and a pause have already sent.
  @ObservationIgnored private var positionReports = PositionReporting()
  /// The Playback Position this device last knew the service to hold for the Set in the player: the
  /// one it loaded, or the last one the service confirmed.
  @ObservationIgnored private var savedPosition: (setId: String, place: ServicePlace)?
  /// By Set id, the newest place of a Set here that the service has not confirmed. Kept on the
  /// device, so one that a suspension or a restart cut off is not lost.
  @ObservationIgnored private var unsentPlaces: [String: UnsentPlace] = [:] {
    didSet {
      guard unsentPlaces != oldValue, let copies, let client else { return }
      copies.writeUnsentPlaces(unsentPlaces, owner: Self.owner(of: client))
    }
  }
  /// The Sets that ended here and that the service has not confirmed, the oldest first. Kept on the
  /// device too. They go out in this order, because the service counts only the end of its active Set.
  @ObservationIgnored private var unsentEnds: [UnsentEnd] = [] {
    didSet {
      queueStore.endedSets = unsentEnds.map(\.setId)
      guard unsentEnds != oldValue, let copies, let client else { return }
      copies.writeUnsentEnds(unsentEnds, owner: Self.owner(of: client))
    }
  }
  /// The start the end of a Set made here, until the service answers with its queue.
  @ObservationIgnored private var queueStart: (generation: Int, at: ContinuousClock.Instant)?
  /// How long after that start the service's queue may still replace what plays. Later, the Set goes
  /// on, and the queue decides again at its end. A test shortens it.
  @ObservationIgnored var followsServiceFor = Duration.seconds(10)
  /// Position reports and ends not yet answered. The app stays awake for them.
  @ObservationIgnored private var reportsLeft = 0 {
    didSet { stayAwake(reportsLeft > 0) }
  }
  /// Holds off the suspension of the app while true. A test gives its own.
  @ObservationIgnored var stayAwake: @MainActor (Bool) -> Void = { isWanted in
    #if canImport(UIKit)
      BackgroundTime.place.set(isWanted)
    #endif
  }
  private var diagnosticsSender: PlaybackDiagnosticsSender?

  /// Every client this model makes uses this session, so a test injects one session and it
  /// covers signing in too.
  private let session: URLSession

  /// Keeps what the service last answered for the next launch. Nil keeps nothing, as in a test or
  /// a journey whose settings live in memory.
  private let copies: LibraryCopyStore?
  /// What `copies` holds, or is about to.
  @ObservationIgnored private var kept = LibraryCopy()

  /// Whether the service has answered with this Person's library since the app opened or signed in.
  /// Until then the library on screen, if any, is the copy this device kept.
  private(set) var hasReadLibrary = false
  /// Why the last read of the library failed while an older one stayed on screen.
  private var libraryRefreshError: OrbisError?
  /// The network this device last had, or nil before the system has said.
  private var network: PlaybackDiagnostics.NetworkState?
  /// The key whose first screens are being read, so the window and the car share one read.
  @ObservationIgnored private var readingFor: String?
  /// Whether the first screens were asked for again while they were being read.
  @ObservationIgnored private var isAskedAgain = false
  /// Whether a wake-up in the background is what reads them.
  @ObservationIgnored private var isWakeUpReading = false
  /// Whether the last read of the Heavy Rotation shelf failed, which no screen says.
  @ObservationIgnored private var hasRotationFailed = false

  /// When this launch reached the model, which is the first of the app's own code to run.
  @ObservationIgnored private let launchedAt = ContinuousClock.now
  /// What the first look for a key found.
  @ObservationIgnored private var launchKey = PlaybackDiagnostics.AppOpenedEvent.Key.found
  @ObservationIgnored private var hasOpened = false
  /// Openings to record once the system has named the network, which their snapshots carry, and a
  /// person has opened the app.
  @ObservationIgnored private var unrecordedOpenings: [PlaybackDiagnostics.AppOpenedEvent] = []

  /// Who this launch has been for so far. Only iOS launches the app for a wake-up.
  private enum Visit { case nobodyYet, onlyAWakeUp, aPerson }
  #if os(iOS)
    @ObservationIgnored private var visit = Visit.nobodyYet
  #else
    @ObservationIgnored private var visit = Visit.aPerson
  #endif

  #if os(iOS)
    /// Reads the library again while the app is closed.
    @ObservationIgnored lazy var backgroundRefresh = BackgroundRefresh(model: self)
  #endif
  #if !os(tvOS)
    /// Keeps the device's search in step with this model. Nil in a test that gives it none.
    @ObservationIgnored var spotlight: Spotlight?
  #endif

  init(
    settings: any ClientSettingsStore = ClientSettings.forCurrentProcess(),
    session: URLSession = .orbisAPI,
    recentStore: UserDefaults? = nil,
    copies: LibraryCopyStore? = nil,
    signedOutKeys: any SignedOutKeyStorage = SignedOutMemory()
  ) {
    self.settings = settings
    let signedOut = SignedOutKeys(storage: signedOutKeys, session: session)
    self.signedOutKeys = signedOut
    self.session = session
    self.recentStore = recentStore
    self.copies = copies
    var filter = LibraryFilter(
      recentTags: recentStore?.stringArray(forKey: Self.recentTagsKey) ?? [],
      recentTagFilters: recentStore?.array(forKey: Self.recentTagFiltersKey) as? [[String]] ?? [])
    let arguments = ProcessInfo.processInfo.arguments
    Self.resetSettings(ifRequestedBy: arguments, in: settings)
    #if DEBUG
      Self.signIn(ifRequestedBy: arguments, in: settings)
    #endif
    // A lane that checks a filtered Library opens already filtered, which is how the no-matches
    // state is reached without a tag that has no Sets.
    if let flag = arguments.firstIndex(of: "-orbisStartTagFiltered"),
      arguments.indices.contains(flag + 1)
    {
      filter.activeTags = [arguments[flag + 1]]
    }
    libraryFilter = filter
    serviceAddress = OrbisService.address(for: arguments)
    // The app was killed inside a sign-out, before it forgot the key.
    if let key = settings.ownKey, signedOut.holds(key) { settings.store(deviceToken: nil) }
    let stored = settings.storedKey
    isKeyUnreadable = stored == .notReadable
    client = stored.client(address: serviceAddress, session: session)
    launchKey =
      switch stored {
      case .key: .found
      case .absent: .absent
      case .notReadable: .unavailable
      }
    refreshDerivedState()
    wirePlayerToQueue()
    startDiagnosticsSender()
    // A device with no key keeps no library, whatever removed the key.
    if stored == .absent { copies?.erase() }
    showKeptCopy()
  }

  /// A model already signed in to a service. The launch screen and the settings file are the real
  /// path; this one exists so tests and previews can drive a change without either.
  init(
    client: OrbisClient, settings: any ClientSettingsStore, player: AudioPlayer? = nil,
    copies: LibraryCopyStore? = nil
  ) {
    self.settings = settings
    signedOutKeys = SignedOutKeys(storage: SignedOutMemory(), session: client.session)
    recentStore = nil
    self.copies = copies
    if let player { audioPlayer = player }
    self.client = client
    session = client.session
    serviceAddress = client.address
    refreshDerivedState()
    wirePlayerToQueue()
    startDiagnosticsSender()
    showKeptCopy()
  }

  /// Clears the store the model was given when the launch arguments ask for a fresh install.
  /// Settings-only, so the reset can be proven against a supplied store rather than by
  /// starting an app that is already signed in.
  static func resetSettings(ifRequestedBy arguments: [String], in settings: any ClientSettingsStore) {
    guard arguments.contains("-orbisResetSettings") else { return }
    settings.store(deviceToken: nil)
  }

  #if DEBUG
    /// A journey that is not about signing in starts signed in, so it skips the sign-in screen.
    /// `-orbisSignedInWith <token>`; the address is `-orbisServiceAddress`.
    static func signIn(ifRequestedBy arguments: [String], in settings: any ClientSettingsStore) {
      guard let flag = arguments.firstIndex(of: "-orbisSignedInWith"),
        arguments.indices.contains(flag + 1)
      else { return }
      settings.store(deviceToken: arguments[flag + 1])
      settings.isKeyLent = true
    }
  #endif

  var isConfigured: Bool { client != nil }

  /// This device holds a key it cannot read yet, so it is neither signed in nor signed out.
  private(set) var isKeyUnreadable = false

  /// Reads a key that was not readable before, and loads the library once it is.
  func readKeyAgain() async {
    guard isKeyUnreadable else { return }
    let stored = settings.storedKey
    isKeyUnreadable = stored == .notReadable
    guard let client = stored.client(address: serviceAddress, session: session) else { return }
    await start(with: client)
  }

  var visibleCount: Int {
    guard case .loaded(let sets) = visibleSets else { return 0 }
    return sets.count
  }

  var totalCount: Int {
    guard case .loaded(let sets) = library else { return 0 }
    return sets.count
  }

  var playlistItems: [Playlist] {
    guard case .loaded(let items) = playlists else { return [] }
    return items
  }

  func setTagFilter(_ tag: String?) {
    activeTags = tag.map { [$0] } ?? []
  }

  /// Adds a Tag to the filter, or takes it out when the filter already holds it.
  func toggleTagFilter(_ tag: String) { libraryFilter.toggle(tag) }

  /// Adds an Automatic Tag to the filter, or takes it out when it is chosen already.
  func toggleAutoTag(_ choice: TagFilter.Choice) { libraryFilter.toggle(choice) }

  /// Puts Tags just added to a Set at the front of the recent ones.
  private func rememberTags(_ tags: [String]) { libraryFilter.rememberTags(tags) }

  /// Shows the Library filtered to one Set's creator, from wherever that Set's page was opened.
  func showCreator(of set: SavedSet) {
    guard let name = set.creator, !name.isEmpty else { return }
    activeCreator = CreatorFilter(id: set.creatorId, name: name)
    openedSets = [:]
    destination = .library
  }

  /// Opens the Library on whoever the line under a Set's title names: the creator, or the artists
  /// of an artist line. Nil when Orbis knows none of those artists by a tag.
  func showByline(of set: SavedSet) -> (() -> Void)? {
    if set.shownName.byline == set.creator { return { self.showCreator(of: set) } }
    let artists = set.autoTags.filter { $0.facet == .artist }
    return artists.isEmpty ? nil : { self.showAutoTags(artists) }
  }

  /// Goes to the Library filtered by one Tag, from Home, Search, or a Set's page.
  func showTag(_ tag: String) {
    showTags([tag])
  }

  /// Goes to the Library filtered by every one of these Tags, as a recent filter asks.
  func showTags(_ tags: [String]) {
    libraryFilter.show(tags: tags)
    openedSets[.library] = nil
    destination = .library
  }

  /// Goes to the Library filtered by these Automatic Tags, from a Set's page.
  func showAutoTags(_ tags: [AutoTag]) {
    libraryFilter.show(tags.map(TagFilter.Choice.init))
    openedSets[.library] = nil
    destination = .library
  }

  var isFilteringLibrary: Bool { libraryFilter.isFiltering }

  func clearLibraryFilters() { libraryFilter.clear() }

  /// The ways a device signs in (ADR 0020, ADR 0022).
  enum SignIn {
    /// A new Person joins the Group with the Group Passcode.
    case join(username: String, passcode: String)
    /// A Sign-in Code another device, or the Host, showed.
    case code(String)
    /// The key a signed-in Person's approval of this device's Approval Request delivered.
    case approved(key: String, username: String)
  }

  /// Signs this device in and stores the key it receives. The key goes to the keychain before
  /// anything commits, so a device that would not hold it stays signed out and says so.
  func signIn(_ request: SignIn) async {
    guard !isSigningIn else { return }
    signInFailure = nil
    refusedCode = nil
    isSigningIn = true
    defer { isSigningIn = false }
    let signedOut = signedOutClient
    let label = String(Self.deviceLabel.prefix(100))
    let key: String
    var greeting: String?
    do {
      switch request {
      case .join(let username, let passcode):
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        key = try await signedOut.join(
          username: username,
          passcode: passcode.trimmingCharacters(in: .whitespacesAndNewlines), label: label)
        greeting = "Welcome, \(username)"
      case .code(let typed):
        key = try await signedOut.redeem(code: typed, label: label)
      case .approved(let approvedKey, let username):
        key = approvedKey
        greeting = "Signed in as \(username)"
      }
    } catch {
      if let refused = refusal(of: request, error) {
        refusedCode = refused
      } else {
        signInFailure = OrbisFailure.explaining(error, at: serviceAddress)
      }
      return
    }
    guard settings.store(deviceToken: key) else {
      signInFailure = OrbisError.storageRefused.failure(at: serviceAddress)
      return
    }
    welcome = greeting
    isKeyUnreadable = false
    // A key that was never readable may belong to someone else, whose library this is not.
    forgetKeptCopy()
    await start(with: OrbisClient(address: serviceAddress, token: key, session: session))
  }

  /// Takes back what the last Person was told, so the next one reads none of it and is offered no
  /// retry of the other's play. Asked for at the sign-out and again at a sign-in, because a change
  /// that was out at the sign-out can fail after it.
  private func forgetMessages() {
    setFailure = nil
    playlistFailure = nil
    playlistRefreshError = nil
    collectionFailure = nil
    revealFailure = nil
    fileFailure = nil
    fileConfirmation = nil
    pasteNotice = nil
  }

  /// Signs the model in with a client whose key this device holds, and loads the shell.
  private func start(with client: OrbisClient) async {
    forgetMessages()
    joinPasscode = nil
    self.client = client
    startDiagnosticsSender()
    showKeptCopy()
    // A link that arrived while signed out is shown now, if its request is still live.
    if approval?.step == .awaitingSignIn {
      await findApproval()
    }
    if let link = openedLink, link.state == .awaitingSignIn { showLinkedSet(link.setId) }
    await readFirstScreens()
  }

  // MARK: - The library this device keeps

  /// Whose copy it is: a digest of the service and the key, so the file never holds the key.
  static func owner(of client: OrbisClient) -> String {
    let identity = Data("\(client.address.absoluteString)\n\(client.token)".utf8)
    return SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
  }

  private func keep(_ change: (inout LibraryCopy) -> Void) {
    guard let copies, let client else { return }
    change(&kept)
    copies.write(kept, owner: Self.owner(of: client))
  }

  /// Puts the kept copy on screen, before the first frame when a launch finds a key.
  private func showKeptCopy() {
    guard let client, let copies else { return }
    client.clock.onSet = { [weak self] in self?.setTimesOfUnsent() }
    let owner = Self.owner(of: client)
    unsentPlaces = copies.readUnsentPlaces(owner: owner)
    unsentEnds = copies.readUnsentEnds(owner: owner)
    guard let copy = copies.read(owner: owner) else { return }
    kept = copy
    if let sets = copy.heavyRotation {
      heavyRotation = sets
      rotationSets[.month] = .loaded(sets)
    }
    if let items = copy.playlists {
      playlists = .loaded(items)
      showsPlaylistsAlone = true
    }
    if let items = copy.collections { collections = .loaded(items) }
    if let queue = copy.queue { queueStore.showSaved(queue) }
    if let sets = copy.sets {
      library = .loaded(sets)
      libraryOpened(from: .disk)
    }
  }

  /// Says when the places held before the service's first answer were heard, so the next launch still
  /// knows it.
  private func setTimesOfUnsent() {
    guard let clock = client?.clock else { return }
    for id in unsentPlaces.keys { unsentPlaces[id]?.setTime(by: clock) }
    for end in unsentEnds.indices { unsentEnds[end].place.setTime(by: clock) }
  }

  /// Erases what this device kept of the last Person's library, in the copy and in `URLCache`.
  /// Call it while `client` still holds the key being let go, so that key's reads are cancelled.
  private func forgetKeptCopy() {
    unsentPlaces = [:]
    unsentEnds = []
    kept = LibraryCopy()
    showsPlaylistsAlone = false
    hasReadLibrary = false
    libraryRefreshError = nil
    copies?.erase()
    ArtworkStore.shared.empty()
    (client ?? signedOutClient).forgetAnswers()
  }

  /// Reads the library, Heavy Rotation, the Playlists, the queue and the Collections, all at once.
  /// What is on screen stays there until its own answer arrives. The window and the car both ask as
  /// they open, and share the reads. If the library or the shelf then fails, whoever asked second
  /// gets a read of their own.
  ///
  /// A wake-up in the background asks for `listsOnly`: a link and Settings wait for a window. iOS
  /// suspends the app once a wake-up returns, so it waits for reads already out. iOS can also stop
  /// it halfway, so whoever opens the app meanwhile waits for it, and then they share one read.
  func readFirstScreens(listsOnly: Bool = false) async {
    guard let client else { return }
    guard readingFor != client.token else {
      if !isWakeUpReading {
        isAskedAgain = true
        guard listsOnly else { return }
      }
      while readingFor == client.token, listsOnly || isWakeUpReading {
        guard (try? await sleep(.milliseconds(50))) != nil else { return }
      }
      if !listsOnly { await readFirstScreens() }
      return
    }
    readingFor = client.token
    isWakeUpReading = listsOnly
    defer { if readingFor == client.token { readingFor = nil } }
    repeat {
      isAskedAgain = false
      async let library: Void = readLibraryForScreens()
      async let playlists: Void = loadPlaylists()
      async let queue: Void = sendUnsentEndsAndLoadQueue()
      async let collections: Void = loadCollections()
      async let places: Void = sendUnsentPlaces()
      _ = await (library, playlists, queue, collections, places)
    } while isAskedAgain && (hasLibraryFailed || hasRotationFailed) && !Task.isCancelled
      && self.client?.token == client.token
    guard !listsOnly else { return }
    await readOpenedLink()
    #if !os(tvOS)
      // Once on a device, so that Settings has its rows in place the first time it opens.
      if recentStore != nil, settingsLayout == nil, keptSettings == nil {
        await SettingsModel(app: self).load()
      }
    #endif
  }

  private var hasLibraryFailed: Bool {
    if case .failed = library { true } else { libraryRefreshError != nil }
  }

  private func readLibraryForScreens() async {
    if library == .idle { await loadLibrary() } else { await refreshLibraryQuietly() }
  }

  /// One line for a library on screen that the service has not confirmed, or nil.
  var libraryNotice: String? {
    guard case .loaded = library else { return nil }
    if let libraryRefreshError { return Self.notice(for: libraryRefreshError) }
    return !hasReadLibrary && network?.path == .offline ? "Offline" : nil
  }

  /// The same line for the opened Playlist, whose own read can fail while the library's works.
  var playlistNotice: String? {
    guard case .loaded = playlistMembers else { return nil }
    return playlistRefreshError.map(Self.notice) ?? libraryNotice
  }

  private static func notice(for error: OrbisError) -> String {
    error == .unreachable ? "Offline" : error.failure().title
  }

  /// What a read with nothing to show yet puts on screen while it waits. A request made with no
  /// network waits for one, up to a minute, so the screen says why at once.
  private func waiting<Value>(for client: OrbisClient) -> Loadable<Value> {
    network?.path == .offline
      ? .failed(OrbisError.unreachable.failure(at: client.address)) : .loading
  }

  /// The network went away, or was never there, with first reads out. They stay out, and an answer
  /// that still comes replaces the failure.
  private func showOfflineWhileWaiting() {
    guard let client else { return }
    if case .loading = playlists { playlists = waiting(for: client) }
    if case .loading = collections { collections = waiting(for: client) }
    if case .loading = playlistMembers { playlistMembers = waiting(for: client) }
    if case .loading = library {
      library = waiting(for: client)
      libraryOpened(from: .absent)
    }
  }

  /// The system named the network, or it changed. With none, a screen still waiting for its first
  /// answer says so. A library whose read failed is read again once there is a network to read it
  /// over.
  func networkChanged(to network: PlaybackDiagnostics.NetworkState) async {
    self.network = network
    PlaybackDiagnostics.network = network
    recordOpenings()
    if network.path == .offline { return showOfflineWhileWaiting() }
    if hasLibraryFailed { await readFirstScreens() }
  }

  /// iOS woke the app in the background, which is nobody opening it.
  func wokenInBackground() {
    if visit == .nobodyYet { visit = .onlyAWakeUp }
  }

  /// A window is active, or the car has connected. Records the launch, which waited for this, and a
  /// return from the background, to whatever library the app still holds. A person who comes after
  /// a wake-up launched the app returns to one already running, so that launch is not recorded.
  func openedByPerson(returning: Bool = false) {
    let followsWakeUp = visit == .onlyAWakeUp
    visit = .aPerson
    if followsWakeUp {
      hasOpened = true
      unrecordedOpenings.removeAll()
    }
    if returning || followsWakeUp {
      let isShowing = if case .loaded = library { true } else { false }
      unrecordedOpenings.append(
        .init(
          start: .warm, key: isKeyUnreadable ? .unavailable : isConfigured ? .found : .absent,
          librarySource: !isShowing ? .absent : hasReadLibrary ? .network : .disk,
          msToLibrary: isShowing ? .init(0) : nil))
    }
    recordOpenings()
  }

  /// Records this launch once, when its library first has an answer. The time counts from the
  /// model's own start, and is left out when a person had to sign in first.
  private func libraryOpened(from source: PlaybackDiagnostics.AppOpenedEvent.LibrarySource) {
    guard !hasOpened else { return }
    hasOpened = true
    let isTimed = source != .absent && launchKey != .absent
    unrecordedOpenings.append(
      .init(
        start: .cold, key: launchKey, librarySource: source,
        msToLibrary: isTimed ? .init((ContinuousClock.now - launchedAt) / .milliseconds(1)) : nil))
    recordOpenings()
  }

  private func recordOpenings() {
    guard network != nil, visit == .aPerson else { return }
    for opening in unrecordedOpenings { audioPlayer.recordAppOpened(opening) }
    unrecordedOpenings.removeAll()
  }

  /// The line to show when the service refused the code itself: 404 for a Sign-in Code it does
  /// not hold, 403 for a passcode that is wrong or that a closed Group no longer takes. Anything
  /// else is not the code's fault.
  private func refusal(of request: SignIn, _ error: any Error) -> String? {
    guard case .server(let status, _) = error as? OrbisError else { return nil }
    switch (request, status) {
    case (.code, 404): return "That code didn't work. Ask for a new one."
    case (.join(_, let passcode), 403) where passcode == joinPasscode:
      // The service says no more about the passcode than that it does not open the Group.
      return "This invite link no longer works. Ask your Host for a new one."
    case (.join, 403): return "Wrong passcode. Ask your Host for a new one."
    default: return nil
    }
  }

  private func startDiagnosticsSender() {
    diagnosticsSender?.cancel()
    diagnosticsSender = client.map { PlaybackDiagnosticsSender(player: audioPlayer, client: $0) }
  }

  /// A client with no key, for the calls a signed-out device makes.
  var signedOutClient: OrbisClient {
    OrbisClient(address: serviceAddress, token: "", session: session)
  }

  /// The name this device has on the Person's Devices list.
  static var deviceLabel: String {
    #if canImport(UIKit)
      "Orbis on \(UIDevice.current.name)"
    #else
      "Orbis on \(Host.current().localizedName ?? "Mac")"
    #endif
  }

  /// What the sign-in screen says while the service has not heard of a sign-out.
  var signOutNotice: String? {
    signedOutKeys.isUnanswered
      ? "Signed out on this device. Orbis will remove it from your account when it can connect." : nil
  }

  /// Forgets this device's key and everything the signed-in Person's library put on screen. The key
  /// stays with `signedOutKeys` until the service has revoked it, which the window asks for as soon
  /// as the app is signed out; nothing here waits for that.
  func signOut() {
    if let client, settings.ownKey == client.token { signedOutKeys.add(client) }
    // Everything the service could still answer becomes unpublishable the moment this runs, so
    // no pending response repopulates a library this device is no longer signed in to.
    libraryGeneration += 1
    searchGeneration += 1
    playlistGeneration += 1
    queueStore.invalidate()
    playGeneration += 1
    pendingActivation = nil
    // Audio still playing comes from a key this device no longer holds, and a download the
    // service is running is the same: nothing here may keep asking about it.
    diagnosticsSender?.cancel()
    diagnosticsSender = nil
    audioPlayer.stop()
    audioPlayer.resetDiagnostics()
    stopDownloadWatches()
    stopReportingPosition()
    audioStates.removeAll()
    requestedDownloads.removeAll()
    tracklistGeneration += 1
    for load in tracklistLoads.values {
      load.task.cancel()
    }
    tracklistLoads.removeAll()
    tracklistReaders.removeAll()
    tracklists.removeAll()
    analyses.removeAll()
    suggestedTags.removeAll()
    refusedTags.removeAll()
    isHost = nil
    settings.store(deviceToken: nil)
    forgetKeptCopy()
    #if os(iOS)
      backgroundRefresh.cancel()
    #endif
    #if !os(tvOS)
      spotlight?.clear()
    #endif
    AudioCache.clear()
    client = nil
    signInFailure = nil
    refusedCode = nil
    isShowingSettings = false
    keptSettings = nil
    approval = nil
    linkNotice = nil
    // The next sign-in starts on Home, so the first Set opened lands in the stack on screen.
    destination = .home
    library = .idle
    heavyRotation = []
    rotationSets = [:]
    openedCollection = nil
    collections = .idle
    collectionMembers = [:]
    clearSearch()
    playlists = .idle
    queueStore.reset()
    selectedPlaylistId = nil
    openedPlaylistId = nil
    playlistMembers = .idle
    lastPlaylistMembers = [:]
    visitedSets = [:]
    libraryFilter.clear()
    openedSets = [:]
    openedLink = nil
    reveal = nil
    linkToFile = ""
    forgetMessages()
    stopFollowingImport()
    playlistImport = .idle
    appleMusicWords = ""
    appleMusicSearch = .idle
    showsAllAlbums = false
    appleMusicSaveFailure = nil
    // Recent Tags, filters, searches, and Playlists are the last Person's habits, not this
    // device's.
    libraryFilter.forgetRecents()
    recentStore?.removeObject(forKey: Self.recentSearchesKey)
    recentStore?.removeObject(forKey: Self.recentPlaylistIdsKey)
    recentStore?.removeObject(forKey: Self.settingsLayoutKey)
  }

  /// Reads the library behind a loading state, for a screen with nothing to show, and Heavy
  /// Rotation beside it.
  func loadLibrary() async {
    async let rotation: Void = loadHeavyRotation()
    await readLibrary()
    await rotation
  }

  private func readLibrary() async {
    guard let client else { return }
    libraryGeneration += 1
    let generation = libraryGeneration
    library = waiting(for: client)
    do {
      let sets = try await client.library(playlistId: selectedPlaylistId)
      guard generation == libraryGeneration else { return }
      guard !Task.isCancelled else { throw OrbisError.cancelled }
      publishRead(sets)
      reloadsAfterCancellation = 0
      await readOpenedLink()
    } catch OrbisError.cancelled {
      guard generation == libraryGeneration else { return }
      guard !Task.isCancelled else {
        // Left as loading, every later quiet refresh would wait for an answer nobody asked for.
        if case .loading = library { library = .idle }
        return
      }
      // The screen that asked for this went away, which is not a failure. The retry runs
      // in a task that is not a child of this one, because a cancelled task cancels
      // everything it waits on, and it is bounded so a screen that keeps vanishing cannot
      // spin forever.
      library = .idle
      if reloadsAfterCancellation < 2 {
        reloadsAfterCancellation += 1
        Task { [weak self] in await self?.loadLibrary() }
      }
    } catch let error as OrbisError {
      guard generation == libraryGeneration else { return }
      library = .failed(error.failure(at: client.address))
      libraryOpened(from: .absent)
    } catch {
      guard generation == libraryGeneration else { return }
      library = .failed(OrbisError.unreachable.failure(at: client.address))
      libraryOpened(from: .absent)
    }
  }

  /// Shows the library the service just answered with.
  private func publishRead(_ sets: [SavedSet]) {
    forgetNoneTheLibraryContradicts(sets)
    hasReadLibrary = true
    libraryRefreshError = nil
    // The same list again wakes every screen that shows the library for nothing.
    if library != .loaded(sets) { library = .loaded(sets) }
    libraryOpened(from: .network)
  }

  /// Files the pasted link and puts the saved Set at the top of the list it belongs in.
  /// The list is not reloaded through a spinner, so filing does not blank the screen.
  func fileLink() async {
    guard let client else { return }
    let link = linkToFile.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !link.isEmpty, !playlistImport.isImporting else { return }
    // A playlist page names no single Set, so filing it would only be refused.
    if PlaylistLink.kind(of: link) == .playlist {
      await importPlaylist(link: link)
      return
    }
    if case .failed = playlistImport { playlistImport = .idle }
    isFiling = true
    fileFailure = nil
    fileConfirmation = nil
    defer { isFiling = false }
    do {
      let saved = try await client.save(url: link)
      // Signed out while it was filed: the Set belongs to a library this device no longer holds.
      guard self.client?.token == client.token else { return }
      linkToFile = ""
      await reveal(filed: saved)
    } catch OrbisError.cancelled {
      return
    } catch let error as OrbisError {
      guard self.client?.token == client.token else { return }
      fileFailure = error
    } catch {
      guard self.client?.token == client.token else { return }
      fileFailure = .unreachable
    }
  }

  /// Opens the naming step for a Set just filed and puts it at the top of the list it belongs in.
  func reveal(filed saved: SavedSet) async {
    // A failed enrichment leaves a placeholder title, so the field starts empty rather
    // than inviting the placeholder to be kept.
    reveal = Reveal(
      set: saved,
      title: saved.metadataState == "failed" ? "" : saved.title,
      tags: saved.tags
    )
    await insert(saved)
  }

  /// Puts a Set just saved at the top of the list it belongs in.
  private func insert(_ saved: SavedSet) async {
    if case .loaded(let sets) = library {
      // A read that was already out may not hold the Set, so it is read again rather than
      // erasing what was just filed.
      libraryEdits += 1
      // While the Library is showing one playlist, a filed Set joins the list only when
      // it belongs there; anything else would say the view holds what it does not.
      let belongs = selectedPlaylistId.map(saved.playlistIds.contains) ?? true
      library = .loaded(
        belongs ? [saved] + sets.filter { $0.id != saved.id } : sets.filter { $0.id != saved.id })
    } else {
      await loadLibrary()
    }
  }

  /// Starts reading a YouTube playlist into a new Playlist. The service imports in the background
  /// and this follows it, so the sheet can close while it runs and show it again when reopened.
  func importPlaylist(link: String) async {
    let link = link.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let client, !link.isEmpty, !isFiling, !playlistImport.isImporting else { return }
    fileFailure = nil
    fileConfirmation = nil
    let sent = PlaylistImport.requesting(link: link)
    playlistImport = sent
    let job: PlaylistImportJob
    do {
      job = try await client.importPlaylist(url: link)
    } catch {
      // Signing out while the request was out resets the import, and its answer belongs to the
      // Person who left.
      guard playlistImport == sent else { return }
      switch error {
      case OrbisError.cancelled: playlistImport = .idle
      case let error as OrbisError: playlistImport = .failed(link: link, .request(error))
      default: playlistImport = .failed(link: link, .request(.unreachable))
      }
      return
    }
    guard playlistImport == sent else { return }
    await receive(job)
    guard playlistImport.isImporting else { return }
    // Listed now, so the Playlists screen can show the import's progress on its row.
    await refreshPlaylistsQuietly()
    followImport(job.id)
  }

  func retryPlaylistImport() async {
    guard case .failed(let link, _) = playlistImport else { return }
    playlistImport = .idle
    await importPlaylist(link: link)
  }

  /// Clears a summary or a failure once its sheet has gone. A running import keeps its state, so
  /// its progress still lands and the next sheet shows it.
  func finishPlaylistImport() {
    if !playlistImport.isImporting {
      playlistImport = .idle
    }
  }

  func openImportedPlaylist() {
    guard case .imported(let imported) = playlistImport else { return }
    playlistImport = .idle
    showPlaylist(imported.playlist.id)
  }

  /// A frame for another import is ignored, and so is a repeat of the end, which the stream and
  /// the poll can both deliver.
  private func receive(_ job: PlaylistImportJob) async {
    let link: String
    let current: PlaylistImportJob?
    switch playlistImport {
    case .requesting(let requested):
      (link, current) = (requested, nil)
    case .importing(let importing, let running) where running.id == job.id:
      (link, current) = (importing, running)
    default:
      return
    }
    if case .done? = current?.state { return }
    switch job.state {
    case .running:
      let advanced = current?.state != job.state
      playlistImport = .importing(link: link, job: job)
      // The Playlist's row shows its Set count beside the progress, so it moves with each page.
      if advanced, current != nil { await refreshPlaylistsQuietly() }
    case .failed(let message):
      playlistImport = .failed(link: link, .stopped(message: message))
      stopFollowingImport()
    case .done(let summary):
      playlistImport = .importing(link: link, job: job)
      let firstSets = (try? await client?.library(playlistId: job.playlist.id)) ?? []
      async let playlists: Void = refreshPlaylistsQuietly()
      async let library: Void = refreshLibraryQuietly()
      _ = await (playlists, library)
      guard playlistImport == .importing(link: link, job: job) else { return }
      if linkToFile.trimmingCharacters(in: .whitespacesAndNewlines) == link {
        linkToFile = ""
      }
      playlistImport = .imported(
        ImportedPlaylist(playlist: job.playlist, summary: summary, firstSets: Array(firstSets.prefix(4))))
      stopFollowingImport()
    }
  }

  private func isFollowing(_ id: String) -> Bool {
    if case .importing(_, let job) = playlistImport { job.id == id } else { false }
  }

  /// Follows a running import on the event stream, and asks for it every two seconds while the
  /// stream is not open. Both stop when the import ends or this device signs out.
  private func followImport(_ id: String) {
    stopFollowingImport()
    importFollow = Task { [weak self] in
      await withTaskGroup(of: Void.self) { group in
        group.addTask { await self?.streamImport(id) }
        group.addTask { await self?.pollImport(id) }
      }
    }
  }

  private func stopFollowingImport() {
    importFollow?.cancel()
    importFollow = nil
    isImportStreamOpen = false
  }

  private func streamImport(_ id: String) async {
    defer { isImportStreamOpen = false }
    while !Task.isCancelled, isFollowing(id), let client {
      do {
        try await client.watchPlaylistImports(
          opened: { [weak self] in
            self?.isImportStreamOpen = true
            // Frames sent before the stream opened are gone, so the import is read once.
            await self?.refreshImport(id)
          },
          { [weak self] job in await self?.receive(job) })
      } catch OrbisError.notSignedIn {
        return
      } catch {
        if Task.isCancelled { return }
      }
      isImportStreamOpen = false
      do {
        try await Task.sleep(for: .seconds(2))
      } catch {
        return
      }
    }
  }

  private func pollImport(_ id: String) async {
    while !Task.isCancelled, isFollowing(id) {
      do {
        try await Task.sleep(for: Self.importPollInterval)
      } catch {
        return
      }
      if !isImportStreamOpen {
        await refreshImport(id)
      }
    }
  }

  private func refreshImport(_ id: String) async {
    guard let client, let job = try? await client.playlistImport(id) else { return }
    await receive(job)
  }

  /// Files the link the clipboard holds, once it is confirmed as one Orbis takes.
  ///
  /// The confirmation happens here, before the round trip, so pasting something else costs no
  /// request and leaves the field as it was.
  func pasteAndFile(_ text: String) async {
    pasteNotice = nil
    guard let url = LinkField.address(of: text), SetSource.named(by: url) != nil else {
      pasteNotice = "The clipboard holds no YouTube, SoundCloud, or Apple Music link."
      return
    }
    linkToFile = text.trimmingCharacters(in: .whitespacesAndNewlines)
    await fileLink()
  }

  /// Names the Set that was just filed. Only what changed goes to the service, and each change
  /// lands in the list as it is accepted, so a failure halfway keeps the part that worked.
  func saveReveal() async {
    guard let open = reveal else { return }
    guard open.hasChanges else {
      closeReveal()
      return
    }
    guard let client else { return }
    isSavingReveal = true
    revealFailure = nil
    defer { isSavingReveal = false }
    do {
      var updated = open.set
      if let title = open.renamedTitle {
        updated = try await client.updateTitle(open.set.id, title: title)
        // The reveal may have been closed while the request was out; a late response
        // never reopens a screen the person left.
        guard reveal?.set.id == open.set.id, !Task.isCancelled else { return }
        await publish(updated)
      }
      if open.tags != open.set.tags {
        updated = try await client.updateTags(open.set.id, tags: open.tags)
        guard reveal?.set.id == open.set.id, !Task.isCancelled else { return }
        await publish(updated)
        rememberTags(open.tags.filter { !open.set.tags.contains($0) })
      }
      closeReveal(with: updated)
    } catch OrbisError.cancelled {
      return
    } catch let error as OrbisError {
      revealFailure = error.failure(at: client.address)
    } catch {
      revealFailure = OrbisError.unreachable.failure(at: client.address)
    }
  }

  /// Asks the service again to name a Set, which is what a link it could not read leaves
  /// behind. A title the person typed over the guess stays theirs.
  func retryMetadata() async {
    // A retry already out owns the answer, and a second one would stack two responses over
    // one draft.
    guard !isSavingReveal else { return }
    guard let client, let open = reveal else { return }
    isSavingReveal = true
    revealFailure = nil
    defer { isSavingReveal = false }
    do {
      let updated = try await client.retryMetadata(open.set.id)
      // The person can keep typing while the retry is out, so the response merges into the
      // draft held now rather than the snapshot the request started from. A reveal that was
      // closed, or replaced by another Set, still discards the late answer.
      guard let current = reveal, current.set.id == open.set.id, !Task.isCancelled else { return }
      await publish(updated)
      reveal = Reveal(
        set: updated, title: current.titleUntouched ? updated.title : current.title,
        tags: current.tags)
    } catch OrbisError.cancelled {
      return
    } catch let error as OrbisError {
      revealFailure = error.failure(at: client.address)
    } catch {
      revealFailure = OrbisError.unreachable.failure(at: client.address)
    }
  }

  /// The Sets whose Download was tapped and whose request has not landed yet. The control shows
  /// them as queued from the tap on, because the request can take seconds on a stalled connection
  /// and a tap that changes nothing reads as a tap that missed.
  private(set) var requestedDownloads: Set<String> = []

  /// Marks a Download as asked for, in the turn of the tap, before its request goes out. The view
  /// calls it inside its animation, then starts `downloadAudio`.
  func markDownloadRequested(_ id: String) {
    guard client != nil else { return }
    requestedDownloads.insert(id)
    downloadsAwaitingShown.insert(id)
    audioPlayer.recordDownload(.tapped)
  }

  /// The Sets whose Download was tapped and whose control has not yet shown a phase past
  /// Download.
  @ObservationIgnored private var downloadsAwaitingShown: Set<String> = []

  /// Called by the Download control each time its phase changes. Records the first phase past
  /// Download after a tap, which says the tap reached the screen.
  func downloadControlShowed(_ phase: DownloadCapsule.Phase, for id: String) {
    let capsule: PlaybackDiagnostics.DownloadEvent.Capsule? =
      switch phase {
      case .available: nil
      case .queued: .queued
      case .downloading: .downloading
      case .failed: .failed
      }
    guard let capsule, downloadsAwaitingShown.remove(id) != nil else { return }
    audioPlayer.recordDownload(.shown(capsule))
  }

  /// What the Download control on this Set's page shows.
  func downloadPhase(_ set: SavedSet) -> DownloadCapsule.Phase {
    SetPresentation.downloadPhase(
      set.downloadState, live: audioStates[set.id],
      requested: requestedDownloads.contains(set.id))
  }

  /// Asks the service to fetch this Set's audio and keep it. The answer carries the
  /// new download state straight into the list, the way a rename lands. The Set stays marked as
  /// requested until that answer is in the list, so the control never steps back to Download
  /// between the two.
  func downloadAudio(_ id: String) async {
    guard let client else { return }
    requestedDownloads.insert(id)
    defer { requestedDownloads.remove(id) }
    do {
      let timed = client.timing { @MainActor [weak self] timing in
        self?.audioPlayer.recordAPI(timing)
        self?.audioPlayer.recordDownload(
          .answered(ms: timing.milliseconds, status: timing.status))
      }
      await publish(try await timed.requestAudioDownload(id))
    } catch OrbisError.cancelled {
      return
    } catch let error as OrbisError {
      setFailure = error.failure(at: client.address)
    } catch {
      setFailure = OrbisError.unreachable.failure(at: client.address)
    }
  }

  /// Stops a running download and drops its partial file.
  func cancelAudioDownload(_ id: String) async {
    guard let client else { return }
    do {
      await publish(try await client.cancelAudioDownload(id))
    } catch OrbisError.cancelled {
      return
    } catch let error as OrbisError {
      setFailure = error.failure(at: client.address)
    } catch {
      setFailure = OrbisError.unreachable.failure(at: client.address)
    }
  }

  /// Reads the service's download progress into the running map, and says whether the service
  /// answered. A settled state reloads the library so the Set's own state is what the service
  /// holds. That includes `none` and `canceled`, which a cancel from another device leaves.
  @discardableResult
  func refreshAudioState(_ id: String) async -> Bool {
    guard let client else { return false }
    guard let state = try? await client.audioState(id) else { return false }
    audioStates[id] = state
    if !SavedSet.isInFlight(state.state) {
      // Quietly: a reload through `.loading` emptied the library for a moment, and the open Set
      // page flashed its "gone" state before the player arrived.
      await refreshLibraryQuietly()
      audioStates[id] = nil
    }
    return true
  }

  private func isDownloading(_ id: String) -> Bool {
    savedSet(id)?.isDownloading ?? false
  }

  /// The wait before the next read: one second after an answer that changed, and double the last
  /// wait, up to `longestWait`, after one that did not.
  private static func nextWait(after wait: Int, changed: Bool) -> Int {
    changed ? 1 : min(wait * 2, longestWait)
  }

  /// Follows one Set's download for its open page, until the service says it ended or the page
  /// closes. Reads the progress again a second later while it moves, and less often while it does
  /// not, so a Set queued with no node is asked about twice a minute.
  func followDownload(_ id: String) async {
    // Only an open page reads the progress, so a page that closes leaves none behind to show
    // when the Set opens again after its download ended elsewhere.
    defer { audioStates[id] = nil }
    var wait = 1
    var last: AudioState?
    while isDownloading(id), !Task.isCancelled {
      let answered = await refreshAudioState(id)
      // A read that ended the download ends the page's follow now, not after the next wait.
      guard isDownloading(id) else { return }
      wait = Self.nextWait(after: wait, changed: answered && audioStates[id] != last)
      last = audioStates[id]
      do {
        try await sleep(.seconds(wait))
      } catch {
        // Cancelled: the page closed.
        return
      }
    }
  }

  /// Reads the library while any Set in it is downloading, so a download that ends with no page
  /// open still lands in the Library, and one another device started shows too. One read for
  /// every Set, and the wait doubles while the library does not change, so fifteen Sets queued
  /// with no node cost two reads a minute.
  private func watchDownloads() {
    guard downloadsWatch == nil, hasDownloadInFlight else { return }
    let watch = UUID()
    let task = Task { [weak self] in
      defer {
        if self?.downloadsWatch?.watch == watch { self?.downloadsWatch = nil }
      }
      var wait = 1
      while let sleep = self?.sleep {
        do {
          try await sleep(.seconds(wait))
        } catch {
          // Cancelled: this device signed out.
          return
        }
        guard let self, !Task.isCancelled, self.hasDownloadInFlight else { return }
        let before = self.library
        await self.refreshLibraryQuietly()
        wait = Self.nextWait(after: wait, changed: self.library != before)
      }
    }
    downloadsWatch = (watch, task)
  }

  private var hasDownloadInFlight: Bool {
    guard case .loaded(let sets) = library else { return false }
    return sets.contains(where: \.isDownloading)
  }

  /// Ends the Library's watch, so nothing keeps asking a service this device has left. A page's
  /// own watch ends when its Set is no longer in the library.
  private func stopDownloadWatches() {
    downloadsWatch?.task.cancel()
    downloadsWatch = nil
  }

  /// The player this screen drives. One player for the model, because only one Set
  /// plays at a time and the lock screen follows whatever it holds.
  private(set) var audioPlayer = AudioPlayer()

  /// Whether this device can play Apple Music Sets. Read when an Apple Music Set's page opens,
  /// and asked for on the first Play of one.
  private(set) var appleMusicAccess = AppleMusicAccess.unknown
  @ObservationIgnored var appleMusicAuthorization = AppleMusicAuthorization.system

  /// Reads the Apple Music access without asking the person, so the Set page knows whether to
  /// offer Play or Open in Apple Music.
  func checkAppleMusicAccess() async {
    appleMusicAccess = await appleMusicAuthorization.current()
  }

  /// Asks for Apple Music access before an Apple Music Set plays, until the answer is yes. A Set
  /// with Retained Audio needs none.
  private func mayPlay(_ id: String) async -> Bool {
    guard let set = savedSet(id) ?? visitedSets[id] else { return true }
    return await mayPlay(set)
  }

  private func mayPlay(_ set: SavedSet) async -> Bool {
    guard set.source == .appleMusic, appleMusicAccess != .allowed else { return true }
    appleMusicAccess = await appleMusicAuthorization.request()
    return appleMusicAccess == .allowed
  }

  /// True while a Set is playing now. This is what makes replacing the queue worth a question:
  /// replacing a queue nobody is listening to interrupts nothing.
  var isPlayingNow: Bool {
    audioPlayer.currentSetId != nil && audioPlayer.state == .playing
  }

  /// The player reports the end of a Set here, because finishing its Listen and starting what the
  /// queue holds next are the model's work.
  private func wirePlayerToQueue() {
    queueStore.onLoaded = { [weak self] queue in self?.keep { $0.queue = queue } }
    queueStore.sendEnds = { [weak self] in try await self?.landEnds() }
    // An end that did not go out before the play would now end the wrong Listen.
    queueStore.onEndsVoid = { [weak self] in self?.unsentEnds = [] }
    audioPlayer.onFinished = { [weak self] setId in
      Task { await self?.finishedPlaying(setId) }
    }
    audioPlayer.onStartedPlaying = { [weak self] id, position in
      guard let self else { return }
      self.reportPositionNow(id, at: position)
      if self.retryFailedPlay != nil { self.setFailure = nil }
    }
    audioPlayer.onSettled = { [weak self] id, position in self?.saveSettledPlace(id, at: position) }
    audioPlayer.onSeeking = { [weak self] id, from, to in
      self?.reportPositionNow(id, at: from)
      self?.reportPositionNow(id, at: to)
    }
    audioPlayer.onReloadNeeded = { [weak self] id, position in
      guard let self else { return }
      let generation = self.playGeneration
      Task { [weak self] in
        guard let self, generation == self.playGeneration else { return }
        await self.playSet(id, startAt: position)
      }
    }
    audioPlayer.onResumeCheck = { [weak self] id, isCurrent in
      await self?.newerSavedPosition(of: id, isCurrent: isCurrent)
    }
    audioPlayer.onCommand = { [weak self] command in
      guard let self, self.pendingActivation != nil else { return false }
      switch command {
      case .play:
        self.pendingActivation?.wantsSound = true
        self.recordPendingActivation(.intentChanged)
        return true
      case .pause:
        self.pendingActivation?.wantsSound = false
        self.recordPendingActivation(.intentChanged)
        return false
      case .toggle:
        self.pendingActivation?.wantsSound.toggle()
        self.recordPendingActivation(.intentChanged)
        return true
      case .seek(let seconds):
        if self.pendingActivation?.setId == self.audioPlayer.currentSetId {
          self.pendingActivation?.startAt = seconds
          self.recordPendingActivation(.intentChanged)
          return false
        }
        self.supersedePendingActivation()
        return false
      }
    }
  }

  private func recordPendingActivation(_ phase: PlaybackDiagnostics.ActivationEvent.Phase) {
    guard let pending = pendingActivation else { return }
    let latency: TimeInterval? =
      switch phase {
      case .accepted, .superseded, .failed, .cancelled:
        ProcessInfo.processInfo.systemUptime - pending.requestedAt
      case .began, .intentChanged:
        nil
      }
    audioPlayer.recordActivation(
      phase, generation: playGeneration, wantsSound: pending.wantsSound,
      target: pending.startAt, latency: latency)
    if phase == .began || phase == .intentChanged, pending.wantsSound {
      audioPlayer.recordPlayHeld(.activationPending)
    }
  }

  /// `client`, recording in playback diagnostics how each request the player waits on went.
  private func timed(_ client: OrbisClient) -> OrbisClient {
    client.timing { @MainActor [weak self] timing in self?.audioPlayer.recordAPI(timing) }
  }

  // MARK: - Playback through the Listening Queue

  private func enqueueQueueMutation<Value: Sendable>(
    _ operation: @escaping @MainActor () async throws -> Value
  ) -> Task<Value, Error> {
    queueStore.submit(currentToken: currentToken, operation).request
  }

  /// The key a queue action may still send with: the one this device holds when it sends.
  private var currentToken: @MainActor () -> String? { { [weak self] in self?.client?.token } }

  /// Whether the play that held `generation` still owns the player.
  private func isCurrent(_ generation: Int) -> @MainActor () -> Bool {
    { [weak self] in self?.playGeneration == generation }
  }

  private func supersedePendingActivation(reassertCurrent: Bool = false) {
    guard pendingActivation != nil || reassertCurrent else { return }
    recordPendingActivation(.superseded)
    playGeneration += 1
    pendingActivation = nil
    audioPlayer.discardPrepared()
    guard let id = audioPlayer.currentSetId, let client else { return }
    startReportingPosition(id)
    let generation = playGeneration
    Task { [weak self] in
      guard let self else { return }
      let outcome = await self.queueStore.play(
        id, client: self.timed(client), currentToken: self.currentToken,
        isCurrent: self.isCurrent(generation))
      guard case .failed(let error) = outcome, generation == self.playGeneration else { return }
      self.setFailure = OrbisFailure.explaining(error, at: client.address)
    }
  }

  /// Records how a play's queue action ended, and answers the queue to play from when it applied.
  /// `retry` is offered beside the failure when asking again may help. `setId` is the Set the play
  /// was for, or nil for a play of many.
  private func acceptedQueue(
    _ outcome: QueueOutcome, at address: URL, playing setId: String? = nil,
    retry: (@MainActor () async -> Void)? = nil
  ) -> ListeningQueue? {
    switch outcome {
    case .applied(let queue):
      recordPendingActivation(.accepted)
      return queue
    case .superseded:
      recordPendingActivation(.cancelled)
      return nil
    case .failed(let error):
      recordPendingActivation(.failed)
      setFailure = error.failure(at: address)
      if !ListeningQueueStore.isRefusal(error) {
        retryFailedPlay = retry
        failedPlaySetId = setId
      }
      return nil
    }
  }

  func playbackWantsSound(for id: String) -> Bool {
    if let pendingActivation {
      return pendingActivation.setId == id && pendingActivation.wantsSound
    }
    guard audioPlayer.currentSetId == id else { return false }
    return audioPlayer.state == .playing || audioPlayer.state == .loading
  }

  /// `playbackWantsSound(for:)` for the Set in the player.
  var currentSetWantsSound: Bool { audioPlayer.currentSetId.map(playbackWantsSound) ?? false }

  /// Whether a queue on screen marks this Set as the one playing now: the Set that sounds here, which
  /// the service's queue may not know yet, or else the queue's own.
  func isPlayingNow(_ id: String, in queue: ListeningQueue) -> Bool {
    currentSetWantsSound ? audioPlayer.currentSetId == id : queue.isActive(id)
  }

  /// Whether a Set's sound is wanted and has not started. True from the tap: the Set may not be in
  /// the player until the service has answered.
  func isPlaybackLoading(for id: String) -> Bool {
    playbackWantsSound(for: id) && !(audioPlayer.currentSetId == id && audioPlayer.state == .playing)
  }

  /// Plays a Set from where it left off, and makes it the active entry so both devices agree on
  /// what is playing.
  func playSet(_ id: String, startAt: TimeInterval? = nil) async {
    guard let client else { return }
    setFailure = nil
    if pendingActivation?.setId == id {
      pendingActivation?.wantsSound = true
      if let startAt { pendingActivation?.startAt = startAt }
      recordPendingActivation(.intentChanged)
      return
    }
    if audioPlayer.currentSetId == id, audioPlayer.canResume {
      switch audioPlayer.state {
      case .loading, .playing, .paused, .interrupted:
        supersedePendingActivation(reassertCurrent: true)
        if let startAt {
          audioPlayer.resume(at: startAt)
        } else {
          audioPlayer.resume()
        }
        return
      case .idle, .failed:
        break
      }
    }
    guard await mayPlay(id) else { return }
    queueNotice = nil
    recordPendingActivation(.superseded)
    playGeneration += 1
    let generation = playGeneration
    stopReportingPosition()
    pendingActivation = nil
    audioPlayer.pause(origin: .internalOperation)
    pendingActivation = PendingActivation(
      setId: id, wantsSound: true, startAt: startAt,
      requestedAt: ProcessInfo.processInfo.systemUptime)
    recordPendingActivation(.began)
    let prepared = prepare(id, startAt: startAt, from: client)
    defer {
      if generation == playGeneration {
        pendingActivation = nil
        // A Set the service refused leaves the player, so nothing can resume it.
        audioPlayer.discardPrepared()
        if positionReporter == nil, let id = audioPlayer.currentSetId { startReportingPosition(id) }
      }
    }
    let outcome = await queueStore.play(
      id, client: timed(client), currentToken: currentToken, isCurrent: isCurrent(generation))
    // A newer play, or signing out, owns the player now. Playing this answer would start audio
    // with a key the device may no longer hold.
    guard generation == playGeneration else { return }
    let chosenStart = pendingActivation?.startAt
    if case .failed(let error) = outcome, !ListeningQueueStore.isRefusal(error), let prepared {
      audioPlayer.failPrepared(prepared, startAt: chosenStart)
    }
    guard
      let loaded = acceptedQueue(
        outcome, at: client.address, playing: id,
        retry: { [weak self] in await self?.playSet(id, startAt: chosenStart) })
    else { return }
    guard let playing = loaded.entries.first(where: { $0.id == id }) else { return }
    let wantsSound = pendingActivation?.wantsSound ?? false
    let requestedAt = pendingActivation?.requestedAt
    pendingActivation = nil
    let start = chosenStart ?? startPosition(of: playing)
    savedPosition = (playing.id, playing.place)
    let adopted = prepared.map {
      audioPlayer.adoptPrepared(
        $0, set: playing, startAt: start, autoplay: wantsSound, requestedAt: requestedAt)
    }
    if adopted != true {
      audioPlayer.play(
        set: playing, baseURL: client.address, token: client.token, startAt: start,
        autoplay: wantsSound, requestedAt: requestedAt)
    }
    attachTracklist(to: playing)
    startReportingPosition(id)
  }

  /// Installs the Set's item from the copy this device holds, quiet, so its audio loads while
  /// `PUT /queue/active` is out; the answer then names the place and allows the sound. With no
  /// answer the item stays as a failed Set, and Play asks again. Only a Set with Retained Audio:
  /// loading an Apple Music Set replaces the system player's queue. Any other play empties the
  /// player of an item no play took, so the one quiet item in the player is always the pending
  /// play's. Answers the item's generation, or nil when nothing was installed.
  private func prepare(_ id: String, startAt: TimeInterval?, from client: OrbisClient) -> Int? {
    guard let set = savedSet(id) ?? visitedSets[id], set.source != .appleMusic,
      set.downloadState == "ready"
    else {
      audioPlayer.discardPrepared()
      return nil
    }
    return audioPlayer.prepare(
      set: set, baseURL: client.address, token: client.token,
      startAt: startAt ?? startPosition(of: set))
  }

  /// Whether a Set has a place to start over from: a saved position, or a place in the player.
  func canPlayFromBeginning(_ set: SavedSet) -> Bool {
    audioPlayer.currentSetId == set.id || set.playbackPositionSeconds > 0
  }

  /// Starts a Set at its first second. The Set in the player moves back there and plays, so the
  /// Listen goes on; any other Set starts the way Play would, but not at its saved position. The
  /// position reporter then writes the new place over the old one.
  func playFromBeginning(_ id: String) async {
    await play(id, from: 0)
  }

  /// Plays a Set from a Cue's start. A tap on a track means hear it, so a paused Set plays too,
  /// and one that failed in the player starts again there rather than ignoring the tap.
  func playCue(_ cue: Cue, in id: String) async {
    guard let seconds = cue.startSeconds else { return }
    await play(id, from: seconds)
  }

  /// Moves the Set in the player to a position and plays it, so the Listen goes on; any other Set,
  /// or one the player cannot resume, starts there the way Play would.
  private func play(_ id: String, from seconds: TimeInterval) async {
    let inPlayer =
      switch audioPlayer.state {
      // A Set whose play is still out may be in the player, quiet, but only the service's answer
      // may start it, so it goes the way of Play too.
      case .loading, .playing, .paused, .interrupted:
        audioPlayer.currentSetId == id && pendingActivation?.setId != id
      // A failed item cannot resume, so a Set that failed in the player starts again too.
      case .idle, .failed: false
      }
    guard inPlayer else {
      await playSet(id, startAt: seconds)
      return
    }
    setFailure = nil
    supersedePendingActivation()
    audioPlayer.resume(at: seconds)
  }

  private func attachTracklist(to set: SavedSet) {
    audioPlayer.setCues(tracklists[set.id]?.cues ?? [])
    if followsTracklist(set),
      tracklists[set.id] == nil || tracklists[set.id]?.state == .pending
    {
      startTracklistLoad(set.id)
    }
  }

  /// The one read running for each Set's Tracklist. The Set page, Now Playing, and the player
  /// each ask for the same Tracklist, so a second caller joins the first rather than polling
  /// beside it. Each load has its own id, so one that ends late cannot remove a newer one.
  @ObservationIgnored private var tracklistLoads: [String: (load: UUID, task: Task<Void, Never>)] = [:]

  /// The screens waiting in `loadTracklist`, by Set. A pending Tracklist is read again only while
  /// one of them is still open, or while its Set is in the player, which shows the Cues.
  @ObservationIgnored private var tracklistReaders: [String: Set<UUID>] = [:]

  /// Whether a screen reads the Set's Tracklist: not when the service found none. The model's
  /// answer comes before the Library's, so a screen follows the run that Find Tracklist starts on
  /// a Set the Library still lists with none (PAL-3282).
  func followsTracklist(_ set: SavedSet) -> Bool {
    (tracklists[set.id]?.state ?? set.tracklistState) != .none
  }

  /// Forgets each none the model holds for a Set the Library now lists with a Tracklist, as when
  /// another device found one later. The Library's answer then decides, so the screens read the
  /// Tracklist again (PAL-3292).
  private func forgetNoneTheLibraryContradicts(_ sets: [SavedSet]) {
    for set in sets
    where set.tracklistState != .none && tracklists[set.id]?.state == TracklistState.none {
      tracklists[set.id] = nil
    }
  }

  /// Reads a Set's Tracklist, and keeps reading a pending one while the caller waits. A screen
  /// calls this from its `.task`, so closing the screen ends its part in the poll. A closed
  /// screen's task still waits for the poll to end, but it no longer keeps the poll going.
  func loadTracklist(_ id: String) async {
    // A ready Tracklist does not change, and the page asks again each time it appears.
    guard client != nil, tracklists[id]?.state != .ready else { return }
    let reader = UUID()
    tracklistReaders[id, default: []].insert(reader)
    let load = startTracklistLoad(id)
    await withTaskCancellationHandler {
      await load.value
    } onCancel: {
      Task { @MainActor [weak self] in self?.releaseTracklist(id, reader: reader) }
    }
    releaseTracklist(id, reader: reader)
  }

  private func releaseTracklist(_ id: String, reader: UUID) {
    tracklistReaders[id]?.remove(reader)
    if tracklistReaders[id]?.isEmpty == true { tracklistReaders[id] = nil }
  }

  /// Starts the read of a Set's Tracklist unless one is running, so a Tracklist asked for at a tap
  /// or by the player is usually in before a screen shows it. A pending answer is read again only
  /// for a screen waiting in `loadTracklist`, or for the Set in the player.
  @discardableResult
  private func startTracklistLoad(_ id: String) -> Task<Void, Never> {
    if let running = tracklistLoads[id] { return running.task }
    let load = UUID()
    let task = Task { [weak self] in
      await self?.pollTracklist(id)
      if self?.tracklistLoads[id]?.load == load { self?.tracklistLoads[id] = nil }
    }
    tracklistLoads[id] = (load, task)
    return task
  }

  /// Reads a Set's tempo and loudness for its page. A measured Set does not change, so it is read
  /// once; a Set the node has not measured is read again each time its page opens.
  func loadSetPage(_ id: String) async {
    let readsTags = Flags.client.getBooleanValue(.automaticTags)
    guard let client, readsTags || analyses[id] == nil else { return }
    // A sign-out moves the generation on, so it drops an answer that arrives after it.
    let generation = tracklistGeneration
    let known = suggestedTags[id]
    guard let page = try? await client.setPage(id) else { return }
    let host = readsTags && isHost == nil ? try? await client.me().host : isHost
    guard generation == tracklistGeneration else { return }
    if let analysis = page.analysis { analyses[id] = analysis }
    isHost = host
    // A tag decided on while the page was read is newer than what the page says.
    guard readsTags, host != nil, suggestedTags[id] == known else { return }
    takeTags(from: page, of: id)
    guard var set = savedSet(id) else { return }
    set.autoTags = page.set.autoTags
    set.leadSuggestions = page.set.leadSuggestions
    // The Library learns it too, so the next opening does not ask what is answered elsewhere.
    if set != savedSet(id) { replace(set) }
  }

  private func takeTags(from page: OrbisKit.SetPage, of id: String) {
    suggestedTags[id] = page.suggestedAutoTags.filter(mayDecide)
    refusedTags[id] = Set(page.rejectedAutoTags.map(\.id))
  }

  /// What a Set's page asks about when it opens. The Library brings it, so it is there from the
  /// first frame and with no network; an older service says it only once the page was read.
  func leadSuggestions(of set: SavedSet) -> [AutoTag] {
    guard Flags.client.getBooleanValue(.automaticTags) else { return [] }
    return set.leadSuggestions ?? AutoTag.strongest(suggestedTags[set.id] ?? [], limit: 3)
  }

  /// The Host decides on every Automatic Tag, and each Person on those their own Playlists gave.
  func mayDecide(on tag: AutoTag) -> Bool { isHost == true || tag.origin == .playlists }

  /// Decides on Automatic Tags of one Set and answers whether the service took it. With no network
  /// it says so and changes nothing, as every change to a Set does.
  func decideTags(_ id: String, _ decisions: [String: AutoTagDecision]) async -> Bool {
    guard let client else { return false }
    setFailure = nil
    if isDecidingTags {
      await withCheckedContinuation { waitingDecisions.append($0) }
    }
    isDecidingTags = true
    defer {
      if waitingDecisions.isEmpty {
        isDecidingTags = false
      } else {
        waitingDecisions.removeFirst().resume()
      }
    }
    guard self.client?.token == client.token else { return false }
    do {
      let page = try await client.decideAutoTags(id, decisions)
      // The page can be answered before the service said who asks.
      let host = isHost == nil ? try? await client.me().host : isHost
      guard self.client?.token == client.token else { return false }
      isHost = host
      takeTags(from: page, of: id)
      await publish(page.set)
      return true
    } catch {
      let error = error as? OrbisError ?? .unreachable
      if error != .cancelled { setFailure = error.failure(at: client.address) }
      return false
    }
  }

  /// What a screen keys its Tracklist read on. A retry makes a failed Tracklist pending again, and
  /// the new key starts the screen's read over, so the screen follows it until it is ready. A none
  /// the Library contradicts is forgotten, and that too starts an open screen's read over.
  struct TracklistRead: Equatable {
    let setId: String
    let pending: Bool
    let none: Bool
  }

  func tracklistRead(_ id: String) -> TracklistRead {
    let state = tracklists[id]?.state
    return TracklistRead(setId: id, pending: state == .pending, none: state == TracklistState.none)
  }

  private func pollTracklist(_ id: String) async {
    guard let client else { return }
    let generation = tracklistGeneration
    var wait = 1
    do {
      while true {
        guard generation == tracklistGeneration, !Task.isCancelled else { return }
        let tracklist = try await client.tracklist(id)
        guard generation == tracklistGeneration, !Task.isCancelled else { return }
        // Written only when it changed: a pending poll answers the same thing most times.
        let changed = tracklists[id] != tracklist
        if changed {
          tracklists[id] = tracklist
          if audioPlayer.currentSetId == id { audioPlayer.setCues(tracklist.cues) }
        }
        guard tracklist.state == .pending else { return }
        wait = Self.nextWait(after: wait, changed: changed)
        try await sleep(.seconds(wait))
        guard tracklistReaders[id] != nil || audioPlayer.currentSetId == id else { return }
      }
    } catch is CancellationError {
      return
    } catch OrbisError.cancelled {
      return
    } catch {
      if generation == tracklistGeneration, tracklists[id]?.state != .ready {
        markTracklistReadFailed(id)
      }
    }
  }

  func retryTracklist(_ id: String) async {
    guard let client else { return }
    let generation = tracklistGeneration
    do {
      let tracklist = try await client.retryTracklist(id)
      guard generation == tracklistGeneration, !Task.isCancelled else { return }
      tracklists[id] = tracklist
      if audioPlayer.currentSetId == id { audioPlayer.setCues(tracklist.cues) }
      if tracklist.state == .pending { await startTracklistLoad(id).value }
    } catch OrbisError.cancelled {
      return
    } catch {
      if generation == tracklistGeneration { markTracklistReadFailed(id) }
    }
  }

  /// The service keeps a Set's Cues through a failed refresh, so a failed read keeps the Cues on
  /// screen as ready. Only a Tracklist with no Cues shows as failed.
  private func markTracklistReadFailed(_ id: String) {
    let cues = tracklists[id]?.cues ?? []
    tracklists[id] = Tracklist(state: cues.isEmpty ? .failed : .ready, cues: cues)
  }

  /// Puts a Set in the queue to play after the one playing now.
  func playNext(_ id: String) async {
    await queueSet(id, placement: .next, notice: "Plays next")
  }

  /// Adds a Set to the end of the queue.
  func addToQueue(_ id: String) async {
    await queueSet(id, placement: .end, notice: "Added to the queue")
  }

  private func queueSet(
    _ id: String, placement: QueuePlacement, notice: String
  ) async {
    guard let client else { return }
    let outcome = await queueStore.add(
      id, placement: placement, notice: notice, client: client,
      currentToken: currentToken)
    if case .failed(let error) = outcome {
      setFailure = error.failure(at: client.address)
    }
  }

  /// Replaces the queue with a Playlist's playable members, in Playlist order or shuffled, and
  /// starts the first of them. Nothing from the old queue stays. A Playlist with no playable
  /// member leaves the queue empty, which stops playback: the queue no longer holds the Set that
  /// was playing.
  func playPlaylist(_ id: String, shuffled: Bool = false) async {
    await replaceQueue { store, client, token, isCurrent in
      await store.playPlaylist(
        id, shuffled: shuffled, client: client, currentToken: token, isCurrent: isCurrent)
    }
  }

  /// Replaces the queue with the Sets in Heavy Rotation over a range, ranked or shuffled, and
  /// starts the first of them, as a Playlist does.
  func playHeavyRotation(_ range: ListeningRange, shuffled: Bool = false) async {
    await replaceQueue { store, client, token, isCurrent in
      await store.playHeavyRotation(
        range, shuffled: shuffled, client: client, currentToken: token, isCurrent: isCurrent)
    }
  }

  /// Replaces the queue with a saved Collection's Sets, ranked or shuffled.
  func playCollection(_ id: String, shuffled: Bool = false) async {
    await replaceQueue { store, client, token, isCurrent in
      await store.playCollection(
        id, shuffled: shuffled, client: client, currentToken: token, isCurrent: isCurrent)
    }
  }

  /// Replaces the queue with the playable Sets a list shows, in its order or shuffled. A list with
  /// none leaves the queue alone.
  func playSets(_ sets: [SavedSet], shuffled: Bool = false) async {
    let ids = sets.filter(\.isPlayable).map(\.id)
    guard !ids.isEmpty else { return }
    await replaceQueue { store, client, token, isCurrent in
      await store.playSets(
        ids, shuffled: shuffled, client: client, currentToken: token, isCurrent: isCurrent)
    }
  }

  private typealias QueueReplacement = (
    ListeningQueueStore, OrbisClient, @escaping @MainActor () -> String?,
    @escaping @MainActor () -> Bool
  ) async -> QueueOutcome

  /// Replaces the queue with what `action` answers and starts its active entry.
  private func replaceQueue(_ action: @escaping QueueReplacement) async {
    guard let client else { return }
    setFailure = nil
    queueNotice = nil
    recordPendingActivation(.superseded)
    playGeneration += 1
    let generation = playGeneration
    stopReportingPosition()
    pendingActivation = nil
    audioPlayer.pause(origin: .internalOperation)
    audioPlayer.discardPrepared()
    pendingActivation = PendingActivation(
      setId: nil, wantsSound: true, requestedAt: ProcessInfo.processInfo.systemUptime)
    recordPendingActivation(.began)
    defer {
      if generation == playGeneration {
        pendingActivation = nil
        if positionReporter == nil, let id = audioPlayer.currentSetId { startReportingPosition(id) }
      }
    }
    let outcome = await action(queueStore, client, currentToken, isCurrent(generation))
    guard generation == playGeneration else { return }
    guard
      let loaded = acceptedQueue(
        outcome, at: client.address, retry: { [weak self] in await self?.replaceQueue(action) })
    else { return }
    let wantsSound = pendingActivation?.wantsSound ?? false
    let requestedAt = pendingActivation?.requestedAt
    pendingActivation = nil
    // Which Set comes first is known only now, after a shuffle, so an Apple Music Set asks for
    // access here, as it does when played by itself. Refused, the queue stays and nothing plays.
    if let active = loaded.active, !(await mayPlay(active)) {
      guard generation == playGeneration else { return }
      audioPlayer.stop()
      stopReportingPosition()
      return
    }
    guard generation == playGeneration else { return }
    playActiveEntry(of: loaded, from: client, autoplay: wantsSound, requestedAt: requestedAt)
  }

  /// Plays the active entry of a queue, or stops when it holds none. `startedByQueue` says that the
  /// end of a Set asked for it, not a person.
  private func playActiveEntry(
    of loaded: ListeningQueue, from client: OrbisClient, autoplay: Bool = true,
    requestedAt: TimeInterval? = nil, startedByQueue: Bool = false
  ) {
    guard let active = loaded.active else {
      audioPlayer.stop()
      stopReportingPosition()
      return
    }
    savedPosition = (active.id, active.place)
    audioPlayer.play(
      set: active, baseURL: client.address, token: client.token,
      startAt: startPosition(of: active),
      autoplay: autoplay, requestedAt: requestedAt, startedByQueue: startedByQueue)
    attachTracklist(to: active)
    startReportingPosition(active.id)
  }

  /// The active Set reached its natural end. What the queue on this device holds next starts at once,
  /// because iOS suspends a quiet app, and the end goes to the service behind it. The end is held
  /// until it lands. When this device does not know what follows, the service's answer starts it. An
  /// empty queue stops.
  func finishedPlaying(_ id: String) async {
    guard let client else { return }
    guard pendingActivation == nil else { return }
    if let current = audioPlayer.currentSetId, current != id { return }
    stopReportingPosition()
    // The Set's end is its last place. It goes out before the completion, so the seconds since
    // the last tick count and the completion's reset to the start lands after it.
    let lastPlace =
      audioPlayer.currentSetId == id
      ? place(of: id, at: audioPlayer.settledPosition ?? audioPlayer.elapsed) : nil
    unsentEnds.append(UnsentEnd(setId: id, place: lastPlace ?? place(of: id, at: 0)))
    // The held end carries the last place, which the completion resets.
    unsentPlaces[id] = nil
    playGeneration += 1
    let generation = playGeneration
    queueStart = (generation, .now)
    if let next = queueStore.advance(past: id) {
      playActiveEntry(of: next, from: client, startedByQueue: true)
    } else {
      pendingActivation = PendingActivation(
        setId: nil, wantsSound: true, requestedAt: ProcessInfo.processInfo.systemUptime)
      recordPendingActivation(.began)
    }
    reportsLeft += 1
    defer {
      reportsLeft -= 1
      if generation == playGeneration { pendingActivation = nil }
    }
    let outcome = await queueStore.finished(
      id, client: client, currentToken: currentToken,
      isCurrent: { [weak self] in self?.unsentEnds.contains { $0.setId == id } ?? false },
      after: { lastPlace.map { reportPositionInOrder(id, $0, settled: false) } },
      sendEarlier: { [weak self] in _ = try await self?.landEnds(before: id) })
    if case .failed(let error) = outcome, ListeningQueueStore.isRefusal(error) {
      unsentEnds.removeAll { $0.setId == id }
    }
    guard case .applied(let queue) = outcome else {
      // With the next Set playing there is nothing to tell: the end goes out again later.
      if generation == playGeneration, pendingActivation != nil {
        _ = acceptedQueue(outcome, at: client.address)
      }
      return
    }
    unsentEnds.removeAll { $0.setId == id }
    follow(queue)
    // The finished Set left the queue and its position went back to the beginning, so the
    // Library is read again rather than patched. Read quietly, because a spinner where the list
    // was would be a flicker the person did not ask for.
    await refreshLibraryQuietly()
  }

  /// Plays what the service's queue holds, once it knows of every end: when the answer had to say
  /// what follows, or when another device changed the queue and this one started something else. A
  /// newer place of the same Set counts only until it sounds.
  private func follow(_ queue: ListeningQueue) {
    guard unsentEnds.isEmpty, let client, let start = queueStart else { return }
    queueStart = nil
    guard start.generation == playGeneration else { return }
    let wantsSound: Bool
    if let pendingActivation {
      recordPendingActivation(.accepted)
      wantsSound = pendingActivation.wantsSound
      self.pendingActivation = nil
    } else {
      let isSamePlace =
        queue.active.flatMap { newestPlace(of: $0)?.yields(to: $0.place) } == false
      let isSame =
        queue.activeSetId == audioPlayer.currentSetId
        && (audioPlayer.state == .playing || isSamePlace)
      guard !isSame, ContinuousClock.now - start.at < followsServiceFor else { return }
      wantsSound = currentSetWantsSound
    }
    playActiveEntry(of: queue, from: client, autoplay: wantsSound, startedByQueue: true)
  }

  /// Sends the held ends, the oldest first, up to the one of `id`. An end goes out only while its Set
  /// is the service's active one, at no later place than the end. Else it was counted already, or a
  /// later play somewhere else took its place. Answers the service's queue after the last one,
  /// and throws when one got no answer. Runs in the turn of a queue action, so two never run at once.
  private func landEnds(before id: String? = nil) async throws -> ListeningQueue? {
    var queue: ListeningQueue?
    while let client = client?.withoutNetworkWait, let end = unsentEnds.first, end.setId != id {
      let held = try await client.listeningQueue()
      queue = held
      // The first answer may only now have said when the end was.
      let end = unsentEnds.first { $0.setId == end.setId } ?? end
      if let place = held.active?.place, held.isActive(end.setId), !end.place.yields(to: place) {
        if place.seconds != end.place.seconds {
          _ = try await client.reportPosition(
            end.setId, seconds: end.place.seconds, savedAt: end.place.heardAt)
        }
        queue = try await client.reportCompletion(end.setId)
      }
      guard unsentEnds.first?.setId == end.setId else { return queue }
      unsentEnds.removeFirst()
    }
    return queue
  }

  /// One more try for the ends the service has not confirmed.
  private func sendUnsentEnds() async {
    if let queue = await queueStore.sendHeldEnds(currentToken: currentToken) { follow(queue) }
  }

  /// In this order, because an end that lands drops the answer of a read that began before it.
  private func sendUnsentEndsAndLoadQueue() async {
    await sendUnsentEnds()
    await loadQueue()
  }

  /// Reads the one Listening Queue. A failure keeps its reason, so the queue screen can say what
  /// went wrong and offer the retry where the answer belongs.
  func loadQueue() async {
    guard let client else { return }
    await queueStore.load(from: client)
  }

  // MARK: - Playback Position

  /// Follows the player and reports where it has reached, so the other device resumes from the same
  /// place. When a position is news belongs to `PositionReporting`, which holds the bound.
  private func startReportingPosition(_ id: String) {
    stopReportingPosition()
    positionReports = PositionReporting()
    positionReporter = Task { [weak self] in
      while !Task.isCancelled {
        do {
          try await Task.sleep(for: PositionReporting.interval)
        } catch {
          // Cancelled: another Set owns the position now.
          return
        }
        guard let self, self.audioPlayer.currentSetId == id else { return }
        guard let elapsed = self.audioPlayer.settledPosition else { continue }
        let state = self.audioPlayer.state
        let seconds = self.positionReports.position(elapsed: elapsed, state: state)
        guard state.wantsSound else {
          // The app may have been suspended since the Set went quiet, so this place may be old, and
          // nobody knows how old.
          if seconds != nil, self.unsentPlaces[id]?.seconds != seconds {
            self.holdUnsentPlace(id, self.place(of: id, at: elapsed, heard: nil))
          }
          await self.sendUnsentPlace(of: id)
          continue
        }
        guard seconds != nil else { continue }
        let answered = await self.reportPositionInOrder(
          id, self.place(of: id, at: elapsed), settled: PositionReporting.settles(state)
        ).value
        // The next tick sends the place the player holds then, so a retry is never older than
        // what this loop already sent.
        if !answered { self.positionReports.forget() }
        // The service answers again.
        if answered { await self.sendUnsentEnds() }
      }
    }
  }

  /// The last Playback Position report made. Each report waits for the one before it, so a
  /// report made at once never lands after a newer one.
  @ObservationIgnored private var positionWrites: Task<Bool, Never>?

  /// Answers, through the task, what `reportPosition` answers.
  @discardableResult
  private func reportPositionInOrder(
    _ id: String, _ place: UnsentPlace, settled: Bool
  ) -> Task<Bool, Never> {
    let previous = positionWrites
    let unsent = unsentPlaces[id]?.seconds
    reportsLeft += 1
    let write = Task { [weak self] in
      _ = await previous?.value
      guard let self else { return true }
      defer { self.reportsLeft -= 1 }
      let answered = await self.reportPosition(id, place, settled: settled)
      // A place held since this report was made is newer, and still has to go out.
      guard self.unsentPlaces[id]?.seconds == unsent else { return answered }
      if answered {
        self.unsentPlaces[id] = nil
      } else if unsent != place.seconds {
        self.holdUnsentPlace(id, place)
      }
      return answered
    }
    positionWrites = write
    return write
  }

  /// Reports the place now rather than at the next tick, so the service counts the next step from
  /// here (PAL-2133).
  @discardableResult
  private func reportPositionNow(_ id: String, at elapsed: TimeInterval) -> Task<Bool, Never> {
    reportPositionInOrder(id, place(of: id, at: elapsed), settled: false)
  }

  /// A place of a Set, heard now unless `heard` says otherwise.
  private func place(
    of id: String, at elapsed: TimeInterval, heard: ContinuousClock.Instant? = .now
  ) -> UnsentPlace {
    UnsentPlace(
      seconds: max(Int(elapsed.rounded(.down)), 0),
      known: savedPosition?.setId == id ? savedPosition?.place : unsentPlaces[id]?.known,
      heard: heard, clock: client?.clock)
  }

  /// The newest place of `set` this device knows: the one it still has to send, or the last one it
  /// knew the service to hold.
  private func newestPlace(of set: SavedSet) -> UnsentPlace? {
    if let unsent = unsentPlaces[set.id] { return unsent }
    guard let savedPosition, savedPosition.setId == set.id else { return nil }
    return UnsentPlace(confirmed: savedPosition.place)
  }

  /// Sends the place a Set was left at, at once: iOS suspends a quiet app within seconds. It is held
  /// as unsent until the service confirms it.
  private func saveSettledPlace(_ id: String, at elapsed: TimeInterval) {
    guard positionReports.position(elapsed: elapsed, state: audioPlayer.state) != nil else { return }
    let place = place(of: id, at: elapsed)
    holdUnsentPlace(id, place)
    reportPositionInOrder(id, place, settled: true)
  }

  private func holdUnsentPlace(_ id: String, _ place: UnsentPlace) {
    // The held end of the Set carries its last place.
    guard !unsentEnds.contains(where: { $0.setId == id }) else { return }
    unsentPlaces[id] = place
  }

  private func sendUnsentPlaces() async {
    for id in unsentPlaces.keys { await sendUnsentPlace(of: id) }
  }

  /// Sends again a place that got no answer, unless the service holds a later one. It is read first,
  /// because an older service takes any place, however old. A Set that plays here again sends newer
  /// places of its own.
  private func sendUnsentPlace(of id: String) async {
    guard let client, let seconds = unsentPlaces[id]?.seconds, !playbackWantsSound(for: id) else { return }
    let held: ServicePlace
    do {
      held = try await client.withoutNetworkWait.setPage(id).set.place
    } catch {
      let isRefused = (error as? OrbisError).map(ListeningQueueStore.isRefusal) ?? false
      if isRefused, unsentPlaces[id]?.seconds == seconds { unsentPlaces[id] = nil }
      return
    }
    // Read again: the first answer may only now have said when the place was heard.
    guard self.client?.token == client.token, let place = unsentPlaces[id], place.seconds == seconds,
      !playbackWantsSound(for: id)
    else { return }
    if held.seconds != seconds, !place.yields(to: held) {
      _ = await reportPositionInOrder(id, place, settled: true).value
      return
    }
    unsentPlaces[id] = nil
    if held.seconds == seconds, savedPosition?.setId == id { savedPosition = (id, held) }
  }

  /// Where a play of `set`, as the service answered it, starts: at its place there, or at a later
  /// one this device has not got through yet.
  private func startPosition(of set: SavedSet) -> TimeInterval {
    let unsent = unsentPlaces[set.id].flatMap {
      $0.yields(to: set.place) ? nil : TimeInterval($0.seconds)
    }
    return AudioPlayer.startPosition(
      unsent ?? set.resumePosition, duration: set.durationSeconds.map(TimeInterval.init))
  }

  private func stopReportingPosition() {
    positionReporter?.cancel()
    positionReporter = nil
  }

  /// Sends one Playback Position. A report while the Set is still playing stays in the player: the
  /// Library holds the position for a row's progress bar, and rebuilding that list every five
  /// seconds would redraw the screen for a bar nobody is watching. A report that settles — a pause
  /// or a stop — is published, because that is the value the row and the other device should show.
  /// Answers false when the report got no answer and may get one if sent again: the request failed,
  /// or it landed and its answer was lost, which this device cannot tell apart. With no network it
  /// fails at once: the next report carries a newer place, and a Set's end waits for this one.
  private func reportPosition(_ id: String, _ place: UnsentPlace, settled: Bool) async -> Bool {
    guard let client else { return true }
    var place = place
    place.setTime(by: client.clock)
    let updated: SavedSet
    do {
      updated = try await client.withoutNetworkWait.reportPosition(
        id, seconds: place.seconds, savedAt: place.heardAt)
    } catch let error as OrbisError {
      return ListeningQueueStore.isRefusal(error)
    } catch {
      return true
    }
    guard self.client?.token == client.token, !Task.isCancelled else { return true }
    // A later place from another device is not known here while the Set is quiet, so the next resume
    // still finds it and moves there.
    if savedPosition?.setId == id, !place.isOlder(than: updated.place) || playbackWantsSound(for: id) {
      savedPosition = (id, updated.place)
    }
    if settled {
      await publish(updated)
    }
    return true
  }

  /// Where a paused Set should play from when another device saved a newer place since this one
  /// last knew the service's, or nil to play from where the player stands. It reads the Listening
  /// Queue, whose time the playback diagnostics keep, and the Set itself, for when a play of
  /// another Set took it out of the queue. Both go at once, because the resume waits only
  /// `resumeCheckWait`. A read that fails answers nil, so the Set still plays.
  /// The newer place becomes the known one only when the player still waits for this read: a
  /// resume that a pause dropped never moved the player, so the next resume must find the same
  /// newer place again.
  private func newerSavedPosition(
    of id: String, isCurrent: @MainActor () -> Bool
  ) async -> TimeInterval? {
    guard let client, savedPosition?.setId == id else { return nil }
    async let page = client.setPage(id)
    guard let loaded = try? await timed(client).listeningQueue() else { return nil }
    var held = loaded.entries.first { $0.id == id }
    if held == nil { held = try? await page.set }
    guard let set = held, isCurrent(), self.client?.token == client.token,
      audioPlayer.currentSetId == id, newestPlace(of: set)?.yields(to: set.place) == true
    else { return nil }
    savedPosition = (id, set.place)
    unsentPlaces[id] = nil
    return AudioPlayer.startPosition(
      set.resumePosition, duration: set.durationSeconds.map(TimeInterval.init))
  }

  /// Reads the library again without blanking it. A change the person did not make on this screen —
  /// a completion, a settled position — must not put a spinner where the list was.
  func refreshLibraryQuietly() async {
    async let rotation: Void = loadHeavyRotation()
    await readLibraryQuietly()
    await rotation
  }

  private func readLibraryQuietly() async {
    guard let client else { return }
    // A load already in flight will answer; taking its generation would leave its spinner up if
    // this refresh then failed or was cancelled.
    if case .loading = library { return }
    libraryGeneration += 1
    let generation = libraryGeneration
    let edits = libraryEdits
    let sets: [SavedSet]
    do {
      sets = try await client.library(playlistId: selectedPlaylistId)
    } catch {
      let error = error as? OrbisError ?? .unreachable
      if generation == libraryGeneration, error != .cancelled { libraryRefreshError = error }
      return
    }
    guard generation == libraryGeneration, !Task.isCancelled else { return }
    // A Set changed here while the read was out, and the read may be older than the change:
    // read again rather than put the old title or Tags back on screen.
    guard edits == libraryEdits else { return await readLibraryQuietly() }
    publishRead(sets)
  }

  /// Opens a collection on `place`'s stack, over whatever that stack showed.
  func openCollection(_ kind: CollectionKind, in place: Destination) {
    openedSets[place] = nil
    collectionFailure = nil
    openedCollection = OpenedCollection(kind: kind, place: place)
  }

  func openHeavyRotation(in place: Destination) {
    openCollection(.heavyRotation, in: place)
  }

  func closeCollection() {
    openedCollection = nil
    collectionFailure = nil
  }

  func collection(_ id: String) -> ListeningCollection? {
    collectionItems.first { $0.id == id }
  }

  /// The Sets a collection shows, as last read.
  func members(of kind: CollectionKind) -> Loadable<[SavedSet]> {
    switch kind {
    case .heavyRotation: rotationSets[rotationRange] ?? .idle
    case .saved(let id): collectionMembers[id] ?? .idle
    }
  }

  func loadMembers(of kind: CollectionKind) async {
    switch kind {
    case .heavyRotation: await loadRotation(rotationRange)
    case .saved(let id): await loadCollectionSets(id)
    }
  }

  func play(_ kind: CollectionKind, shuffled: Bool) async {
    switch kind {
    case .heavyRotation: await playHeavyRotation(rotationRange, shuffled: shuffled)
    case .saved(let id): await playCollection(id, shuffled: shuffled)
    }
  }

  func loadCollections() async {
    guard let client else { return }
    if case .loaded = collections {} else { collections = waiting(for: client) }
    let edits = collectionEdits
    do {
      let items = try await client.collections()
      guard self.client?.token == client.token, !Task.isCancelled else { return }
      // Older than a Collection saved or deleted here meanwhile, so it is read again.
      guard edits == collectionEdits else { return await loadCollections() }
      if collections != .loaded(items) { collections = .loaded(items) }
    } catch {
      guard self.client?.token == client.token else { return }
      if error is CancellationError || error as? OrbisError == .cancelled {
        if case .loading = collections { collections = .idle }
        return
      }
      if case .loaded = collections { return }
      collections = .failed((error as? OrbisError ?? .unreachable).failure(at: client.address))
    }
  }

  func loadCollectionSets(_ id: String) async {
    guard let client else { return }
    if case .loaded = collectionMembers[id] {} else { collectionMembers[id] = .loading }
    do {
      let sets = try await client.collectionSets(id)
      guard self.client?.token == client.token, !Task.isCancelled else { return }
      collectionMembers[id] = .loaded(sets)
    } catch {
      guard self.client?.token == client.token else { return }
      if error is CancellationError || error as? OrbisError == .cancelled {
        if case .loading = collectionMembers[id] { collectionMembers[id] = .idle }
        return
      }
      if case .loaded = collectionMembers[id] { return }
      collectionMembers[id] = .failed(
        (error as? OrbisError ?? .unreachable).failure(at: client.address))
    }
  }

  /// Saves a new Collection, or a new filter for one, and reads its Sets again. Nil when the
  /// service refused it; the refusal is in `collectionFailure`.
  func saveCollection(_ filter: CollectionFilter, id: String? = nil) async -> ListeningCollection? {
    guard let client else { return nil }
    isWorkingOnCollection = true
    collectionFailure = nil
    defer { isWorkingOnCollection = false }
    do {
      let saved =
        if let id {
          try await client.updateCollection(id, to: filter)
        } else {
          try await client.createCollection(filter)
        }
      guard self.client?.token == client.token else { return nil }
      collectionEdits += 1
      var items = collectionItems.filter { $0.id != saved.id }
      items.append(saved)
      items.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
      collections = .loaded(items)
      collectionMembers[saved.id] = nil
      return saved
    } catch {
      guard self.client?.token == client.token else { return nil }
      if error as? OrbisError == .cancelled { return nil }
      collectionFailure = (error as? OrbisError ?? .unreachable).failure(at: client.address)
      return nil
    }
  }

  func deleteCollection(_ id: String) async {
    guard let client else { return }
    isWorkingOnCollection = true
    collectionFailure = nil
    defer { isWorkingOnCollection = false }
    do {
      try await client.removeCollection(id)
      guard self.client?.token == client.token else { return }
      collectionEdits += 1
      collections = .loaded(collectionItems.filter { $0.id != id })
      collectionMembers[id] = nil
      if openedCollection?.kind == .saved(id) { closeCollection() }
    } catch {
      guard self.client?.token == client.token else { return }
      if error as? OrbisError == .cancelled { return }
      collectionFailure = (error as? OrbisError ?? .unreachable).failure(at: client.address)
    }
  }

  /// The creators of the Library's Sets, by name, for a Collection's creator filter.
  var libraryCreators: [(id: String, name: String)] {
    guard case .loaded(let sets) = library else { return [] }
    var names: [String: String] = [:]
    for set in sets {
      if let id = set.creatorId, let name = set.creator, names[id] == nil { names[id] = name }
    }
    return names.map { (id: $0.key, name: $0.value) }
      .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  /// Reads the collection for a range. A range already read keeps its Sets on screen while it
  /// reads again, and a failure replaces them only when there were none.
  func loadRotation(_ range: ListeningRange) async {
    guard let client else { return }
    if case .loaded = rotationSets[range] {} else { rotationSets[range] = .loading }
    do {
      let sets = try await client.heavyRotation(range)
      guard self.client?.token == client.token, !Task.isCancelled else { return }
      rotationSets[range] = .loaded(sets)
      if range == .month, sets != heavyRotation { heavyRotation = sets }
    } catch {
      guard self.client?.token == client.token else { return }
      if error is CancellationError || error as? OrbisError == .cancelled {
        if case .loading = rotationSets[range] { rotationSets[range] = .idle }
        return
      }
      if case .loaded = rotationSets[range] { return }
      let failure = (error as? OrbisError ?? .unreachable).failure(at: client.address)
      rotationSets[range] = .failed(failure)
    }
  }

  /// Reads the Heavy Rotation shelf again. A failed read keeps the shelf as it was: Home has no
  /// place to show an error for one shelf, and the next refresh tries again. An answer from a
  /// session that has since signed out is dropped, so it cannot fill another Person's Home.
  func loadHeavyRotation() async {
    guard let client else { return }
    let read = try? await client.heavyRotation()
    hasRotationFailed = read == nil
    guard let sets = read else { return }
    guard self.client?.token == client.token, !Task.isCancelled, sets != heavyRotation else {
      return
    }
    heavyRotation = sets
  }

  /// Counts the changes made to the loaded library here, for a quiet refresh to tell whether its
  /// answer is older than one of them.
  @ObservationIgnored private var libraryEdits = 0
  /// The same count for the Collections.
  @ObservationIgnored private var collectionEdits = 0

  /// What the mini player's button does. Pausing and resuming stay inside the player, because the
  /// Set is already the active one and pausing is part of the same Listen.
  func togglePlayback() {
    audioPlayer.togglePlayPause()
  }

  /// What a row's artwork control does: pauses or resumes the Set in the player, and starts
  /// any other. One entry point, so a row never has to know which it is pressing.
  func togglePlayback(_ id: String) {
    if pendingActivation?.setId == id {
      pendingActivation?.wantsSound.toggle()
      recordPendingActivation(.intentChanged)
      return
    }
    guard audioPlayer.currentSetId == id else {
      Task { await playSet(id) }
      return
    }
    supersedePendingActivation()
    togglePlayback()
  }

  /// Closes the reveal, leaving nothing behind when the person filed the Set and walked away.
  func closeReveal(with set: SavedSet? = nil) {
    guard let closed = set ?? reveal?.set else {
      reveal = nil
      revealFailure = nil
      return
    }
    reveal = nil
    revealFailure = nil
    fileConfirmation = "Filed “\(closed.title)”"
  }

  /// Swaps one Set in the loaded library for a newer copy of it. While the Library is
  /// showing one playlist, a Set that moved out of it leaves the list; keeping the row
  /// would say the move did nothing. Answers whether the loaded library took the change.
  @discardableResult
  private func replace(_ set: SavedSet) -> Bool {
    guard case .loaded(let sets) = library else { return false }
    libraryEdits += 1
    if let selectedPlaylistId, !set.playlistIds.contains(selectedPlaylistId) {
      library = .loaded(sets.filter { $0.id != set.id })
    } else {
      library = .loaded(sets.map { $0.id == set.id ? set : $0 })
    }
    return true
  }

  /// Publishes a Set the service accepted. A write that lands while the library is already being
  /// loaded has nothing to swap into, and the load in flight may have read the Set before the
  /// write, so the list is read again rather than the change being dropped.
  private func publish(_ set: SavedSet) async {
    guard !replace(set) else { return }
    if case .loading = library {
      await loadLibrary()
    }
  }

  // MARK: - One Set's page

  var openedSets: [Destination: String] = [:] {
    // The Sets opened from a Set's page go with it.
    didSet { setsAbove = setsAbove.filter { openedSets[$0.key] == oldValue[$0.key] } }
  }
  /// The Sets opened from the page of the tab's open Set, and from theirs, the last one on top.
  private(set) var setsAbove: [Destination: [String]] = [:]

  /// The mini player shows on every page while a Set is in the player. On the Mac it stands aside
  /// on that Set's own page, which has the seek bar.
  var showsMiniPlayer: Bool {
    guard let current = audioPlayer.currentSetId else { return false }
    #if os(macOS)
      return openedSetId != current
    #else
      return true
    #endif
  }

  /// The Set whose page is on top in the tab on screen. Setting it closes the pages above the first.
  var openedSetId: String? {
    get { setsAbove[destination]?.last ?? openedSets[destination] }
    set {
      setsAbove[destination] = nil
      openedSets[destination] = newValue
    }
  }

  /// The Set opened from the page that has `depth` Set pages under it.
  func setAbove(_ depth: Int, in place: Destination) -> String? {
    setsAbove[place]?.dropFirst(depth).first
  }

  func closeSets(above depth: Int, in place: Destination) {
    guard let above = setsAbove[place], above.count > depth else { return }
    setsAbove[place] = Array(above.prefix(depth))
  }

  /// What the last change from the page said. The Set stays where it is and the message stays
  /// in front of the person, who can try the same action again.
  var setFailure: OrbisFailure? {
    didSet {
      retryFailedPlay = nil
      failedPlaySetId = nil
    }
  }
  /// Asks again for the play `setFailure` tells of, or nil when it tells of something else or the
  /// service refused.
  private(set) var retryFailedPlay: (@MainActor () async -> Void)?
  /// The Set whose play `setFailure` tells of, when that play may be asked again.
  private var failedPlaySetId: String?
  /// Whether the mini player already tells of `setFailure`: it holds the Set that did not play, says
  /// why, and its Play button asks again.
  var miniPlayerTellsFailure: Bool {
    guard showsMiniPlayer, let failedPlaySetId, failedPlaySetId == audioPlayer.currentSetId,
      case .failed = audioPlayer.shownState
    else { return false }
    return true
  }
  var isWorkingOnSet = false

  func savedSet(_ id: String) -> SavedSet? {
    guard case .loaded(let sets) = library else { return nil }
    return sets.first { $0.id == id }
  }

  /// Whether the Library on screen lacks this Set, as it does one played from someone else's. Such
  /// a Set can be saved; it has no title, Tags or Playlists of this Person's to change.
  func isOutsideLibrary(_ id: String) -> Bool {
    guard case .loaded = library else { return false }
    return savedSet(id) == nil
  }

  /// Saves a Set from someone else's library to this one.
  func save(_ set: SavedSet) async {
    await change(set.id) { client in
      let saved: SavedSet
      do {
        saved = try await client.save(url: set.url)
      } catch OrbisError.duplicate {
        // Saved from another device since the Library was read.
        saved = try await client.setPage(set.id).set
      }
      guard self.client?.token == client.token else { throw OrbisError.cancelled }
      await insert(saved)
      return saved
    }
  }

  /// Sets played from someone else's library, which this library does not hold, so the player
  /// can still show what it plays.
  @ObservationIgnored private var visitedSets: [String: SavedSet] = [:]

  /// The Set in the player: this library's copy, or the one played from someone else's.
  var playingSet: SavedSet? {
    audioPlayer.currentSetId.flatMap { savedSet($0) ?? visitedSets[$0] }
  }

  /// Plays or pauses a Set from someone else's library, remembering it for the player.
  func togglePlayback(_ set: SavedSet) {
    if savedSet(set.id) == nil { visitedSets[set.id] = set }
    togglePlayback(set.id)
  }

  func openSet(_ id: String) {
    openedSetId = id
    prepareSetPage(id)
  }

  /// Opens a Set from the page of another, which stays under it with its place.
  func openSet(_ id: String, above depth: Int, in place: Destination) {
    setsAbove[place] = Array((setsAbove[place] ?? []).prefix(depth)) + [id]
    prepareSetPage(id)
  }

  private func prepareSetPage(_ id: String) {
    setFailure = nil
    // Asked for at the tap rather than when the page appears, so the Tracklist is usually in
    // before the page finishes zooming open, instead of pushing the page down once it lands.
    if let set = savedSet(id), followsTracklist(set) {
      startTracklistLoad(id)
    }
  }

  // MARK: - An Orbis Link

  /// An Orbis Link the app was asked to open (ADR 0023), and what is known of the Set it names.
  struct OpenedLink: Equatable {
    let setId: String
    var state: State

    enum State: Equatable {
      /// The device is signed out. The Set opens once sign-in completes.
      case awaitingSignIn
      /// The Set's page is open and waits for the Library, or the shared facts, to say what it
      /// shows.
      case opening
      /// The Set is outside this Library: its shared facts, with Save.
      case shared(SharedSet)
      /// The service knows no Set by this id.
      case unavailable
      case failed(OrbisFailure)
    }
  }

  var openedLink: OpenedLink?

  /// Opens a link the system handed the app: an Approval link, an Orbis Link, or a Join Link. Any
  /// other address is ignored.
  func open(_ url: URL) async {
    // What a link opens is a page, sheet or notice under Now Playing, so the player makes way.
    isNowPlayingOpen = false
    if let code = ApprovalLink.code(in: url) {
      await openApproval(code)
    } else if let id = OrbisLink.setId(in: url) {
      await openLinkedSet(id)
    } else if let passcode = JoinLink.passcode(in: url) {
      await openJoinLink(passcode)
    }
  }

  // MARK: - A Join Link

  /// A signed-out device opens Join Your Group with the link's passcode in place, so the
  /// username is all it asks for. A signed-in one has no one to join as, and says who it is.
  private func openJoinLink(_ passcode: String) async {
    guard let client else {
      signInFailure = nil
      refusedCode = nil
      joinPasscode = passcode
      return
    }
    let username = try? await client.me().username
    guard self.client?.token == client.token else { return }
    linkNotice = username.map { "You are already signed in as \($0)." } ?? "You are already signed in."
  }

  /// Opens the Set an Orbis Link names. A Set in the Library opens its own page. Whether it is in
  /// the Library is decided only once the Library has arrived.
  private func openLinkedSet(_ id: String) async {
    guard isConfigured else {
      openedLink = OpenedLink(setId: id, state: .awaitingSignIn)
      return
    }
    showLinkedSet(id)
    switch library {
    case .idle: await loadLibrary()
    case .loaded:
      // The copy this device kept cannot say that a Set is outside the Library.
      if !hasReadLibrary, savedSet(id) == nil { await readLibraryQuietly() }
      await readOpenedLink()
    // The load in flight, or the page's own retry, reads the link when the Library arrives.
    case .loading, .failed: break
    }
  }

  private func showLinkedSet(_ id: String) {
    openedLink = OpenedLink(setId: id, state: .opening)
    // People holds no Set pages, so a link opened there opens on Home.
    if destination == .people { destination = .home }
    openSet(id)
  }

  func retryOpenedLink() async {
    guard let link = openedLink, link.state != .awaitingSignIn else { return }
    openedLink?.state = .opening
    await readOpenedLink()
  }

  /// With the Library loaded, a saved Set needs nothing more: its page shows it. Any other Set's
  /// page shows the shared facts.
  private func readOpenedLink() async {
    guard let client, let link = openedLink, link.state == .opening, case .loaded = library else {
      return
    }
    guard savedSet(link.setId) == nil else {
      openedLink = nil
      return
    }
    let state: OpenedLink.State
    do {
      state = .shared(try await client.sharedSet(link.setId))
    } catch OrbisError.server(status: 404, _) {
      state = .unavailable
    } catch {
      state = .failed((error as? OrbisError ?? .unreachable).failure(at: client.address))
    }
    // A newer link, or a sign-out, replaced this one while it was read.
    guard openedLink == link else { return }
    openedLink?.state = state
  }

  /// Saves the linked Set's Source Link through the same request as filing, and the page becomes
  /// the Set's own.
  func saveOpenedLink() async {
    guard let client, let link = openedLink, case .shared(let shared) = link.state else { return }
    isWorkingOnSet = true
    setFailure = nil
    defer { isWorkingOnSet = false }
    do {
      let saved = try await client.save(url: shared.url)
      guard self.client?.token == client.token else { return }
      await insert(saved)
      if openedLink == link { openedLink = nil }
      // One Set exists per Source Link, so the id is the link's; a page on any other id would
      // say the Set is gone.
      if saved.id != link.setId { openSet(saved.id) }
    } catch OrbisError.duplicate {
      // Saved from another device since the page opened, so the Library is read again.
      guard openedLink == link else { return }
      openedLink?.state = .opening
      await readLibraryQuietly()
      await readOpenedLink()
    } catch {
      setFailure = (error as? OrbisError ?? .unreachable).failure(at: client.address)
    }
  }

  func closeSet() {
    setFailure = nil
    openedSetId = nil
  }

  /// Takes the destination on screen back to its first page: the Set, Playlist, or Person open in
  /// it closes.
  func returnToRoot() {
    closeSet()
    if playlistPlace == destination { closePlaylist() }
    if destination == .people { peopleRootRequests += 1 }
  }

  /// Runs one change from the page. Every path reports through `setError`, so a refusal is
  /// readable where the action was taken and nothing disappears before it is understood.
  private func change(
    _ id: String, _ work: (OrbisClient) async throws -> SavedSet
  ) async {
    guard let client else { return }
    isWorkingOnSet = true
    setFailure = nil
    defer { isWorkingOnSet = false }
    do {
      await publish(try await work(client))
    } catch OrbisError.cancelled {
      return
    } catch let error as OrbisError {
      setFailure = error.failure(at: client.address)
    } catch {
      setFailure = OrbisError.unreachable.failure(at: client.address)
    }
  }

  func rename(_ id: String, to title: String) async {
    let trimmed = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    guard !trimmed.isEmpty, trimmed != savedSet(id)?.title else { return }
    await change(id) { try await $0.updateTitle(id, title: trimmed) }
  }

  /// The Set a whole-list change starts from. A Tags or Playlists change sends the full list, so
  /// one built on the copy this device kept would take back what another device changed since: the
  /// library is read first, and a failed read refuses the change.
  private func setToChange(_ id: String) async -> SavedSet? {
    if copies != nil, !hasReadLibrary {
      setFailure = nil
      await readLibraryQuietly()
      guard hasReadLibrary else {
        setFailure = (libraryRefreshError ?? .unreachable).failure(at: serviceAddress)
        return nil
      }
    }
    return savedSet(id)
  }

  func replaceTags(_ id: String, with chosen: [String]) async {
    let before = savedSet(id)?.tags ?? []
    guard chosen != before, let current = await setToChange(id)?.tags else { return }
    // The person chose from the Tags on screen, so what they added and removed goes onto the
    // service's Tags when those differ.
    let tags =
      current == before
      ? chosen
      : current.filter { chosen.contains($0) || !before.contains($0) }
        + chosen.filter { !before.contains($0) && !current.contains($0) }
    await change(id) { try await $0.updateTags(id, tags: tags) }
    guard setFailure == nil, !Task.isCancelled else { return }
    rememberTags(tags.filter { !before.contains($0) })
  }

  /// Puts one Tag on every one of these Sets, or takes it off. The service changes one Set's
  /// Tags at a time, so each Set is its own write, and the first refusal stops the rest and
  /// stays on screen the way a single change's does.
  func setTag(_ tag: String, on ids: [String], to included: Bool) async {
    guard let tag = TagInput.normalize(tag) else { return }
    for id in ids {
      guard let current = await setToChange(id)?.tags else {
        guard setFailure == nil else { return }
        continue
      }
      let wanted = included ? TagInput.adding(tag, to: current) : current.filter { $0 != tag }
      guard wanted != current else { continue }
      await change(id) { try await $0.updateTags(id, tags: wanted) }
      guard setFailure == nil, !Task.isCancelled else { return }
    }
    if included { rememberTags([tag]) }
  }

  /// Moves a Set to a Playlist, or out of every one. Orbis holds a Set in one Playlist, so
  /// choosing another is a move rather than a second membership.
  func move(_ id: String, to playlistId: String?) async {
    let wanted = playlistId.map { [$0] } ?? []
    guard wanted != savedSet(id)?.playlistIds else { return }
    await change(id) { try await $0.updatePlaylists(id, playlistIds: wanted) }
  }

  /// The changes to who is in which Playlist that wait for the one being made. Each sends a whole
  /// list built on what the service holds, so two at once would undo each other.
  @ObservationIgnored private var waitingMemberChanges: [CheckedContinuation<Void, Never>] = []
  @ObservationIgnored private var isChangingMembers = false

  private func inTurn(_ change: () async -> Void) async {
    if isChangingMembers {
      await withCheckedContinuation { waitingMemberChanges.append($0) }
    }
    isChangingMembers = true
    await change()
    if waitingMemberChanges.isEmpty {
      isChangingMembers = false
    } else {
      waitingMemberChanges.removeFirst().resume()
    }
  }

  /// Puts a Set in a Playlist or takes it out. The service takes the Set's whole list of Playlists,
  /// so the list is read first: one from memory can name a Playlist the Set left, or one deleted.
  func setMembership(_ id: String, in playlistId: String, _ included: Bool) async {
    guard !isOutsideLibrary(id) else {
      setFailure = OrbisFailure(
        title: "Not in your Library",
        message: "Save this Set to your Library first, then add it to a playlist.",
        symbol: "text.badge.plus", isRetryable: false, address: serviceAddress.absoluteString)
      return
    }
    await inTurn {
      await change(id) { client in
        let current = try await client.setPage(id).set
        guard current.playlistIds.contains(playlistId) != included else { return current }
        var wanted = current.playlistIds.filter { $0 != playlistId }
        if included { wanted.append(playlistId) }
        return try await client.updatePlaylists(id, playlistIds: wanted)
      }
      guard setFailure == nil else { return }
      await refreshPlaylistsQuietly()
    }
  }

  /// Puts a Set in a Playlist, or takes it out when it is already there. Answers whether the Set
  /// went in, which is when the Add to Playlist sheet remembers the Playlist and closes.
  func choosePlaylist(_ playlistId: String, for setId: String, isMember: Bool) async -> Bool {
    await setMembership(setId, in: playlistId, !isMember)
    return setFailure == nil && !isMember
  }

  /// Makes a Playlist and puts the Set in it first. Answers the Playlist once the Set is in it.
  func createPlaylist(named name: String, adding setId: String) async -> Playlist? {
    guard let created = await createPlaylist(named: name, opening: false) else { return nil }
    await setMembership(setId, in: created.id, true)
    return setFailure == nil ? created : nil
  }

  func refreshPlaylistsQuietly() async {
    guard let client else { return }
    playlistGeneration += 1
    let generation = playlistGeneration
    guard let items = try? await client.playlists(),
      generation == playlistGeneration, !Task.isCancelled
    else { return }
    playlists = .loaded(items)
  }

  /// Closes the pages of a Set that is gone. One that lay under another goes too, so Back never
  /// lands on it.
  private func closePages(of id: String) {
    for (place, first) in openedSets {
      let pages = [first] + (setsAbove[place] ?? [])
      guard pages.contains(id) else { continue }
      let left = pages.filter { $0 != id }
      setFailure = nil
      openedSets[place] = left.first
      setsAbove[place] = left.count > 1 ? Array(left.dropFirst()) : nil
    }
  }

  func nameAgain(_ id: String) async {
    await change(id) { try await $0.retryMetadata(id) }
  }

  func remove(_ id: String) async {
    guard let client else { return }
    isWorkingOnSet = true
    setFailure = nil
    defer { isWorkingOnSet = false }
    let request = enqueueQueueMutation { try await client.deleteSet(id) }
    do {
      let removed = try await request.value
      AudioCache.remove(setId: removed.id)
      guard self.client?.token == client.token, !Task.isCancelled else { return }
      if case .loaded(let sets) = library {
        libraryEdits += 1
        library = .loaded(sets.filter { $0.id != removed.id })
      }
      // Nor may a Playlist opened next show it from what it held last time.
      lastPlaylistMembers = lastPlaylistMembers.mapValues { $0.filter { $0.id != removed.id } }
      closePages(of: removed.id)
      // Its audio goes with it, so the player lets it go rather than play on with no Set.
      if audioPlayer.currentSetId == removed.id {
        audioPlayer.stop()
        stopReportingPosition()
      }
      // A removed Set leaves the queue with it, so the queue is read again rather than patched.
      await loadQueue()
    } catch OrbisError.cancelled {
      return
    } catch let error as OrbisError {
      guard self.client?.token == client.token, !Task.isCancelled else { return }
      setFailure = error.failure(at: client.address)
    } catch {
      guard self.client?.token == client.token, !Task.isCancelled else { return }
      setFailure = OrbisError.unreachable.failure(at: client.address)
    }
  }

  /// The playlists a sidebar offers. A failure keeps its reason and a retry, because an
  /// empty section reads as "no playlists" and sends a person relaunching the app instead
  /// of trying again where the answer belongs.
  func loadPlaylists() async {
    guard let client else { return }
    playlistGeneration += 1
    let generation = playlistGeneration
    // Playlists already on screen stay while they reload after an edit, so an open Playlist's
    // page is not torn down and rebuilt, and a failed reload leaves them as they were.
    let isShowing = if case .loaded = playlists { true } else { false }
    if !isShowing { playlists = waiting(for: client) }
    do {
      let items = try await client.playlists()
      // Forget clears the sidebar too, so an answer already out cannot put the old service's
      // Playlists back into a device that no longer holds it.
      guard generation == playlistGeneration, !Task.isCancelled else { return }
      if playlists != .loaded(items) { playlists = .loaded(items) }
    } catch OrbisError.cancelled {
      guard generation == playlistGeneration, !isShowing else { return }
      playlists = .idle
    } catch let error as OrbisError {
      guard generation == playlistGeneration, !isShowing else { return }
      playlists = .failed(error.failure(at: client.address))
    } catch {
      guard generation == playlistGeneration, !isShowing else { return }
      playlists = .failed(OrbisError.unreachable.failure(at: client.address))
    }
  }

  func selectPlaylist(_ id: String?) async {
    guard selectedPlaylistId != id else { return }
    selectedPlaylistId = id
    await loadLibrary()
  }

  /// The Playlist whose ordered members the Playlists destination is showing.
  var openedPlaylistId: String?

  /// The ordered Sets in the opened Playlist, loaded apart from the Library filter so a tab
  /// change does not disturb what another screen is showing.
  var playlistMembers: Loadable<[SavedSet]> = .idle {
    didSet {
      if case .loaded(let sets) = playlistMembers, let id = openedPlaylistId {
        lastPlaylistMembers[id] = sets
      }
    }
  }
  /// The members each Playlist had when last loaded, so a page opens on them while it refreshes
  /// rather than zooming open on a placeholder.
  @ObservationIgnored private var lastPlaylistMembers: [String: [SavedSet]] = [:] {
    didSet {
      let ids = lastPlaylistMembers.mapValues { $0.map(\.id) }
      keep { $0.playlistMembers = ($0.playlistMembers ?? [:]).merging(ids) { $1 } }
      refreshPlaylistCovers()
    }
  }
  /// Why the last read of the opened Playlist failed while older members stayed on screen.
  private var playlistRefreshError: OrbisError?
  /// Counts the member changes the service took, so a read that left before one never undoes it.
  @ObservationIgnored private var playlistMemberEdits = 0

  /// The members a Playlist last had, in this run or in the copy this device kept.
  func lastMembers(_ id: String) -> [SavedSet]? {
    lastPlaylistMembers[id] ?? kept.members(ofPlaylist: id)
  }

  /// What the last Playlist change refused, kept where the action was taken.
  var playlistFailure: OrbisFailure?
  var isWorkingOnPlaylist = false

  func playlist(_ id: String) -> Playlist? {
    playlistItems.first { $0.id == id }
  }

  /// The destination whose stack the open Playlist's page is pushed on. Home pushes a Playlist on
  /// its own stack on a phone, so Back returns to Home.
  var playlistPlace: Destination = .playlists

  func openPlaylist(_ id: String, in place: Destination = .playlists) {
    playlistFailure = nil
    // A page left open from the last Playlist must not be the first thing this one shows.
    openedSets[place] = nil
    // One Playlist is open at a time. The tab that loses it loses the Set pushed on it too, or
    // that Set would land on the tab's first page with Back skipping the Playlist.
    if playlistPlace != place, openedPlaylistId != nil { openedSets[playlistPlace] = nil }
    playlistPlace = place
    openedPlaylistId = id
    playlistRefreshError = nil
    playlistMembers = lastMembers(id).map(Loadable.loaded) ?? .idle
  }

  /// Goes to a Playlist's own page from anywhere: Home's folders, the sidebar, or Search.
  func showPlaylist(_ id: String) {
    destination = .playlists
    openPlaylist(id)
  }

  /// Loads every Playlist's members that are not yet in memory, one Playlist after another, so
  /// a folder opens on its Sets and their artwork rather than on a placeholder.
  func prefetchPlaylistMembers() async {
    guard let client else { return }
    for playlist in playlistItems where lastPlaylistMembers[playlist.id] == nil {
      guard !Task.isCancelled else { return }
      guard let sets = try? await client.library(playlistId: playlist.id) else { continue }
      // Signed out, or the Playlist was opened and read fresher while this read was out.
      guard self.client?.token == client.token else { return }
      guard lastPlaylistMembers[playlist.id] == nil else { continue }
      lastPlaylistMembers[playlist.id] = sets
      await ArtworkPrefetch.load(sets.prefix(6).compactMap { SetPresentation.row($0).artwork })
    }
  }

  func closePlaylist() {
    playlistFailure = nil
    openedPlaylistId = nil
    playlistRefreshError = nil
    playlistMembers = .idle
  }

  /// Reads the opened Playlist's members. Those already on screen stay until the answer arrives,
  /// and stay when the read fails.
  func loadPlaylistMembers(_ id: String) async {
    guard let client else { return }
    if case .loaded = playlistMembers {} else { playlistMembers = waiting(for: client) }
    let edits = playlistMemberEdits
    do {
      let sets = try await client.library(playlistId: id)
      guard openedPlaylistId == id, !Task.isCancelled, edits == playlistMemberEdits else { return }
      playlistRefreshError = nil
      playlistMembers = .loaded(sets)
    } catch OrbisError.cancelled {
      return
    } catch {
      guard openedPlaylistId == id else { return }
      let error = error as? OrbisError ?? .unreachable
      if case .loaded = playlistMembers {
        playlistRefreshError = error
      } else {
        playlistMembers = .failed(error.failure(at: client.address))
      }
    }
  }

  /// A Playlist's members, in Playlist order, read without touching `playlistMembers`, so the car
  /// can open a Playlist while the phone shows another. When the read fails, it is the members last
  /// known.
  func playlistSets(_ id: String) async -> Loadable<[SavedSet]> {
    guard let client else { return .idle }
    do {
      let sets = try await client.library(playlistId: id)
      guard self.client?.token == client.token else { return .idle }
      lastPlaylistMembers[id] = sets
      return .loaded(sets)
    } catch {
      guard self.client?.token == client.token else { return .idle }
      if let sets = lastMembers(id) { return .loaded(sets) }
      return .failed((error as? OrbisError ?? .unreachable).failure(at: client.address))
    }
  }

  private func playlistChange(_ work: (OrbisClient) async throws -> Void) async {
    guard let client else { return }
    isWorkingOnPlaylist = true
    playlistFailure = nil
    defer { isWorkingOnPlaylist = false }
    do {
      try await work(client)
    } catch OrbisError.cancelled {
      return
    } catch let error as OrbisError {
      playlistFailure = error.failure(at: client.address)
    } catch {
      playlistFailure = OrbisError.unreachable.failure(at: client.address)
    }
  }

  func createPlaylist(named name: String, opening: Bool = true) async -> Playlist? {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard let client else { return nil }
    isWorkingOnPlaylist = true
    playlistFailure = nil
    defer { isWorkingOnPlaylist = false }
    do {
      let created = try await client.createPlaylist(name: trimmed)
      guard opening else {
        await refreshPlaylistsQuietly()
        return created
      }
      await loadPlaylists()
      openPlaylist(created.id)
      await loadPlaylistMembers(created.id)
      return created
    } catch OrbisError.cancelled {
      return nil
    } catch let error as OrbisError {
      playlistFailure = error.failure(at: client.address)
      return nil
    } catch {
      playlistFailure = OrbisError.unreachable.failure(at: client.address)
      return nil
    }
  }

  func renamePlaylist(_ id: String, to name: String) async {
    let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
    guard !trimmed.isEmpty, trimmed != playlist(id)?.name else { return }
    await playlistChange { client in
      _ = try await client.renamePlaylist(id, name: trimmed)
      await loadPlaylists()
      if selectedPlaylistId == id {
        await loadLibrary()
      }
      if openedPlaylistId == id {
        await loadPlaylistMembers(id)
      }
    }
  }

  func deletePlaylist(_ id: String) async {
    await inTurn {
      await playlistChange { client in
        _ = try await client.deletePlaylist(id)
        if selectedPlaylistId == id {
          selectedPlaylistId = nil
          await loadLibrary()
        }
        refreshLibraryAfterPlaylistChange(playlistId: id, sets: [])
        if openedPlaylistId == id {
          closePlaylist()
        }
        await loadPlaylists()
      }
    }
  }

  /// Sends a Playlist's whole member list. One built on the members on screen would take back what
  /// changed since they were read, so they are read again first, and a failed read refuses the
  /// change. A page closed meanwhile does not stop it.
  func replacePlaylistMembers(_ playlistId: String, with chosen: [String]) async {
    guard case .loaded(let shown) = playlistMembers, openedPlaylistId == playlistId else {
      return
    }
    let before = shown.map(\.id)
    guard chosen != before else { return }
    await inTurn {
      await playlistChange { client in
        let read = try await client.library(playlistId: playlistId)
        let current = read.map(\.id)
        // The person's order, without what was removed since and with what was added.
        let setIds =
          chosen.filter { current.contains($0) || !before.contains($0) }
          + current.filter { !before.contains($0) && !chosen.contains($0) }
        let sets =
          try await setIds == current
          ? read : client.setPlaylistMembers(playlistId, setIds: setIds)
        guard self.client?.token == client.token else { return }
        playlistMemberEdits += 1
        if openedPlaylistId == playlistId {
          playlistRefreshError = nil
          playlistMembers = .loaded(sets)
        } else {
          lastPlaylistMembers[playlistId] = sets
        }
        await loadPlaylists()
        refreshLibraryAfterPlaylistChange(playlistId: playlistId, sets: sets)
      }
    }
  }

  func addSetToPlaylist(_ playlistId: String, setId: String) async {
    guard case .loaded(let current) = playlistMembers, openedPlaylistId == playlistId else {
      return
    }
    guard !current.contains(where: { $0.id == setId }) else { return }
    await replacePlaylistMembers(playlistId, with: current.map(\.id) + [setId])
  }

  func removeSetFromPlaylist(_ playlistId: String, setId: String) async {
    guard case .loaded(let current) = playlistMembers, openedPlaylistId == playlistId else {
      return
    }
    await replacePlaylistMembers(
      playlistId, with: current.filter { $0.id != setId }.map(\.id))
  }

  func movePlaylistMembers(
    _ playlistId: String, from source: IndexSet, to destination: Int
  ) async {
    guard case .loaded(let current) = playlistMembers, openedPlaylistId == playlistId else {
      return
    }
    var ids = current.map(\.id)
    ids.move(fromOffsets: source, toOffset: destination)
    await replacePlaylistMembers(playlistId, with: ids)
  }

  /// Gives the Library the Sets a Playlist now has, and takes the Playlist off those that left it.
  private func refreshLibraryAfterPlaylistChange(playlistId: String, sets: [SavedSet]) {
    libraryEdits += 1
    if selectedPlaylistId == playlistId {
      library = .loaded(sets)
      return
    }
    guard case .loaded(let librarySets) = library else { return }
    let returned = Dictionary(uniqueKeysWithValues: sets.map { ($0.id, $0) })
    library = .loaded(
      librarySets.map { set in
        if let member = returned[set.id] { return member }
        guard set.playlistIds.contains(playlistId) else { return set }
        var left = set
        left.playlistIds.removeAll { $0 == playlistId }
        return left
      })
  }

  /// Whether the service was asked for the words in the field, or needs no asking.
  var hasAskedSearch: Bool {
    searchResultsFor == trimmedSearchQuery && searchReach != .device
  }

  /// One line for results that lack what only the service could find, or nil.
  var searchNotice: String? {
    guard case .loaded = search else { return nil }
    let isCut = searchReach == .failed || (searchReach == .asking && network?.path == .offline)
    return isCut ? "Could not search the rest of your library" : nil
  }

  /// Read again only for a library that changed; comparing the same array costs nothing.
  @ObservationIgnored private var librarySearch = LibrarySearch([])

  private var trimmedSearchQuery: String {
    searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Shows what the loaded library holds for the words in the field, with no request, so every key
  /// press has its answer. When it holds nothing, the screen waits for `runSearch`.
  func searchDevice() {
    let query = trimmedSearchQuery
    guard !query.isEmpty, query != searchResultsFor else { return }
    // The Tags come from the library already loaded, so a Tag search asks the service nothing.
    let isTagQuery = SetPresentation.isTagQuery(query)
    var found: [SavedSet] = []
    if !isTagQuery, case .loaded(let sets) = library {
      if librarySearch.library != sets { librarySearch = LibrarySearch(sets) }
      found = librarySearch.sets(query)
    }
    guard isTagQuery || !found.isEmpty else { return }
    searchGeneration += 1
    searchReach = isTagQuery ? .service : .device
    searchResultsFor = query
    search = .loaded(found)
  }

  func runSearch() async {
    guard let client else { return }
    let query = trimmedSearchQuery
    guard !query.isEmpty else {
      clearSearch()
      return
    }
    searchDevice()
    guard !SetPresentation.isTagQuery(query) else {
      refreshCueMatches()
      return
    }
    searchGeneration += 1
    let generation = searchGeneration
    let isShowing = if case .loaded = search { searchResultsFor == query } else { false }
    searchReach = .asking
    searchResultsFor = query
    refreshCueMatches()
    if !isShowing { search = cueMatches.isEmpty ? waiting(for: client) : .loaded([]) }

    let answer: Result<[SavedSet], OrbisError>
    do {
      answer = .success(try await client.library(query: query))
    } catch {
      answer = .failure(error as? OrbisError ?? .unreachable)
    }
    guard generation == searchGeneration else { return }
    let shown: [SavedSet]? = if case .loaded(let sets) = search { sets } else { nil }
    switch answer {
    case .success(let sets) where !Task.isCancelled:
      searchReach = .service
      search = .loaded(LibrarySearch.merge(sets, into: shown ?? [], for: query))
    case .success, .failure(.cancelled):
      // The page went away or the typing went on. What is on screen stays, and the page asks again
      // when it is back.
      searchReach = .device
    case .failure(let error):
      searchReach = .failed
      if shown == nil { search = .failed(error.failure(at: client.address)) }
    }
  }

  /// Tracks inside the library's Tracklists whose title or artist holds the submitted query, with
  /// the Set each plays in. Only Tracklists this device has loaded are read, so
  /// `loadTracklistsForSearch` runs first. Held rather than derived on demand, because the scan
  /// reads every cue and the results body renders on every change of the player.
  private(set) var cueMatches: [CueMatch] = []

  private func refreshCueMatches() {
    let query = (searchResultsFor ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty, case .loaded(let sets) = library else {
      if !cueMatches.isEmpty { cueMatches = [] }
      return
    }
    cueMatches = sets.flatMap { set in
      (tracklists[set.id]?.cues ?? [])
        .filter {
          $0.title.localizedCaseInsensitiveContains(query)
            || $0.artist.localizedCaseInsensitiveContains(query)
        }
        .map { CueMatch(set: set, cue: $0) }
    }
  }

  /// Reads every ready Tracklist the device has not loaded yet, a few at a time, so Search can
  /// look inside them. One read per Set and no polling: a pending Tracklist has nothing to match.
  func loadTracklistsForSearch() async {
    guard case .loaded(let sets) = library else { return }
    await loadTracklists(sets)
  }

  /// Fetches the ready Tracklists of `sets` not yet in memory, four at a time, so a page opened
  /// from them shows its Tracklist from the first frame.
  func loadTracklists(_ sets: [SavedSet]) async {
    guard let client else { return }
    let missing = sets.filter { $0.tracklistState == .ready && tracklists[$0.id] == nil }.map(\.id)
    await withTaskGroup(of: (String, Tracklist?).self) { group in
      var pending = missing[...]
      for _ in 0..<4 {
        guard let id = pending.popFirst() else { break }
        group.addTask { (id, try? await client.tracklist(id)) }
      }
      while let (id, tracklist) = await group.next() {
        if let tracklist { tracklists[id] = tracklist }
        if let next = pending.popFirst() {
          group.addTask { (next, try? await client.tracklist(next)) }
        }
      }
    }
  }

  /// Empties the search: the field, the results, and the name they answer to go together. A
  /// cleared field cannot leave a heading naming results that are no longer on screen, and the
  /// screen returns to the state it shows before anything was typed rather than waiting on a
  /// request that was never sent.
  func clearSearch() {
    searchGeneration += 1
    searchQuery = ""
    search = .idle
    searchResultsFor = nil
  }
}

/// What Now Playing shows beside or in place of the player's artwork.
enum NowPlayingPanel: String, Hashable, CaseIterable, Identifiable {
  case tracklist = "Tracklist"
  case upNext = "Up Next"

  var id: Self { self }
}

/// A collection the app can open: Heavy Rotation over its chosen range, or a saved Collection.
enum CollectionKind: Hashable, Sendable {
  case heavyRotation
  case saved(String)
}

/// The collection open on one destination's stack.
struct OpenedCollection: Equatable {
  let kind: CollectionKind
  let place: Destination
}

enum Destination: String, CaseIterable, Identifiable, Hashable {
  case home = "Home"
  case library = "Library"
  case playlists = "Playlists"
  case people = "People"
  case search = "Search"

  /// Identity is the destination itself, so a list binding can select the case directly.
  var id: Self { self }

  /// The Mac sidebar lists Search first, apart from the other destinations.
  static var shellCases: [Destination] {
    allCases.filter { $0 != .search }
  }

  var symbol: String {
    switch self {
    case .home: "house"
    case .library: "music.note.list"
    case .playlists: "rectangle.stack"
    case .people: "person.2"
    case .search: "magnifyingglass"
    }
  }
}

/// A track found inside a Set's Tracklist.
struct CueMatch: Identifiable {
  let set: SavedSet
  let cue: Cue
  var id: String { "\(set.id)-\(cue.position)" }
}
