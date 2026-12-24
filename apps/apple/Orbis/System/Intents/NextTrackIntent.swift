import AppIntents

/// Does what Next on the lock screen does.
struct NextTrackIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Next Track"
  static let description: IntentDescription? = IntentDescription(
    "Skips to the next track in the set, or 30 seconds ahead when its tracks are not known.")

  @Dependency var model: AppModel

  @MainActor
  func perform() async throws -> some IntentResult {
    try IntentPlayback(model: model).next()
    return .result()
  }
}
