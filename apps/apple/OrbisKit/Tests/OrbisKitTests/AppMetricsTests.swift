import Foundation
import OrbisKitTesting
import XCTest

@testable import OrbisKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

final class AppMetricsTests: XCTestCase {
  private static let period = DateInterval(
    start: Date(timeIntervalSince1970: 1_798_000_000), duration: 86_400)
  private static let source = AppMetricsReport.Source(
    appVersion: "0.1.0", appBuild: "412", osName: "iOS",
    osVersion: AppMetricsReport.Source.osVersion(number: "27.0", build: "24A434"), device: "iPhone18,1")

  /// Every metric present, each with its own value.
  private static func fullDay() -> AppMetricValues {
    var day = AppMetricValues()
    for (index, metric) in AppMetric.allCases.enumerated() { day[metric] = Double(index + 1) }
    return day
  }

  private static func report(
    _ day: AppMetricValues, id: UUID = UUID(), multipleVersions: Bool = false
  ) -> AppMetricsReport? {
    AppMetricsReport(
      id: id, source: source, period: period, multipleVersions: multipleVersions, day: day,
      states: AppActivity.allCases.compactMap { .init(state: $0, seconds: 3_600.5, values: day) },
      stateLimitExceeded: false)
  }

  func testAFullDayBecomesUsageAndSpeedWithNothingLeftOut() throws {
    let report = try XCTUnwrap(Self.report(Self.fullDay()))
    let usage = try XCTUnwrap(report.usage)
    let speed = try XCTUnwrap(report.speed)
    XCTAssertEqual(usage.merging(speed) { _, _ in -1 }, Self.fullDay().values)
    XCTAssertEqual(usage[.cpuSeconds], Self.fullDay()[.cpuSeconds])
    XCTAssertEqual(speed[.launchMs], Self.fullDay()[.launchMs])
    XCTAssertEqual(report.states?.map(\.state), AppActivity.allCases)
    XCTAssertNil(report.states?.first?.values[.cpuSeconds], "MetricKit does not split it by state")
  }

  /// 16 values and at most 8 facts about the report keep a record within 24 attributes.
  func testNoEventHoldsMoreThanSixteenMetrics() throws {
    let report = try XCTUnwrap(Self.report(Self.fullDay()))
    let events = [report.usage, report.speed].compactMap(\.self) + (report.states ?? []).map(\.values)
    XCTAssertEqual(events.count, 5)
    for event in events { XCTAssertLessThanOrEqual(event.count, 16) }
  }

  func testAMissingMetricIsLeftOutAndNeverZero() throws {
    var day = Self.fullDay()
    day[.gpuSeconds] = nil
    day[.pixelLuminance] = .nan
    day[.wifiUpBytes] = -1
    day[.backgroundMemoryExits] = 0
    let usage = try XCTUnwrap(Self.report(day)?.usage)
    XCTAssertEqual(
      AppMetric.usage.subtracting(usage.keys), [.gpuSeconds, .pixelLuminance, .wifiUpBytes])
    XCTAssertEqual(usage[.backgroundMemoryExits], 0, "a measured 0 is sent")
  }

  func testAPartOfADayWithNoMetricsIsLeftOut() {
    XCTAssertNil(
      AppMetricsReport(
        source: Self.source, period: Self.period, multipleVersions: false, day: AppMetricValues()))
    var day = AppMetricValues()
    day[.cpuSeconds] = 3
    let report = AppMetricsReport(
      source: Self.source, period: Self.period, multipleVersions: false, day: day)
    XCTAssertEqual(report?.usage, [.cpuSeconds: 3])
    XCTAssertNil(report?.speed)
    XCTAssertNil(report?.states)
  }

