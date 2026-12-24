import Foundation
import OrbisKit

/// The keys that wait for their revoke, in a keychain item of their own. This file is not in the
/// share extension, and the item is in no access group it shares, so nothing there can use one.
@MainActor
final class SignedOutKeychain: SignedOutKeyStorage {
  private let keychain: KeychainStore

  init(keychain: KeychainStore = KeychainStore(service: "app.orbis.client.signed-out", account: "keys")) {
    self.keychain = keychain
  }

  func read() -> [SignedOutKey]? {
    switch keychain.read() {
    case .key(let text): (try? JSONDecoder().decode([SignedOutKey].self, from: Data(text.utf8))) ?? []
    case .absent: []
    case .notReadable: nil
    }
  }

  func write(_ keys: [SignedOutKey]) {
    guard !keys.isEmpty, let data = try? JSONEncoder().encode(keys) else { return keychain.delete() }
    _ = keychain.write(String(decoding: data, as: UTF8.self))
  }
}

/// The same in memory, for a test, whose keys reach no keychain.
@MainActor
final class SignedOutMemory: SignedOutKeyStorage {
  private var keys: [SignedOutKey] = []

  func read() -> [SignedOutKey]? { keys }
  func write(_ keys: [SignedOutKey]) { self.keys = keys }
}
