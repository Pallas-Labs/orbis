#if canImport(MediaIntents)
  import AppIntents
  import Foundation
  import MediaIntents
  import OrbisKit

  // Siri on iOS 27 and macOS 27 plays audio by schema, with no phrase to learn. A Playlist is the
  // schema's playlist. A Set is its song collection, whose one fact is a title: a song or an album
  // would need an artist and an album that a DJ mix does not have. The schema's types exist only on
  // 27, so these stand beside `SetEntity` and `PlaylistEntity` and carry the same ids.

  @available(iOS 27.0, macOS 27.0, *)
  @AppEntity(schema: .audio.songCollection)
  struct AudioSetEntity {
    static let defaultQuery = AudioSetQuery()

    let id: String
    let subtitle: String
    var title: String?

    var displayRepresentation: DisplayRepresentation {
      DisplayRepresentation(title: "\(title ?? "")", subtitle: "\(subtitle)")
    }

    init(_ set: SetEntity) {
      id = set.id
      subtitle = set.subtitle
      title = set.title
    }
  }

  @available(iOS 27.0, macOS 27.0, *)
  struct AudioSetQuery: EntityStringQuery {
    @Dependency var model: AppModel

    @MainActor
    func entities(for identifiers: [String]) async throws -> [AudioSetEntity] {
      try await IntentLibrary(model: model).sets(ids: identifiers).map { .init(SetEntity($0)) }
    }

    @MainActor
    func entities(matching string: String) async throws -> [AudioSetEntity] {
      try await IntentLibrary(model: model).sets(named: string).map { .init(SetEntity($0)) }
    }
  }

  @available(iOS 27.0, macOS 27.0, *)
  @UnionValue
  enum AudioPlaylistOwner {
    case person(IntentPerson)
    case name(String)
  }

  @available(iOS 27.0, macOS 27.0, *)
  @AppEntity(schema: .audio.playlist)
  struct AudioPlaylistEntity {
    static let defaultQuery = AudioPlaylistQuery()

    let id: String
    var title: String
    /// Orbis does not say who made a Playlist, so these three stay empty.
    var owner: AudioPlaylistOwner?
    var createdByMe: Bool?
    var curatedForMe: Bool?

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }

    init(_ playlist: Playlist) {
      id = playlist.id
      title = playlist.name
      owner = nil
      createdByMe = nil
      curatedForMe = nil
    }
  }

  @available(iOS 27.0, macOS 27.0, *)
  struct AudioPlaylistQuery: EntityStringQuery {
    @Dependency var model: AppModel

    @MainActor
    func entities(for identifiers: [String]) async throws -> [AudioPlaylistEntity] {
      try await IntentLibrary(model: model).playlists(ids: identifiers).map { .init($0) }
    }

    @MainActor
    func entities(matching string: String) async throws -> [AudioPlaylistEntity] {
      try await IntentLibrary(model: model).playlists(named: string).map { .init($0) }
    }
  }

  @available(iOS 27.0, macOS 27.0, *)
  @UnionValue
  enum AudioItem {
    case songCollection(AudioSetEntity)
    case playlist(AudioPlaylistEntity)
  }

  /// The schema asks for this type. Orbis prepares no queue ahead, so nothing ever makes one.
  @available(iOS 27.0, macOS 27.0, *)
  @AppEntity(schema: .audio.warmupAudioQueueResult)
  struct WarmupAudioQueueResult: TransientAppEntity {
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "Queue") }
    init() {}
  }

  @available(iOS 27.0, macOS 27.0, *)
  @AppEnum(schema: .audio.playbackAttributes)
  enum PlaybackAttributes: String {
    case shuffle
    case `repeat`

    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
      .shuffle: "Shuffle", .repeat: "Repeat",
    ]
  }

  @available(iOS 27.0, macOS 27.0, *)
  @AppEnum(schema: .audio.queueInsertionLocation)
  enum QueueInsertionLocation: String {
    case next
    case tail

    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
      .next: "Play Next", .tail: "Play Last",
    ]
  }

  /// Plays what Siri found through `AudioSearchQuery`. Orbis cannot repeat, so a request to repeat
  /// plays once.
  @available(iOS 27.0, macOS 27.0, *)
  @AppIntent(schema: .audio.playAudio)
  struct PlayAudioIntent: AudioPlaybackIntent {
    var audioEntity: AudioItem
    @Parameter(default: [])
    var playbackAttributes: Set<PlaybackAttributes>
    var warmupAudioQueueResult: WarmupAudioQueueResult?
    var queueLocation: QueueInsertionLocation?
    @Dependency var model: AppModel

    @MainActor
    func perform() async throws -> some IntentResult {
      let playback = IntentPlayback(model: model)
      switch audioEntity {
      case .songCollection(let set):
        if let queueLocation {
          try await playback.queueSet(set.id, next: queueLocation == .next)
        } else {
          try await playback.playSet(set.id)
        }
      case .playlist(let playlist):
        guard queueLocation == nil else { throw IntentFailure.playlistCannotQueue }
        try await playback.playPlaylist(
          playlist.id, shuffled: playbackAttributes.contains(.shuffle))
      }
      return .result()
    }
  }

  /// Finds what a person asked Siri to play, among the Sets and the Playlists together.
  @available(iOS 27.0, macOS 27.0, *)
  struct AudioSearchQuery: IntentValueQuery {
    @Dependency var model: AppModel

    @MainActor
    func values(for input: AudioSearch) async throws -> [AudioItem] {
      let library = IntentLibrary(model: model)
      switch input.criteria {
      case .searchQuery(let words):
        return try await library.find(
          {
            let playlists = try await library.playlists().map { playlist in
              SpokenName.Candidate(
                item: AudioItem.playlist(.init(playlist)), titles: playlist.spokenName.titles)
            }
            let sets = try await library.sets().map { set in
              SpokenName.Candidate(
                item: AudioItem.songCollection(.init(SetEntity(set))),
                titles: set.spokenName.titles, others: set.spokenName.others)
            }
            return SpokenName.matches(words, in: playlists + sets)
          },
          refresh: {
            async let sets: Void = model.refreshLibraryQuietly()
            async let playlists: Void = model.refreshPlaylistsQuietly()
            _ = await (sets, playlists)
          })
      case .url(let urls):
        return try await library.sets(ids: urls.compactMap(OrbisLink.setId))
          .map { .songCollection(.init(SetEntity($0))) }
      case .unspecified:
        // "Play Orbis" names nothing, so it means the last Set.
        return [.songCollection(.init(SetEntity(try await IntentPlayback(model: model).lastSet())))]
      @unknown default:
        return []
      }
    }
  }
#endif
