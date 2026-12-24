import CryptoKit
import Foundation
import OrbisKit

/// One Set or Playlist as the device's search holds it: its names as the pages show them, and never
/// an address, a key or a file path.
struct SpotlightItem: Equatable, Sendable {
  /// The index keeps each kind in a domain of this name, so a sign-out can remove it whole.
  enum Kind: String, CaseIterable {
    case sets, playlists
  }

  enum Entity: Equatable, Sendable {
    case set(SetEntity)
    case playlist(PlaylistEntity)
  }

  let entity: Entity
  /// Where its cover comes from, to find the copy on this device. It never goes into the index.
  let coverURL: URL?
  /// The small cover, read just before the item is written.
  var cover: Data?

  init(_ set: SavedSet) {
    entity = .set(SetEntity(set))
    coverURL = set.artworkUrl.flatMap(URL.init(string:))
  }

  init(_ playlist: Playlist) {
    entity = .playlist(PlaylistEntity(playlist))
    coverURL = nil
  }

  var kind: Kind {
    switch entity {
    case .set: .sets
    case .playlist: .playlists
    }
  }

  /// Its id in the index, where a Set and a Playlist may not share one.
  var id: String {
    switch entity {
    case .set(let set): Self.prefix(.sets) + set.id
    case .playlist(let playlist): Self.prefix(.playlists) + playlist.id
    }
  }

  static func prefix(_ kind: Kind) -> String { "\(kind.rawValue)/" }

  /// Changes with anything the index shows. The ledger keeps this in place of the names.
  var digest: UInt64 {
    let shown: [String] =
      switch entity {
      case .set(let set): [set.title, set.artist ?? "", set.subtitle]
      case .playlist(let playlist): [playlist.name, String(playlist.setCount)]
      }
    let parts = shown + [coverURL?.absoluteString ?? ""]
    return SHA256.hash(data: Data(parts.joined(separator: "\n").utf8))
      .withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
  }
}
