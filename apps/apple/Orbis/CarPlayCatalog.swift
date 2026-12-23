import Foundation
import OrbisDesign
import OrbisKit

/// What the car shows, read from the model in one pass. A value, so the scene redraws only when
/// it changes, and so the rules for what reaches the car hold without a car to look at.
///
/// Only Sets with Retained Audio reach the car: a row there is a promise that a tap plays.
struct CarPlayCatalog: Equatable {
  /// A tab's state before it has rows: still loading, or a reason it has none.
  enum Status: Equatable {
    case loading
    case signedOut
    /// The iPhone holds a key it cannot read until it is unlocked once.
    case keyNotReadable
    case failed(OrbisFailure)
    case ready
  }

  let library: Status
  let playlistsStatus: Status
  /// Home, picked by the same rules as the phone's, from the playable Sets.
  let home: HomeSelection
  let playlists: [Playlist]
  /// The Person's saved Collections, listed after Heavy Rotation.
  let collections: [ListeningCollection]
  /// The ready-made lists, vibes before sounds. Empty while `automatic-tags` is off.
  let tagLists: [TagList]
  /// Every playable Set, in the Library's order.
  let sets: [SavedSet]
  /// The Set in the player, which its rows mark.
  let playingSetId: String?
  /// The Tracklist of the Set in the player, for Up Next.
  let cues: [Cue]
  /// The Cue playing now, which its row marks. The player writes it once per track, never with its
  /// clock, so the car draws nothing in between.
  let currentCue: Cue?

  @MainActor
  init(model: AppModel) {
    guard model.isConfigured else {
      library = model.isKeyUnreadable ? .keyNotReadable : .signedOut
      playlistsStatus = library
      home = HomeSelection(library: [], visible: [])
      playlists = []
      collections = []
      sets = []
      tagLists = []
      playingSetId = nil
      cues = []
      currentCue = nil
      return
    }
    let all = if case .loaded(let sets) = model.library { sets } else { [SavedSet]() }
    let visible = if case .loaded(let sets) = model.visibleSets { sets } else { [SavedSet]() }
    library = Self.status(of: model.library)
    playlistsStatus = Self.status(of: model.playlists)
    sets = all.filter(Self.isPlayable)
    tagLists = Flags.client.getBooleanValue(.automaticTags) ? Self.tagLists(of: sets) : []
    home = HomeSelection(
      library: sets, visible: visible.filter(Self.isPlayable),
      heavyRotation: model.heavyRotation.filter(Self.isPlayable))
    playlists = model.playlistItems
    collections = model.collectionItems
    playingSetId = model.audioPlayer.currentSetId
    cues = playingSetId.flatMap { model.tracklists[$0]?.cues } ?? []
    currentCue = model.audioPlayer.currentCue
  }

  /// One vibe or sound, and the playable Sets that carry it, in the Library's order.
  struct TagList: Equatable {
    let id: String
    let name: String
    let sets: [SavedSet]
    /// A Set's artwork that no list above it wears, so two lists do not look alike.
    let artwork: URL?
  }

  /// The most used vibes, then sounds, of these Sets. A list has three Sets or more, and the two
  /// kinds together fit one screen of a car that shows only 12 rows.
  static func tagLists(of sets: [SavedSet]) -> [TagList] {
    var worn: Set<String> = []
    return TagFilter().options(in: sets).leading(each: 6, atLeast: 3).map { option in
      let members = sets.filter { TagFilter(choices: [option.choice]).admits($0) }
      let artwork = members.lazy.compactMap(\.artworkUrl).first { !worn.contains($0) }
      if let artwork { worn.insert(artwork) }
      return TagList(
        id: option.id, name: option.choice.name, sets: members,
        artwork: artwork.flatMap(URL.init(string:)))
    }
  }

  static func isPlayable(_ set: SavedSet) -> Bool { set.downloadState == "ready" }

  private static func status<Value>(of loadable: Loadable<Value>) -> Status {
    switch loadable {
    case .idle, .loading: .loading
    case .loaded: .ready
    case .failed(let failure): .failed(failure)
    }
  }
}
