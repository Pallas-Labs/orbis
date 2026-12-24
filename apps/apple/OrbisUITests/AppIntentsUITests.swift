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

  /// A Set and a Playlist can be found in Spotlight, and signing out leaves nothing to find. `SpotlightTests`
  /// covers what is written and when; this proves that the system's own index takes it and lets go.
  @MainActor
  func testSpotlightFindsTheLibraryUntilTheSignOut() async throws {
    #if canImport(AppIntentsTesting)
      guard #available(iOS 27.0, *) else { throw XCTSkip("AppIntentsTesting needs iOS 27") }
      let service = try LaneService()
      let own = try saveOwnSet("Searched for")
      let playlist = try service.createPlaylist(named: "List of \(own.word)")
      addTeardownBlock {
        try? service.deletePlaylist(playlist.id)
        _ = try? service.removeSet(own.set.id)
      }
      let app = try launch()
      let entities = IntentDefinitions(bundleIdentifier: "app.orbis.client").entities
      let sets = entities["SetEntity"]
      let playlists = entities["PlaylistEntity"]

      let found = try await onceListed(isFound: true) { try await sets.spotlightQuery(own.word) }
      XCTAssertEqual(found.count, 1, "the word is in one Set's title only")
      let lists = try await onceListed(isFound: true) {
        try await playlists.spotlightQuery(own.word)
      }
      XCTAssertEqual(lists.count, 1, "the word is in one Playlist's name only")
      // Asked without a word, the search answers with all it holds. The end of this test needs that.
      let held = try await onceListed(isFound: true) { try await sets.spotlightQuery(nil) }
      XCTAssertFalse(held.isEmpty, "a question without a word must find the Set too")

      let gear = app.buttons["settings-open"].firstMatch
      XCTAssertTrue(gear.waitForExistence(timeout: 30), "Home must offer Settings")
      gear.tap()
      let signOut = app.buttons["settings-sign-out"]
      for _ in 0..<6 where !(signOut.exists && signOut.isHittable) { app.swipeUp() }
      signOut.tap()
      let confirm = app.buttons.matching(
        NSPredicate(format: "label == %@ AND identifier != %@", "Sign Out", "settings-sign-out")
      ).firstMatch
      XCTAssertTrue(confirm.waitForExistence(timeout: 10), "the dialog must ask first")
      confirm.tap()
      XCTAssertTrue(app.buttons["signin-new"].waitForExistence(timeout: 15))

      let left = try await onceListed(isFound: false) { try await sets.spotlightQuery(nil) }
      XCTAssertEqual(left.count, 0, "no Set of the Person's is left to find")
      let leftLists = try await onceListed(isFound: false) {
        try await playlists.spotlightQuery(nil)
      }
      XCTAssertEqual(leftLists.count, 0, "no Playlist of the Person's is left to find")
    #else
      throw XCTSkip("AppIntentsTesting needs the iOS 27 SDK")
    #endif
  }

  /// The system lists a newly installed app some time after its first launch, up to about 2.5 minutes
  /// on a new simulator. Until then it answers each question with "not present", so this asks again;
  /// any other error fails at once. With `isFound` it also asks again until there is something to find,
  /// or nothing, and gives the last answer when time is up. Until nothing is left, a signed-out app
  /// refuses to look up what the search still finds, so then every error is asked again.
  @MainActor
  private func onceListed<Found>(
    isFound: Bool? = nil, _ ask: @MainActor () async throws -> [Found]
  ) async throws -> [Found] {
    let deadline = Date().addingTimeInterval(180)
    while true {
      do {
        let answer = try await ask()
        if isFound != answer.isEmpty || Date() >= deadline { return answer }
      } catch let error as NSError
        where Date() < deadline
        && (isFound == false
          || error.domain == "AppIntentsServicesMetadataErrorDomain" && error.code == 400)
      {
        continue
      }
    }
  }
}
