import Foundation
import OrbisDesign
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

@MainActor
final class PlaybackDiagnosticsTests: XCTestCase {
  private func decode(_ text: String) throws -> PlaybackDiagnostics.Report {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(PlaybackDiagnostics.Report.self, from: Data(text.utf8))
  }

  func testReportCapsEntriesBytesAndNonFiniteNumbers() throws {
    let diagnostics = PlaybackDiagnostics(maxReportBytes: 4_096)
    var snapshot = PlaybackDiagnostics.Snapshot()
    snapshot.actualTime = .init(.nan)
    snapshot.displayedTime = .init(.infinity)
    snapshot.rate = .init(-.infinity)

    for index in 0..<300 {
      diagnostics.record(
        .command(.init(kind: .seek, origin: .app, target: .init(Double(index)))),
        snapshot: snapshot,
        wallTime: Date(timeIntervalSince1970: Double(index)), uptime: Double(index))
    }

    let text = diagnostics.report(current: snapshot)
    let report = try decode(text)
    XCTAssertLessThanOrEqual(Data(text.utf8).count, 4_096)
    XCTAssertLessThanOrEqual(report.entries.count, 256)
    XCTAssertGreaterThan(report.evictedCount, 44)
    XCTAssertEqual(report.entries.map(\.sequence), report.entries.map(\.sequence).sorted())
    XCTAssertEqual(report.entries.last?.sequence, 300)
    XCTAssertNil(report.current.actualTime.value)
    XCTAssertNil(report.current.displayedTime.value)
    XCTAssertNil(report.current.rate.value)
  }

  /// The device's own uptime says when it last started, so a report counts from the run's start
  /// (PAL-4334).
  func testUptimeCountsFromTheStartOfTheRun() throws {
    let before = ProcessInfo.processInfo.systemUptime
    let diagnostics = PlaybackDiagnostics()
    diagnostics.record(.stalled, snapshot: .init())
    let report = try decode(diagnostics.report(current: .init()))
    let run = 0...(ProcessInfo.processInfo.systemUptime - before)
    let recorded = try XCTUnwrap(report.entries.first?.uptime.value)
    let generated = try XCTUnwrap(report.generatedUptime.value)
    XCTAssertTrue(run.contains(recorded), "\(recorded) is not in \(run)")
    XCTAssertTrue(run.contains(generated), "\(generated) is not in \(run)")
    XCTAssertLessThanOrEqual(recorded, generated)
  }

  func testPrivatePlaybackValuesAndSDKErrorTextNeverEnterAReport() throws {
    let setID = "set-7381"
    let privateTitle = "Private Sunday mix"
    let privateToken = "secret-token-9917"
    let privateAddress = "https://private.example.test/secret"
    let localized = "Could not load \(privateAddress)?token=\(privateToken)"
    let error = NSError(
      domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
      userInfo: [NSLocalizedDescriptionKey: localized])
    let described = AudioPlayer.describe(error)
    XCTAssertFalse(described.contains(localized))
    XCTAssertFalse(described.contains(privateAddress))
    XCTAssertFalse(described.contains(privateToken))

    let set = SavedSet(
      id: setID, url: privateAddress, title: privateTitle, source: .youtube, tags: [],
      createdAt: "2026-01-01T00:00:00.000Z", releasedAt: nil, creator: nil,
      artworkUrl: nil, artworkLargeUrl: nil, durationSeconds: 30, metadataState: "enriched",
      downloadState: "ready", playlistIds: [], playbackPositionSeconds: 0, listenCount: 0,
      finishCount: 0, lastListenedAt: nil)
    let player = AudioPlayer(session: .init(start: { false }, end: {}))
    defer { player.stop() }
    player.play(
      set: set, baseURL: try XCTUnwrap(URL(string: privateAddress)), token: privateToken,
      autoplay: false)
    player.recordError(error)
    let report = player.playbackReport()
    for privateValue in [privateTitle, privateToken, privateAddress, localized] {
      XCTAssertFalse(report.contains(privateValue), "Report leaked \(privateValue)")
    }
    XCTAssertTrue(report.contains("\"setId\":\"\(setID)\""), "Report names the playing Set")
    XCTAssertNoThrow(try decode(report))
  }

