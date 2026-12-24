import AppIntents

/// Plays one Set from where it was left.
struct PlaySetIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Play Set"
  static let description: IntentDescription? = IntentDescription("Plays a set from where you left it.")
  static var parameterSummary: some ParameterSummary { Summary("Play \(\.$set)") }

  @Parameter(title: "Set", requestValueDialog: "Which set?")
  var set: SetEntity
  @Dependency var model: AppModel

  @MainActor
  func perform() async throws -> some IntentResult {
    try await IntentPlayback(model: model).playSet(set.id)
    return .result()
  }
}
