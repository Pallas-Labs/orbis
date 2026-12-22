import Foundation
import Observation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// Settings brings its sections in together, but never waits long for the service (PAL-4366).
@MainActor
final class SettingsModelTests: XCTestCase {
  nonisolated private static func answer(_ request: URLRequest) -> (Int, String) {
    let path = request.url?.path() ?? ""
    if path.hasSuffix("/me") {
      return (200, #"{"autoDownload":false,"host":false,"id":"p1","social":false,"username":"ada"}"#)
    }
    if path.hasSuffix("/me/devices") {
      return (
        200,
        #"{"devices":[{"id":"d1","label":"Phone","addedAt":"2026-01-01T00:00:00.000Z","lastUsedAt":null,"current":true}]}"#
      )
    }
    return (500, "{}")
  }

  /// Signed in, with each answer held for as many seconds as `holding` says.
  private func signedInApp(holding: @Sendable @escaping (URLRequest) -> TimeInterval = { _ in 0 }) -> AppModel {
    let settings = MemoryClientSettings()
    settings.store(deviceToken: "token")
    return AppModel(
      settings: settings, session: StubProtocol.session(responder: { Self.answer($0) }, holding: holding))
  }

  private func fail() { StubProtocol.responder = { _ in (503, "{}") } }

  /// Returns once the page draws its sections, waking when that changes. The test's own time limit
  /// ends a wait that never does.
  private func whenOpened(_ settings: SettingsModel) async {
    while settings.isOpening {
      await withCheckedContinuation { continuation in
        withObservationTracking {
          _ = settings.isOpening
        } onChange: {
          continuation.resume()
        }
      }
    }
  }

  func testTheSectionsComeInTogether() async {
    let settings = SettingsModel(
      app: signedInApp(holding: { $0.url?.path().hasSuffix("/me/devices") == true ? 0.3 : 0 }))
    let load = Task { await settings.load() }

    await whenOpened(settings)

    XCTAssertTrue(settings.me.isLoaded)
    XCTAssertTrue(settings.devices.isLoaded, "the devices must show with the account above them")
    await load.value
  }

  func testAServiceThatDoesNotAnswerHoldsThePageForASecondAtMost() async {
    let settings = SettingsModel(app: signedInApp(holding: { _ in 30 }))
    let clock = ContinuousClock()
    let began = clock.now
    let load = Task { await settings.load() }

    await whenOpened(settings)

    XCTAssertLessThan(began.duration(to: clock.now), .seconds(3), "Sign Out needs no service")
    XCTAssertEqual(settings.me, .loading)
    load.cancel()
    await load.value
  }

  func testAFailedRefreshKeepsSettingsAndSaysSoUntilOneWorks() async {
    let settings = SettingsModel(app: signedInApp())
    await settings.load()
    let (me, devices) = (settings.me, settings.devices)
    XCTAssertTrue(devices.isLoaded)
    XCTAssertNil(settings.notice, "Settings just read are not old")

    fail()
    await settings.load()
    XCTAssertEqual(settings.me, me)
    XCTAssertEqual(settings.devices, devices)
    XCTAssertNotNil(settings.notice)

    // The account answers, and the devices do not.
    StubProtocol.responder = {
      $0.url?.path().hasSuffix("/me") == true ? Self.answer($0) : (503, "{}")
    }
    await settings.load()
    XCTAssertEqual(settings.devices, devices)
    XCTAssertNotNil(settings.notice, "a device signed out elsewhere may still be listed")

    StubProtocol.responder = { Self.answer($0) }
    await settings.load()
    XCTAssertNil(settings.notice)
  }

  func testSettingsOpenOnWhatTheyShowedLastButNeverOnAnotherPerson() async throws {
    let app = signedInApp()
    let settings = SettingsModel(app: app)
    await settings.load()
    XCTAssertTrue(app.keptSettings === settings, "opened again, Settings show the same page")

    app.signOut()
    XCTAssertNil(app.keptSettings)
    fail()
    await app.signIn(.approved(key: "another-key", username: "bo"))

    XCTAssertNil(app.keptSettings, "Bo's first page holds nothing of Ada's")
    // The Mac's window outlives a sign-out, so the page it holds forgets Ada too.
    await settings.load()
    guard case .failed = settings.me else { return XCTFail("Ada's account must be gone") }
    XCTAssertEqual(settings.devices, .idle)
    XCTAssertEqual(settings.username, "")
    XCTAssertNil(settings.notice)
  }
}