  func testAMedianIsTheMiddleOfItsBucket() {
    var day = AppMetricValues()
    day.setMedian(.launchMs, count: .launchCount, of: [.init(start: 400, end: 500, count: 1)])
    XCTAssertEqual(day[.launchMs], 450)
    XCTAssertEqual(day[.launchCount], 1)
    day.setMedian(
      .resumeMs, count: .resumeCount,
      of: [.init(start: 150, end: 160, count: 5), .init(start: 100, end: 110, count: 4)])
    XCTAssertEqual(day[.resumeMs], 155)
    XCTAssertEqual(day[.resumeCount], 9)
    day.setMedian(.prewarmedLaunchMs, count: .prewarmedLaunchCount, of: [])
    XCTAssertNil(day[.prewarmedLaunchMs])
    XCTAssertEqual(day[.prewarmedLaunchCount], 0)
    day.setTotal(
      .hangMs, count: .hangCount,
      of: [.init(start: 200, end: 300, count: 2), .init(start: 1_000, end: 1_100, count: 1)])
    XCTAssertEqual(day[.hangMs], 1_550)
    XCTAssertEqual(day[.hangCount], 3)
  }

  func testAHangWithNoUpperLimitSendsNoCountWithoutItsTime() {
    var day = AppMetricValues()
    let known = AppMetricValues.Bucket(start: 200, end: 300, count: 2)
    day.setTotal(.hangMs, count: .hangCount, of: [known, .init(start: 5_000, end: .infinity, count: 1)])
    XCTAssertNil(day[.hangMs])
    XCTAssertNil(day[.hangCount])
    day.setTotal(.hangMs, count: .hangCount, of: [known, .init(start: 5_000, end: .infinity, count: 0)])
    XCTAssertEqual(day[.hangMs], 500, "an empty bucket has no time to miss")
    XCTAssertEqual(day[.hangCount], 2)
  }

  func testAHitchRatioFollowsItsOwnUnit() {
    XCTAssertEqual(AppMetricValues.hitchMsPerSecond(4.5, unit: "ms per s"), 4.5)
    XCTAssertEqual(AppMetricValues.hitchMsPerSecond(0.0045, unit: ""), 4.5, accuracy: 0.000_1)
  }

  func testStatesThatDifferNameNoActivity() {
    XCTAssertEqual(AppActivity(agreedBy: ["browsing"]), .browsing)
    XCTAssertEqual(AppActivity(agreedBy: ["browsing", "browsing"]), .browsing)
    XCTAssertNil(AppActivity(agreedBy: ["browsing", "playingOnScreen"]))
    XCTAssertNil(AppActivity(agreedBy: []))
  }

  func testAReportThatSpansTwoBuildsSaysSo() throws {
    let report = try XCTUnwrap(Self.report(Self.fullDay(), multipleVersions: true))
    XCTAssertTrue(report.multipleVersions)
    XCTAssertEqual(report.source.appBuild, "412", "the build measured, not this one")
  }

  func testAnOlderSystemsVersionReadsAsPlaybackDiagnosticsWriteIt() {
    XCTAssertEqual(
      AppMetricsReport.Source.osVersion(fromMetaData: "iPhone OS 26.2 (23C55)"),
      "Version 26.2 (Build 23C55)")
    XCTAssertEqual(AppMetricsReport.Source.osVersion(fromMetaData: "unknown"), "unknown")
  }

  func testTheStateFollowsTheSoundAndTheScreen() {
    XCTAssertEqual(AppActivity(wantsSound: true, isOnScreen: true), .playingOnScreen)
    XCTAssertEqual(AppActivity(wantsSound: true, isOnScreen: false), .playingInBackground)
    XCTAssertEqual(AppActivity(wantsSound: false, isOnScreen: true), .browsing)
    XCTAssertNil(AppActivity(wantsSound: false, isOnScreen: false))
  }

