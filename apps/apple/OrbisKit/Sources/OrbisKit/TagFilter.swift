import Foundation

/// Which Sets a choice of tags shows, and what each tag would show.
///
/// The choices stand in groups: each facet of Automatic Tags is one, and each Tag a Person typed is
/// one of its own, because it has no facet. A Set matches a group when it carries any tag chosen
/// there, and the filter admits a Set that matches every group. So typed Tags narrow as they always
/// have, and a second tag of one facet widens.
public struct TagFilter: Equatable, Sendable {
  /// An Automatic Tag chosen here. It keeps its name, so a choice the Library no longer holds can
  /// still be shown and taken out.
  public struct Choice: Identifiable, Hashable, Sendable {
    public let id: String
    public let facet: AutoTagFacet
    public let name: String

    public init(_ tag: AutoTag) { self.init(id: tag.id, facet: tag.facet, name: tag.name) }

    public init(id: String, facet: AutoTagFacet, name: String) {
      self.id = id
      self.facet = facet
      self.name = name
    }
  }

  /// The Tags a Person typed, each of which a Set must carry.
  public var tags: [String]
  /// The Automatic Tags, in the order they were chosen.
  public private(set) var choices: [Choice] = []

  public init(tags: [String] = [], choices: [Choice] = []) {
    self.tags = tags
    self.choices = choices
  }

  public var isEmpty: Bool { tags.isEmpty && choices.isEmpty }

  public func isChosen(_ id: String) -> Bool { choices.contains { $0.id == id } }

  /// Adds an Automatic Tag, or takes it out when it is chosen already.
  public mutating func toggle(_ choice: Choice) {
    if isChosen(choice.id) {
      choices.removeAll { $0.id == choice.id }
    } else {
      choices.append(choice)
    }
  }

  public func admits(_ set: SavedSet) -> Bool { reach(of: set, in: idsByFacet) == .shown }

  // MARK: What each tag would show

  /// One Automatic Tag to offer, with its counts.
  public struct Option: Identifiable, Equatable, Sendable {
    public let choice: Choice
    /// The Sets of the whole Library that carry it.
    public let setCount: Int
    /// The Sets that carry it among those the other groups leave: what this tag shows by itself in
    /// its facet.
    public let matchCount: Int
    /// Whether so many Sets carry it that choosing it says little.
    public let isCommon: Bool

    public var id: String { choice.id }
  }

  public struct Options: Equatable, Sendable {
    /// Nothing to offer, before a Library has arrived.
    public static let none = Options(offered: [], tagCounts: [:])

    /// The Automatic Tags in facet order, the most used first in each and the common ones last. The
    /// order comes from the whole Library, so no tag moves as others are chosen.
    public let offered: [Option]
    /// How many Sets the list shows with each typed Tag added to the filter.
    public let tagCounts: [String: Int]
  }

  /// What to offer for `library`. A tag that one Set has is left out unless it is chosen. `admits`
  /// is what else narrows the list, such as a creator.
  public func options(
    in library: [SavedSet], where admits: (SavedSet) -> Bool = { _ in true }
  ) -> Options {
    let ids = idsByFacet
    var known = Dictionary(choices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var setCounts: [String: Int] = [:]
    var matchCounts: [String: Int] = [:]
    var tagCounts: [String: Int] = [:]
    for set in library {
      let reach = admits(set) ? reach(of: set, in: ids) : .hidden
      for tag in set.autoTags {
        known[tag.id] = Choice(id: tag.id, facet: tag.facet, name: tag.name)
        setCounts[tag.id, default: 0] += 1
        if reach == .shown || reach == .hiddenBy(tag.facet) { matchCounts[tag.id, default: 0] += 1 }
      }
      if reach == .shown {
        for tag in Set(set.tags) { tagCounts[tag, default: 0] += 1 }
      }
    }
    let offered = known.values.compactMap { choice -> Option? in
      let setCount = setCounts[choice.id, default: 0]
      guard setCount > 1 || isChosen(choice.id) else { return nil }
      return Option(
        choice: choice, setCount: setCount, matchCount: matchCounts[choice.id, default: 0],
        isCommon: Double(setCount) >= Self.commonShare * Double(library.count))
    }
    return Options(offered: offered.sorted { $0.rank < $1.rank }, tagCounts: tagCounts)
  }

  /// The share of the Library from which a tag counts as common: near half the Sets carry it.
  static let commonShare = 0.4

  /// How near a Set is to the list: on it, one facet away, or further.
  private enum Reach: Equatable {
    case shown
    case hiddenBy(AutoTagFacet)
    case hidden
  }

  private var idsByFacet: [AutoTagFacet: Set<String>] {
    Dictionary(grouping: choices, by: \.facet).mapValues { Set($0.map(\.id)) }
  }

  private func reach(of set: SavedSet, in ids: [AutoTagFacet: Set<String>]) -> Reach {
    guard tags.allSatisfy(set.tags.contains) else { return .hidden }
    let missing = ids.filter { _, chosen in !set.autoTags.contains { chosen.contains($0.id) } }.keys
    guard let facet = missing.first else { return .shown }
    return missing.count == 1 ? .hiddenBy(facet) : .hidden
  }
}

extension TagFilter.Option {
  fileprivate var rank: (Int, Int, Int, String, String) {
    (
      AutoTagFacet.allCases.firstIndex(of: choice.facet) ?? 0, isCommon ? 1 : 0, -setCount,
      choice.name, id
    )
  }
}

extension TagFilter.Options {
  /// The few tags to start a filter with.
  public var starters: [TagFilter.Option] { leading(each: 5) }

  /// The Person's own Tags to stand after `vibes` in one row, the most used first. A Tag with the
  /// name of a vibe in the row is left out, because the two would read as the same button.
  public func ownTags(after vibes: [TagFilter.Option]) -> [String] {
    tagCounts.keys
      .filter { tag in
        !vibes.contains {
          $0.choice.name.compare(tag, options: [.caseInsensitive, .diacriticInsensitive])
            == .orderedSame
        }
      }
      .sorted { left, right in
        let (more, fewer) = (tagCounts[left, default: 0], tagCounts[right, default: 0])
        return more == fewer ? left < right : more > fewer
      }
  }

  /// The `each` most used vibes, then as many sounds: how a Set feels comes before what it is. A
  /// common tag is never one of them, nor one on fewer Sets than `atLeast`. When there are too few
  /// vibes, or too few sounds, the other fills the places.
  public func leading(each: Int, atLeast: Int = 2) -> [TagFilter.Option] {
    let useful = offered.filter { !$0.isCommon && $0.setCount >= atLeast }
    let vibes = useful.filter { $0.choice.facet == .vibe }
    let sounds = useful.filter { $0.choice.facet == .sound }
    let vibeShare = max(each, 2 * each - sounds.count)
    let soundShare = max(each, 2 * each - vibes.count)
    return Array(vibes.prefix(vibeShare)) + Array(sounds.prefix(soundShare))
  }
}
