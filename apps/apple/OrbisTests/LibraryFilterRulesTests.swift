import Testing

@testable import Orbis
@testable import OrbisKit

/// The filter's rules on the value alone, with no model, client, or store.
struct LibraryFilterRulesTests {
  private func set(
    id: String, tags: [String] = [], autoTags: [AutoTag] = [], artwork: String? = nil,
    creator: String? = nil, creatorId: String? = nil,
    createdAt: String = "2026-01-01T00:00:00.000Z"
  ) -> SavedSet {
    SavedSet(
      id: id,
      url: "https://www.youtube.com/watch?v=abcdefghijk",
      title: "Set \(id)",
      source: .youtube,
      tags: tags,
      createdAt: createdAt,
      releasedAt: nil,
      creator: creator,
      creatorId: creatorId,
      artworkUrl: artwork,
      artworkLargeUrl: nil,
      durationSeconds: nil,
      metadataState: "enriched",
      downloadState: "none",
      playlistIds: [],
      playbackPositionSeconds: 0,
      listenCount: 0,
      finishCount: 0,
      lastListenedAt: nil,
      autoTags: autoTags
    )
  }

  private func tag(_ facet: AutoTagFacet, _ name: String) -> AutoTag {
    AutoTag(id: name, facet: facet, name: name, state: .applied, origin: .init(rawValue: "title"))
  }

  @Test func automaticTagsReplaceTheFilterAndClearWithIt() {
    let garage = tag(.sound, "UK garage")
    let library: Loadable<[SavedSet]> = .loaded([
      set(id: "1", tags: ["live"], autoTags: [garage]), set(id: "2", tags: ["live"]),
    ])
    var filter = LibraryFilter()
    filter.toggle("live")
    filter.show([garage, tag(.sound, "Bassline"), tag(.vibe, "Dark")].map(TagFilter.Choice.init))
    #expect(filter.summary == "Dark · UK garage or Bassline")
    #expect(filter.isFiltering)
    #expect(visibleIds(filter.derive(from: library)) == [])
    filter.show([TagFilter.Choice(garage)])
    #expect(visibleIds(filter.derive(from: library)) == ["1"])
    filter.clear()
    #expect(!filter.isFiltering)
  }

  @MainActor @Test func aSetPageAsksAboutTheBestSuggestionOfEachFacetFirst() {
    let suggested = [
      tag(.sound, "House"), tag(.sound, "Techno"), tag(.vibe, "Dark"), tag(.vibe, "Rave"),
      tag(.vibe, "Euphoric"),
    ]
    #expect(SetTagLine.firstAsked(suggested).map(\.name) == ["Dark", "House", "Rave"])
    #expect(SetTagLine.firstAsked(Array(suggested.prefix(1))).map(\.name) == ["House"])
  }

  @Test func theCarListsVibesThenSoundsThatThreeSetsShare() {
    let dark = tag(.vibe, "Dark")
    let house = tag(.sound, "House")
    let rare = tag(.sound, "Donk")
    let sets = (0..<10).map { id in
      set(
        id: "\(id)", autoTags: (id < 3 ? [house, dark] : []) + (id < 2 ? [rare] : []),
        artwork: "https://example.com/\(id).jpg")
    }
    let lists = CarPlayCatalog.tagLists(of: sets)
    #expect(lists.map(\.name) == ["Dark", "House"])
    #expect(lists.first?.sets.map(\.id) == ["0", "1", "2"])
    #expect(lists.map { $0.artwork?.lastPathComponent } == ["0.jpg", "1.jpg"])
  }

  private func visibleIds(_ derived: LibraryFilter.Derived) -> [String]? {
    guard case .loaded(let sets) = derived.visibleSets else { return nil }
    return sets.map(\.id)
  }

  @Test func aLibraryNotLoadedDerivesNothing() {
    var filter = LibraryFilter(recentTags: ["techno"])
    filter.toggle("techno")
    let derived = filter.derive(from: .loading)
    #expect(derived == LibraryFilter.Derived(visibleSets: .loading))
  }

