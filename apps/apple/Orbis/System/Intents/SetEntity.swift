import AppIntents
import CoreSpotlight
import OrbisKit

/// A Set as Siri, Shortcuts and Spotlight know it. The type's name and the id are saved in
/// people's shortcuts, so neither may change.
struct SetEntity: IndexedEntity, Equatable {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Set"
  static let defaultQuery = SetQuery()

  let id: String
  let title: String
  /// Who plays, which Spotlight finds the Set by too.
  let artist: String?
  /// Who plays and how long, which tells two Sets with one title apart.
  let subtitle: String

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(title: "\(title)", subtitle: "\(subtitle)")
  }

  init(_ set: SavedSet) {
    let name = set.shownName
    id = set.id
    title = name.title
    artist = name.byline
    subtitle = [name.byline, set.durationSeconds.map(SetPresentation.length)].compactMap { $0 }.joined(separator: " · ")
  }
}

struct SetQuery: EntityStringQuery {
  @Dependency var model: AppModel

  @MainActor
  func entities(for identifiers: [String]) async throws -> [SetEntity] {
    try await IntentLibrary(model: model).sets(ids: identifiers).map(SetEntity.init)
  }

  @MainActor
  func entities(matching string: String) async throws -> [SetEntity] {
    try await IntentLibrary(model: model).sets(named: string).map(SetEntity.init)
  }

  @MainActor
  func suggestedEntities() async throws -> [SetEntity] {
    await IntentLibrary(model: model).suggestedSets().map(SetEntity.init)
  }
}
