#if os(tvOS)
  import SwiftUI

  /// Stands in for the new Playlist page with today's.
  struct TVPlaylistDetail: View {
    @Bindable var model: AppModel
    let playlistId: String

    var body: some View {
      TVPlaylistPage(model: model, playlistId: playlistId)
    }
  }
#endif
