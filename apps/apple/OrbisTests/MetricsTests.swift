#if !os(tvOS)
  import Foundation
  import OrbisKitTesting
  import XCTest

  @testable import Orbis
  @testable import OrbisKit

  /// What the app tells the MetricKit outbox about who is signed in (PAL-4560).
  @MainActor
  final class MetricsTests: XCTestCase {
    private let directory = URL.temporaryDirectory.appending(path: "orbis-metrics-\(UUID().uuidString)")
    private var following: Task<Void, Never>?

    override func tearDown() async throws {
      following?.cancel()
      try? FileManager.default.removeItem(at: directory)
    }

    private let report = AppMetricsReport(
      source: .init(appVersion: "1", appBuild: "2", osName: "iOS", osVersion: "3", device: "4"),
      period: DateInterval(start: Date(timeIntervalSince1970: 1_798_000_000), duration: 60),
      crash: .init(signal: 6, exceptionType: 10))

    private var file: URL { directory.appending(path: "reports.json") }

    private func follow(_ model: AppModel) -> AppMetricsOutbox {
      let outbox = AppMetricsOutbox(directory: directory)
      following = Task { await Metrics.follow(model, with: outbox) }
      return outbox
    }

    /// Waits on the outbox's file being there, or gone.
    private func waitForFile(_ exists: Bool, _ message: String) async {
      let path = file.path
      let expectation = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: path) == exists },
        object: nil)
      await fulfillment(of: [expectation], timeout: 5)
      XCTAssertEqual(FileManager.default.fileExists(atPath: path), exists, message)
    }

    func testSigningOutReachesTheOutbox() async throws {
      let settings = MemoryClientSettings()
      settings.store(deviceToken: "ada-key")
      let model = AppModel(settings: settings, session: StubProtocol.session(status: 503, body: "{}"))
      let outbox = follow(model)
      await outbox.add([report])
      await waitForFile(true, "the outbox knows who is signed in")

      model.signOut()

      await waitForFile(false, "the sign-out deletes the file")
      let waiting = await outbox.waiting
      XCTAssertEqual(waiting, [])
    }

    func testAReportHeldForALockedKeyIsKeptForThatKey() async throws {
      let settings = LockedKey()
      let model = AppModel(settings: settings, session: StubProtocol.session(status: 503, body: "{}"))
      let outbox = follow(model)
      await outbox.add([report])

      settings.storedKey = .key("ada-key")
      await model.readKeyAgain()

      await waitForFile(true, "the key names the report's owner")
      let waiting = await outbox.waiting
      XCTAssertEqual(waiting, [report])
    }

    func testASignInOverALockedKeyDropsWhatWasHeld() async throws {
      // What Ada left: Bo's sign-in deletes it, which shows that the outbox heard of Bo.
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data("ada".utf8).write(to: file)
      let model = AppModel(
        settings: LockedKey(), session: StubProtocol.session(status: 503, body: "{}"))
      let outbox = follow(model)
      await outbox.add([report])

      await model.signIn(.approved(key: "bo-key", username: "bo"))

      await waitForFile(false, "the outbox knows Bo signed in")
      let waiting = await outbox.waiting
      XCTAssertEqual(waiting, [], "it may be Ada's")
    }
  }

  @MainActor
  private final class LockedKey: ClientSettingsStore {
    var storedKey: StoredKey = .notReadable
    let ownKey: String? = nil
    var isKeyLent = false

    @discardableResult
    func store(deviceToken newToken: String?) -> Bool {
      storedKey = newToken.map(StoredKey.key) ?? .absent
      return true
    }
  }
#endif
