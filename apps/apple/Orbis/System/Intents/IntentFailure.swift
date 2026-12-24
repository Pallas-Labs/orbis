import Foundation

/// Why Orbis did not do what an intent asked. Siri speaks the sentence and Shortcuts shows it, so
/// each one says what to do next where there is something to do.
enum IntentFailure: Error, Equatable, CustomLocalizedStringResourceConvertible {
  case signedOut
  /// The device restarted and nobody has unlocked it, so the key is there and cannot be read.
  case locked
  case offline
  case nothingPlayed
  case nothingPlaying
  case setGone
  case setNotReady(String)
  case playlistGone
  case playlistEmpty(String)
  case playlistCannotQueue
  /// An intent cannot ask for Apple Music access: with no window there is nowhere to answer.
  case appleMusicNotAsked
  case appleMusicRefused
  case appleMusicNoSubscription
  case tookTooLong
  case didNotStart
  /// What the service or the player said, in the words the app shows.
  case refused(String)

  var localizedStringResource: LocalizedStringResource {
    switch self {
    case .signedOut: "Sign in to Orbis first."
    case .locked: "Unlock this device once, then ask Orbis again."
    case .offline: "Orbis is offline. Try again when you have a connection."
    case .nothingPlayed: "You haven't played a set in Orbis yet."
    case .nothingPlaying: "Nothing is playing in Orbis."
    case .setGone: "That set is not in your library any more."
    case .setNotReady(let title): "“\(title)” is not ready to play yet."
    case .playlistGone: "That playlist is not in your library any more."
    case .playlistEmpty(let name): "“\(name)” has no sets that are ready to play."
    case .playlistCannotQueue: "Orbis can add a set to the queue, but not a playlist."
    case .appleMusicNotAsked: "Open Orbis and play this Apple Music set once to allow access."
    case .appleMusicRefused: "Allow Apple Music for Orbis in Settings to play this set."
    case .appleMusicNoSubscription: "This set needs an Apple Music subscription."
    case .tookTooLong: "Orbis took too long to answer. Try again."
    case .didNotStart: "Orbis could not start that."
    case .refused(let message): "\(message)"
    }
  }
}
