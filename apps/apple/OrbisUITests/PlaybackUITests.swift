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
    XCTAssertTrue(app.descendants(matching: .any)["cue-2"].exists)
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
    XCTAssertFalse(app.buttons.matching(identifier: "mini-player").firstMatch.exists)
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
