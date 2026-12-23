import Foundation
import OrbisKit

/// What a search finds in the library this device holds. The rules are the service's own
/// (`searchSets` in `apps/server/src/library.ts`), so its answer moves no row this device found.
/// This device adds a Person's own Tags, which the service does not search.
///
/// The names are read once for each library, so a key press only compares them.
struct LibrarySearch {
  let library: [SavedSet]
  /// The names of each Set, without case, as one run of bytes: comparing bytes is what the service
  /// does, and it is fast enough for thousands of Sets at each key press.
  private let names: [[UInt8]]
  /// Each tag once, with the places of its Sets in the library.
  private let autoTags: [(words: [String], places: [Int])]
  private let ownTags: [String: [Int]]

  init(_ library: [SavedSet]) {
    self.library = library
    names = library.map { set in
      let names = [set.title, set.cleanTitle, set.artistLine, set.creator, set.url]
      // No typed words hold a zero, so none match across two names.
      return Array(names.compactMap(\.self).joined(separator: "\0").lowercased().utf8)
    }
    var autoTags: [String: [Int]] = [:]
    var ownTags: [String: [Int]] = [:]
    for (place, set) in library.enumerated() {
      for tag in set.autoTags { autoTags[tag.name, default: []].append(place) }
      for tag in set.tags { ownTags[tag, default: []].append(place) }
    }
    self.autoTags = autoTags.map { (Self.words(of: $0.key), $0.value) }
    self.ownTags = ownTags
  }

  /// The Sets named so first, then those an Automatic Tag finds, then those a Tag of the Person's
  /// own finds, each in the library's order.
  func sets(_ query: String) -> [SavedSet] {
    let wanted = Array(
      query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().utf8)
    guard !wanted.isEmpty else { return [] }
    let named = names.indices.filter { Self.holds(names[$0], wanted) }
    let spoken = Self.words(of: query).joined(separator: " ")
    let tagged = autoTags.filter { Self.answers($0.words, spoken) }.flatMap(\.places)
    let own = ownTags.filter { Self.holds($0.key, query) }.flatMap(\.value)
    var found = Set<Int>()
    return [named, tagged.sorted(), own.sorted()].joined()
      .filter { found.insert($0).inserted }.map { library[$0] }
  }

  /// The service's answer laid over the rows on screen. A row it holds too keeps its place, with the
  /// service's copy of the Set, and the Sets only it found follow. A row it left out goes, unless
  /// one of the Person's own Tags found it.
  static func merge(
    _ answer: [SavedSet], into shown: [SavedSet], for query: String
  ) -> [SavedSet] {
    var added = Dictionary(answer.map { ($0.id, $0) }) { first, _ in first }
    let kept = shown.compactMap { set in
      added.removeValue(forKey: set.id)
        ?? (set.tags.contains { holds($0, query) } ? set : nil)
    }
    return kept + answer.filter { added[$0.id] != nil }
  }

  private static func holds(_ names: [UInt8], _ wanted: [UInt8]) -> Bool {
    memmem(names, names.count, wanted, wanted.count) != nil
  }

  /// The same rule as the Tags a search offers above its results.
  private static func holds(_ tag: String, _ query: String) -> Bool {
    !SetPresentation.tagsMatching(query, in: [tag]).isEmpty
  }

  /// `answersSearch` on the service: "house" finds "Deep house" and not "Warehouse".
  private static func answers(_ words: [String], _ spoken: String) -> Bool {
    !spoken.isEmpty
      && words.indices.contains { words[$0...].joined(separator: " ").hasPrefix(spoken) }
  }

  /// `wordsOf` on the service: without case, accents, ligatures, styled letters or punctuation, and
  /// with "&" as the word it stands for.
  private static func words(of text: String) -> [String] {
    let letters = text.replacingOccurrences(of: "&", with: " and ")
      .decomposedStringWithCompatibilityMapping.unicodeScalars
      .filter { !(0x300...0x36F).contains($0.value) }
    return String(letters).precomposedStringWithCanonicalMapping.lowercased()
      .replacingOccurrences(of: "æ", with: "ae")
      .replacingOccurrences(of: "œ", with: "oe")
      .components(separatedBy: CharacterSet.alphanumerics.inverted)
      .filter { !$0.isEmpty }
  }
}
