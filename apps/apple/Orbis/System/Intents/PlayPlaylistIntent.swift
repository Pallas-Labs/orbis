import AppIntents

/// Replaces the queue with a Playlist and plays it.
struct PlayPlaylistIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Play Playlist"
  static let description: IntentDescription? = IntentDescription("Plays a playlist, in its order or shuffled.")
  static var parameterSummary: some ParameterSummary {
    Summary("Play \(\.$playlist)") { \.$shuffled }
  }

  @Parameter(title: "Playlist", requestValueDialog: "Which playlist?")
  var playlist: PlaylistEntity
  @Parameter(title: "Shuffle", default: false)
  var shuffled: Bool
  @Dependency var model: AppModel

  @MainActor
  func perform() async throws -> some IntentResult {
    try await IntentPlayback(model: model).playPlaylist(playlist.id, shuffled: shuffled)
    return .result()
  }
}
