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

  func testAReportThatSpansTwoBuildsSaysSo() throws {
    let report = try XCTUnwrap(Self.report(Self.fullDay(), multipleVersions: true))
    let kept = try XCTUnwrap(AppMetricsUpload(AppMetricsUpload([report]).encoded()))
    XCTAssertEqual(kept.reports.map(\.multipleVersions), [true])
    XCTAssertEqual(kept.reports.map(\.source.appBuild), ["412"], "the build measured, not this one")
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
  private let directory = FileManager.default.temporaryDirectory
    .appending(path: "orbis-metrics-\(UUID().uuidString)", directoryHint: .isDirectory)

  override func tearDown() {
    try? FileManager.default.removeItem(at: directory)
  }

  private var kept: [AppMetricsReport] {
    get throws {
      let file = directory.appending(path: "reports.json")
      guard FileManager.default.fileExists(atPath: file.path) else { return [] }
      return try XCTUnwrap(AppMetricsUpload(Data(contentsOf: file))).reports
    }
  }

  private func report() -> AppMetricsReport {
    AppMetricsReport(
      source: .init(appVersion: "1", appBuild: "2", osName: "iOS", osVersion: "3", device: "4"),
      period: DateInterval(start: Date(timeIntervalSince1970: 1_798_000_000), duration: 60),
      crash: .init(signal: 6, exceptionType: 10))
  }

  private func client(_ session: URLSession, token: String = "key") throws -> OrbisClient {
    OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: token, session: session)
  }

  /// Answers every request with `status`, and counts them.
  private func service(_ status: Int) -> (URLSession, Counter) {
    let counter = Counter()
    let session = StubProtocol.session(responder: { _ in
      counter.add()
      return (status, #"{"accepted":1,"rejected":0}"#)
    })
    return (session, counter)
  }

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    var count: Int { lock.withLock { total } }
    func add() { lock.withLock { total += 1 } }
  }

  func testAReportIsSentWithTheKeyAndNothingIsKept() async throws {
    let (session, requests) = service(200)
    let outbox = AppMetricsOutbox(directory: directory)
    await outbox.use(try client(session))
    await outbox.add([report()])
    await outbox.settled()
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/diagnostics/metrics")
    XCTAssertEqual(StubProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer key")
    XCTAssertEqual(try kept, [])
  }

  func testAReportThatArrivesSignedOutIsSentAtSignIn() async throws {
    let first = report()
    await AppMetricsOutbox(directory: directory).add([first])
    XCTAssertEqual(try kept, [first])
    // The next launch, with no key yet, then a sign-in.
    let (session, requests) = service(200)
    let outbox = AppMetricsOutbox(directory: directory)
    await outbox.use(nil)
    XCTAssertEqual(try kept, [first])
    await outbox.use(try client(session))
    await outbox.settled()
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(try kept, [])
  }

  func testAReportMadeOfflineGoesWithTheNextOne() async throws {
    let outbox = AppMetricsOutbox(directory: directory)
    await outbox.use(try client(StubProtocol.session(failure: URLError(.notConnectedToInternet))))
    let first = report()
    await outbox.add([first])
    await outbox.settled()
    XCTAssertEqual(try kept, [first])
    let (_, requests) = service(200)
    await outbox.add([report()])
    await outbox.settled()
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(try kept, [])
  }

  func testOnlyTheNewestReportsWait() async throws {
    let reports = (0..<10).map { _ in report() }
    let outbox = AppMetricsOutbox(directory: directory)
    for report in reports { await outbox.add([report]) }
    XCTAssertEqual(try kept, Array(reports.suffix(8)))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
  }

  func testAServiceWithoutTheRouteIsAskedOnce() async throws {
    let (session, requests) = service(404)
    let outbox = AppMetricsOutbox(directory: directory)
    await outbox.use(try client(session))
    for _ in 0..<3 {
      await outbox.add([report()])
      await outbox.settled()
    }
    XCTAssertEqual(requests.count, 1)
  }

  func testARefusedReportIsNotSentAgain() async throws {
    let (session, requests) = service(400)
    let outbox = AppMetricsOutbox(directory: directory)
    await outbox.use(try client(session))
    await outbox.add([report()])
    await outbox.settled()
    await outbox.use(try client(session))
    await outbox.settled()
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(try kept, [])
  }

  func testABusyServiceIsAskedOnceForEachReport() async throws {
    let (session, requests) = service(503)
    let outbox = AppMetricsOutbox(directory: directory)
    await outbox.use(try client(session))
    await outbox.add([report()])
    await outbox.settled()
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(try kept.count, 1)
  }

  func testSigningOutDeletesWhatWaits() async throws {
    let outbox = AppMetricsOutbox(directory: directory)
    await outbox.use(try client(StubProtocol.session(failure: URLError(.notConnectedToInternet))))
    await outbox.add([report()])
    await outbox.settled()
    XCTAssertEqual(try kept.count, 1)
    await outbox.use(nil)
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
  }

  func testAnotherPersonNeverSendsTheLastOnesReports() async throws {
    let outbox = AppMetricsOutbox(directory: directory)
    await outbox.use(try client(StubProtocol.session(failure: URLError(.notConnectedToInternet))))
    await outbox.add([report()])
    await outbox.settled()
    // The sign-out and the next sign-in can reach the outbox as one change.
    let (session, requests) = service(200)
    await outbox.use(try client(session, token: "another"))
    await outbox.settled()
    XCTAssertEqual(requests.count, 0)
    XCTAssertEqual(try kept, [])
  }
}