  /// `apps/server/src/app-metrics.test.ts` sends this file through the service's own schema.
  func testTheBodyIsTheOneTheServiceTests() throws {
    let ids = try (1...3).map {
      try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-00000000000\($0)"))
    }
    let hang = try XCTUnwrap(AppMetricsReport.Hang(ms: 2_250, state: .browsing))
    let upload = AppMetricsUpload([
      try XCTUnwrap(Self.report(Self.fullDay(), id: ids[0])),
      AppMetricsReport(
        id: ids[1], source: Self.source, period: Self.period,
        crash: .init(signal: 11, exceptionType: 1, category: .badAccess, state: .playingInBackground)),
      AppMetricsReport(id: ids[2], source: Self.source, period: Self.period, hang: hang),
    ])
    let file = URL(filePath: #filePath).deletingLastPathComponent()
      .appending(path: "../../../../server/src/fixtures/metrics-upload.json").standardizedFileURL
    let written = try JSONSerialization.jsonObject(with: upload.encoded()) as? NSDictionary
    let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary
    XCTAssertEqual(try XCTUnwrap(written), try XCTUnwrap(expected))
  }

  func testAFullOutboxFitsTheServicesLimit() throws {
    let long = String(repeating: "\u{1F3B5}", count: 64)
    let source = AppMetricsReport.Source(
      appVersion: long, appBuild: long, osName: long, osVersion: long, device: long)
    XCTAssertEqual(source.device.utf16.count, 64)
    var day = AppMetricValues()
    for metric in AppMetric.allCases { day[metric] = 123_456_789.123_456_7 }
    let report = try XCTUnwrap(
      AppMetricsReport(
        source: source, period: Self.period, multipleVersions: true, day: day,
        states: AppActivity.allCases.compactMap { .init(state: $0, seconds: 86_399.123, values: day) },
        stateLimitExceeded: true))
    let upload = AppMetricsUpload(Array(repeating: report, count: 20))
    XCTAssertEqual(upload.reports.count, 8)
    XCTAssertLessThan(try upload.encoded().count, 32 * 1_024)
  }
}

final class AppMetricsOutboxTests: XCTestCase {
  private let root = FileManager.default.temporaryDirectory
    .appending(path: "orbis-metrics-\(UUID().uuidString)", directoryHint: .isDirectory)
  private var directory: URL { root.appending(path: "AppMetrics", directoryHint: .isDirectory) }
  private var file: URL { directory.appending(path: "reports.json") }

  override func setUpWithError() throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDown() {
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    try? FileManager.default.removeItem(at: root)
  }

  private var hasFile: Bool { FileManager.default.fileExists(atPath: file.path) }

  private func report() -> AppMetricsReport {
    AppMetricsReport(
      source: .init(appVersion: "1", appBuild: "2", osName: "iOS", osVersion: "3", device: "4"),
      period: DateInterval(start: Date(timeIntervalSince1970: 1_798_000_000), duration: 60),
      crash: .init(signal: 6, exceptionType: 10))
  }

  /// A service that answers each request with what `answer` makes of its report ids.
  private final class Service: @unchecked Sendable {
    struct Request: Equatable {
      let key: String
      let ids: [UUID]
    }

    private struct Body: Decodable {
      struct Report: Decodable { let id: UUID }
      let reports: [Report]
    }

    private let lock = NSLock()
    private var seen: [Request] = []
    private var answer: @Sendable ([UUID]) -> Int
    let session: URLSession

    var requests: [Request] { lock.withLock { seen } }

    init(
      _ answer: @escaping @Sendable ([UUID]) -> Int, holding seconds: TimeInterval = 0,
      body: String = #"{"accepted":1,"rejected":0}"#
    ) {
      self.answer = answer
      let box = Box()
      session = StubProtocol.session(
        responder: { (box.service?.take($0) ?? 500, body) }, holding: { _ in seconds })
      box.service = self
    }

    convenience init(_ status: Int, holding seconds: TimeInterval = 0) {
      self.init({ _ in status }, holding: seconds)
    }

    func answer(with status: Int) { lock.withLock { answer = { _ in status } } }

