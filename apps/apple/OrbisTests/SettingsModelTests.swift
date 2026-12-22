import Foundation
import Observation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// Settings opens without its sections pushing each other down (PAL-4366).
@MainActor
final class SettingsModelTests: XCTestCase {
  /// The service's status, which a test changes between two reads.
  private final class Status: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 200

    var value: Int {
      get { lock.withLock { stored } }
      set { lock.withLock { stored = newValue } }
    }
  }

  private func model(status: @escaping @Sendable () -> Int) throws -> SettingsModel {
    let client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
      session: StubProtocol.session(responder: { request in
        let path = request.url?.path() ?? ""
        guard status() == 200 else { return (status(), "{}") }
        if path.hasSuffix("/me") {
          return (200, #"{"autoDownload":false,"host":false,"id":"p1","social":false,"username":"ada"}"#)
        }
        if path.hasSuffix("/me/devices") {
          return (
            200,
            #"{"devices":[{"id":"d1","label":"Phone","addedAt":"2026-01-01T00:00:00.000Z","lastUsedAt":null,"current":true}]}"#
          )
        }
        return (404, "{}")
      }))
    return SettingsModel(app: AppModel(client: client, settings: MemoryClientSettings()))
  }

  /// Notes, at each change of the Person shown, whether the devices had arrived.
  @MainActor private final class Watch {
    let settings: SettingsModel
    private(set) var devicesArrived: [Bool] = []

    init(_ settings: SettingsModel) {
      self.settings = settings
      follow()
    }

    private func follow() {
      withObservationTracking {
        _ = settings.me
      } onChange: { [weak self] in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.devicesArrived.append(self.settings.devices.isSettled)
          self.follow()
        }
      }
    }
  }

  func testTheAccountShowsOnlyOnceTheDevicesHaveArrived() async throws {
    let settings = try model { 200 }
    let watch = Watch(settings)

    await settings.load()

    XCTAssertTrue(settings.me.isSettled)
    XCTAssertEqual(watch.devicesArrived.last, true, "the Person must show beside their devices")
  }

  func testARefreshThatFailsKeepsWhatSettingsShowed() async throws {
    let answer = Status()
    let settings = try model { answer.value }
    await settings.load()
    let shown = settings.me
    answer.value = 503

    await settings.load()

    XCTAssertEqual(settings.me, shown)
    guard case .loaded(let devices) = settings.devices else {
      return XCTFail("the devices must stay on screen")
    }
    XCTAssertEqual(devices.map(\.id), ["d1"])
  }
}
