import AppIntents
import Observation
import OrbisKit

/// The phrases that work in Siri, Spotlight and on the Action button with nothing to set up. The
/// system takes ten shortcuts at most, one parameter in a phrase, and the app's name in each.
struct OrbisShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: ResumeIntent(),
      phrases: [
        "Play my last set in \(.applicationName)",
        "Play my last set on \(.applicationName)",
        "Resume \(.applicationName)",
        "Continue \(.applicationName)",
        "Continue my set in \(.applicationName)",
        "Keep playing \(.applicationName)",
        "Play \(.applicationName)",
      ],
      shortTitle: "Play My Last Set", systemImageName: "play.fill")
    AppShortcut(
      intent: PlayPlaylistIntent(),
      phrases: [
        "Play \(\.$playlist) in \(.applicationName)",
        "Play \(\.$playlist) on \(.applicationName)",
        "Play the playlist \(\.$playlist) in \(.applicationName)",
        "Play my \(\.$playlist) playlist in \(.applicationName)",
        "Start \(\.$playlist) in \(.applicationName)",
        "Play a playlist in \(.applicationName)",
        "Play an \(.applicationName) playlist",
      ],
      shortTitle: "Play Playlist", systemImageName: "music.note.list")
    AppShortcut(
      intent: PlaySetIntent(),
      phrases: [
        "Play the set \(\.$set) in \(.applicationName)",
        "Play the set \(\.$set) on \(.applicationName)",
        "Play the mix \(\.$set) in \(.applicationName)",
        "Listen to \(\.$set) in \(.applicationName)",
        "Play a set in \(.applicationName)",
        "Play an \(.applicationName) set",
      ],
      shortTitle: "Play Set", systemImageName: "waveform")
    AppShortcut(
      intent: PauseIntent(),
      phrases: [
        "Pause \(.applicationName)",
        "Pause the music in \(.applicationName)",
        "Pause my set in \(.applicationName)",
        "Stop \(.applicationName)",
      ],
      shortTitle: "Pause", systemImageName: "pause.fill")
    AppShortcut(
      intent: NextTrackIntent(),
      phrases: [
        "Next track in \(.applicationName)",
        "Skip this track in \(.applicationName)",
        "Skip ahead in \(.applicationName)",
      ],
      shortTitle: "Next Track", systemImageName: "forward.end.fill")
    AppShortcut(
      intent: PreviousTrackIntent(),
      phrases: [
        "Previous track in \(.applicationName)",
        "Go back a track in \(.applicationName)",
        "Skip back in \(.applicationName)",
      ],
      shortTitle: "Previous Track", systemImageName: "backward.end.fill")
    AppShortcut(
      intent: FindInOrbisIntent(),
      phrases: [
        "Find a set in \(.applicationName)",
        "Search \(.applicationName)",
        "Search in \(.applicationName)",
      ],
      shortTitle: "Find", systemImageName: "magnifyingglass")
  }

  /// Gives the intents the app's one model. The system can start the app for an intent alone, so
  /// this runs at launch, before any window.
  @MainActor
  static func register(_ model: AppModel) {
    AppDependencyManager.shared.add(dependency: model)
    keepPhrases(for: model)
  }

  /// Tells the system the names to listen for each time they change: after a sign-in, a change to
  /// the library or the Playlists, and at sign-out, so no phrase names the last Person's.
  @MainActor
  @discardableResult
  static func keepPhrases(
    for model: AppModel,
    refresh: @escaping @MainActor () -> Void = { OrbisShortcuts.updateAppShortcutParameters() }
  ) -> Task<Void, Never> {
    Task {
      var told: SuggestedNames?
      for await names in Observations({ @MainActor in SuggestedNames(model) }) {
        guard let names, names != told else { continue }
        told = names
        refresh()
      }
    }
  }
}

/// What the phrases name now, by id and by name.
private struct SuggestedNames: Equatable {
  var sets: [String] = []
  var playlists: [String] = []

  /// Nil while a list is still on its way or could not be read, or the key is locked. The system
  /// would ask for the names again and get none, and those it has are as good as any until then.
  @MainActor
  init?(_ model: AppModel) {
    guard model.isConfigured else {
      if model.isKeyUnreadable { return nil }
      return
    }
    guard case .loaded(let heldSets) = model.library,
      case .loaded(let heldPlaylists) = model.playlists
    else { return nil }
    sets = IntentLibrary.suggested(heldSets).flatMap { [$0.id, $0.shownName.title] }
    playlists = IntentLibrary.suggested(heldPlaylists).flatMap { [$0.id, $0.name] }
  }
}
