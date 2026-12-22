import Foundation

/// The app's feature flags, declared in `flags.json` at the repo root. `Flags.gen.swift` holds
/// one `Flag` case per declared flag; read one as `Flags.client.getBooleanValue(.<accessor>)`.
///
/// Every build reads each flag's declared state, so an internal TestFlight build shows only what
/// Parth has turned on. A Debug build launched with `-flags all-on` reads every flag as on, which
/// is how a change behind an off flag is checked before its flip PR merges. `-flags <key>` reads
/// that flag alone as on, which is how the change will ship.
enum Flags {
  static let client = FlagClient(provider: provider(for: ProcessInfo.processInfo.arguments))

  static func provider(for arguments: [String]) -> any FlagProvider {
    #if DEBUG
      switch zip(arguments, arguments.dropFirst()).first(where: { $0.0 == "-flags" })?.1 {
      case "all-on": return AllOnFlagProvider()
      case let key?: return OneOnFlagProvider(key: key)
      case nil: break
      }
    #endif
    return DeclaredFlagProvider()
  }
}

/// Serves every flag as on.
struct AllOnFlagProvider: FlagProvider {
  func state(forKey _: String) -> FlagState? {
    .on
  }
}

/// Serves one flag as on and every other as declared.
struct OneOnFlagProvider: FlagProvider {
  let key: String

  func state(forKey key: String) -> FlagState? {
    key == self.key ? .on : nil
  }
}