    private func take(_ request: URLRequest) -> Int {
      let body = request.httpBody.flatMap { try? JSONDecoder().decode(Body.self, from: $0) }
      let ids = body?.reports.map(\.id) ?? []
      let key = request.value(forHTTPHeaderField: "Authorization") ?? ""
      return lock.withLock {
        seen.append(Request(key: key, ids: ids))
        // More than any test needs: a loop fails here and does not hang.
        return seen.count > 50 ? 401 : answer(ids)
      }
    }

    private final class Box: @unchecked Sendable { weak var service: Service? }

    func waitForARequest() async throws {
      for _ in 0..<500 where requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
      XCTAssertFalse(requests.isEmpty)
    }
  }

  private func signIn(
    _ outbox: AppMetricsOutbox, to service: Service, as key: String = "ada", isNew: Bool = false
  ) async throws {
    let client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: key,
      session: service.session)
    await outbox.signedIn(client, owner: "\(key)-digest", isNewSignIn: isNew)
  }

  /// An outbox of Ada's with `reports` waiting in memory and in the file.
  private func outbox(keeping reports: [AppMetricsReport]) async throws -> AppMetricsOutbox {
    let outbox = AppMetricsOutbox(directory: directory)
    try await signIn(outbox, to: Service(503))
    await outbox.add(reports)
    await outbox.settled()
    XCTAssertTrue(hasFile)
    return outbox
  }

  func testAReportIsSentWithTheKeyAndNothingIsKept() async throws {
    let service = Service(200)
    let outbox = AppMetricsOutbox(directory: directory)
    try await signIn(outbox, to: service)
    let report = report()
    await outbox.add([report])
    await outbox.settled()
    XCTAssertEqual(service.requests, [.init(key: "Bearer ada", ids: [report.id])])
    XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/diagnostics/metrics")
    XCTAssertFalse(hasFile)
  }

  // MARK: Whose the reports are

