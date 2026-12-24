import AppIntents

/// Does what Pause on the lock screen does.
struct PauseIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Pause"
  static let description: IntentDescription? = IntentDescription("Pauses the set that is playing.")

  @Dependency var model: AppModel

  @MainActor
  func perform() async throws -> some IntentResult {
    try IntentPlayback(model: model).pause()
    return .result()
  }
}
