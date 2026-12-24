/// The two lines that name a Set on every screen.
public struct SetName: Hashable, Sendable {
  public let title: String
  /// Who plays: the artist line under a clean title, or the source's creator.
  public let byline: String?
}

extension SavedSet {
  /// The two lines that name this Set on screen. Read these, never `title` and `creator`, wherever
  /// a Set is named; those two stay for the source's own words and for who uploaded it.
  ///
  /// They are the clean title over its artist line (ADR 0026), or `title` and `creator` when either
  /// line is missing or a Person wrote the title.
  public var shownName: SetName {
    guard !titleEditedByUser, let cleanTitle, !cleanTitle.isEmpty, let artistLine,
      !artistLine.isEmpty
    else { return SetName(title: title, byline: creator) }
    return SetName(title: cleanTitle, byline: artistLine)
  }
}