  func testTheNextLaunchSendsWhatItsOwnerLeft() async throws {
    let report = report()
    _ = try await outbox(keeping: [report])
    XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(#""ada""#), "never the key")
    let service = Service(200)
    let next = AppMetricsOutbox(directory: directory)
    try await signIn(next, to: service)
    await next.settled()
    XCTAssertEqual(service.requests.map(\.ids), [[report.id]])
    XCTAssertFalse(hasFile)
  }

  func testASignInAfterAnUnreadableKeyNeverSendsTheLastOnesReports() async throws {
    _ = try await outbox(keeping: [report()])
    let service = Service(200)
    let next = AppMetricsOutbox(directory: directory)
    try await signIn(next, to: service, as: "bo", isNew: true)
    await next.settled()
    XCTAssertEqual(service.requests, [])
    XCTAssertFalse(hasFile)
  }

  func testALaunchThatFindsNoKeyDeletesTheFile() async throws {
    _ = try await outbox(keeping: [report()])
    await AppMetricsOutbox(directory: directory).signedOut()
    XCTAssertFalse(hasFile)
  }

  func testSigningOutDeletesWhatWaits() async throws {
    let outbox = try await outbox(keeping: [report()])
    await outbox.signedOut()
    XCTAssertFalse(hasFile)
    let waiting = await outbox.waiting
    XCTAssertEqual(waiting, [])
    let service = Service(200)
    try await signIn(outbox, to: service)
    await outbox.settled()
    XCTAssertEqual(service.requests, [])
  }

  func testAnotherPersonNeverSendsTheLastOnesReports() async throws {
    let outbox = try await outbox(keeping: [report()])
    // The sign-out and the next sign-in can reach the outbox as one change.
    let service = Service(200)
    try await signIn(outbox, to: service, as: "bo", isNew: true)
    await outbox.settled()
    XCTAssertEqual(service.requests, [])
    XCTAssertFalse(hasFile)
  }

  func testAReportThatArrivesSignedOutIsDropped() async throws {
    let outbox = AppMetricsOutbox(directory: directory)
    await outbox.signedOut()
    await outbox.add([report()])
    XCTAssertFalse(hasFile)
    let waiting = await outbox.waiting
    XCTAssertEqual(waiting, [])
    let service = Service(200)
    try await signIn(outbox, to: service, isNew: true)
    await outbox.settled()
    XCTAssertEqual(service.requests, [])
  }

  func testAReportHeldForAnUnreadableKeyGoesOnlyWithThatKey() async throws {
    for isNew in [false, true] {
      let report = report()
      let outbox = AppMetricsOutbox(directory: directory)
      await outbox.add([report])
      XCTAssertFalse(hasFile, "nobody to name as its owner")
      let service = Service(200)
      try await signIn(outbox, to: service, isNew: isNew)
      await outbox.settled()
      XCTAssertEqual(service.requests.map(\.ids), isNew ? [] : [[report.id]])
    }
  }

  /// The last person's answer decides nothing about the next one's reports.
  func testAnAnswerToTheLastPersonDoesNotStopTheNext() async throws {
    let service = Service(401, holding: 0.3)
    let outbox = AppMetricsOutbox(directory: directory)
    try await signIn(outbox, to: service)
    await outbox.add([report()])
    try await service.waitForARequest()
    try await signIn(outbox, to: service, as: "bo", isNew: true)
    let next = report()
    await outbox.add([next])
    service.answer(with: 200)
    await outbox.settled()
    XCTAssertEqual(service.requests.map(\.key), ["Bearer ada", "Bearer bo"])
    XCTAssertEqual(service.requests.last?.ids, [next.id])
    XCTAssertFalse(hasFile)
  }

  // MARK: A disk that fails

  func testADeleteThatFailsSendsAReportOnce() async throws {
    try XCTSkipIf(getuid() == 0, "root ignores the folder's permissions")
    let service = Service(200, holding: 0.3)
    let outbox = AppMetricsOutbox(directory: directory)
    try await signIn(outbox, to: service)
    await outbox.add([report()])
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
    await outbox.settled()
    XCTAssertTrue(hasFile, "the delete must have failed")
    XCTAssertEqual(service.requests.count, 1)
  }

  func testAWriteThatFailsStillSendsTheReport() async throws {
    let blocked = root.appending(path: "blocked")
    try Data().write(to: blocked)
    let service = Service(503)
    let outbox = AppMetricsOutbox(directory: blocked.appending(path: "AppMetrics"))
    try await signIn(outbox, to: service)
    let reports = [report(), report()]
    await outbox.add([reports[0]])
    await outbox.settled()
    service.answer(with: 200)
    await outbox.add([reports[1]])
    await outbox.settled()
    XCTAssertEqual(service.requests.map(\.ids), [[reports[0].id], reports.map(\.id)])
  }

  // MARK: What the service answers

  func testAnAnswerThatIsNoRefusalKeepsTheReportAndIsAskedOnce() async throws {
    for status in [302, 408, 429, 500, 502, 503, 504] {
      let service = Service(status)
      let outbox = AppMetricsOutbox(directory: directory)
      try await signIn(outbox, to: service)
      let report = report()
      await outbox.add([report])
      await outbox.settled()
      XCTAssertEqual(service.requests.count, 1, "\(status)")
      let waiting = await outbox.waiting
      XCTAssertEqual(waiting, [report], "\(status)")
      await outbox.signedOut()
    }
  }

  func testAReportMadeOfflineGoesWithTheNextOne() async throws {
    let service = Service(200)
    let outbox = AppMetricsOutbox(directory: directory)
    try await signIn(outbox, to: service)
    let reports = [report(), report()]
    _ = StubProtocol.session(failure: URLError(.notConnectedToInternet))
    await outbox.add([reports[0]])
    await outbox.settled()
    XCTAssertTrue(hasFile)
    let online = Service(200)
    await outbox.add([reports[1]])
    await outbox.settled()
    XCTAssertEqual(online.requests.map(\.ids), [reports.map(\.id)])
    XCTAssertFalse(hasFile)
  }

  func testACaptivePortalsPageIsNoDelivery() async throws {
    let service = Service({ _ in 200 }, body: "<html>Sign in to Wi-Fi</html>")
    let outbox = AppMetricsOutbox(directory: directory)
    try await signIn(outbox, to: service)
    await outbox.add([report()])
    await outbox.settled()
    XCTAssertEqual(service.requests.count, 1)
    XCTAssertTrue(hasFile)
  }

  func testANoToTheKeyOrTheRouteStopsUntilANewSignIn() async throws {
    for status in [401, 403, 404] {
      let service = Service(status)
      let outbox = AppMetricsOutbox(directory: directory)
      try await signIn(outbox, to: service)
      for _ in 0..<3 {
        await outbox.add([report()])
        await outbox.settled()
      }
      XCTAssertEqual(service.requests.count, 1, "\(status)")
      let waiting = await outbox.waiting
      XCTAssertEqual(waiting.count, 3, "\(status)")

      service.answer(with: 200)
      try await signIn(outbox, to: service, as: "bo", isNew: true)
      let next = report()
      await outbox.add([next])
      await outbox.settled()
      XCTAssertEqual(service.requests.dropFirst().map(\.ids), [[next.id]], "\(status)")
      await outbox.signedOut()
    }
  }

  func testARefusedReportIsNotSentAgain() async throws {
    for status in [400, 413] {
      let service = Service(status)
      let outbox = AppMetricsOutbox(directory: directory)
      try await signIn(outbox, to: service)
      await outbox.add([report()])
      await outbox.settled()
      XCTAssertEqual(service.requests.count, 1, "\(status)")
      XCTAssertFalse(hasFile, "\(status)")
    }
  }

  func testOneBadReportLosesNoGoodOne() async throws {
    let reports = (0..<4).map { _ in report() }
    let ids = reports.map(\.id)
    let service = Service({ $0.contains(ids[1]) ? 400 : 200 })
    let outbox = AppMetricsOutbox(directory: directory)
    try await signIn(outbox, to: service)
    await outbox.add(reports)
    await outbox.settled()
    XCTAssertEqual(service.requests.map(\.ids), [ids] + ids.map { [$0] })
    XCTAssertFalse(hasFile)
  }

  func testAFaultWhileSendingEachAloneKeepsTheRest() async throws {
    let reports = (0..<4).map { _ in report() }
    let ids = reports.map(\.id)
    let service = Service({ $0.count > 1 || $0 == [ids[0]] ? 400 : $0 == [ids[1]] ? 200 : 503 })
    let outbox = AppMetricsOutbox(directory: directory)
    try await signIn(outbox, to: service)
    await outbox.add(reports)
    await outbox.settled()
    XCTAssertEqual(service.requests.count, 4)
    let waiting = await outbox.waiting
    XCTAssertEqual(waiting, Array(reports.suffix(2)))
  }

  func testAReportThatArrivesDuringARequestGoesNext() async throws {
    let service = Service(200, holding: 0.3)
    let outbox = AppMetricsOutbox(directory: directory)
    try await signIn(outbox, to: service)
    let reports = [report(), report()]
    await outbox.add([reports[0]])
    try await service.waitForARequest()
    await outbox.add([reports[1]])
    XCTAssertEqual(service.requests.count, 1, "one request at a time")
    await outbox.settled()
    XCTAssertEqual(service.requests.map(\.ids), reports.map { [$0.id] })
    XCTAssertFalse(hasFile)
  }

  func testOnlyTheNewestReportsWait() async throws {
    let reports = (0..<10).map { _ in report() }
    let outbox = try await outbox(keeping: reports)
    let waiting = await outbox.waiting
    XCTAssertEqual(waiting, Array(reports.suffix(8)))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
  }
}
