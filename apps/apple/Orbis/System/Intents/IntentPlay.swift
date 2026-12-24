import Observation

/// One play that an intent asked the model for, shared by every intent that waits for its sound.
@MainActor
@Observable
final class IntentPlay {
  /// The Set it plays. A Playlist's is known once the model has answered.
  var setId: String?
  /// Whether the model is done with the request, so only the audio is still to come.
  var isAnswered = false
  @ObservationIgnored var request: Task<Void, Never>?
  @ObservationIgnored var waiting = 0

  init(setId: String?) { self.setId = setId }
}
