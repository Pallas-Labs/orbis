import AppIntents

/// Goes on with the last Set, from where it was left.
struct ResumeIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Play My Last Set"
  static let description: IntentDescription? = IntentDescription(
    "Goes on with the set you heard last, from where you left it.")

  @Dependency var model: AppModel

  @MainActor
  func perform() async throws -> some IntentResult {
    try await IntentPlayback(model: model).resume()
    return .result()
  }
}
