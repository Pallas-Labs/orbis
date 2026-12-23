import Foundation

/// Finds what a person named out loud. Siri writes down what it heard, so case, accents and
/// punctuation count for nothing, and the words around a name may come with it.
enum SpokenName {
  /// One thing a person can name.
  struct Candidate<Item> {
    let item: Item
    /// The names that are the whole name, such as the title on screen.
    let titles: [String]
    /// Other words that help to find it, such as who plays.
    var others: [String] = []
  }

  /// Words that belong to the request and not to the name.
  private static let fillers: Set<String> = ["play", "by", "in", "on", "from", "orbis"]

  /// The items whose whole name was said, or else those that hold every word that was said. More
  /// than one is a question for the person, which the system asks.
  static func matches<Item>(_ spoken: String, in candidates: [Candidate<Item>]) -> [Item] {
    let said = words(spoken)
    let found = matches(said, in: candidates)
    guard found.isEmpty else { return found }
    return matches(said.filter { !fillers.contains($0) }, in: candidates)
  }

  private static func matches<Item>(_ said: [String], in candidates: [Candidate<Item>]) -> [Item] {
    guard !said.isEmpty else { return [] }
    let named = candidates.filter { $0.titles.contains { words($0) == said } }
    guard named.isEmpty else { return named.map(\.item) }
    return candidates.filter { candidate in
      let held = (candidate.titles + candidate.others).flatMap(words)
      return said.allSatisfy { word in held.contains { $0.hasPrefix(word) } }
    }.map(\.item)
  }

  private static func words(_ text: String) -> [String] {
    text.filter { $0 != "'" && $0 != "’" }
      .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
      .split { !$0.isLetter && !$0.isNumber }
      .map(String.init)
  }
}
