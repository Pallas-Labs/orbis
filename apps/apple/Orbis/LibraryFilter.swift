import Foundation
import OrbisKit

/// What the Library is filtered by, and the recent Tags and filters that order and fill the
/// filter row. A value, so the rules hold without a model, a client, or a store: `AppModel`
/// keeps one, writes the recent ones to the device, and shows what `derive(from:)` returns.
struct LibraryFilter: Equatable {
  /// The Tags the Library is filtered by, typed and automatic, and which Sets they admit.
  private(set) var tags = TagFilter()

  /// The Tags a Person typed that the Library is filtered by, in the order they were chosen.
  var activeTags: [String] {
    get { tags.tags }
    set { tags.tags = newValue }
  }

  /// The creator the Library is filtered by, set from a Set's page. It matches on the provider's
  /// creator id when both sides have one, because names change and collide, and on the name
  /// otherwise, so a Set saved before the service read its details still belongs to its creator.
  var activeCreator: CreatorFilter?

  /// The Tags this device last put on a Set, newest first, and the last Tag filters it applied.
  /// Kept on the device, like recent searches: they are this person's habits here, not part of
  /// the library.
  private(set) var recentTags: [String] = []
  private(set) var recentTagFilters: [[String]] = []

  static let recentTagLimit = 20
  static let recentTagFilterLimit = 4

  init(recentTags: [String] = [], recentTagFilters: [[String]] = []) {
    self.recentTags = recentTags
    self.recentTagFilters = recentTagFilters
  }

  var isFiltering: Bool { !tags.isEmpty || activeCreator != nil }

  /// Adds a Tag to the filter, or takes it out when the filter already holds it.
  mutating func toggle(_ tag: String) {
    if activeTags.contains(tag) {
      activeTags.removeAll { $0 == tag }
    } else {
      activeTags.append(tag)
      rememberFilter(activeTags)
    }
  }

  /// Adds an Automatic Tag to the filter, or takes it out when it is chosen already.
  mutating func toggle(_ choice: TagFilter.Choice) { tags.toggle(choice) }

  /// Filters by every one of these Tags and no creator, as a Tag or a recent filter asks.
  mutating func show(tags: [String]) {
    self.tags = TagFilter(tags: tags)
    rememberFilter(tags)
    activeCreator = nil
  }

  /// Filters by these Automatic Tags and nothing else, as a tag on a Set's page asks.
  mutating func show(_ choices: [TagFilter.Choice]) {
    tags = TagFilter(choices: choices)
    activeCreator = nil
  }

  /// The chosen Tags in words: "house and live · Night drive · UK garage or Breakbeat".
  var summary: String {
    let typed = activeTags.isEmpty ? [] : [activeTags.formatted(.list(type: .and))]
    let automatic = AutoTagFacet.allCases.compactMap { facet -> String? in
      let names = tags.choices.filter { $0.facet == facet }.map(\.name)
      return names.isEmpty ? nil : names.formatted(.list(type: .or))
    }
    return (typed + automatic).joined(separator: " · ")
  }

  mutating func clear() {
    tags = TagFilter()
    activeCreator = nil
  }

  /// Drops the recent Tags and filters, which are the last Person's habits, not this device's.
  mutating func forgetRecents() {
    recentTags = []
    recentTagFilters = []
  }

  /// Puts a filter at the front of the recent ones. A filter built one Tag at a time replaces
  /// the narrower one it grew from, so building "techno and live" leaves one entry, not two.
  private mutating func rememberFilter(_ tags: [String]) {
    guard !tags.isEmpty else { return }
    var kept = recentTagFilters.filter { $0 != tags }
    if let latest = kept.first, Set(latest).isStrictSubset(of: tags) {
      kept.removeFirst()
    }
    recentTagFilters = Array(([tags] + kept).prefix(Self.recentTagFilterLimit))
  }

  /// Puts Tags just added to a Set at the front of the recent ones.
  mutating func rememberTags(_ tags: [String]) {
    guard !tags.isEmpty else { return }
    let used = Array(tags.reversed())
    recentTags = Array(
      (used + recentTags.filter { !used.contains($0) }).prefix(Self.recentTagLimit))
  }

  /// What the Library shows for this filter.
  struct Derived: Equatable {
    /// Every tag in the loaded library, in a stable order, so the filter row does not reshuffle
    /// between loads. Derived from the Sets rather than fetched, because the Library already
    /// holds all of them.
    var availableTags: [String] = []
    var tagCounts: [String: Int] = [:]
    /// The Automatic Tags to offer, and what each tag, typed or automatic, would show.
    var options = TagFilter.Options.none
    /// The Sets the filter admits. Unfiltered, it is the library itself.
    var visibleSets: Loadable<[SavedSet]> = .idle
  }

  func derive(from library: Loadable<[SavedSet]>) -> Derived {
    guard case .loaded(let sets) = library else { return Derived(visibleSets: library) }
    return Derived(
      availableTags: SetPresentation.orderedTags(sets, recent: recentTags),
      tagCounts: SetPresentation.tagCounts(sets),
      options: tags.options(in: sets) { activeCreator?.admits($0) ?? true },
      visibleSets: .loaded(
        sets.filter { set in
          tags.admits(set) && (activeCreator?.admits(set) ?? true)
        }))
  }
}

/// The orders the Library offers. Newest is the order the service returns, grouped by day.
enum LibrarySort: String, CaseIterable, Identifiable {
  case newest = "Newest"
  case title = "Title"
  case longest = "Longest"

  var id: Self { self }

  func ordered(_ sets: [SavedSet]) -> [SavedSet] {
    switch self {
    case .newest: sets
    case .title:
      sets.sorted {
        $0.shownName.title.localizedStandardCompare($1.shownName.title) == .orderedAscending
      }
    case .longest: sets.sorted { ($0.durationSeconds ?? 0) > ($1.durationSeconds ?? 0) }
    }
  }
}

/// One creator, as the Library filters by it.
struct CreatorFilter: Hashable {
  let id: String?
  let name: String

  func admits(_ set: SavedSet) -> Bool {
    if let id, let setId = set.creatorId { return id == setId }
    return set.creator == name
  }
}

extension AutoTagFacet {
  /// The facet as a heading and as VoiceOver names it.
  var title: String {
    switch self {
    case .vibe: "Vibe"
    case .sound: "Sound"
    case .scene: "Scene"
    case .artist: "Artist"
    case .series: "Series"
    case .kind: "Kind"
    case .tempo: "Tempo"
    }
  }
}