  func testRoutineSamplesRetainAnIncidentAndFullSnapshotsStayBounded() throws {
    var snapshot = PlaybackDiagnostics.Snapshot()
    snapshot.state = .playing
    snapshot.itemState = .ready
    snapshot.actualTime = .init(123.456)
    snapshot.displayedTime = .init(123.456)
    snapshot.duration = .init(7_200)
    snapshot.rate = .init(1)
    snapshot.sessionReady = true
    snapshot.bufferRanges = (0..<8).map {
      .init(start: .init(Double($0) * 20.123456), duration: .init(10.123456))
    }
    snapshot.access = .init(
      bytesTransferred: 1_234_567, transferDuration: .init(12.3456),
      observedBitrate: .init(128_000.123), indicatedBitrate: .init(128_000),
      stalls: 1, downloadedDuration: .init(120.1234))

    let incidents = PlaybackDiagnostics()
    incidents.record(
      .discontinuity(.init(mediaDelta: .init(-1), wallDelta: .init(0.5), rate: .init(1), gap: .init(-1.5))),
      snapshot: snapshot)
    for _ in 0..<300 { incidents.record(.sample, snapshot: snapshot) }
    let incidentReport = try decode(incidents.report(current: snapshot))
    XCTAssertTrue(
      incidentReport.entries.contains { if case .discontinuity = $0.event { true } else { false } },
      "Routine samples must not evict the incident")

    let full = PlaybackDiagnostics()
    for index in 0..<256 {
      full.record(.command(.init(kind: .seek, origin: .app, target: .init(Double(index)))), snapshot: snapshot)
    }
    let text = full.report(current: snapshot)
    let report = try decode(text)
    XCTAssertLessThanOrEqual(text.utf8.count, PlaybackDiagnostics.reportByteLimit)
    XCTAssertLessThanOrEqual(report.entries.count, PlaybackDiagnostics.retainedEntryLimit)
    XCTAssertEqual(report.entries.last?.sequence, 256)
    let attachment = XCTAttachment(data: Data(text.utf8), uniformTypeIdentifier: "public.json")
    attachment.name = "full-playback-report-\(report.entries.count)-entries-\(text.utf8.count)-bytes"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  // MARK: - Where the time goes from a tap to a visible change

  /// Each timing entry encodes only its own fields, in the shape the relay accepts: a `status`
  /// with no answer is absent, never null.
  func testTimingEntriesEncodeOnlyTheirOwnFields() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let cases: [(PlaybackDiagnostics.Event, String)] = [
      (.playHeld(.init(reason: .isCheckingResume)), #"{"playHeld":{"_0":{"reason":"isCheckingResume"}}}"#),
      (.soundStarted(.init(msSinceCommand: .init(2105.5))), #"{"soundStarted":{"_0":{"msSinceCommand":2105.5}}}"#),
      (.download(.tapped), #"{"download":{"_0":{"phase":"tapped"}}}"#),
      (.download(.answered(ms: 412.5, status: nil)), #"{"download":{"_0":{"ms":412.5,"phase":"answered"}}}"#),
      (
        .download(.answered(ms: 412.5, status: 202)),
        #"{"download":{"_0":{"ms":412.5,"phase":"answered","status":202}}}"#
      ),
      (.download(.shown(.queued)), #"{"download":{"_0":{"capsule":"queued","phase":"shown"}}}"#),
      (.scrub(.began), #"{"scrub":{"_0":{"phase":"began"}}}"#),
      (
        .scrub(.ended(dragMs: 840, valueChanges: 12)),
        #"{"scrub":{"_0":{"dragMs":840,"phase":"ended","valueChanges":12}}}"#
      ),
      (
        .api(.init(APITiming(route: .queue, milliseconds: 2003.25, outcome: .ok, status: 200))),
        #"{"api":{"_0":{"ms":2003.25,"outcome":"ok","route":"GET /queue","status":200}}}"#
      ),
      (
        .api(.init(APITiming(route: .activeQueue, milliseconds: .nan, outcome: .timeout, status: nil))),
        #"{"api":{"_0":{"ms":null,"outcome":"timeout","route":"PUT /queue/active"}}}"#
      ),
      (
        .appOpened(.init(start: .cold, key: .found, librarySource: .disk, msToLibrary: .init(12.5))),
        #"{"appOpened":{"_0":{"key":"found","librarySource":"disk","msToLibrary":12.5,"start":"cold"}}}"#
      ),
      (
        .appOpened(.init(start: .cold, key: .absent, librarySource: .absent, msToLibrary: nil)),
        #"{"appOpened":{"_0":{"key":"none","librarySource":"none","start":"cold"}}}"#
      ),
    ]
    for (event, expected) in cases {
      let data = try encoder.encode(event)
      XCTAssertEqual(String(decoding: data, as: UTF8.self), expected)
      XCTAssertEqual(try JSONDecoder().decode(PlaybackDiagnostics.Event.self, from: data), event)
    }
  }

  /// A Download tap records the tap, the first phase the control shows after it, and the
  /// service's answer with its status and time; the request's own timing comes just before.
  func testADownloadTapRecordsTappedShownAndAnswered() async throws {
    let set = """
      {"id":"1","url":"https://www.youtube.com/watch?v=abcdefghijk","title":"Seeded set",
      "source":"youtube","tags":[],"createdAt":"2026-01-01T00:00:00.000Z","creator":null,
      "artworkUrl":null,"durationSeconds":5400,"metadataState":"enriched",
      "downloadState":"STATE","playlistIds":[],"playbackPositionSeconds":0,"listenCount":0,
      "finishCount":0,"lastListenedAt":null}
      """
    let model = AppModel(
      client: OrbisClient(
        address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
        session: StubProtocol.session(
          responder: { request in
            switch (request.httpMethod, request.url?.path()) {
            case ("POST", "/sets/1/audio/download"):
              (202, set.replacingOccurrences(of: "STATE", with: "queued"))
            case ("GET", "/sets"):
              (200, "{\"sets\":[\(set.replacingOccurrences(of: "STATE", with: "queued"))]}")
            case ("POST", "/diagnostics/playback"): (404, "{}")
            default: (200, "{}")
            }
          },
          holding: { $0.httpMethod == "POST" && $0.url?.path() == "/sets/1/audio/download" ? 0.3 : 0 })
      ), settings: MemoryClientSettings())
    defer { model.signOut() }
    let saved = try JSONDecoder().decode(
      SavedSet.self, from: Data(set.replacingOccurrences(of: "STATE", with: "none").utf8))
    model.library = .loaded([saved])

    model.downloadControlShowed(.available, for: "1")
    model.markDownloadRequested("1")
    // What the control's `onChange` does when the tap moves it on, twice as a redraw may.
    model.downloadControlShowed(model.downloadPhase(saved), for: "1")
    model.downloadControlShowed(model.downloadPhase(saved), for: "1")
    await model.downloadAudio("1")

    let entries = try decode(model.audioPlayer.playbackReport()).entries
    let downloads = entries.compactMap { entry -> PlaybackDiagnostics.DownloadEvent? in
      guard case .download(let event) = entry.event else { return nil }
      return event
    }
    XCTAssertEqual(downloads.map(\.phase), [.tapped, .shown, .answered])
    XCTAssertEqual(downloads[1].capsule, .queued)
    XCTAssertEqual(downloads[2].status, 202)
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(downloads[2].ms?.value), 250, "the 0.3 s hold")
    let answered = try XCTUnwrap(
      entries.firstIndex { if case .download(let event) = $0.event { event.phase == .answered } else { false } })
    guard case .api(let api) = entries[answered - 1].event else {
      return XCTFail("the request's timing must come just before the answer")
    }
    XCTAssertEqual(api.route, .download)
    XCTAssertEqual(api.outcome, .ok)
    XCTAssertEqual(api.status, 202)
    XCTAssertEqual(api.ms, downloads[2].ms)
  }

  /// A drag on the seek bar records its start once and its end with how long it took and how
  /// many times it moved the value, before the seek it sends.
  func testADragOnTheSeekBarRecordsItsStartAndItsEnd() throws {
    let player = AudioPlayer(
      session: OwnSession().session, engines: { FakeEngine(source: $0.source) })
    defer { player.stop() }
    player.play(
      set: SavedSet(
        id: "1", url: "https://www.youtube.com/watch?v=abcdefghijk", title: "Night session",
        source: .youtube, tags: [], createdAt: "2026-01-01T00:00:00.000Z", releasedAt: nil,
        creator: nil, artworkUrl: nil, artworkLargeUrl: nil, durationSeconds: 3600,
        metadataState: "enriched", downloadState: "ready", playlistIds: [],
        playbackPositionSeconds: 0, listenCount: 0, finishCount: 0, lastListenedAt: nil),
      baseURL: try XCTUnwrap(URL(string: "http://10.255.255.1:9")), token: "token",
      autoplay: false)

    player.scrubEnded()
    // The bar's value can change before it says editing began; that change starts the drag.
    player.scrubMoved()
    player.scrubBegan()
    player.scrubMoved()
    player.scrubMoved()
    player.scrubEnded()
    player.seek(to: 900)

    let events = try decode(player.playbackReport()).entries.map(\.event)
    let scrubs = events.compactMap { event -> PlaybackDiagnostics.ScrubEvent? in
      guard case .scrub(let scrub) = event else { return nil }
      return scrub
    }
    XCTAssertEqual(scrubs.map(\.phase), [.began, .ended])
    XCTAssertEqual(scrubs.last?.valueChanges, 3)
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(scrubs.last?.dragMs?.value), 0)
    let ended = try XCTUnwrap(events.firstIndex(of: .scrub(try XCTUnwrap(scrubs.last))))
    XCTAssertEqual(events[ended + 1], .command(.init(kind: .seek, origin: .app, target: .init(900))))
  }
}
