import XCTest

/// Downloads, playback, the Tracklist, the mini player and Now Playing.
final class PlaybackUITests: LibraryJourney {
  func testCancelsAndRetriesADownload() throws {
    let service = try LaneService()
    let seeded = try service.saveSlowDownloadSet(
      title: "Download twice", url: "https://www.youtube.com/watch?v=slowaudio01")
    var observations: [LaneService.DownloadObservation] = []
    defer {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      encoder.dateEncodingStrategy = .iso8601
      do {
        let data = try encoder.encode(observations)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "download-cancel-retry"
        attachment.lifetime = .keepAlways
        add(attachment)
      } catch {
        XCTFail("Could not record download states: \(error)")
      }
    }
    func observe(_ phase: String, until matches: (LaneService.AudioState) -> Bool) throws {
      let deadline = Date().addingTimeInterval(30)
      repeat {
        let state = try service.audioState(seeded.id)
        observations.append(
          .init(phase: phase, observedAt: Date(), setId: seeded.id, audio: state))
        if matches(state) { return }
        usleep(200_000)
      } while Date() < deadline
      XCTFail("Download did not reach \(phase)")
      throw URLError(.timedOut)
    }
    let app = try launch()
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 30))
    tapAtCentre(of: row, in: app)
    let download = app.descendants(matching: .any)["detail-download"].firstMatch
    XCTAssertTrue(download.waitForExistence(timeout: 15))
    try observe("initial") { $0.state == "none" }
    tapAtCentre(of: download, in: app)
    capture("download-tapped")
    try observe("first-download") { $0.hasProgress }
    let progress = app.descendants(matching: .any).matching(
      NSPredicate(format: "label MATCHES %@", "Downloading [1-9][0-9]?%")
    ).firstMatch
    XCTAssertTrue(progress.waitForExistence(timeout: 15), "The page must show partial progress")
    XCTAssertFalse(app.buttons["detail-play-toggle"].exists)
    capture("download-first-progress")
    app.buttons["detail-cancel-download"].tap()
    try observe("canceled") { $0.state == "none" && $0.bytesReceived == 0 }
    XCTAssertTrue(app.buttons["Download"].waitForExistence(timeout: 15))
    capture("download-canceled")
    tapAtCentre(of: download, in: app)
    try observe("second-download") { $0.hasProgress }
    XCTAssertTrue(progress.waitForExistence(timeout: 15), "The retry must show partial progress")
    XCTAssertFalse(app.buttons["detail-play-toggle"].exists)
    capture("download-retry-progress")
    try service.finishSlowDownload(seeded.id)
    try observe("ready") { $0.state == "ready" }
    XCTAssertTrue(app.buttons["detail-play-toggle"].waitForExistence(timeout: 30))
    XCTAssertFalse(app.buttons["detail-cancel-download"].exists)
    capture("download-retry-ready")
  }

  func testPlaysASetWithRetainedAudio() throws {
    let seeded = try LaneService().saveReadySet(
      title: "Ready to play", url: "https://www.youtube.com/watch?v=readyaudio1")
    let app = try launch()
    openLibrary(in: app)

    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)

    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 30))
    XCTAssertFalse(app.buttons["Download"].exists)
    play.tap()
    XCTAssertTrue(waitUntil(play, NSPredicate(format: "label == %@", "Pause"), timeout: 6))
    capture("16-ready-audio-playing")
    let seek = openNowPlaying(seeded.title, in: app)
    XCTAssertEqual(XCTWaiter.wait(for: [elapsed(on: seek) { $0 > 0 }], timeout: 6), .completed)
    capture("16-ready-audio-now-playing")
  }

  func testPlaysFromBeginningInsteadOfResuming() throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Start over journey", url: "https://www.youtube.com/watch?v=startover01")
    try service.setPosition(of: seeded.id, to: 20)
    let app = try launch()
    XCTAssertTrue(
      app.buttons["home-hero-play-from-beginning"].waitForExistence(timeout: 30),
      "Home's part-played lead must offer to start over")
    capture("play-from-beginning-home-hero")
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)

    let toggle = app.buttons["detail-play-toggle"]
    XCTAssertTrue(toggle.waitForExistence(timeout: 30))
    XCTAssertEqual(toggle.label, "Resume")
    let fromBeginning = app.buttons["detail-play-from-beginning"]
    XCTAssertTrue(fromBeginning.exists, "A part-played Set must offer to start over")
    capture("play-from-beginning-offered")

    fromBeginning.tap()
    XCTAssertTrue(waitUntil(toggle, NSPredicate(format: "label == %@", "Pause"), timeout: 15))
    var seek = openNowPlaying(seeded.title, in: app)
    XCTAssertEqual(
      XCTWaiter.wait(for: [elapsed(on: seek) { $0 < 10 }], timeout: 8),
      .completed, "A saved position must not be resumed")
    capture("play-from-beginning-from-saved-position")
    let restarted = try service.position(of: seeded.id) { $0 < 10 }
    XCTAssertLessThan(restarted, 10, "The saved position must move back to the start")

    XCTAssertEqual(
      XCTWaiter.wait(for: [elapsed(on: seek) { (10..<20).contains($0) }], timeout: 20), .completed)
    let nowPlayingToggle = app.buttons["now-playing-play-toggle"]
    nowPlayingToggle.tap()
    XCTAssertTrue(
      waitUntil(nowPlayingToggle, NSPredicate(format: "label == %@", "Play"), timeout: 4))
    let paused = try service.position(of: seeded.id, becomesAtLeast: 10)
    XCTAssertGreaterThanOrEqual(paused, 10)
    closeNowPlaying(in: app)
    tapAtCentre(of: row, in: app)
    XCTAssertTrue(toggle.waitForExistence(timeout: 30))
    XCTAssertEqual(toggle.label, "Play")
    XCTAssertTrue(fromBeginning.exists, "The paused Set in the player must offer to start over")
    capture("play-from-beginning-current-paused")

    fromBeginning.tap()
    XCTAssertTrue(waitUntil(toggle, NSPredicate(format: "label == %@", "Pause"), timeout: 5))
    seek = openNowPlaying(seeded.title, in: app)
    XCTAssertEqual(
      XCTWaiter.wait(for: [elapsed(on: seek) { $0 < 10 }], timeout: 5),
      .completed, "The Set in the player must move back to the start")
    capture("play-from-beginning-current-restarted")
    nowPlayingToggle.tap()
    let stored = try service.position(of: seeded.id) { $0 < 10 }
    XCTAssertLessThan(stored, 10)
    try record(
      "play-from-beginning",
      [
        "setId": seeded.id,
        "savedPositionSeconds": 20,
        "afterSavedRestartSeconds": restarted,
        "pausedInPlayerSeconds": paused,
        "afterPlayerRestartSeconds": stored,
      ])
  }

  func testPlaysAndSeeksFromTracklistCues() throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Tracklist journey", url: "https://www.youtube.com/watch?v=tracklist01")
    try service.seedTracklist(seeded.id)
    let app = try launch()
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)

    let tracklist = app.descendants(matching: .any)["tracklist"]
    XCTAssertTrue(tracklist.waitForExistence(timeout: 30))
    let first = app.buttons["cue-0"]
    let second = app.buttons["cue-1"]
    XCTAssertTrue(second.exists)
    XCTAssertEqual(second.label, "Second Cue, Second Artist, starts at 0:12")
    XCTAssertFalse(app.buttons["cue-2"].exists)
    XCTAssertEqual(app.descendants(matching: .any)["cue-2"].label, "Untimed Cue", "Its artist is unknown")
    for _ in 0..<3 {
      if second.isHittable { break }
      app.swipeUp()
    }
    XCTAssertTrue(second.isHittable)
    capture("tracklist-before-play")

    // The player marks the Cue the elapsed time falls in, so a selected Cue places the position.
    let isSelected = NSPredicate(format: "selected == true")
    second.tap()
    XCTAssertTrue(waitUntil(second, isSelected, timeout: 8), "The Set must play from 0:12")
    capture("tracklist-second-cue-playing")

    // A selected Cue bounds the position from below only, so Now Playing reads where it landed.
    // A pause first holds the position while the journey walks there.
    let pause = app.buttons["detail-play-toggle"]
    pause.tap()
    XCTAssertTrue(waitUntil(pause, NSPredicate(format: "label == %@", "Play"), timeout: 4))
    var seek = openNowPlaying(seeded.title, in: app)
    XCTAssertEqual(
      XCTWaiter.wait(for: [elapsed(on: seek) { (10..<20).contains($0) }], timeout: 8), .completed,
      "The 0:12 Cue must play from 0:12")
    try record(
      "tracklist-second-cue",
      ["cueSeconds": 12, "elapsedSeconds": Self.elapsedSeconds(seek.value as? String) ?? -1])
    capture("tracklist-elapsed-after-cue")
    closeNowPlaying(in: app)
    tapAtCentre(of: row, in: app)
    XCTAssertTrue(tracklist.waitForExistence(timeout: 30))

    for _ in 0..<3 {
      if first.isHittable { break }
      app.swipeDown()
    }
    first.tap()
    XCTAssertTrue(waitUntil(first, isSelected, timeout: 5), "The Set must move back to 0:00")
    XCTAssertFalse(second.isSelected)
    XCTAssertTrue(
      waitUntil(pause, NSPredicate(format: "label == %@", "Pause"), timeout: 4),
      "A Cue must play a paused Set")
    capture("tracklist-first-cue-playing")

    pause.tap()
    XCTAssertEqual(pause.label, "Play")

    seek = openNowPlaying(seeded.title, in: app)
    XCTAssertEqual(XCTWaiter.wait(for: [elapsed(on: seek) { $0 < 10 }], timeout: 5), .completed)
    XCTAssertEqual(app.staticTexts["now-playing-cue"].label, "First Cue · First Artist")
    capture("tracklist-now-playing")
  }

  /// At the largest text the player's controls stay apart, large enough to tap and on the screen
  /// with no scroll: with the artwork, with the Tracklist in its place, and on its side. The next
  /// track's name is whole (PAL-4381).
  func testThePlayersControlsStayInReachAtTheLargestText() throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Large text journey", url: "https://www.youtube.com/watch?v=largetext01")
    try service.seedTracklist(seeded.id)
    XCUIDevice.shared.orientation = .portrait
    defer { XCUIDevice.shared.orientation = .portrait }
    let app = launchOrbis(
      address: service.address, token: service.token,
      arguments: [
        "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
      ])
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 30))
    for _ in 0..<3 where !play.isHittable { app.swipeUp() }
    // Paused before the second Cue, so the next track stays on the page.
    play.tap()
    XCTAssertTrue(waitUntil(play, NSPredicate(format: "label == %@", "Pause"), timeout: 8))
    play.tap()
    let seek = openNowPlaying(seeded.title, in: app)

    capture("largest-text-artwork")
    try assertControlsInReach("artwork", in: app)
    let next = app.buttons["now-playing-next-cue-bar"]
    for _ in 0..<4 where next.frame.maxY > seek.frame.minY {
      app.staticTexts["now-playing-title"].swipeUp()
    }
    XCTAssertLessThanOrEqual(next.frame.maxY, seek.frame.minY)
    XCTAssertTrue(next.label.contains("Second Artist — Second Cue"), next.label)
    capture("largest-text-next-track")

    let tracklist = app.buttons["now-playing-tracklist"]
    tracklist.tap()
    let cue = app.buttons["now-playing-cue-1"]
    XCTAssertTrue(cue.waitForExistence(timeout: 10))
    capture("largest-text-tracklist")
    try assertControlsInReach("tracklist", in: app)

    XCUIDevice.shared.orientation = .landscapeLeft
    let window = app.windows.firstMatch
    let isOnItsSide = NSPredicate { _, _ in window.frame.width > window.frame.height }
    XCTAssertTrue(waitUntil(window, isOnItsSide, timeout: 10))
    capture("largest-text-landscape-tracklist")
    try assertControlsInReach("landscape-tracklist", in: app)
    tracklist.tap()
    XCTAssertTrue(cue.waitForNonExistence(timeout: 10))
    capture("largest-text-landscape-artwork")
    try assertControlsInReach("landscape-artwork", in: app)
  }

  /// On its side the player stands in two columns with every control on the screen. A turn of the phone
  /// either way keeps the Tracklist open, and the Set paused or playing on from its place. The Tracklist
  /// button, the only way back to the artwork there, says that it is on (PAL-4546).
  func testThePlayerFitsOnItsSide() throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Landscape journey with a name too long for one line beside the artwork",
      url: "https://www.youtube.com/watch?v=landscape01")
    try service.seedTracklist(seeded.id)
    XCUIDevice.shared.orientation = .portrait
    defer { XCUIDevice.shared.orientation = .portrait }
    let app = launchOrbis(address: service.address, token: service.token)
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 30))
    play.tap()
    XCTAssertTrue(waitUntil(play, NSPredicate(format: "label == %@", "Pause"), timeout: 8))
    play.tap()
    let seek = openNowPlaying(seeded.title, in: app)
    let tracklist = app.buttons["now-playing-tracklist"]
    XCTAssertFalse(tracklist.isSelected)
    tracklist.tap()
    let cue = app.buttons["now-playing-cue-1"]
    XCTAssertTrue(cue.waitForExistence(timeout: 10))

    turn(to: .landscapeLeft, in: app)
    XCTAssertTrue(cue.exists)
    XCTAssertTrue(tracklist.isSelected)
    let playToggle = app.buttons["now-playing-play-toggle"]
    XCTAssertEqual(playToggle.label, "Play")
    // The line may be cut, but a reader hears the whole name.
    XCTAssertEqual(app.staticTexts["now-playing-title"].label, seeded.title)
    XCTAssertTrue(app.staticTexts["now-playing-title"].isHittable)
    capture("landscape-tracklist")
    try assertControlsInReach("landscape-tracklist", in: app)
    let playFrame = playToggle.frame

    tracklist.tap()
    XCTAssertTrue(cue.waitForNonExistence(timeout: 10))
    XCTAssertFalse(tracklist.isSelected)
    XCTAssertEqual(playToggle.frame, playFrame)
    XCTAssertTrue(app.buttons["now-playing-next-cue-bar"].isHittable)
    capture("landscape-artwork")
    try assertControlsInReach("landscape-artwork", in: app)

    tracklist.tap()
    XCTAssertTrue(cue.waitForExistence(timeout: 10))
    for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
      // The Set is 30 seconds long, so each turn starts from its first Cue.
      app.buttons["now-playing-cue-0"].tap()
      XCTAssertTrue(waitUntil(playToggle, NSPredicate(format: "label == %@", "Pause"), timeout: 8))
      wait(for: [elapsed(on: seek) { (2..<12).contains($0) }], timeout: 10)
      let before = try XCTUnwrap(Self.elapsedSeconds(seek.value as? String))
      turn(to: orientation, in: app)
      let after = try XCTUnwrap(Self.elapsedSeconds(seek.value as? String))
      XCTAssertGreaterThanOrEqual(after, before, "the turn moved the place back")
      wait(for: [elapsed(on: seek) { $0 > after }], timeout: 10)
      XCTAssertEqual(playToggle.label, "Pause")
      XCTAssertTrue(cue.exists)
      XCTAssertTrue(tracklist.isSelected)
      // Paused, so "Pause" on the button after the next Cue's tap means that the jump is made.
      playToggle.tap()
      XCTAssertTrue(waitUntil(playToggle, NSPredicate(format: "label == %@", "Play"), timeout: 4))
    }
  }

  private func turn(to orientation: UIDeviceOrientation, in app: XCUIApplication, line: UInt = #line) {
    XCUIDevice.shared.orientation = orientation
    let window = app.windows.firstMatch
    let isTurned = NSPredicate { _, _ in
      (window.frame.width > window.frame.height) == orientation.isLandscape
    }
    XCTAssertTrue(waitUntil(window, isTurned, timeout: 10), line: line)
  }

  private func assertControlsInReach(
    _ name: String, in app: XCUIApplication, line: UInt = #line
  ) throws {
    let controls = [
      "close", "back", "previous-cue", "play-toggle", "next-cue", "forward", "tracklist", "queue",
    ]
    let frames = controls.map { app.buttons["now-playing-\($0)"].frame }
    try record(
      "controls-\(name)",
      Dictionary(uniqueKeysWithValues: zip(controls, frames.map { "\($0)" })))
    XCTAssertTrue(app.buttons["now-playing-play-toggle"].isHittable, line: line)
    XCTAssertFalse(
      app.sliders["now-playing-seek"].frame.intersects(frames[0].insetBy(dx: 0.5, dy: 0.5)),
      "seek under close", line: line)
    let window = app.windows.firstMatch.frame
    for (index, frame) in frames.enumerated() {
      XCTAssertTrue(window.contains(frame), "\(controls[index]) \(frame)", line: line)
      // Half a point for a frame that lands between two pixels.
      XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), 43.5, controls[index], line: line)
      for other in frames.indices.dropFirst(index + 1) {
        XCTAssertFalse(
          frame.insetBy(dx: 0.5, dy: 0.5).intersects(frames[other]),
          "\(controls[index]) \(frame) lies over \(controls[other]) \(frames[other])", line: line)
      }
    }
  }

  func testRefreshKeepsAReadyTracklist() throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Refresh journey", url: "https://www.youtube.com/watch?v=refresh0001")
    try service.seedTracklist(seeded.id)
    let app = try launch()
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)

    XCTAssertTrue(app.descendants(matching: .any)["tracklist"].waitForExistence(timeout: 30))
    let refresh = app.buttons["tracklist-refresh"]
    for _ in 0..<4 {
      if refresh.isHittable { break }
      app.swipeUp()
    }
    XCTAssertTrue(refresh.isHittable)
    capture("tracklist-refresh")

    refresh.tap()
    // The lane's service has no Versos, so the scan finds nothing and the Set keeps its Cues.
    let pending = app.descendants(matching: .any)["tracklist-pending"]
    let settled = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: pending)
    XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 30), .completed)
    XCTAssertTrue(refresh.waitForExistence(timeout: 10))
    XCTAssertTrue(app.buttons["cue-1"].exists)
    capture("tracklist-after-refresh")

    // While Versos scans, the page keeps the Cues and says it is looking.
    try service.holdTracklistRun(seeded.id)
    refresh.tap()
    XCTAssertTrue(pending.waitForExistence(timeout: 10))
    XCTAssertTrue(app.buttons["cue-1"].exists)
    XCTAssertFalse(refresh.exists)
    capture("tracklist-refreshing")
  }

  func testAColdCueNearTheEndStartsAtItsTimestamp() throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Late Cue journey", url: "https://www.youtube.com/watch?v=latecue0001")
    try service.seedLateTracklist(seeded.id)
    let app = try launch()
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)
    let cue = app.buttons["cue-1"]
    XCTAssertTrue(cue.waitForExistence(timeout: 30))
    XCTAssertEqual(cue.label, "Second Cue, Second Artist, starts at 0:26")
    for _ in 0..<3 {
      if cue.isHittable { break }
      app.swipeUp()
    }
    XCTAssertTrue(cue.isHittable)
    capture("cold-late-cue-before-play")
    cue.tap()
    // The player marks the Cue the elapsed time falls in, so a selected Cue places the position.
    XCTAssertTrue(
      waitUntil(cue, NSPredicate(format: "selected == true"), timeout: 6),
      "An explicit Cue must keep its timestamp even within five seconds of the end")
    let deadline = Date().addingTimeInterval(12)
    var finishes = 0
    repeat {
      finishes = try service.set(id: seeded.id)?.finishCount ?? 0
      if finishes > 0 { break }
      usleep(100_000)
    } while Date() < deadline
    usleep(3_000_000)
    finishes = try service.set(id: seeded.id)?.finishCount ?? 0
    capture("cold-late-cue-finished")
    try record(
      "cold-late-cue", ["setId": seeded.id, "requestedSeconds": 26, "finishCount": finishes])
    XCTAssertEqual(
      finishes, 1, "Starting at 26 seconds must finish the 30-second Set within 12 seconds")
  }

  /// Now Playing is the system's sheet (PAL-4365): a short pull springs back, a drag along the seek
  /// bar seeks, and a pull closes it, from the artwork or from the top of the Tracklist. A link
  /// closes it too, so the page it opens is not left under the player.
  func testNowPlayingClosesAsASheet() throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Sheet journey", url: "https://www.youtube.com/watch?v=sheetclose1")
    try service.seedTracklist(seeded.id)
    let app = try launch()
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 30))
    play.tap()

    let seek = openNowPlaying(seeded.title, in: app)
    // The lane's Set lasts 30 seconds, and the player closes when it ends.
    app.buttons["now-playing-play-toggle"].tap()
    let close = app.buttons["now-playing-close"]
    let artwork = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
    let resting = close.frame
    artwork.press(
      forDuration: 0.05, thenDragTo: artwork.withOffset(CGVector(dx: 0, dy: 90)),
      withVelocity: .slow, thenHoldForDuration: 0.3)
    XCTAssertTrue(
      waitUntil(close, NSPredicate { _, _ in close.exists && close.frame == resting }, timeout: 5),
      "a short pull must spring back")

    seek.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).press(
      forDuration: 0.05,
      thenDragTo: seek.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)))
    XCTAssertTrue(close.exists, "a drag along the seek bar must not close the player")
    capture("now-playing-sheet")

    artwork.press(
      forDuration: 0.05, thenDragTo: artwork.withOffset(CGVector(dx: 0, dy: 420)),
      withVelocity: .fast, thenHoldForDuration: 0)
    XCTAssertTrue(close.waitForNonExistence(timeout: 5), "a pull must close the player")

    let miniPlayer = app.buttons.matching(
      NSPredicate(
        format: "identifier == %@ AND label == %@", "mini-player", "Now playing, \(seeded.title)")
    ).firstMatch
    miniPlayer.tap()
    let tracklist = app.buttons["now-playing-tracklist"]
    XCTAssertTrue(tracklist.waitForExistence(timeout: 10))
    tracklist.tap()
    let cue = app.buttons["now-playing-cue-0"]
    XCTAssertTrue(cue.waitForExistence(timeout: 5))
    capture("now-playing-sheet-tracklist")
    cue.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
      forDuration: 0.05, thenDragTo: artwork.withOffset(CGVector(dx: 0, dy: 480)),
      withVelocity: .fast, thenHoldForDuration: 0)
    XCTAssertTrue(
      close.waitForNonExistence(timeout: 5), "a pull from the top of the Tracklist must close it")

    miniPlayer.tap()
    XCTAssertTrue(close.waitForExistence(timeout: 10))
    try openLink(to: seeded)
    XCTAssertTrue(
      close.waitForNonExistence(timeout: 10), "a link must close the player over its page")
    XCTAssertTrue(app.staticTexts["detail-title"].waitForExistence(timeout: 10))
    capture("now-playing-sheet-link")
  }

  private func openLink(to set: LaneService.Set) throws {
    // `app.open` relaunches the app. The system opens the link in the running one.
    XCUIDevice.shared.system.open(try XCTUnwrap(URL(string: "orbis://s/\(set.id)")))
    let prompt = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
    if prompt.waitForExistence(timeout: 5) { prompt.tap() }
  }

  /// Up Next opens over the Tracklist, which stays behind it. A link closes both, and the player
  /// comes back on the Tracklist, without Up Next.
  func testALinkClosesUpNextWithThePlayer() throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Up Next journey", url: "https://www.youtube.com/watch?v=sheetupnext")
    try service.seedTracklist(seeded.id)
    let app = try launch()
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 30))
    play.tap()

    _ = openNowPlaying(seeded.title, in: app)
    // The lane's Set lasts 30 seconds, and the player closes when it ends.
    app.buttons["now-playing-play-toggle"].tap()
    app.buttons["now-playing-tracklist"].tap()
    let cue = app.buttons["now-playing-cue-0"]
    XCTAssertTrue(cue.waitForExistence(timeout: 5))
    app.buttons["now-playing-queue"].tap()
    let queue = app.buttons["queue-done"]
    XCTAssertTrue(queue.waitForExistence(timeout: 5))
    capture("up-next-over-the-tracklist")

    try openLink(to: seeded)
    XCTAssertTrue(queue.waitForNonExistence(timeout: 10), "a link must close Up Next")
    XCTAssertTrue(app.staticTexts["detail-title"].waitForExistence(timeout: 10))
    app.navigationBars.buttons.firstMatch.tap()
    app.buttons.matching(identifier: "mini-player").firstMatch.tap()
    XCTAssertTrue(cue.waitForExistence(timeout: 10), "the player must come back on its Tracklist")
    XCTAssertFalse(
      queue.waitForExistence(timeout: 3), "the player must open without the Up Next it closed with")
    capture("player-after-a-link")
  }

  @MainActor
  func testAnEndedSetStaysOnThePageUntilThePlayerCloses() throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Ending journey", url: "https://www.youtube.com/watch?v=sheetending")
    try service.seedTracklist(seeded.id)
    let app = try launch()
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 30))
    play.tap()

    _ = openNowPlaying(seeded.title, in: app)
    // One picture of the whole page at a time, so the words and the page belong together.
    let deadline = Date().addingTimeInterval(60)
    var isOpen = true
    while isOpen, Date() < deadline {
      let page = Set(identifiers(in: try app.snapshot()))
      isOpen = page.contains("now-playing-close")
      if isOpen {
        XCTAssertFalse(
          page.contains("now-playing-empty"), "the last Set must stay until the page is gone")
      }
    }
    XCTAssertFalse(isOpen, "the player must close when its last Set ends")
  }

  @MainActor
  private func identifiers(in snapshot: any XCUIElementSnapshot) -> [String] {
    [snapshot.identifier] + snapshot.children.flatMap { identifiers(in: $0) }
  }

  /// The page of the Set that plays has no seek bar, so its mini player is the way to the player
  /// (PAL-4387). The bar arrives under the open page, and the page's last line clears it.
  func testThePlayingSetsPageLeadsToThePlayer() throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Own page journey", url: "https://www.youtube.com/watch?v=ownpagemini")
    try service.seedTracklist(seeded.id)
    let app = try launch()
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 30))
    play.tap()

    let pause = app.buttons.matching(
      NSPredicate(format: "identifier == %@ AND label == %@", "mini-player", "Pause")
    ).firstMatch
    XCTAssertTrue(
      pause.waitForExistence(timeout: 10), "the page of the Set that plays must show the mini player")
    // The lane's Set lasts 30 seconds, and the bar goes when it ends.
    pause.tap()
    capture("mini-player-on-set-page")

    let miniPlayer = app.buttons.matching(
      NSPredicate(
        format: "identifier == %@ AND label == %@", "mini-player", "Now playing, \(seeded.title)")
    ).firstMatch
    let facts = app.descendants(matching: .any)["detail-facts"]
    for _ in 0..<6 { app.swipeUp() }
    XCTAssertTrue(
      waitUntil(
        facts, NSPredicate { _, _ in facts.exists && facts.frame.maxY <= miniPlayer.frame.minY },
        timeout: 5), "the page's last line must clear the bar\n\(app.debugDescription)")
    capture("mini-player-set-page-end")

    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertTrue(row.waitForExistence(timeout: 10))
    tapAtCentre(of: row, in: app)
    XCTAssertTrue(app.staticTexts["detail-title"].waitForExistence(timeout: 10))
    XCTAssertTrue(miniPlayer.isHittable, "the bar must stay when the page opens")
    miniPlayer.tap()
    XCTAssertTrue(app.sliders["now-playing-seek"].waitForExistence(timeout: 10))
  }

  /// Play Next is confirmed on the page it was asked from, over the page, and the confirmation goes
  /// by itself (PAL-4392).
  func testPlayNextIsConfirmedOnEachPageAndMovesNothing() throws {
    let service = try LaneService()
    let word = String((0..<8).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement() ?? "a" })
    let seeded = try service.saveReadySet(
      title: "Queued \(word)", url: "https://www.youtube.com/watch?v=\(word)que")
    try service.seedTracklist(seeded.id)
    let app = try launch()
    submitSearch(word, in: app, spot: openSearch(in: app))
    let playNext = app.buttons["Play Next"]
    XCTAssertTrue(playNext.waitForExistence(timeout: 30))
    playNext.tap()
    // Its words are part of the query: read on their own, they can come after it has gone.
    let notice = app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier == %@ AND label == %@", "detail-queue-notice", "Plays next")
    ).firstMatch
    XCTAssertTrue(notice.waitForExistence(timeout: 5), "Search must say what Play Next did")
    capture("queue-confirmed-search")
    XCTAssertTrue(notice.waitForNonExistence(timeout: 6), "the confirmation must go by itself")

    app.buttons["search-top-result"].tap()
    let tracklist = app.descendants(matching: .any)["tracklist"]
    XCTAssertTrue(tracklist.waitForExistence(timeout: 30))
    let queue = app.buttons["detail-queue-actions"]
    XCTAssertTrue(queue.isHittable)
    let resting = tracklist.frame
    queue.tap()
    XCTAssertTrue(notice.waitForExistence(timeout: 5))
    XCTAssertEqual(tracklist.frame, resting, "the confirmation must not push the page down")
    capture("queue-confirmed-set-page")
    XCTAssertTrue(notice.waitForNonExistence(timeout: 6))
  }

  /// The last Set ends while its page is at its end, with the mini player at full size: the bar goes
  /// and the page stays where it is (PAL-4387).
  func testAPageAtItsEndStaysPutWhenTheLastSetEnds() throws {
    let service = try LaneService()
    // A title of several lines makes the page longer than the screen.
    let title = "Page end journey" + String(repeating: ", with a name as long as many have", count: 4)
    let seeded = try service.saveReadySet(
      title: title, url: "https://www.youtube.com/watch?v=pageendmini")
    try service.seedTracklist(seeded.id)
    let app = try launchAndPlay(seeded, at: 8, service: service)
    let play = pausePlayer(in: app)
    assertStaysPut(app.descendants(matching: .any)["detail-facts"], resuming: play, in: app)
    capture("set-page-end-after-last-set")
  }

  /// The same for the Library, the first page of a tab: every page keeps the room (PAL-4451).
  func testTheLibraryAtItsEndStaysPutWhenTheLastSetEnds() throws {
    let service = try LaneService()
    let word = String((0..<7).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement() ?? "a" })
    // Older Sets fill more than a screen under the one that plays, as other journeys' Sets do.
    let older = try (0..<12).map { index in
      try service.saveSet(
        title: "Older \(index) \(word)",
        url: "https://www.youtube.com/watch?v=\(word)e\(String(format: "%03d", index))")
    }
    let playing = try service.saveReadySet(
      title: "Library end \(word)", url: "https://www.youtube.com/watch?v=\(word)last")
    addTeardownBlock { for set in older + [playing] { _ = try? service.removeSet(set.id) } }
    // The Library ends with its oldest Set, which another journey may have saved.
    let oldest = try XCTUnwrap(service.library().last)
    XCTAssertNotEqual(oldest.id, playing.id)
    let app = try launchAndPlay(playing, at: 8, service: service)
    let play = pausePlayer(in: app)
    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10))

    assertStaysPut(
      app.descendants(matching: .any)["set-row-\(oldest.id)"], resuming: play, in: app)
    capture("library-end-after-last-set")
  }

  /// The same for the pages the two journeys above do not open: a Set opened from another Set's
  /// page, a Playlist, a Person and the Group Library (PAL-4451).
  func testEveryOtherPageAtItsEndStaysPutWhenTheLastSetEnds() throws {
    let service = try LaneService()
    let friend = try LaneService.settingsPerson()
    try service.turnOnSocial()
    try friend.turnOnSocial()
    let word = String((0..<7).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement() ?? "a" })
    // Ten rows make each page longer than the screen. One creator makes each Set's page offer the
    // others, and a friend who saved them too has them on their page and in the Group Library.
    let sets = try (0..<10).map { index in
      let title = "Every page \(index) \(word)"
      let url = "https://www.youtube.com/watch?v=\(word)p\(String(format: "%03d", index))"
      let set = try service.saveReadySet(title: title, url: url)
      try service.dress(set.id, index: index, creator: "Harbour \(word)", seconds: 30)
      _ = try friend.saveSet(title: title, url: url)
      return set
    }
    let playlist = try service.createPlaylist(named: "Every page \(word)")
    try service.setMembers(of: playlist.id, to: sets.map(\.id))
    addTeardownBlock {
      try? service.deletePlaylist(playlist.id)
      for set in sets {
        _ = try? friend.removeSet(set.id)
        _ = try? service.removeSet(set.id)
      }
    }
    // Lists start with the newest Set, and the Playlist with the first.
    let (above, under, inPerson, inGroup, inPlaylist) = (sets[9], sets[8], sets[7], sets[6], sets[0])
    try service.seedNoTracklist(under.id)
    try service.seedTracklist(above.id)
    try service.emptyQueue(with: above.id)
    for set in [above, inPerson, inGroup, inPlaylist] { try service.setPosition(of: set.id, to: 8) }
    let app = launchOrbis(
      address: service.address, token: service.token, arguments: ["-orbisKeepsTabBar"])

    openLibrary(in: app)
    open(app.descendants(matching: .any)["set-row-\(under.id)"], in: app)
    open(app.buttons["more-from-creator-card-\(above.id)"], in: app)
    let title = app.staticTexts.matching(
      NSPredicate(format: "identifier == 'detail-title' AND label BEGINSWITH %@", above.title)
    ).firstMatch
    XCTAssertTrue(title.waitForExistence(timeout: 30), app.debugDescription)
    assertStaysPut(
      "set-above-a-set", playing: app.buttons["detail-play-toggle"].firstMatch,
      end: app.descendants(matching: .any)["detail-facts"].firstMatch, in: app)

    selectTab("Playlists", in: app, sidebarIdentifier: "sidebar-playlists")
    open(app.buttons["playlist-row-\(playlist.name)"].firstMatch, in: app)
    assertStaysPut(
      "playlist", playing: app.descendants(matching: .any)["playlist-member-\(inPlaylist.id)"],
      end: app.descendants(matching: .any)["playlist-member-\(sets[9].id)"], in: app)

    selectTab("People", in: app, sidebarIdentifier: "sidebar-people")
    let name = try friend.me().username
    open(app.buttons["person-\(name)"], in: app)
    XCTAssertTrue(
      app.descendants(matching: .any)["person-page"].waitForExistence(timeout: 30),
      app.debugDescription)
    assertStaysPut(
      "person", playing: row(inPerson.title, in: app),
      end: app.descendants(matching: .any)["people-appear-\(name)"].firstMatch, in: app)

    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertTrue(app.navigationBars["People"].waitForExistence(timeout: 30), app.debugDescription)
    open(app.buttons["group-library"], in: app)
    XCTAssertTrue(
      app.descendants(matching: .any)["group-library-page"].waitForExistence(timeout: 30),
      app.debugDescription)
    // The friend's oldest Set ends the list, which another journey may have saved.
    let oldest = try XCTUnwrap(friend.library().last)
    assertStaysPut(
      "group-library", playing: row("\(inGroup.title), saved by", in: app),
      end: app.buttons["group-save-\(oldest.id)"], in: app)
  }

  private func row(_ label: String, in app: XCUIApplication) -> XCUIElement {
    app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
  }

  /// Opens what a row or a card leads to, scrolling to it when the page draws it further down.
  private func open(_ element: XCUIElement, in app: XCUIApplication) {
    _ = element.waitForExistence(timeout: 30)
    for _ in 0..<8 where !(element.exists && element.isHittable) { app.swipeUp(velocity: .slow) }
    XCTAssertTrue(element.exists, app.debugDescription)
    settle()
    tapAtCentre(of: element, in: app)
  }

  /// Plays a Set from the page on screen, where the mini player must move nothing as it comes, and
  /// then lets it end with the page at its end.
  private func assertStaysPut(
    _ page: String, playing control: XCUIElement, end: XCUIElement, in app: XCUIApplication,
    file: StaticString = #filePath, at sourceLine: UInt = #line
  ) {
    XCTAssertTrue(
      waitUntil(control, NSPredicate(format: "hittable == true"), timeout: 30),
      "\(page) must offer the Set\n\(app.debugDescription)", file: file, line: sourceLine)
    uncover(control, in: app)
    settle()
    let top = control.frame.minY
    // A row's artwork plays, and the rest of some rows opens the Set.
    control.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
    let play = pausePlayer(in: app, file: file, at: sourceLine)
    settle()
    XCTAssertEqual(
      control.frame.minY, top, accuracy: 1, "\(page) must not move as the mini player comes",
      file: file, line: sourceLine)
    capture("\(page)-mini-player-came")

    assertStaysPut(end, resuming: play, in: app, file: file, at: sourceLine)
    capture("\(page)-end-after-last-set")
    XCTAssertTrue(
      !control.exists || control.frame.minY < top - 64,
      "\(page) must be long enough to drop when its room goes", file: file, line: sourceLine)
  }

  /// Pauses the Set as soon as the mini player shows, so that it waits for a slow Mac to look, and
  /// returns the button that plays on.
  private func pausePlayer(
    in app: XCUIApplication, file: StaticString = #filePath, at sourceLine: UInt = #line
  ) -> XCUIElement {
    let pause = miniPlayerButton("Pause", in: app)
    XCTAssertTrue(
      pause.waitForExistence(timeout: 20), "the mini player must show", file: file,
      line: sourceLine)
    pause.tap()
    let play = miniPlayerButton("Play", in: app)
    XCTAssertTrue(play.waitForExistence(timeout: 10), file: file, line: sourceLine)
    return play
  }

  private func miniPlayerButton(_ label: String, in app: XCUIApplication) -> XCUIElement {
    app.buttons.matching(
      NSPredicate(format: "identifier == %@ AND label == %@", "mini-player", label)
    ).firstMatch
  }

  /// Plays a Set from its page, `seconds` into the lane's 30, with a tab bar that keeps its size.
  private func launchAndPlay(
    _ set: LaneService.Set, at seconds: Int, service: LaneService
  ) throws -> XCUIApplication {
    try service.emptyQueue(with: set.id)
    try service.setPosition(of: set.id, to: seconds)
    let app = launchOrbis(
      address: service.address, token: service.token, arguments: ["-orbisKeepsTabBar"])
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(set.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)
    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 30))
    play.tap()
    return app
  }

  /// Scrolls to the end of the page, where `line` stands, then plays the last Set on and looks at
  /// the line as it ends.
  private func assertStaysPut(
    _ line: XCUIElement, resuming play: XCUIElement, in app: XCUIApplication,
    file: StaticString = #filePath, at sourceLine: UInt = #line
  ) {
    let miniPlayer = app.buttons.matching(identifier: "mini-player").firstMatch
    XCTAssertTrue(miniPlayer.waitForExistence(timeout: 10), file: file, line: sourceLine)
    // A page can be as long as the journeys before this one made it.
    for _ in 0..<30 where !(line.exists && line.frame.maxY <= miniPlayer.frame.minY) {
      app.swipeUp(velocity: .fast)
    }
    // Once more, for the space under the line.
    app.swipeUp(velocity: .fast)
    settle()
    XCTAssertTrue(
      line.exists, "the page must end with the line\n\(app.debugDescription)", file: file,
      line: sourceLine)
    let resting = line.frame.minY
    XCTAssertTrue(miniPlayer.exists, "the Set must still be there", file: file, line: sourceLine)
    XCTAssertLessThanOrEqual(
      miniPlayer.frame.maxY, app.tabBars.firstMatch.frame.minY, "the bar must be at full size",
      file: file, line: sourceLine)
    play.tap()
    XCTAssertTrue(
      miniPlayer.waitForNonExistence(timeout: 60), "the bar goes with the last Set", file: file,
      line: sourceLine)
    XCTAssertEqual(
      line.frame.minY, resting, accuracy: 1, "the page must stay where it is", file: file,
      line: sourceLine)
  }

  func testMiniPlayerNowPlayingAndStoredPosition() throws {
    let service = try LaneService()
    let seeded = try service.saveReadySet(
      title: "Now Playing journey", url: "https://www.youtube.com/watch?v=nowplaying1")
    let app = try launch()
    openLibrary(in: app)
    let row = app.descendants(matching: .any)["set-row-\(seeded.id)"]
    XCTAssertTrue(row.waitForExistence(timeout: 60))
    tapAtCentre(of: row, in: app)

    let play = app.buttons["detail-play-toggle"]
    XCTAssertTrue(play.waitForExistence(timeout: 30))
    play.tap()
    capture("17-playing-on-set-page")

    app.navigationBars.buttons.firstMatch.tap()
    let miniToggle = app.buttons.matching(
      NSPredicate(format: "identifier == %@ AND label == %@", "mini-player", "Pause")
    ).firstMatch
    XCTAssertTrue(miniToggle.waitForExistence(timeout: 10))
    XCTAssertEqual(miniToggle.label, "Pause")
    capture("18-mini-player")

    let openNowPlaying = app.buttons.matching(
      NSPredicate(
        format: "identifier == %@ AND label == %@", "mini-player", "Now playing, \(seeded.title)")
    ).firstMatch
    openNowPlaying.tap()
    let title = app.staticTexts["now-playing-title"]
    XCTAssertTrue(title.waitForExistence(timeout: 10))
    XCTAssertEqual(title.label, seeded.title)
    let seek = app.sliders["now-playing-seek"]
    XCTAssertEqual(XCTWaiter.wait(for: [elapsed(on: seek) { $0 > 0 }], timeout: 4), .completed)
    let beforePause = try service.set(id: seeded.id)?.playbackPositionSeconds ?? 0
    // The pause must report a later position than the one stored, so the Set plays on past it.
    XCTAssertEqual(
      XCTWaiter.wait(for: [elapsed(on: seek) { $0 >= beforePause + 2 }], timeout: 10), .completed,
      "playback must move on from the stored position")
    let pause = app.buttons.matching(
      NSPredicate(format: "identifier == %@ AND label == %@", "now-playing-play-toggle", "Pause")
    ).firstMatch
    pause.tap()
    let resume = app.buttons.matching(
      NSPredicate(format: "identifier == %@ AND label == %@", "now-playing-play-toggle", "Play")
    ).firstMatch
    XCTAssertTrue(resume.waitForExistence(timeout: 4))
    capture("19-now-playing-paused")

    let stored = try service.position(of: seeded.id, becomesAtLeast: beforePause + 1)
    XCTAssertGreaterThan(stored, beforePause)
    XCTAssertLessThan(stored, 30)
    let storedTitle = try service.set(id: seeded.id)?.title
    XCTAssertEqual(storedTitle, seeded.title)
    try record(
      "playback-position",
      [
        "setId": seeded.id,
        "expected": [
          "title": seeded.title, "minimumPositionSeconds": beforePause + 1,
          "maximumPositionSeconds": 29,
        ],
        "stored": [
          "title": storedTitle ?? "", "positionBeforePauseSeconds": beforePause,
          "positionSeconds": stored,
        ],
      ])
  }

}
