import AppIntents

/// Opens a Playlist's page. Spotlight runs it for a tap on a Playlist.
struct OpenPlaylistIntent: OpenIntent {
  static let title: LocalizedStringResource = "Open Playlist"
  static let description: IntentDescription? = IntentDescription("Opens a playlist in Orbis.")
  static var parameterSummary: some ParameterSummary { Summary("Open \(\.$target)") }

  @Parameter(title: "Playlist", requestValueDialog: "Which playlist?")
  var target: PlaylistEntity
  @Dependency var model: AppModel

  @MainActor
  func perform() async throws -> some IntentResult {
    await IntentPage(model: model).openPlaylist(target.id)
    return .result()
  }
}
