import Foundation
import Observation
import OrbisDesign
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

  /// The play the intents started last, for as long as one of them waits for its sound.
  private static var current: IntentPlay?
  /// How often an intent paused. A play that finds more than when it was asked for stays quiet.
  private static var pauses = 0

  let model: AppModel
  private let pausesBefore = Self.pauses

  private var library: IntentLibrary { IntentLibrary(model: model) }
  private var player: AudioPlayer { model.audioPlayer }

  // MARK: - Play

  /// Goes on with the Set in the player, or else the queue's active Set, or else the one heard last.
  func resume() async throws {
    try await run {
      // A play that is already on its way is what the person asked for, paused or not.
      if player.waitingPlayWantsSound == false { player.resume(origin: .systemRemote) }
      if player.shownState == .loading { return try await join() }
      if let id = player.currentSetId, isInPlayer(id) { return try await start(id) }
      try await play(try await lastSet())
    }
  }

  func playSet(_ id: String) async throws {
    try await run {
      // The Set in the player holds its own audio, so it needs neither the network nor a check.
      if isInPlayer(id) || model.isPlaybackLoading(for: id) { return try await start(id) }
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
      try await start(IntentPlay(setId: nil)) {
        await model.playPlaylist(id, shuffled: shuffled)
      }
    }
  }

  /// Puts a Set in the queue without changing what plays.
  func queueSet(_ id: String, next: Bool) async throws {
    try await run {
      let set = try await playableSet(id)
      try Task.checkCancellation()
      model.setFailure = nil
      if next { await model.playNext(set.id) } else { await model.addToQueue(set.id) }
      if let failure = model.setFailure { throw IntentFailure.refused(failure.message) }
    }
  }

  // MARK: - The lock screen's commands

  /// Pausing silence is done already, so it is not a failure.
  func pause() throws {
    try library.requireSignIn()
    Self.pauses += 1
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

  /// The members as the service has them now, or as last known when it does not answer.
  private func playableMembers(of id: String) async throws -> [SavedSet] {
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

  /// Plays a Set, or waits with whoever asked for the same one first.
  private func start(_ id: String) async throws {
    if model.isPlaybackLoading(for: id) { return try await join() }
    try await start(IntentPlay(setId: id)) { await model.playSet(id) }
  }

  /// Asks the model for a play and waits for its sound. Every play starts here, so nothing starts
  /// after the intent gave up, or after a Pause that was said while it looked for the Set.
  private func start(
    _ play: IntentPlay, _ ask: @escaping @MainActor @Sendable () async -> Void
  ) async throws {
    try Task.checkCancellation()
    guard pausesBefore == Self.pauses else { return }
    Self.current = play
    // Not a part of the intent's own work: another intent may come to wait for the same request.
    play.request = Task.immediate {
      await ask()
      // A play that waits now is a newer one, so this one started nothing.
      if play.setId == nil, player.waitingPlayWantsSound == nil { play.setId = player.currentSetId }
      play.isAnswered = true
    }
    try await wait(for: play)
  }

  /// Waits for a play that is on its way already. One that no intent started is not this
  /// intent's to stop, and a failure on screen from before it is not its failure.
  private func join() async throws {
    if let play = Self.current, isLoading(play) { return try await wait(for: play) }
    let earlier = model.setFailure
    await whileLoading { player.shownState == .loading }
    try Task.checkCancellation()
    try requireSound(of: nil, since: earlier)
  }

  private func wait(for play: IntentPlay) async throws {
    play.waiting += 1
    defer {
      play.waiting -= 1
      if play.waiting == 0, Self.current === play { Self.current = nil }
    }
    await whileLoading { isLoading(play) }
    guard Task.isCancelled else { return try requireSound(of: play.setId, since: nil) }
    // The answer was "too long", so the sound must not start by itself later, unless another
    // intent still waits for it.
    if play.waiting == 1 {
      if !play.isAnswered {
        // The model drops a cancelled play only while it is the newest one.
        play.request?.cancel()
      } else if isLoading(play) {
        player.pause(origin: .automatic)
      }
    }
    throw CancellationError()
  }

  /// Whether the sound of this play, and of no other, is still to come.
  private func isLoading(_ play: IntentPlay) -> Bool {
    if let id = play.setId { return model.isPlaybackLoading(for: id) }
    guard !play.isAnswered else { return false }
    // Sound with no play waiting is a newer play's: this one has not been answered.
    return player.waitingPlayWantsSound ?? !player.state.wantsSound
  }

  private func whileLoading(_ isLoading: @escaping @MainActor @Sendable () -> Bool) async {
    for await loads in Observations({ @MainActor in isLoading() }) where !loads { break }
  }

  /// Says why no sound came. A newer play, a pause or an interruption is the person's own answer
  /// and not a failure.
  private func requireSound(of id: String?, since earlier: OrbisFailure?) throws {
    if player.waitingPlayWantsSound != nil || player.state.wantsSound { return }
    if let failure = model.setFailure, failure != earlier {
      throw IntentFailure.refused(failure.message)
    }
    switch player.state {
    case .paused, .interrupted:
      if let id, id != player.currentSetId { throw IntentFailure.didNotStart }
    case .failed(let message): throw IntentFailure.refused(message)
    case .idle, .loading, .playing: throw IntentFailure.didNotStart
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
