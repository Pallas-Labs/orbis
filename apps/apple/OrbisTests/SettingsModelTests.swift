import Foundation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// Settings opens in its final layout, whatever the service does (PAL-4366).
@MainActor
final class SettingsModelTests: XCTestCase {
  nonisolated private static func answer(_ request: URLRequest, asHost: Bool = false) -> (Int, String) {
    let path = request.url?.path() ?? ""
    if path.hasSuffix("/me") {
      return (200, #"{"autoDownload":false,"host":\#(asHost),"id":"p1","social":false,"username":"ada"}"#)
    }
    if path.hasSuffix("/me/devices") {
      let devices = (asHost ? ["d1", "d2"] : ["d1"]).map {
        #"{"id":"\#($0)","label":"Phone","addedAt":"2026-01-01T00:00:00.000Z","lastUsedAt":null,"current":true}"#
      }
      return (200, #"{"devices":[\#(devices.joined(separator: ","))]}"#)
    }
    if path.hasSuffix("/admin/passcode") { return (200, #"{"passcode":"code"}"#) }
    if path.hasSuffix("/admin/people") {
      return (200, #"{"people":[{"id":"p1","username":"ada"},{"id":"p2","username":"bo"}]}"#)
    }
    return (500, "{}")
  }

  private func signedInApp(remembering store: UserDefaults? = nil, asHost: Bool = false) -> AppModel {
    let settings = MemoryClientSettings()
    settings.store(deviceToken: "token")
    return AppModel(
      settings: settings,
      session: StubProtocol.session(responder: { Self.answer($0, asHost: asHost) }), recentStore: store)
  }

  private func fail() { StubProtocol.responder = { _ in (503, "{}") } }

  /// A page the service has not answered yet draws the rows it had, so none moves Sign Out.
  func testTheNextLaunchLaysSettingsOutAsTheyWereUntilTheSignOut() async throws {
    let name = "orbis.settings-layout"
    let store = try XCTUnwrap(UserDefaults(suiteName: name))
    store.removePersistentDomain(forName: name)
    defer { store.removePersistentDomain(forName: name) }
    XCTAssertEqual(SettingsModel(app: signedInApp(remembering: store)).layout.devices, 1)

    await SettingsModel(app: signedInApp(remembering: store, asHost: true)).load()

    let app = signedInApp(remembering: store)
    fail()
    let settings = SettingsModel(app: app)
    await settings.load()
    XCTAssertFalse(settings.me.isLoaded)
    XCTAssertEqual(
      settings.layout, SettingsLayout(isHost: true, devices: 2, isJoiningOpen: true, people: 1))

    app.signOut()
    XCTAssertEqual(
      SettingsModel(app: signedInApp(remembering: store)).layout, SettingsLayout(),
      "the next Person's page holds nothing of this one's")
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
