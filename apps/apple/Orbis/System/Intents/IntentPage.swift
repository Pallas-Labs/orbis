import Foundation
import OrbisKit

/// Opens a page that a person chose outside the app, such as a result in Spotlight. The app is on
/// screen by then, so what went wrong is said there, in the alert a link uses.
@MainActor
struct IntentPage {
  let model: AppModel

  private var library: IntentLibrary { IntentLibrary(model: model) }

  func openSet(_ id: String) async {
    await open {
      let found = try await library.find(
        { try await library.sets(ids: [id]) }, refresh: { await model.refreshLibraryQuietly() })
      guard !found.isEmpty else { throw IntentFailure.setGone }
      // Signed out while the library was on its way.
      try library.requireSignIn()
      await model.open(OrbisLink.url(forSet: id))
    }
  }

  func openPlaylist(_ id: String) async {
    await open {
      let found = try await library.find(
        { try await library.playlists(ids: [id]) },
        refresh: { await model.refreshPlaylistsQuietly() })
      guard !found.isEmpty else { throw IntentFailure.playlistGone }
      try library.requireSignIn()
      model.showPlaylist(id)
    }
  }

  private func open(_ page: () async throws -> Void) async {
    // Whatever covers the page goes first.
    model.isNowPlayingOpen = false
    model.isShowingSettings = false
    model.linkNotice = nil
    do {
      try await page()
    } catch let failure as IntentFailure {
      model.linkNotice = String(localized: failure.localizedStringResource)
    } catch {
      // Only a cancelled intent ends here, and nobody waits for it.
    }
  }
}
