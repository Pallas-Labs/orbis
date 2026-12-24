import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// What holding the remote on a Set's tile offers. When it closes, the remote is back on the tile.
  struct TVSetMenu<Rest: View>: View {
    let model: AppModel
    let set: SavedSet
    /// Handed over, because a menu is not a part of the page.
    let stage: TVStage
    /// What starts the Set while it is not in the player.
    let word: String
    let offersPlay: Bool
    /// The way to its page, or what comes before that.
    @ViewBuilder let rest: () -> Rest

    var body: some View {
      if offersPlay {
        let isPlaying = model.playbackWantsSound(for: self.set.id)
        let isInPlayer = isPlaying || model.audioPlayer.currentSetId == self.set.id
        Button(
          isPlaying ? "Pause" : isInPlayer ? "Resume" : word, systemImage: isPlaying ? "pause.fill" : "play.fill"
        ) {
          stage.asked.ask(self.set.id, from: .menu, on: stage.top)
          model.togglePlayback(self.set)
        }
        if !isInPlayer {
          Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            queue { await model.playNext(self.set.id) }
          }
          Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") {
            queue { await model.addToQueue(self.set.id) }
          }
        }
      }
      rest()
    }

    private func queue(_ change: @escaping () async -> Void) {
      Task {
        await stage.changeQueue(in: model, change)
        stage.queueWords.say(model.queueNotice)
      }
    }
  }

  /// The same for someone else's Set. The page of a Set is only for one in this Library, so until it is
  /// saved the last entry saves it.
  struct TVFriendSetMenu: View {
    let model: AppModel
    let set: SavedSet
    let stage: TVStage
    let isSaved: Bool
    let open: () -> Void
    let save: () -> Void

    var body: some View {
      TVSetMenu(
        model: model, set: self.set, stage: stage, word: "Play Here", offersPlay: self.set.downloadState == "ready"
      ) {
        if isSaved {
          Button("Go to Set", systemImage: "music.note", action: open)
        } else {
          Button("Save to Library", systemImage: "plus", action: save)
        }
      }
    }
  }

  /// A Set someone in the Group is playing now. Pressing it goes to them.
  struct TVListeningLockup: View {
    let model: AppModel
    let presence: Presence
    /// Opens the Set's page, once the Set is in this Library.
    let openSet: () -> Void
    let action: () -> Void
    @Environment(TVStage.self) private var stage

    var body: some View {
      let set = presence.set
      // Not `TVSetLockup`, whose progress and download are this person's own.
      TVLockup(
        title: set.shownName.title, detail: presence.username,
        artwork: set.artworkUrl.flatMap(URL.init(string:)), isSquare: set.hasSquareArtwork, action: action
      )
      .contextMenu {
        TVFriendSetMenu(
          model: model, set: set, stage: stage, isSaved: model.savedSet(set.id) != nil, open: openSet
        ) {
          // A save that fails is not a play that failed.
          stage.asked.askOther()
          Task { await model.save(set) }
        }
      }
    }
  }

  extension TVStage {
    /// Changes the queue with `change`, whose failure the page then says.
    @MainActor func changeQueue(in model: AppModel, _ change: () async -> Void) async {
      // An older failure would hide how this ends. One of a play stays until the next play.
      if !asked.isFailedPlay { model.setFailure = nil }
      asked.askOther()
      await change()
    }
  }
#endif
