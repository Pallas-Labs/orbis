/// The two lines that name a Set on every screen.
public struct SetName: Hashable, Sendable {
  public let title: String
  /// Who plays: the artist line under a clean title, or the source's creator.
  public let byline: String?
}

extension SavedSet {
  /// The clean title over its artist line (ADR 0026), or the title and creator the app has always
  /// shown: when `clean` is off, when either line is missing, or when a Person wrote the title.
  public func name(clean: Bool) -> SetName {
    guard clean, !titleEditedByUser, let cleanTitle, !cleanTitle.isEmpty, let artistLine,
      !artistLine.isEmpty
    else { return SetName(title: title, byline: creator) }
    return SetName(title: cleanTitle, byline: artistLine)
  }
}
