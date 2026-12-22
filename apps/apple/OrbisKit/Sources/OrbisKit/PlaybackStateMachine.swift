/// Where playback stands, and what the person last asked for. One value holds both, so a press
/// and a late callback can never disagree about whether sound is wanted: `.loading` and
/// `.playing` mean the person asked to hear the Set, `.paused` means they asked for quiet, and
/// `.interrupted` means the system took the sound away while they wanted it. Sound starts only
/// after the audio session and the latest seek are ready.
public enum PlaybackState: Equatable, Sendable {
  case idle
  /// Sound is wanted and has not started: the session is coming up or the stream is filling.
  case loading
  case playing
  case paused
  /// The audio session reported an interruption while sound was wanted.
  case interrupted
  case failed(String)

  /// True while the person has asked to hear the Set, whether or not the sound has started.
  public var wantsSound: Bool { self == .loading || self == .playing }
}

/// Why playback failed. Each reason has the one sentence the player shows for it.
public enum PlaybackFailure: Equatable, Sendable {
  /// A stall did not recover, or a stalled item that was loaded again failed.
  case stopped
  /// The audio session would not come up.
  case sessionUnavailable
  /// The item failed before it ever played.
  case unplayable
  /// A seek did not land.
  case seek
  /// The system reset its media services, which took the engine with it.
  case reset
  /// The service did not answer the play that put the Set in the player.
  case unanswered

  public var message: String {
    switch self {
    case .stopped: "The audio stopped loading."
    case .sessionUnavailable: "Audio could not start on this device."
    case .unplayable: "This audio would not play."
    case .seek: "The audio could not move to that position."
    case .reset: "Audio was reset on this device. Press Play to resume."
    case .unanswered: "Orbis did not answer."
    }
  }
}

/// What happened to playback: a person's act, or a report from the engine or the audio session.
/// An event names what happened, never the state that should follow; `PlaybackStateMachine`
/// decides that.
public enum PlaybackEvent: Equatable, Sendable {
  /// A Set was put in the player, to play now or to wait paused.
  case load(autoplay: Bool)
  /// The player was emptied.
  case unload
  /// The person asked to hear the Set, which has an item that can play.
  case play
  /// The person asked for quiet.
  case pause
  /// A seek waits for the item to be ready before it can move.
  case seekHeld
  /// The item reported it is ready, or more of it arrived.
  case engineReady
  /// The engine is sounding and nothing the player waits on holds it.
  case engineStarted
  /// The engine stopped or waits for data while the person did not ask it to.
  case engineStalled
  /// The engine reached the end before the Set's length and may play on.
  case engineEndedEarly
  case engineFailed(PlaybackFailure)
  case interruptionBegan
  /// The interruption ended and the system did not say the Set may resume. An end that may
  /// resume is the person's `.play`, which brings the session back first.
  case interruptionEnded
}

/// What the player must do after a transition.
public enum PlaybackEffect: Equatable, Sendable {
  /// Silence the engine.
  case quiet
  /// Bring the audio session up, then play once the item and any seek are ready.
  case startSession
  /// Play now if the session, the item and any seek are ready.
  case playIfReady
}

/// The rules for every playback transition, with no engine, session or clock, so a test can drive
/// it through any order of events.
public enum PlaybackStateMachine {
  public static func reduce(
    _ state: PlaybackState, _ event: PlaybackEvent
  ) -> (state: PlaybackState, effects: [PlaybackEffect]) {
    switch event {
    case .load(let autoplay):
      return autoplay ? (.loading, [.startSession]) : (.paused, [])
    case .unload:
      return (.idle, [.quiet])
    case .play:
      switch state {
      case .paused, .interrupted, .failed: return (.loading, [.startSession])
      case .loading: return (.loading, [.playIfReady])
      case .idle, .playing: return (state, [])
      }
    case .pause:
      switch state {
      case .loading, .playing, .interrupted: return (.paused, [.quiet])
      case .idle, .paused, .failed: return (state, [.quiet])
      }
    case .seekHeld:
      return (state.wantsSound ? .loading : state, [.quiet])
    case .engineReady:
      return (state, state.wantsSound ? [.playIfReady] : [])
    case .engineStarted:
      return (state == .loading ? .playing : state, [])
    case .engineStalled, .engineEndedEarly:
      return (state.wantsSound ? .loading : state, [])
    case .engineFailed(let failure):
      return (.failed(failure.message), [.quiet])
    case .interruptionBegan:
      return state.wantsSound ? (.interrupted, [.quiet]) : (state, [])
    case .interruptionEnded:
      return (state == .interrupted ? .paused : state, [])
    }
  }
}
