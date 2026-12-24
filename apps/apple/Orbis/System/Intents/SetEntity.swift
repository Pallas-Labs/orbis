import AppIntents
import OrbisKit

/// A Set as Siri, Shortcuts and Spotlight know it. The type's name and the id are saved in
/// people's shortcuts, so neither may change.
struct SetEntity: AppEntity, Equatable {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Set"
  static let defaultQuery = SetQuery()

  let id: String
  let title: String
  /// Who plays and how long, which tells two Sets with one title apart.
  let subtitle: String

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(title: "\(title)", subtitle: "\(subtitle)")
  }

  @MainActor
  init(_ set: SavedSet) {
    let row = SetPresentation.row(set)
    id = set.id
    title = row.title
    subtitle = [row.creator, row.length].compactMap { $0 }.joined(separator: " · ")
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
