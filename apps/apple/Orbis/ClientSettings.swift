import Foundation
import OrbisKit
import Security
import os

/// What a look for this device's key found. Only `absent` means signed out: a key the keychain
/// will not hand over yet, as before the first unlock after a restart, is still this device's key.
enum StoredKey: Equatable {
  case key(String)
  case absent
  case notReadable

  /// A client for the key, or nil when there is none to use.
  func client(address: URL, session: URLSession = .orbisAPI) -> OrbisClient? {
    guard case .key(let token) = self, !token.isEmpty else { return nil }
    return OrbisClient(address: address, token: token, session: session)
  }
}

/// Where the device's key lives. The address is not stored; every build knows it
/// (`OrbisService.address(for:)`).
///
/// The app reads and writes the key through this interface, so a test can hand a model a store
/// of its own and prove what the app does without reaching a real key.
@MainActor
protocol ClientSettingsStore: AnyObject {
  /// Reads the key. Each call asks the storage again.
  var storedKey: StoredKey { get }

  /// Stores the key, answering whether this device really holds it. A write that fails
  /// must not read as a saved token: the caller learns the truth here instead of on the
  /// next launch.
  @discardableResult
  func store(deviceToken newToken: String?) -> Bool

  /// The key this device was given when it signed in, which a sign-out revokes. Nil for a key it
  /// only borrows, which others go on using: the development file's, and one a journey was launched
  /// with.
  var ownKey: String? { get }

  /// Whether a journey's launch arguments gave the stored key. Storing another clears it.
  var isKeyLent: Bool { get set }
}

extension ClientSettingsStore {
  /// The stored device token, or nil when there is none to use now.
  var deviceToken: String? {
    guard case .key(let token) = storedKey else { return nil }
    return token
  }

  func configuredClient(address: URL, session: URLSession = .orbisAPI) -> OrbisClient? {
    storedKey.client(address: address, session: session)
  }
}

/// The device's own storage: the token in the keychain, with a development file as a fallback
/// for a build on the developer's Mac.
@MainActor
final class LiveClientSettings: ClientSettingsStore {
  private let keychain: KeychainStore
  /// The same item asked for without an access group, where early builds stored the key.
  private let legacy: KeychainStore?
  private let developmentToken: () -> String?
  private let defaults: UserDefaults
  private static let lentKey = "orbisKeyIsLent"

  /// The provider is held rather than called, so constructing a store never opens the
  /// development file, and a test supplies one that answers nil.
  init(
    keychain: KeychainStore, legacy: KeychainStore? = nil,
    developmentToken: @escaping () -> String?, defaults: UserDefaults = .standard
  ) {
    self.keychain = keychain
    self.legacy = legacy
    self.developmentToken = developmentToken
    self.defaults = defaults
  }

  /// Kept across launches, as the key is: a journey opens the app again without the argument.
  var isKeyLent: Bool {
    get { defaults.bool(forKey: Self.lentKey) }
    set { defaults.set(newValue ? true : nil, forKey: Self.lentKey) }
  }

  /// The keychain's, never the development file's: `storedKey` falls back to that one.
  var ownKey: String? {
    guard !isKeyLent, case .key(let key) = readKeychain() else { return nil }
    return key
  }

  var storedKey: StoredKey {
    let stored = readKeychain()
    if case .key = stored { return stored }
    return developmentToken().map(StoredKey.key) ?? stored
  }

  /// Reads the shared item, and copies an early build's key into it when there is none. The old
  /// item stays: a query without an access group matches every group, so deleting it would
  /// delete the copy too.
  private func readKeychain() -> StoredKey {
    let shared = keychain.read()
    guard shared == .absent, let legacy else { return shared }
    let old = legacy.read()
    if case .key(let token) = old { _ = keychain.write(token) }
    return old
  }

  @discardableResult
  func store(deviceToken newToken: String?) -> Bool {
    isKeyLent = false
    guard let newToken else {
      keychain.delete()
      legacy?.delete()
      return true
    }
    return keychain.write(newToken)
  }
}

/// A store that keeps the key in memory and nowhere else. Two instances never share
/// state, so what a test writes cannot reach another test or a real key.
@MainActor
final class MemoryClientSettings: ClientSettingsStore {
  private var token: String?

  var storedKey: StoredKey { token.map(StoredKey.key) ?? .absent }
  var isKeyLent = false
  var ownKey: String? { isKeyLent ? nil : token }

  @discardableResult
  func store(deviceToken newToken: String?) -> Bool {
    isKeyLent = false
    token = newToken
    return true
  }
}

