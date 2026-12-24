import AppIntents
import CoreSpotlight
import OrbisKit

/// A Playlist as Siri, Shortcuts and Spotlight know it. The type's name and the id are saved in
/// people's shortcuts, so neither may change.
struct PlaylistEntity: IndexedEntity, Equatable {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Playlist"
  static let defaultQuery = PlaylistQuery()

  let id: String
  let name: String
  let setCount: Int

  var subtitle: String { setCount == 1 ? "1 set" : "\(setCount) sets" }

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(title: "\(name)", subtitle: "\(subtitle)")
  }

  init(_ playlist: Playlist) {
    id = playlist.id
    name = playlist.name
    setCount = playlist.setCount
  }
}

struct PlaylistQuery: EntityStringQuery {
  @Dependency var model: AppModel

  @MainActor
  func entities(for identifiers: [String]) async throws -> [PlaylistEntity] {
    try await IntentLibrary(model: model).playlists(ids: identifiers).map(PlaylistEntity.init)
  }

  @MainActor
  func entities(matching string: String) async throws -> [PlaylistEntity] {
    try await IntentLibrary(model: model).playlists(named: string).map(PlaylistEntity.init)
  }

  @MainActor
  func suggestedEntities() async throws -> [PlaylistEntity] {
    await IntentLibrary(model: model).suggestedPlaylists().map(PlaylistEntity.init)
  }
}