  @Test func everyActiveTagMustBeOnTheSet() {
    let library: Loadable<[SavedSet]> = .loaded([
      set(id: "1", tags: ["techno"]),
      set(id: "2", tags: ["ambient"]),
      set(id: "3", tags: ["techno", "live"]),
    ])
    var filter = LibraryFilter()
    #expect(visibleIds(filter.derive(from: library)) == ["1", "2", "3"])

    filter.toggle("techno")
    #expect(visibleIds(filter.derive(from: library)) == ["1", "3"])
    filter.toggle("live")
    #expect(visibleIds(filter.derive(from: library)) == ["3"])
    filter.toggle("techno")
    #expect(filter.activeTags == ["live"])
    #expect(visibleIds(filter.derive(from: library)) == ["3"])
  }

  @Test func tagsAreCountedAndRecentOnesComeFirst() {
    let library: Loadable<[SavedSet]> = .loaded([
      set(id: "1", tags: ["techno", "live"], createdAt: "2026-03-01T00:00:00.000Z"),
      set(id: "2", tags: ["ambient"], createdAt: "2026-02-01T00:00:00.000Z"),
      set(id: "3", tags: ["techno"], createdAt: "2026-01-01T00:00:00.000Z"),
    ])
    let derived = LibraryFilter(recentTags: ["ambient"]).derive(from: library)
    #expect(derived.tagCounts == ["techno": 2, "live": 1, "ambient": 1])
    #expect(derived.availableTags.first == "ambient")
    #expect(Set(derived.availableTags) == ["techno", "live", "ambient"])
  }

  @Test func aCreatorMatchesOnIdThenOnName() {
    let library: Loadable<[SavedSet]> = .loaded([
      set(id: "1", creator: "Old Name", creatorId: "UC1"),
      set(id: "2", creator: "New Name", creatorId: "UC1"),
      set(id: "3", creator: "New Name", creatorId: "UC2"),
      set(id: "4", creator: "New Name"),
    ])
    var filter = LibraryFilter()
    filter.activeCreator = CreatorFilter(id: "UC1", name: "Old Name")
    #expect(filter.isFiltering)
    #expect(visibleIds(filter.derive(from: library)) == ["1", "2"])

    filter.activeCreator = CreatorFilter(id: nil, name: "New Name")
    #expect(visibleIds(filter.derive(from: library)) == ["2", "3", "4"])
  }

  @Test func showingTagsReplacesTheCreatorAndClearDropsBoth() {
    var filter = LibraryFilter()
    filter.activeCreator = CreatorFilter(id: nil, name: "Someone")
    filter.show(tags: ["techno", "live"])
    #expect(filter.activeTags == ["techno", "live"])
    #expect(filter.activeCreator == nil)

    filter.activeCreator = CreatorFilter(id: nil, name: "Someone")
    filter.clear()
    #expect(!filter.isFiltering)
    #expect(filter.recentTagFilters == [["techno", "live"]])
  }

  @Test func aFilterBuiltOneTagAtATimeLeavesOneRecentEntry() {
    var filter = LibraryFilter()
    filter.toggle("techno")
    filter.toggle("live")
    #expect(filter.recentTagFilters == [["techno", "live"]])

    // Taking a Tag out is not a new filter.
    filter.toggle("live")
    #expect(filter.recentTagFilters == [["techno", "live"]])

    filter.show(tags: ["ambient"])
    filter.show(tags: ["techno", "live"])
    #expect(filter.recentTagFilters == [["techno", "live"], ["ambient"]])
  }

  @Test func recentFiltersKeepTheLastFour() {
    var filter = LibraryFilter()
    for tag in ["a", "b", "c", "d", "e"] { filter.show(tags: [tag]) }
    #expect(filter.recentTagFilters == [["e"], ["d"], ["c"], ["b"]])
  }

  @Test func tagsJustAddedGoToTheFrontOfTheRecentOnes() {
    var filter = LibraryFilter(recentTags: ["old", "techno"])
    filter.rememberTags(["techno", "live"])
    #expect(filter.recentTags == ["live", "techno", "old"])

    filter.rememberTags([])
    #expect(filter.recentTags == ["live", "techno", "old"])

    filter.rememberTags((1...25).map { "t\($0)" })
    #expect(filter.recentTags.count == LibraryFilter.recentTagLimit)
    #expect(filter.recentTags.first == "t25")
  }

  @Test func forgettingRecentsKeepsTheActiveFilter() {
    var filter = LibraryFilter(recentTags: ["techno"], recentTagFilters: [["techno"]])
    filter.toggle("live")
    filter.forgetRecents()
    #expect(filter.recentTags.isEmpty)
    #expect(filter.recentTagFilters.isEmpty)
    #expect(filter.activeTags == ["live"])
  }
}