/// The store the running app should use. The Debug path keeps tests off the device's real
/// key; a release build always uses the device's own storage.
enum ClientSettings {
  /// A development convenience. A build on this machine reads a device token, and the service
  /// that token belongs to, from `~/.orbis/config.json`, so neither is retyped after a sign-out
  /// or a fresh install. The file sits outside the repository, so no credential is committed,
  /// and a stored key always wins over its token.
  ///
  /// macOS and the iOS simulator only, because the file is a path on the Mac. The simulator
  /// names the Mac's home directory in `SIMULATOR_HOST_HOME`, so an agent driving a simulator
  /// build sees live data without typing the pairing. A phone has no such directory.
  ///
  /// `ORBIS_DEVELOPMENT_CONFIG=off` turns it off for a journey that has to start, and stay,
  /// signed out on a Mac that has the file.
  static var developmentConfiguration: (address: String, token: String)? {
    #if DEBUG && (os(macOS) || targetEnvironment(simulator))
      guard ProcessInfo.processInfo.environment["ORBIS_DEVELOPMENT_CONFIG"] != "off" else {
        return nil
      }
      #if os(macOS)
        let home = FileManager.default.homeDirectoryForCurrentUser
      #else
        guard let hostHome = ProcessInfo.processInfo.environment["SIMULATOR_HOST_HOME"]
        else { return nil }
        let home = URL(filePath: hostHome, directoryHint: .isDirectory)
      #endif
      let file = home.appending(path: ".orbis/config.json")
      guard let data = try? Data(contentsOf: file),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
        let address = json["serviceAddress"],
        let token = json["deviceToken"],
        !address.isEmpty, !token.isEmpty
      else { return nil }
      return (address, token)
    #else
      return nil
    #endif
  }

  static let testSettingsKey = "ORBIS_TEST_SETTINGS"
  static let memoryMode = "memory"

  @MainActor
  static func forCurrentProcess() -> any ClientSettingsStore {
    #if DEBUG
      let environment = ProcessInfo.processInfo.environment
      // A test bundle is loaded into this process, so both the runtime lookup and the launch
      // variables name a running test. They stand behind the hosted scheme's explicit memory
      // mode rather than replacing it, and they fail closed: a recognized test that is
      // missing the override still selects memory.
      let isTestHost =
        NSClassFromString("XCTestCase") != nil
        || environment["XCTestConfigurationFilePath"] != nil
        || environment["XCTestSessionIdentifier"] != nil
      return makeForProcess(
        environment: environment,
        isTestHost: isTestHost,
        liveStore: makeLiveStore
      )
    #else
      return makeLiveStore()
    #endif
  }

  /// Selects the store for a Debug process. Memory mode and a recognized test host both
  /// select memory without calling the live constructor, so no test can reach a real
  /// key even when the override is missing or mistyped.
  @MainActor
  static func makeForProcess(
    environment: [String: String],
    isTestHost: Bool,
    liveStore: @MainActor () -> any ClientSettingsStore
  ) -> any ClientSettingsStore {
    if environment[testSettingsKey] == memoryMode || isTestHost {
      return MemoryClientSettings()
    }
    return liveStore()
  }

  /// The device's own storage: the shared keychain identity, so the share extension can read
  /// the same key.
  @MainActor
  private static func makeLiveStore() -> any ClientSettingsStore {
    let sharedKeychain = KeychainStore(
      service: OrbisSharedIdentity.keychainService,
      account: OrbisSharedIdentity.keychainAccount,
      accessGroup: OrbisSharedIdentity.keychainAccessGroup
    )
    return LiveClientSettings(
      keychain: sharedKeychain,
      legacy: KeychainStore(
        service: OrbisSharedIdentity.keychainService,
        account: OrbisSharedIdentity.keychainAccount
      ),
      developmentToken: { developmentConfiguration?.token }
    )
  }
}

/// What Security answered a read: its status and, on success, the value and its policy.
struct KeychainAnswer {
  var status: OSStatus
  var data: Data?
  /// The item's `kSecAttrAccessible`, or nil where the keychain keeps none, as a Mac's file-based
  /// one does.
  var accessible: String?
}

/// The Security framework operations one keychain namespace needs. The live adapter calls the
/// same functions the store used to call directly; a test adapter records the calls it was
/// handed and answers with statuses it chose, so a failure path can be proven without a real
/// keychain and without an unsafe annotation.
@MainActor
protocol KeychainOperations {
  func update(query: [String: Any], attributes: [String: Any]) -> OSStatus
  func add(attributes: [String: Any]) -> OSStatus
  func read(query: [String: Any]) -> KeychainAnswer
  func delete(query: [String: Any]) -> OSStatus
}

