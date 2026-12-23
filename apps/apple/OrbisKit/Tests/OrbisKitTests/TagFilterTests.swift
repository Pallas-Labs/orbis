import Testing

@testable import OrbisKit

/// The filter's rules, over random Libraries and choices. Each property runs one case per seed from
/// a fixed range, so a failure names the seed that reproduces it on any machine.
///
/// Ways it could fail:
/// - A second tag of one facet narrows the list, or a tag of another facet widens it.
/// - A typed Tag stops narrowing.
/// - A count promises Sets the list then does not show.
/// - A tag on one Set is offered, or a chosen one is not and can no longer be taken out.
/// - Tags move under the finger as others are chosen.
struct TagFilterTests {
  private typealias Random = QueuePropertyTests.SeededGenerator

  static let seeds: ClosedRange<UInt64> = 1...200

  private static func tag(_ facet: AutoTagFacet, _ index: Int) -> AutoTag {
    AutoTag(
      id: "\(facet)-\(index)", facet: facet, name: "\(facet) \(index)", state: .applied,
      origin: .init(rawValue: "title"))
  }

  private static func set(_ id: Int, tags: [String] = [], autoTags: [AutoTag] = []) -> SavedSet {
    SavedSet(
      id: "\(id)", url: "https://www.youtube.com/watch?v=abcdefghijk", title: "Set \(id)",
      source: .youtube, tags: tags, createdAt: "2026-01-01T00:00:00.000Z", releasedAt: nil,
      creator: id.isMultiple(of: 3) ? "Ada" : "Grace", artworkUrl: nil, artworkLargeUrl: nil,
      durationSeconds: nil, metadataState: "enriched", downloadState: "none", playlistIds: [],
      playbackPositionSeconds: 0, listenCount: 0, finishCount: 0, lastListenedAt: nil,
      autoTags: autoTags)
  }

  private static func choice(_ tag: AutoTag) -> TagFilter.Choice {
    .init(id: tag.id, facet: tag.facet, name: tag.name)
  }

  /// Three facets of four tags each, so choices often share a facet and often clash.
  private static let vocabulary = [AutoTagFacet.sound, .vibe, .artist].flatMap { facet in
    (0..<4).map { tag(facet, $0) }
  }
  private static let typed = ["live", "vinyl", "classic"]

  private static func library(_ random: inout Random) -> [SavedSet] {
    (0..<Int.random(in: 0...12, using: &random)).map { id in
      set(
        id, tags: typed.filter { _ in Int.random(in: 0..<2, using: &random) == 0 },
        autoTags: vocabulary.filter { _ in Int.random(in: 0..<3, using: &random) == 0 })
    }
  }

  private static func filter(_ random: inout Random) -> TagFilter {
    var filter = TagFilter(tags: typed.filter { _ in Int.random(in: 0..<4, using: &random) == 0 })
    for _ in 0..<Int.random(in: 0...4, using: &random) {
      filter.toggle(choice(vocabulary.randomElement(using: &random)!))
    }
    return filter
  }

  @Test(arguments: TagFilterTests.seeds)
  func aSetShowsWhenItCarriesEveryTypedTagAndOneChoiceOfEachFacet(seed: UInt64) {
    var random = Random(seed: seed)
    let filter = Self.filter(&random)
    for set in Self.library(&random) {
      let carried = Set(set.autoTags.map(\.id))
      let expected =
        Set(filter.tags).isSubset(of: set.tags)
        && AutoTagFacet.allCases.allSatisfy { facet in
          let chosen = filter.choices.filter { $0.facet == facet }.map(\.id)
          return chosen.isEmpty || !carried.isDisjoint(with: chosen)
        }
      #expect(filter.admits(set) == expected)
    }
  }

  @Test(arguments: TagFilterTests.seeds)
  func aCountIsTheListItsTagWouldShow(seed: UInt64) {
    var random = Random(seed: seed)
    let library = Self.library(&random)
    let filter = Self.filter(&random)
    let byAda = { (set: SavedSet) in set.creator == "Ada" }
    let options = filter.options(in: library, where: byAda)

    for option in options.offered {
      var alone = TagFilter(tags: filter.tags)
      for other in filter.choices where other.facet != option.choice.facet { alone.toggle(other) }
      alone.toggle(option.choice)
      #expect(option.matchCount == library.count { byAda($0) && alone.admits($0) })
      #expect(option.setCount == library.count { $0.autoTags.map(\.id).contains(option.id) })
    }
    for tag in Self.typed {
      var narrowed = filter
      narrowed.tags.append(tag)
      let shown = library.count { byAda($0) && narrowed.admits($0) }
      #expect(options.tagCounts[tag, default: 0] == shown)
    }
  }

