import Foundation
import Observation
import OrbisKit

/// The Sets and Playlists an intent can name, read from the model. The system can start the app in
/// the background with no window for one question, so each read waits for the copy this device
/// kept, or else for the service, but never past its limit.
@MainActor
struct IntentLibrary {
  /// How long a list may take. Siri waits for it before it says anything.
  private static let readLimit = Duration.seconds(10)
  /// The most Siri offers, or learns to hear in a phrase.
  private static let suggestionLimit = 100

  let model: AppModel

  /// Refuses when this device holds no key it can read. A key that was locked away at launch is
  /// read again first, because the unlock may have come since.
  func requireSignIn() throws {
    if model.isKeyUnreadable {
      // Runs as far as the key before this returns. The reads after it go on alone.
      Task.immediate { await model.readKeyAgain() }
    }
    if model.isKeyUnreadable { throw IntentFailure.locked }
    guard model.isConfigured else { throw IntentFailure.signedOut }
  }

  func requireNetwork() throws {
    if PlaybackDiagnostics.network?.path == .offline { throw IntentFailure.offline }
  }

  // MARK: - Sets

  func sets() async throws -> [SavedSet] {
    try await loaded({ model.library }, read: { await model.loadLibrary() })
  }

  func sets(named spoken: String) async throws -> [SavedSet] {
    try await find(
      { SpokenName.matches(spoken, in: try await sets().map(\.spokenName)) },
      refresh: { await model.refreshLibraryQuietly() })
  }

  /// The system asks about no ids when its search found nothing, which needs no sign-in.
  func sets(ids: [String]) async throws -> [SavedSet] {
    guard !ids.isEmpty else { return [] }
    let sets = try await sets()
    return ids.compactMap { id in sets.first { $0.id == id } }
  }

  /// The Sets to offer first: those that can play, the last heard leading. None when signed out.
  func suggestedSets() async -> [SavedSet] {
    Self.suggested((try? await sets()) ?? [])
  }

  static func suggested(_ sets: [SavedSet]) -> [SavedSet] {
    let ordered = sets.filter(\.isPlayable).sorted {
      ($0.lastListenedAt ?? "", $0.createdAt) > ($1.lastListenedAt ?? "", $1.createdAt)
    }
    return Array(ordered.prefix(suggestionLimit))
  }

  // MARK: - Playlists

  func playlists() async throws -> [Playlist] {
    try await loaded({ model.playlists }, read: { await model.loadPlaylists() })
  }

  func playlists(named spoken: String) async throws -> [Playlist] {
    try await find(
      { SpokenName.matches(spoken, in: try await playlists().map(\.spokenName)) },
      refresh: { await model.refreshPlaylistsQuietly() })
  }

  func playlists(ids: [String]) async throws -> [Playlist] {
    guard !ids.isEmpty else { return [] }
    let playlists = try await playlists()
    return ids.compactMap { id in playlists.first { $0.id == id } }
  }

  func suggestedPlaylists() async -> [Playlist] {
    Self.suggested((try? await playlists()) ?? [])
  }

  static func suggested(_ playlists: [Playlist]) -> [Playlist] {
    Array(playlists.filter { $0.setCount > 0 }.prefix(suggestionLimit))
  }

  // MARK: - Waiting

  /// Looks for a name, and once more after a refresh when nothing has it: the copy this device
  /// kept does not know what was made elsewhere since. Both looks share one limit.
  func find<Item: Sendable>(
    _ look: @escaping @MainActor @Sendable () async throws -> [Item],
    refresh: @escaping @MainActor @Sendable () async -> Void
  ) async throws -> [Item] {
    try await within(Self.readLimit) {
      let found = try await look()
      guard found.isEmpty, PlaybackDiagnostics.network?.path != .offline else { return found }
      await refresh()
      return try await look()
    }
  }

  /// What the model holds, or what it holds once a read has answered. The read goes on after the
  /// limit: a first read that is cancelled would leave its screen loading.
  private func loaded<Value: Equatable & Sendable>(
    _ value: @escaping @MainActor @Sendable () -> Loadable<Value>,
    read: @escaping @MainActor @Sendable () async -> Void
  ) async throws -> Value {
    try requireSignIn()
    if case .loaded(let held) = value() { return held }
    try requireNetwork()
    // Runs as far as the request before this returns, so an old failure is gone by then.
    if value() != .loading { Task.immediate { await read() } }
    return try await within(Self.readLimit) {
      for await isSettled in Observations({ @MainActor in value().isSettled }) where isSettled {
        switch value() {
        case .loaded(let held): return held
        case .failed(let failure): throw IntentFailure.refused(failure.message)
        case .idle, .loading: continue
        }
      }
      throw CancellationError()
    }
  }

  /// Does the work, or gives up on it at the limit. The answer does not wait for the work to
  /// notice that it was cancelled, so a request that hangs cannot hold Siri.
  func within<Value: Sendable>(
    _ limit: Duration, _ work: @escaping @MainActor @Sendable () async throws -> Value
  ) async throws -> Value {
    let (answers, answer) = AsyncThrowingStream<Value, any Error>.makeStream()
    let working = Task {
      do {
        answer.yield(try await work())
        answer.finish()
      } catch {
        answer.finish(throwing: error)
      }
    }
    let sleep = model.sleep
    let clock = Task {
      do { try await sleep(limit) } catch { return }
      answer.finish(throwing: IntentFailure.tookTooLong)
    }
    defer {
      working.cancel()
      clock.cancel()
    }
    for try await value in answers { return value }
    throw CancellationError()
  }
}

extension SavedSet {
  /// The names a person can say for this Set: the one on screen, and the source's own.
  var spokenName: SpokenName.Candidate<SavedSet> {
    let shown = shownName
    return .init(
      item: self, titles: [shown.title, title], others: [shown.byline, creator].compactMap { $0 })
  }
}

extension Playlist {
  var spokenName: SpokenName.Candidate<Playlist> { .init(item: self, titles: [name]) }
}
