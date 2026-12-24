import XCTest

#if canImport(AppIntentsTesting)
  import AppIntentsTesting
#endif

/// Plays, pauses and resumes by name through the system's own App Intents, as Siri and Shortcuts
/// do. `AppIntentTests` covers each refusal; this proves the system finds the intents, resolves a
/// spoken name to a Set, and gives them the app's model.
final class AppIntentsUITests: LibraryJourney {
  @MainActor
  func testPlaysPausesAndResumesByName() async throws {
    #if canImport(AppIntentsTesting)
      guard #available(iOS 27.0, *) else { throw XCTSkip("AppIntentsTesting needs iOS 27") }
      let service = try LaneService()
      let word = String((0..<8).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement() ?? "a" })
      let title = "Asked for \(word)"
      let set = try service.saveReadySet(
        title: title, url: "https://www.youtube.com/watch?v=\(word)abc")
      // The system lists the intents of the build that was launched last.
      let app = try launch()
      let orbis = IntentDefinitions(bundleIdentifier: "app.orbis.client")

      let found = try await onceListed {
        try await orbis.entities["SetEntity"].entities(matching: title)
      }
      XCTAssertEqual(found.count, 1, "the whole title names one Set")
      let entity = try XCTUnwrap(found.first)
      _ = try await orbis.intents["PlaySetIntent"].makeIntent(set: entity).run()
      XCTAssertEqual(try service.queue().activeSetId, set.id)
      let player = app.buttons.matching(
        NSPredicate(
          format: "identifier == %@ AND label == %@", "mini-player", "Now playing, \(title)")
      ).firstMatch
      XCTAssertTrue(player.waitForExistence(timeout: 10))
      // The mini player's identifier covers the ones of its buttons.
      let toggle = app.buttons.matching(
        NSPredicate(format: "identifier == %@ AND label IN %@", "mini-player", ["Play", "Pause"])
      ).firstMatch
      XCTAssertTrue(waitUntil(toggle, NSPredicate(format: "label == 'Pause'"), timeout: 10))
      capture("intent-played")

      _ = try await orbis.intents["PauseIntent"].makeIntent().run()
      XCTAssertTrue(waitUntil(toggle, NSPredicate(format: "label == 'Play'"), timeout: 10))

      _ = try await orbis.intents["ResumeIntent"].makeIntent().run()
      XCTAssertTrue(waitUntil(toggle, NSPredicate(format: "label == 'Pause'"), timeout: 10))
      capture("intent-resumed")
    #else
      throw XCTSkip("AppIntentsTesting needs the iOS 27 SDK")
    #endif
  }

  /// The system lists a newly installed app a moment after its first launch. Until then it answers
  /// each question with "not present", so this asks again; any other error fails at once.
  @MainActor
  private func onceListed<Answer>(
    _ ask: @MainActor () async throws -> Answer
  ) async throws -> Answer {
    let deadline = Date().addingTimeInterval(30)
    while true {
      do {
        return try await ask()
      } catch let error as NSError
        where error.domain == "AppIntentsServicesMetadataErrorDomain" && error.code == 400
        && Date() < deadline
      {
        continue
      }
    }
  }
}
