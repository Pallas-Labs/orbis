import Foundation

/// What an Automatic Tag says about a Set (ADR 0025), in the order the app lists facets:
/// how a Set feels comes before what it is.
public enum AutoTagFacet: String, Codable, CaseIterable, Hashable, Sendable {
  case vibe, sound, scene, artist, series, kind, tempo
}

/// A label Orbis gives a Set by itself. Mirrors `AutoTag` in packages/contracts.
public struct AutoTag: Identifiable, Codable, Hashable, Sendable {
  /// `applied` had enough evidence and `suggested` waits for a decision; the other two are decisions.
  public enum State: String, Codable, Hashable, Sendable {
    case applied, suggested, accepted, rejected
  }

  /// Where the tag came from, in the service's word, so a word this build does not know is kept.
  public struct Origin: RawRepresentable, Codable, Hashable, Sendable {
    /// The reader's own Playlists gave it: only they see it, and they decide on it. The Host decides
    /// on every other tag.
    public static let playlists = Origin(rawValue: "playlists")

    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
  }

  public let id: String
  public let facet: AutoTagFacet
  public let name: String
  public let state: State
  public let origin: Origin
}

extension AutoTag {
  /// The best tag of each facet, then the next best of each, up to `limit`: the service ranks tags
  /// only within a facet.
  public static func strongest(_ tags: [AutoTag], limit: Int) -> [AutoTag] {
    let ranked = AutoTagFacet.allCases.flatMap { facet in
      tags.filter { $0.facet == facet }.enumerated().map { (rank: $0.offset, tag: $0.element) }
    }
    let rounds = Set(ranked.map(\.rank)).sorted()
    let inTurn = rounds.flatMap { round in ranked.filter { $0.rank == round }.map(\.tag) }
    return Array(inTurn.prefix(limit))
  }
}

/// The word on a suggested or applied tag. `undecided` takes an earlier one back.
public enum AutoTagDecision: String, Encodable, Sendable {
  case accepted, rejected, undecided
}

struct DecideAutoTagsRequest: Encodable {
  struct Decision: Encodable {
    let id: String
    let state: AutoTagDecision
  }

  let decisions: [Decision]
}

/// One thing Orbis believes about an artist or a series, for the Host to check.
public struct AutoTagFact: Decodable, Equatable, Sendable {
  public enum Relation: String, Codable, Sendable {
    /// The subject is known for the tag `name`.
    case plays
    /// `name` is another spelling of the subject.
    case spelled
    /// `name` is someone else.
    case isNot = "is-not"
  }

  public struct Subject: Decodable, Hashable, Identifiable, Sendable {
    public let id: String
    public let facet: AutoTagFacet
    public let name: String
  }

  public let subject: Subject
  public let relation: Relation
  public let name: String
  /// The links that support it.
  public let sources: [String]
  /// The Sets in the Library that carry the subject.
  public let setCount: Int
}

/// Facts nobody has checked, those of the most common subjects first. `total` counts them all.
public struct AutoTagFactList: Decodable, Equatable, Sendable {
  enum CodingKeys: String, CodingKey {
    case facts, total
  }

  public let facts: [AutoTagFact]
  public let total: Int

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    facts = try values.decodeKnown(AutoTagFact.self, forKey: .facts)
    total = try values.decode(Int.self, forKey: .total)
  }
}

struct CheckFactRequest: Encodable {
  enum Verdict: String, Encodable {
    case right, wrong
  }

  let name: String
  let relation: AutoTagFact.Relation
  let verdict: Verdict
}

extension KeyedDecodingContainer {
  /// The items this build can read, and none when the service predates the field. A facet or a state
  /// that a newer service adds must not make the whole Library unreadable.
  func decodeKnown<Item: Decodable>(_ type: Item.Type, forKey key: Key) throws -> [Item] {
    try decodeIfPresent([Known<Item>].self, forKey: key)?.compactMap(\.item) ?? []
  }
}

private struct Known<Item: Decodable>: Decodable {
  let item: Item?

  init(from decoder: any Decoder) throws { item = try? Item(from: decoder) }
}
