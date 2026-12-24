import AppIntents

/// Opens the app on Search with the words filled in.
struct FindInOrbisIntent: AppIntent {
  static let title: LocalizedStringResource = "Find in Orbis"
  static let description: IntentDescription? = IntentDescription("Opens Orbis and searches your library.")
  static let supportedModes: IntentModes = .foreground
  static var parameterSummary: some ParameterSummary { Summary("Find \(\.$text) in Orbis") }

  @Parameter(title: "Words", requestValueDialog: "What do you want to find?")
  var text: String
  @Dependency var model: AppModel

  @MainActor
  func perform() async throws -> some IntentResult {
    try IntentLibrary(model: model).requireSignIn()
    // Whatever covers Search goes first, or its results would be found under a Set or the player.
    model.isNowPlayingOpen = false
    model.isShowingSettings = false
    model.destination = .search
    model.returnToRoot()
    model.searchQuery = text
    return .result()
  }
}
