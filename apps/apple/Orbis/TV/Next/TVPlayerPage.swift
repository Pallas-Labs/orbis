import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// Stands in for the new Now Playing with today's. With nothing in the player it rests on the Set
  /// to go back to, so the tab always has something to focus.
  struct TVPlayerPage: View {
    @Bindable var model: AppModel
    @Binding var isShowingQueue: Bool

    var body: some View {
      if model.audioPlayer.currentSetId != nil {
        TVNowPlaying(model: model, isShowingQueue: $isShowingQueue)
      } else {
        resting
      }
    }

    private var resting: some View {
      var playable: [SavedSet] = []
      if case .loaded(let sets) = model.library { playable = sets.filter(\.isPlayable) }
      let home = HomeSelection(library: playable, visible: playable)
      return ContentUnavailableView {
        Label("Nothing playing", systemImage: "play.slash")
      } description: {
        Text(home.lead?.title ?? "Play a Set from your Library.")
      } actions: {
        if let lead = home.lead {
          Button(home.isResume ? "Resume" : "Play", systemImage: "play.fill") {
            model.togglePlayback(lead.id)
          }
          .accessibilityIdentifier("now-playing-rest-play")
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background { TintGlow() }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("now-playing-rest")
    }
  }
#endif
