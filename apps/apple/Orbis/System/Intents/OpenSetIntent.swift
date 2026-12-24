import AppIntents

/// Opens a Set's page. Spotlight runs it for a tap on a Set.
struct OpenSetIntent: OpenIntent {
  static let title: LocalizedStringResource = "Open Set"
  static let description: IntentDescription? = IntentDescription("Opens a set in Orbis.")
  static var parameterSummary: some ParameterSummary { Summary("Open \(\.$target)") }

  @Parameter(title: "Set", requestValueDialog: "Which set?")
  var target: SetEntity
  @Dependency var model: AppModel

  @MainActor
  func perform() async throws -> some IntentResult {
    await IntentPage(model: model).openSet(target.id)
    return .result()
  }
}
