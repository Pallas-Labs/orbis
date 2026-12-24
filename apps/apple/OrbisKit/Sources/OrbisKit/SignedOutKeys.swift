import Foundation
import Observation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// A key this device let go that the service may still take for a signed-in device. It keeps the
/// service it belongs to, so it is never sent to another one.
public struct SignedOutKey: Codable, Equatable, Sendable {
  public let address: URL
  public let key: String

  public init(address: URL, key: String) {
    self.address = address
    self.key = key
  }
}

/// Where the keys wait. `SignedOutKeys` alone reads and writes it.
@MainActor
public protocol SignedOutKeyStorage: AnyObject {
  /// The keys that wait, oldest first, or nil when they cannot be read now.
  func read() -> [SignedOutKey]?
  func write(_ keys: [SignedOutKey])
}

/// Revokes the keys of finished sign-outs (PAL-4344). A sign-out never waits for the service, so its
/// key stays here, for this one purpose, until the service has let it go.
///
/// The service answers 200 as it revokes a key, and 401 to one it no longer knows; both end the
/// wait. A service without `DELETE /me/devices/current` answers 404, and the key waits for a later
/// one. Any other answer keeps the key too.
@MainActor
@Observable
public final class SignedOutKeys {
  /// Whether the last try got no answer, which the sign-in screen says.
  public private(set) var isUnanswered = false

  @ObservationIgnored private let storage: any SignedOutKeyStorage
  @ObservationIgnored private let session: URLSession
  @ObservationIgnored private var isRevoking = false
  @ObservationIgnored private var isAskedAgain = false

  public init(storage: any SignedOutKeyStorage, session: URLSession = .orbisAPI) {
    self.storage = storage
    self.session = session
  }

  /// Keeps the key for the revoke. Call it before the device forgets the key, so an app killed
  /// between the two still knows of the sign-out.
  public func add(_ client: OrbisClient) {
    guard !holds(client.token), let keys = storage.read() else { return }
    storage.write(keys + [SignedOutKey(address: client.address, key: client.token)])
  }

  /// Whether a person signed out of this key.
  public func holds(_ key: String) -> Bool {
    storage.read()?.contains { $0.key == key } ?? false
  }

  /// Asks the service to revoke each key, once. A call made while another runs has it go round
  /// again, so a key added meanwhile is not left for the next opening.
  public func revoke() async {
    guard !isRevoking else {
      isAskedAgain = true
      return
    }
    isRevoking = true
    defer { isRevoking = false }
    repeat {
      isAskedAgain = false
      isUnanswered = await revokeAll()
    } while isAskedAgain
  }

  /// Answers whether a request got no answer. The rest then wait too, because each would.
  private func revokeAll() async -> Bool {
    for waiting in storage.read() ?? [] {
      // A client of its own, which reports nothing to the diagnostics and does not wait for a
      // network: the next opening of the app tries again.
      let client = OrbisClient(address: waiting.address, token: waiting.key, session: session)
        .withoutNetworkWait
      do {
        try await client.revokeThisDevice()
      } catch OrbisError.notSignedIn {
        // The service no longer knows the key.
      } catch let error as OrbisError where ListeningQueueStore.mayOutlast(error) {
        return true
      } catch {
        continue
      }
      storage.write((storage.read() ?? []).filter { $0 != waiting })
    }
    return false
  }
}
