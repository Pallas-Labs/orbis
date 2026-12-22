import OrbisKit
#if os(tvOS)
  import SwiftUI

  /// One Playlist's page. It reads the Playlist from the model on every pass, so a reload never
  /// blanks it.
  struct TVPlaylistDetail: View {
    let model: AppModel
    let playlistId: String

    var body: some View {
      Group {
        if let playlist = model.playlist(playlistId) {
          TVSetsPage(
            model: model, title: playlist.name, detail: detail(playlist), notice: model.playlistNotice,
            sets: model.playlistMembers, identifier: "playlist", emptyTitle: "This Playlist is empty",
            emptyMessage: "Add Sets to it from Orbis on your iPhone or Mac.",
            reload: { await model.loadPlaylistMembers(playlistId) },
            play: { await model.playPlaylist(playlistId, shuffled: $0) },
            controls: {})
        } else if case .loaded = model.playlists {
          ContentUnavailableView {
            Label("This playlist is gone", systemImage: "questionmark.folder")
          } description: {
            Text("It was removed from your library.")
          }
          .tvHoldsFocus()
          .accessibilityIdentifier("playlist-missing")
        } else {
          TVLoading()
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .task(id: playlistId) { await model.loadPlaylistMembers(playlistId) }
      .tvSetDetail(model, in: .playlists)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tv-playlist-page")
    }

    private func detail(_ playlist: Playlist) -> String {
      guard case .loaded(let sets) = model.playlistMembers else { return tvSetCount(playlist.setCount) }
      let seconds = sets.compactMap(\.durationSeconds).reduce(0, +)
      let count = tvSetCount(sets.count)
      return seconds > 0 ? "\(count) · \(SetPresentation.length(seconds))" : count
    }
  }
#endif
