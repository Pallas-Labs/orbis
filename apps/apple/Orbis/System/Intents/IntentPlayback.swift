import Foundation
import Observation
import OrbisKit

/// What every playback intent does, through the model as the car does it, so the saved place, the
/// queue and the refusals are the same. The model's calls do not throw; this reads what became of
/// them and says it.
@MainActor
struct IntentPlayback {
  /// The system stops an intent after about 30 seconds. Giving up first leaves time to say why.
  private static let limit = Duration.seconds(25)
  /// How long the last Set waits for the queue. Another device may have moved it on, but an old
  /// answer is better than none.
  private static let queueLimit = Duration.seconds(5)

  let model: AppModel

  private var library: IntentLibrary { IntentLibrary(model: model) }
  private var player: AudioPlayer { model.audioPlayer }

  // MARK: - Play

  /// Goes on with the Set in the player, or else the queue's active Set, or else the one heard last.
  func resume() async throws {
    try await run {
      // A play that is already on its way is what the person asked for.
      if player.shownState == .loading { return try await waitForSound() }
      if let id = player.currentSetId, isInPlayer(id) { return try await start(id) }
      try await play(try await lastSet())
    }
  }

  func playSet(_ id: String) async throws {
    try await run {
      // The Set in the player holds its own audio, so it needs neither the network nor a check.
      if isInPlayer(id) { return try await start(id) }
      try await play(try await playableSet(id))
    }
  }

  func playPlaylist(_ id: String, shuffled: Bool) async throws {
    try await run {
      try library.requireNetwork()
      let name = try await playlistName(id)
      // Read before the queue is replaced: a Playlist with nothing to play would stop the music.
      let members = try await playableMembers(of: id)
      guard let first = members.first else { throw IntentFailure.playlistEmpty(name) }
      try await requireAppleMusic(for: shuffled ? members : [first])
      await model.playPlaylist(id, shuffled: shuffled)
      try await waitForSound()
    }
  }

  /// Puts a Set in the queue without changing what plays.
  func queueSet(_ id: String, next: Bool) async throws {
    try await run {
      let set = try await playableSet(id)
      model.setFailure = nil
      if next { await model.playNext(set.id) } else { await model.addToQueue(set.id) }
      if let failure = model.setFailure { throw IntentFailure.refused(failure.message) }
    }
  }

  // MARK: - The lock screen's commands

  /// Pausing silence is done already, so it is not a failure.
  func pause() throws {
    try library.requireSignIn()
    guard player.currentSetId != nil || player.shownState.wantsSound else { return }
    player.pause(origin: .systemRemote)
  }

  func next() throws {
    try requireSetInPlayer()
    if player.canSkipCues {
      player.skipToNextCue(origin: .systemRemote)
    } else {
      player.skip(by: AudioPlayer.skipAhead, origin: .systemRemote)
    }
  }

  func previous() throws {
    try requireSetInPlayer()
    if player.canSkipCues {
      player.skipToPreviousCue(origin: .systemRemote)
    } else {
      player.skip(by: -AudioPlayer.skipBack, origin: .systemRemote)
    }
  }

  private func requireSetInPlayer() throws {
    try library.requireSignIn()
    guard player.currentSetId != nil else { throw IntentFailure.nothingPlaying }
  }

  // MARK: - Choosing

  private func isInPlayer(_ id: String) -> Bool {
    guard player.currentSetId == id else { return false }
    return switch player.state {
    case .loading, .playing, .paused, .interrupted: true
    case .idle, .failed: false
    }
  }

  /// The Set to go on with, which is the one in the player when there is one.
  func lastSet() async throws -> SavedSet {
    try library.requireSignIn()
    if let held = player.currentSetId.flatMap(model.savedSet), held.isPlayable { return held }
    try library.requireNetwork()
    try? await library.within(Self.queueLimit) { await model.loadQueue() }
    if case .loaded(let queue) = model.queue, let active = queue.active, active.isPlayable {
      return active
    }
    let heard = try await library.sets().filter { $0.isPlayable && $0.lastListenedAt != nil }
    guard let last = heard.max(by: { ($0.lastListenedAt ?? "") < ($1.lastListenedAt ?? "") })
    else { throw IntentFailure.nothingPlayed }
    return last
  }

  /// The Set, read once more when this device's copy says it cannot play: its audio may have
  /// arrived since.
  private func playableSet(_ id: String) async throws -> SavedSet {
    try library.requireNetwork()
    if let set = try await library.sets(ids: [id]).first, set.isPlayable { return set }
    await model.refreshLibraryQuietly()
    guard let set = model.savedSet(id) else { throw IntentFailure.setGone }
    guard set.isPlayable else { throw IntentFailure.setNotReady(set.shownName.title) }
    return set
  }

  private func playlistName(_ id: String) async throws -> String {
    if let playlist = try await library.playlists(ids: [id]).first { return playlist.name }
    await model.refreshPlaylistsQuietly()
    guard let playlist = model.playlist(id) else { throw IntentFailure.playlistGone }
    return playlist.name
  }

  private func playableMembers(of id: String) async throws -> [SavedSet] {
    let known = (model.lastMembers(id) ?? []).filter(\.isPlayable)
    guard known.isEmpty else { return known }
    switch await model.playlistSets(id) {
    case .loaded(let sets): return sets.filter(\.isPlayable)
    case .failed(let failure): throw IntentFailure.refused(failure.message)
    case .idle, .loading: throw IntentFailure.didNotStart
    }
  }

  // MARK: - Starting

  /// Checks the key, then does the work within the limit.
  private func run(_ work: @escaping @MainActor @Sendable () async throws -> Void) async throws {
    try library.requireSignIn()
    try await library.within(Self.limit, work)
  }

  private func play(_ set: SavedSet) async throws {
    try await requireAppleMusic(for: [set])
    try await start(set.id)
  }

  private func start(_ id: String) async throws {
    await model.playSet(id)
    try await waitForSound()
    guard player.currentSetId == id else { throw IntentFailure.didNotStart }
  }

  /// Returns once the sound is there, or says why it is not. A pause or an interruption that came
  /// first is the person's own answer, not a failure.
  private func waitForSound() async throws {
    if let failure = model.setFailure { throw IntentFailure.refused(failure.message) }
    for await state in Observations({ @MainActor in player.shownState }) where state != .loading {
      break
    }
    if Task.isCancelled {
      // The answer was "too long", so the sound must not start by itself later.
      if player.shownState == .loading { player.pause(origin: .automatic) }
      throw CancellationError()
    }
    switch player.state {
    case .playing, .paused, .interrupted: return
    case .failed(let message): throw IntentFailure.refused(message)
    case .idle, .loading:
      throw model.setFailure.map { IntentFailure.refused($0.message) } ?? .didNotStart
    }
  }

  /// The model would ask the person for access, and with no window that question may never be
  /// seen. A shuffle needs one Set it may play; the model passes a refusal on by itself.
  private func requireAppleMusic(for sets: [SavedSet]) async throws {
    guard sets.contains(where: { $0.source == .appleMusic }) else { return }
    await model.checkAppleMusicAccess()
    let hasOthers = sets.contains { $0.source != .appleMusic }
    switch model.appleMusicAccess {
    case .allowed: return
    case .unknown: throw IntentFailure.appleMusicNotAsked
    case .refused: if !hasOthers { throw IntentFailure.appleMusicRefused }
    case .noSubscription: if !hasOthers { throw IntentFailure.appleMusicNoSubscription }
    }
  }
}