  @Test(arguments: TagFilterTests.seeds)
  func offersEveryUsefulTagInAnOrderThatChoicesDoNotChange(seed: UInt64) {
    var random = Random(seed: seed)
    let library = Self.library(&random)
    let filter = Self.filter(&random)
    let offered = filter.options(in: library).offered
    let unfiltered = TagFilter().options(in: library).offered

    #expect(unfiltered.allSatisfy { $0.setCount > 1 })
    #expect(offered.filter { $0.setCount > 1 }.map(\.id) == unfiltered.map(\.id))
    #expect(Set(filter.choices.map(\.id)).isSubset(of: offered.map(\.id)))
    for facet in AutoTagFacet.allCases {
      let common = unfiltered.filter { $0.choice.facet == facet }.map(\.isCommon)
      #expect(common == common.filter { !$0 } + common.filter { $0 })
    }
  }

  @Test func aTagOnFourSetsInTenOrMoreComesLastInItsFacet() {
    let library = (0..<10).map { id in
      Self.set(
        id,
        autoTags: [Self.tag(.sound, 1)] + (id < 4 ? [Self.tag(.sound, 0)] : [])
          + (id < 3 ? [Self.tag(.sound, 2)] : []) + (id < 2 ? [Self.tag(.sound, 3)] : []))
    }
    let offered = TagFilter().options(in: library).offered
    #expect(offered.map(\.id) == ["sound-2", "sound-3", "sound-1", "sound-0"])
    #expect(offered.map(\.isCommon) == [false, false, true, true])
  }

  @Test func startsWithTheMostUsedVibesThenSounds() {
    // Ten tags in each facet, on two to eleven of 40 Sets, and one vibe on every Set.
    let library = (0..<40).map { id in
      Self.set(
        id,
        autoTags: AutoTagFacet.allCases.flatMap { facet in
          (0..<10).filter { id < $0 + 2 }.map { Self.tag(facet, $0) }
        } + [Self.tag(.vibe, 99)])
    }
    let starters = TagFilter().options(in: library).starters
    #expect(
      starters.map(\.id)
        == (5..<10).reversed().map { "vibe-\($0)" } + (5..<10).reversed().map { "sound-\($0)" })

    let soundsOnly = library.map { set in
      Self.set(Int(set.id)!, autoTags: set.autoTags.filter { $0.facet == .sound })
    }
    #expect(TagFilter().options(in: soundsOnly).starters.count == 10)
    // The least used tags are on two and three Sets.
    let lists = TagFilter().options(in: library).leading(each: 10, atLeast: 4)
    #expect(lists.map(\.setCount).min() == 4)
  }

  @Test func theirOwnTagsFollowTheVibesTheMostUsedFirst() {
    let vibe = AutoTag(
      id: "nightdrive", facet: .vibe, name: "Night drive", state: .applied,
      origin: .init(rawValue: "title"))
    let library = [
      Self.set(1, tags: ["crate", "night DRIVE"], autoTags: [vibe]),
      Self.set(2, tags: ["warmup", "crate"], autoTags: [vibe]),
      Self.set(3, tags: ["closing"]),
    ]
    let options = TagFilter().options(in: library)
    let vibes = options.offered.filter { $0.choice.facet == .vibe }
    #expect(vibes.map(\.id) == ["nightdrive"])
    #expect(options.ownTags(after: vibes) == ["crate", "closing", "warmup"])
    #expect(
      options.ownTags(after: []) == ["crate", "closing", "night DRIVE", "warmup"],
      "only a vibe in the row hides a Tag")
  }

  @Test func theStrongestTagsAreTheBestOfEachFacetInTurn() {
    let tags = [
      Self.tag(.sound, 0), Self.tag(.sound, 1), Self.tag(.vibe, 0), Self.tag(.vibe, 1),
      Self.tag(.vibe, 2),
    ]
    #expect(AutoTag.strongest(tags, limit: 3).map(\.id) == ["vibe-0", "sound-0", "vibe-1"])
    #expect(AutoTag.strongest(tags, limit: 9).count == 5)
    #expect(AutoTag.strongest([], limit: 3).isEmpty)
  }

  @Test func aSecondToggleTakesAChoiceOut() {
    var filter = TagFilter(tags: ["live"])
    let garage = Self.choice(Self.tag(.sound, 0))
    let renamed = TagFilter.Choice(id: garage.id, facet: .sound, name: "UKG")
    filter.toggle(garage)
    #expect(filter.isChosen(garage.id))
    filter.toggle(renamed)
    #expect(filter == TagFilter(tags: ["live"]))
  }
}
