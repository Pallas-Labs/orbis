import XCTest

final class PlaybackRecoveryUITests: LibraryJourney {
  func testDetailPlayRetriesAFailedAudioItem() throws {
    try recoverPlayback(on: .detail, sourceId: "retrydet001")
  }

  func testNowPlayingPlayRetriesAFailedAudioItem() throws {
    try recoverPlayback(on: .nowPlaying, sourceId: "retrynow001")
  }

  /// A path that holds the audio body: the first item times out before it plays, and the player
  /// loads it again on its own, so the Set plays with no tap.
  func testHeldAudioRetriesOnItsOwn() throws { try retryHeldAudio(cached: false) }
  func testHeldAudioRetriesOnItsOwnWithTheAudioCache() throws { try retryHeldAudio(cached: true) }

  private func retryHeldAudio(cached: Bool) throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Held audio", url: "https://www.youtube.com/watch?v=heldbody00\(cached ? 2 : 1)")
    try service.fault(seeded.id, with: .heldBody, ogg: cached)
    let app = try launchThroughProxy(service, cached: cached)
    var findings: [String: Any] = ["setId": seeded.id]
    defer { keep("held-body-retry\(cached ? "-cache" : "")", findings, service: service, setId: seeded.id) }
    let (play, seek) = startPlaying(seeded, in: app) { play in
      XCTAssertTrue(
        waitUntil(play, NSPredicate(format: "value == %@", "Loading audio"), timeout: 5),
        "The Set page must say that the audio is loading")
      capture("held-body-detail-loading")
    }
    let failure = app.staticTexts["This audio would not play."]
    let played = waitForSound(on: seek, beyond: 2, seconds: 150) {
      if failure.exists { findings["failureShown"] = true }
    }
    findings["elapsedSeconds"] = Self.elapsedSeconds(seek.value as? String) ?? -1
    capture("held-body-playing")
    XCTAssertTrue(played, "The Set must play after the first timeout, with no tap")
    XCTAssertNil(findings["failureShown"], "The automatic retry must not show the failure")
    XCTAssertEqual(play.label, "Pause")
    let events = try diagnostics(of: seeded.id, service: service) {
      $0.contains("command.reload.automatic")
    }
    findings["events"] = events
    XCTAssertEqual(
      events.filter { $0.hasPrefix("item.failed") || $0 == "command.reload.automatic" },
      ["item.failed.url", "command.reload.automatic"],
      "One failed item, then one automatic reload: \(events)")
    if cached { try assertTheCacheServed(seeded, service: service) }
  }

  /// A path that sends the first part of the body and then pauses: the stall outlasts the window,
  /// so the player records it, loads the item again once, and plays on.
  func testStallReloadsOnItsOwn() throws { try reloadAStall(cached: false) }
  func testStallReloadsOnItsOwnWithTheAudioCache() throws { try reloadAStall(cached: true) }

  private func reloadAStall(cached: Bool) throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Paused audio", url: "https://www.youtube.com/watch?v=pausedbody\(cached ? 3 : 1)")
    try service.fault(seeded.id, with: .pausedBody, ogg: cached)
    let app = try launchThroughProxy(service, cached: cached)
    var findings: [String: Any] = ["setId": seeded.id]
    defer { keep("stall-reload\(cached ? "-cache" : "")", findings, service: service, setId: seeded.id) }
    let (_, seek) = startPlaying(seeded, in: app)
    let stalled = try diagnostics(of: seeded.id, service: service, seconds: 60) {
      $0.contains("stalled")
    }
    findings["eventsAtStall"] = stalled
    capture("stall-reload-stalled")
    // The faulted item gets about its first fifteen seconds, so playing beyond 24 s proves the
    // reload replaced it.
    let recovered = waitForSound(on: seek, beyond: 24, seconds: 60) {}
    findings["elapsedSeconds"] = Self.elapsedSeconds(seek.value as? String) ?? -1
    capture("stall-reload-playing")
    XCTAssertTrue(recovered, "The reloaded item must play past the stall")
    XCTAssertFalse(app.staticTexts["The audio stopped loading."].exists)
    let entries = try service.proxiedDiagnostics(for: seeded.id)
    let events = entries.map(Self.label)
    findings["events"] = events
    XCTAssertEqual(
      events.filter { ["stallUnrecovered", "command.reload.automatic"].contains($0) },
      ["stallUnrecovered", "command.reload.automatic"],
      "One unrecovered stall, then one automatic reload: \(events)")
    let stalledAt = try XCTUnwrap(Self.wallTime(of: "stalled", in: entries))
    let unrecoveredAt = try XCTUnwrap(Self.wallTime(of: "stallUnrecovered", in: entries))
    let window = (unrecoveredAt - stalledAt) / 1_000
    findings["secondsFromStallToUnrecovered"] = window
    XCTAssertTrue((0...30).contains(window), "The stall must be acted on within 30 s: \(window)")
    if cached { try assertTheCacheServed(seeded, service: service) }
  }

  /// A pause that outlasts the reload too: a Set that has sounded loads again after a longer gap
  /// and still shows that sound is wanted. `PlaybackRecoveryTests` covers how it ends, five minutes
  /// on.
  func testStallThatOutlastsItsReloadKeepsTrying() throws { try outlastAReload(cached: false) }
  func testStallThatOutlastsItsReloadKeepsTryingWithTheAudioCache() throws {
    try outlastAReload(cached: true)
  }

  private func outlastAReload(cached: Bool) throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Stopped audio", url: "https://www.youtube.com/watch?v=pausedbody\(cached ? 4 : 2)")
    try service.fault(seeded.id, with: .pausedBody, everySession: true, ogg: cached)
    let app = try launchThroughProxy(service, cached: cached)
    var findings: [String: Any] = ["setId": seeded.id]
    defer { keep("stall-keeps-trying\(cached ? "-cache" : "")", findings, service: service, setId: seeded.id) }
    _ = startPlaying(seeded, in: app)
    let steps = ["stallUnrecovered", "command.reload.automatic"]
    let events = try diagnostics(of: seeded.id, service: service, seconds: 150) { labels in
      labels.filter { $0 == "command.reload.automatic" }.count >= 2
    }
    findings["events"] = events
    if cached {
      // The reloaded item gets nothing it can play, so AVPlayer times it out before the longer
      // stall window ends, and the second reload can follow that network failure instead.
      XCTAssertEqual(Array(events.filter(steps.contains).prefix(2)), steps, "\(events)")
      XCTAssertEqual(events.filter { $0 == "command.reload.automatic" }.count, 2, "\(events)")
      XCTAssertFalse(events.contains("state.failed"), "\(events)")
    } else {
      XCTAssertEqual(events.filter(steps.contains), steps + steps, "\(events)")
    }
    XCTAssertFalse(app.staticTexts["The audio stopped loading."].exists)
    XCTAssertEqual(app.buttons["now-playing-play-toggle"].label, "Pause")
    capture("stall-keeps-trying")
    if cached { try assertTheCacheServed(seeded, service: service) }
  }

  /// A Set that played once starts again from the audio this device kept: in a new launch, while
  /// the service answers everything but sends no more audio. A play still needs the service's
  /// answer to its queue request, so this is not a start with no network.
  func testASetHeardBeforeStartsFromItsKeptAudio() throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Kept audio", url: "https://www.youtube.com/watch?v=keptaudio01")
    try service.recordAudio(of: seeded.id)
    let app = try launchThroughProxy(service, cached: true)
    var findings: [String: Any] = ["setId": seeded.id]
    defer { keep("kept-audio", findings, service: service, setId: seeded.id) }
    let first = startPlaying(seeded, in: app)
    XCTAssertTrue(waitForSound(on: first.seek, beyond: 2, seconds: 30) {}, "The Set must play")
    XCTAssertFalse(try audioRequests(of: seeded, service: service).isEmpty)

    app.terminate()
    // From here on the record starts again, and no item gets a byte of the audio.
    try service.fault(seeded.id, with: .heldBody, everySession: true, ogg: true)
    app.launch()
    let second = startPlaying(seeded, in: app)
    let from = Self.elapsedSeconds(second.seek.value as? String) ?? 0
    XCTAssertTrue(
      waitForSound(on: second.seek, beyond: from + 2, seconds: 10) {},
      "The Set must play from the kept audio\n\(app.debugDescription)")
    capture("kept-audio-playing")

    let asked = try audioRequests(of: seeded, service: service)
    findings["askedInTheSecondStart"] = asked.count
    XCTAssertEqual(asked.compactMap { $0["sent"] as? Int }.reduce(0, +), 0)
    XCTAssertFalse(
      asked.contains { $0["range"] as? String == "bytes=0-262143" },
      "The start of the Set must come from the kept audio: \(asked)")
  }

  private func audioRequests(of set: LaneService.Set, service: LaneService) throws
    -> [[String: Any]]
  {
    try XCTUnwrap(service.faultState(of: set.id)["requests"] as? [[String: Any]])
  }

  /// A service that stops answering: the mini player shows the wait, then the reason, and keeps the
  /// tapped Set. No card says it again (PAL-4392), and Play there plays the Set again.
  func testTheMiniPlayerShowsAPlayThatWaitsAndWhyItFailed() throws {
    // Home must lead with this Set. The host's Home leads with whatever an earlier journey on
    // this simulator left part-way, so the lane's second Person plays this one.
    let service = try LaneService.settingsPerson()
    let seeded = try service.saveReadySet(
      title: "Unanswered play", url: "https://www.youtube.com/watch?v=unanswered1")
    addTeardownBlock { _ = try? service.removeSet(seeded.id) }
    try service.setPosition(of: seeded.id, to: 12)
    let name = "mini-player-failure"
    let app = launchOrbis(address: try LaneService.quietableAddress(name), token: service.token)
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 30))
    tapAtCentre(of: row, in: app)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 30))
    try service.silence(name)
    play.tap()

    selectTab("Home", in: app, sidebarIdentifier: "sidebar-home")
    // The mini player's identifier covers the ones of its buttons.
    let toggle = app.buttons.matching(
      NSPredicate(format: "identifier == %@ AND label IN %@", "mini-player", ["Play", "Pause"])
    ).firstMatch
    XCTAssertTrue(toggle.waitForExistence(timeout: 5), "the tapped Set must be in the mini player")
    XCTAssertEqual(toggle.label, "Pause")
    XCTAssertEqual(toggle.value as? String, "Loading audio")
    // Home leads with the same Set, and its button shows the wait and takes the sound back too.
    let lead = app.buttons["home-hero-play"]
    XCTAssertEqual(lead.label, "Pause")
    XCTAssertEqual(lead.value as? String, "Loading audio")
    capture("mini-player-loading")
    lead.tap()
    XCTAssertTrue(waitUntil(toggle, NSPredicate(format: "label == %@", "Play"), timeout: 5))
    lead.tap()
    XCTAssertTrue(waitUntil(toggle, NSPredicate(format: "label == %@", "Pause"), timeout: 5))

    let mini = app.buttons.matching(
      NSPredicate(
        format: "identifier == %@ AND label == %@", "mini-player", "Now playing, \(seeded.title)")
    ).firstMatch
    XCTAssertTrue(
      waitUntil(
        mini, NSPredicate(format: "value == %@", "Orbis did not answer."),
        timeout: 30), "the mini player must say why\n\(app.debugDescription)")
    XCTAssertEqual(toggle.label, "Play")
    capture("mini-player-failed")
    XCTAssertFalse(
      app.staticTexts["detail-error"].firstMatch.exists, "one failed play, one message")
    toggle.tap()
    XCTAssertTrue(
      waitUntil(toggle, NSPredicate(format: "value == %@", "Loading audio"), timeout: 5),
      "Play must play the Set again")
  }

  /// A failed play with nothing in the player: the card says so on the page, and its Try Again asks
  /// again.
  func testAFailedPlayWithNoMiniPlayerKeepsTheCard() throws {
    let service = try LaneService.settingsPerson()
    let seeded = try service.saveReadySet(
      title: "Unanswered playlist", url: "https://www.youtube.com/watch?v=unanswered2")
    let playlist = try service.createPlaylist(named: "Unanswered \(seeded.id.prefix(6))")
    addTeardownBlock {
      try? service.deletePlaylist(playlist.id)
      _ = try? service.removeSet(seeded.id)
    }
    _ = try service.setMembers(of: playlist.id, to: [seeded.id])
    let name = "playlist-play-failure"
    let app = launchOrbis(address: try LaneService.quietableAddress(name), token: service.token)
    selectTab("Playlists", in: app, sidebarIdentifier: "sidebar-playlists")
    let folder = app.buttons["playlist-row-\(playlist.name)"]
    XCTAssertTrue(folder.waitForExistence(timeout: 30))
    folder.tap()
    let play = app.buttons["playlist-play"]
    XCTAssertTrue(play.waitForExistence(timeout: 30))
    try service.silence(name)
    play.tap()

    let card = app.staticTexts["detail-error"].firstMatch
    XCTAssertTrue(card.waitForExistence(timeout: 30))
    XCTAssertFalse(app.buttons.matching(identifier: "mini-player").firstMatch.exists)
    capture("playlist-failed-card")
    app.buttons["detail-error-retry"].firstMatch.tap()
    XCTAssertTrue(card.waitForNonExistence(timeout: 5), "the card must go when a play starts")
    XCTAssertTrue(card.waitForExistence(timeout: 30), "Try Again must ask again")
    app.buttons["detail-error-close"].firstMatch.tap()
    XCTAssertTrue(card.waitForNonExistence(timeout: 5))
  }

  private func launchThroughProxy(_ service: LaneService, cached: Bool) throws -> XCUIApplication {
    launchOrbis(
      address: try LaneService.proxyAddress(), token: service.token,
      arguments: cached ? ["-flags", "audio-cache"] : [])
  }

  /// Every request asked for a whole page of the file, as the cache's loader does. AVPlayer asks
  /// the direct URL for two bytes first, so a fall back to it shows here.
  private func assertTheCacheServed(_ set: LaneService.Set, service: LaneService) throws {
    let ranges = try audioRequests(of: set, service: service).map { $0["range"] as? String ?? "none" }
    XCTAssertEqual(ranges.first, "bytes=0-262143")
    XCTAssertFalse(ranges.contains("bytes=0-1"), "The direct URL served the audio: \(ranges)")
  }

  /// Opens the Set's detail and presses Play once, then opens Now Playing, whose seek bar shows
  /// the position; the journey taps nothing else. `onPage` looks at the detail between the two.
  private func startPlaying(
    _ set: LaneService.Set, in app: XCUIApplication, onPage: (XCUIElement) -> Void = { _ in }
  ) -> (play: XCUIElement, seek: XCUIElement) {
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(set.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 30))
    tapAtCentre(of: row, in: app)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 30))
    play.tap()
    onPage(play)
    let seek = openNowPlaying(set.title, in: app)
    return (app.buttons["now-playing-play-toggle"], seek)
  }

  /// Waits until the seek bar passes `seconds` of media time, checking `each` on every look.
  private func waitForSound(
    on seek: XCUIElement, beyond position: Int, seconds: TimeInterval, each: () -> Void
  ) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
      each()
      if (Self.elapsedSeconds(seek.value as? String) ?? 0) > position { return true }
      usleep(500_000)
    }
    return false
  }

  /// The diagnostics the app sent for the Set, as labels, once `ready` holds for them. The app
  /// sends every five seconds, so a short wait follows the event itself.
  private func diagnostics(
    of setId: String, service: LaneService, seconds: TimeInterval = 30,
    until ready: ([String]) -> Bool
  ) throws -> [String] {
    let deadline = Date().addingTimeInterval(seconds)
    var labels: [String] = []
    repeat {
      labels = try service.proxiedDiagnostics(for: setId).map(Self.label)
      if ready(labels) { return labels }
      usleep(500_000)
    } while Date() < deadline
    return labels
  }

  /// `item.failed.url`, `command.reload.automatic`, `state.failed`, `stalled`: what a diagnostics
  /// entry records, in the words the assertions use.
  private static func label(_ entry: [String: Any]) -> String {
    guard let event = entry["event"] as? [String: Any], let key = event.keys.first else {
      return "unknown"
    }
    let value = (event[key] as? [String: Any])?["_0"] as? [String: Any]
    switch key {
    case "item":
      let phase = value?["phase"] as? String ?? "?"
      let domain = (value?["error"] as? [String: Any])?["domain"] as? String
      return domain.map { "item.\(phase).\($0)" } ?? "item.\(phase)"
    case "command":
      return "command.\(value?["kind"] as? String ?? "?").\(value?["origin"] as? String ?? "?")"
    case "state":
      return "state.\(value?["to"] as? String ?? "?")"
    default:
      return key
    }
  }

  private static func wallTime(of label: String, in entries: [[String: Any]]) -> Double? {
    entries.first { Self.label($0) == label }?["wallTime"] as? Double
  }

  /// Attaches what the journey found, the app's diagnostics, and each audio request the seed
  /// server answered, so a run can be checked again from its artifacts alone.
  private func keep(_ name: String, _ findings: [String: Any], service: LaneService, setId: String) {
    var evidence = findings
    evidence["diagnostics"] = (try? service.proxiedDiagnostics(for: setId)) ?? []
    evidence["audioRequests"] = (try? service.faultState(of: setId)) ?? [:]
    do {
      try record(name, evidence)
    } catch {
      XCTFail("Could not record \(name): \(error)")
    }
  }

  private enum Surface: String {
    case detail
    case nowPlaying = "now-playing"
  }

  private func recoverPlayback(on surface: Surface, sourceId: String) throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Retry \(surface.rawValue)", url: "https://www.youtube.com/watch?v=\(sourceId)")
    try service.markAudioUnavailable(seeded.id)
    XCTAssertEqual(try service.audioState(seeded.id).state, "ready")
    let app = try launch()
    var observations: [[String: Any]] = []
    defer {
      capture("\(surface.rawValue)-retry-final")
      do {
        try record(
          "\(surface.rawValue)-retry",
          ["setId": seeded.id, "surface": surface.rawValue, "observations": observations])
      } catch {
        XCTFail("Could not record playback retry observations: \(error)")
      }
    }
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 30))
    tapAtCentre(of: row, in: app)
    let detailPlay = app.buttons["detail-play-toggle"]
    XCTAssertTrue(detailPlay.waitForExistence(timeout: 30))
    detailPlay.tap()
    let failure = app.staticTexts["This audio would not play."]
    let mini = app.buttons.matching(
      NSPredicate(
        format: "identifier == %@ AND label == %@", "mini-player", "Now playing, \(seeded.title)")
    ).firstMatch
    XCTAssertTrue(
      waitUntil(
        mini, NSPredicate(format: "value == %@", "This audio would not play."), timeout: 30),
      "The unavailable file must fail playback")
    XCTAssertEqual(
      app.staticTexts.matching(identifier: "This audio would not play.").count, 1,
      "the page must not say again what the mini player says")
    capture("\(surface.rawValue)-retry-failed-item")

    if surface == .nowPlaying {
      openNowPlaying(seeded.title, in: app)
      XCTAssertTrue(failure.waitForExistence(timeout: 5))
    }

    let seek = app.sliders["now-playing-seek"]
    let beforeRetry = seek.exists ? Self.elapsedSeconds(seek.value as? String) ?? 0 : 0
    observations.append([
      "phase": "failed", "elapsedSeconds": beforeRetry, "failureVisible": failure.exists,
    ])
    try service.restoreReadyAudio(seeded.id)
    let play = app.buttons["\(surface.rawValue)-play-toggle"]
    XCTAssertEqual(play.label, "Play")
    play.tap()
    if surface == .detail {
      openNowPlaying(seeded.title, in: app)
    }
    XCTAssertTrue(seek.waitForExistence(timeout: 10))
    let firstAdvance = XCTWaiter.wait(
      for: [elapsed(on: seek) { $0 > beforeRetry }], timeout: 12)
    let resumedAt = Self.elapsedSeconds(seek.value as? String) ?? -1
    observations.append([
      "phase": "after-retry", "elapsedSeconds": resumedAt, "failureVisible": failure.exists,
    ])
    XCTAssertEqual(firstAdvance, .completed, "Retry must replace the failed item and play audio")
    XCTAssertEqual(
      XCTWaiter.wait(for: [elapsed(on: seek) { $0 >= resumedAt + 2 }], timeout: 8),
      .completed, "The recovered playback timeline must keep advancing")
    observations.append([
      "phase": "advancing", "elapsedSeconds": Self.elapsedSeconds(seek.value as? String) ?? -1,
      "failureVisible": failure.exists,
    ])
    XCTAssertFalse(failure.exists, "A successful retry must clear the playback failure")
    let shownPlay = app.buttons["now-playing-play-toggle"]
    XCTAssertEqual(shownPlay.label, "Pause")
    capture("\(surface.rawValue)-retry-playing")
    shownPlay.tap()
    XCTAssertEqual(shownPlay.label, "Play")
  }

}
