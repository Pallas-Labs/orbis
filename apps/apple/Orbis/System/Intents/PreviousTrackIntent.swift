import AppIntents

/// Does what Previous on the lock screen does.
struct PreviousTrackIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Previous Track"
  static let description: IntentDescription? = IntentDescription(
    "Skips to the previous track in the set, or 15 seconds back when its tracks are not known.")

  @Dependency var model: AppModel

  @MainActor
  func perform() async throws -> some IntentResult {
    try IntentPlayback(model: model).previous()
    return .result()
  }
}