/// The device's real keychain.
@MainActor
struct LiveKeychainOperations: KeychainOperations {
  func update(query: [String: Any], attributes: [String: Any]) -> OSStatus {
    SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
  }

  func add(attributes: [String: Any]) -> OSStatus {
    SecItemAdd(attributes as CFDictionary, nil)
  }

  func read(query: [String: Any]) -> KeychainAnswer {
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    let found = item as? [String: Any]
    return KeychainAnswer(
      status: status,
      data: found?[kSecValueData as String] as? Data,
      accessible: found?[kSecAttrAccessible as String] as? String)
  }

  func delete(query: [String: Any]) -> OSStatus {
    SecItemDelete(query as CFDictionary)
  }
}

/// One keychain namespace, named by its service and account. Production supplies the app's own
/// identity; a test supplies a unique `app.orbis.tests.<UUID>` service, so nothing it writes
/// can reach a real key. The Security calls arrive through an injected adapter, which is
/// how a test proves a write failure without touching a real keychain.
@MainActor
struct KeychainStore {
  let service: String
  let account: String
  /// When set, the item is shared with every process that carries the same access group
  /// entitlement — the share extension and the main app.
  let accessGroup: String?
  private let operations: any KeychainOperations
  private static let log = Logger(subsystem: "app.orbis", category: "keychain")

  init(
    service: String,
    account: String,
    accessGroup: String? = nil,
    operations: any KeychainOperations = LiveKeychainOperations()
  ) {
    self.service = service
    self.account = account
    self.accessGroup = accessGroup
    self.operations = operations
  }

  /// The class, service, and account that name one keychain item. These keys belong in a
  /// query: `SecItemUpdate` refuses an item class or a search property among the attributes it
  /// applies.
  private var identity: [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    if let accessGroup {
      query[kSecAttrAccessGroup as String] = accessGroup
    }
    return query
  }

  /// What a write changes about an item: the value and the policy that keeps the credential on
  /// this device alone, out of backups and out of iCloud Keychain. The key stays readable while
  /// the device is locked, once it was unlocked after a restart: CarPlay starts Orbis on a locked
  /// iPhone.
  private var valueAttributes: [String: Any] {
    [kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
  }

  func write(_ token: String) -> Bool {
    var attributes = valueAttributes
    attributes[kSecValueData as String] = Data(token.utf8)
    // Update first, so a token that is already held stays held even when a write fails.
    // Adding only when there is nothing to update keeps a failed first save from reading
    // as a stored key.
    switch operations.update(query: identity, attributes: attributes) {
    case errSecSuccess:
      return true
    // Nothing stored yet, so adding is the whole job. An add creates the item, so it carries
    // the identity the query carried as well as the value.
    case errSecItemNotFound:
      var addAttributes = identity
      addAttributes.merge(attributes) { _, value in value }
      return operations.add(attributes: addAttributes) == errSecSuccess
    default:
      // Any other status means the stored item is still there and still holds the old token.
      // Deleting what could not be updated would throw away a working key, and the add
      // that followed could fail too, so the write reports failure and changes nothing. A
      // duplicate on the add above is the same answer for the same reason: another writer's
      // item is not this write's to remove.
      return false
    }
  }

  func read() -> StoredKey {
    var query = identity
    query[kSecReturnData as String] = true
    query[kSecReturnAttributes as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    let answer = operations.read(query: query)
    if answer.status == errSecItemNotFound { return .absent }
    guard answer.status == errSecSuccess, let data = answer.data else {
      Self.log.error("Keychain read failed: \(answer.status, privacy: .public)")
      return .notReadable
    }
    upgradePolicy(from: answer.accessible)
    return .key(String(decoding: data, as: UTF8.self))
  }

  /// Gives an item an earlier build stored the current policy. The update names the policy and
  /// not the value, so a failure leaves the key as it was and the next read tries again.
  private func upgradePolicy(from accessible: String?) {
    guard let accessible, accessible != valueAttributes[kSecAttrAccessible as String] as? String
    else { return }
    let status = operations.update(query: identity, attributes: valueAttributes)
    if status != errSecSuccess {
      Self.log.error("Keychain policy upgrade failed: \(status, privacy: .public)")
    }
  }

  func delete() {
    // Nothing to report: an item that was never there is already gone, which is the
    // only other answer this call gives.
    _ = operations.delete(query: identity)
  }
}
