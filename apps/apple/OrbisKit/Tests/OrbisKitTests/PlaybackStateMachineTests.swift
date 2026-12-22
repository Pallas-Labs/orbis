import Testing

@testable import OrbisKit

/// Property tests for the playback state machine. Each run sends one random sequence of events,
/// fixed by its seed, through `PlaybackStateMachine.reduce`, so a failure names the seed that
/// reproduces it on any machine.
///
/// Ways it could fail:
/// - A late engine report lands after the person's pause and reads as playing (PAL-3416: an
///   AVPlayer rate rise did this until then).
/// - The end of an interruption, or an engine report during one, plays a Set the system took the
///   sound from.
/// - A failure clears itself, so the screen stops saying why the Set is quiet.
/// - The state says quiet while the engine was last told to play.
struct PlaybackStateMachineTests {
  /// SplitMix64: a small generator whose sequence is fixed by its seed on every platform.
  struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var mixed = state
      mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
      mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
      return mixed ^ (mixed >> 31)
    }
  }

  static let seeds: ClosedRange<UInt64> = 1...2_000

  static let failures: [PlaybackFailure] = [.stopped, .sessionUnavailable, .unplayable, .seek, .reset, .unanswered]

  /// One random event. A load always follows an unload, as `AudioPlayer` stops the old Set before
  /// it loads the next.
  static func events(using random: inout SeededGenerator) -> [PlaybackEvent] {
    switch Int.random(in: 0..<14, using: &random) {
    case 0: [.unload, .load(autoplay: Bool.random(using: &random))]
    case 1: [.unload]
    case 2: [.play]
    case 3: [.pause]
    case 4: [.seekHeld]
    case 5: [.engineReady]
    case 6, 7: [.engineStarted]
    case 8: [.engineStalled]
    case 9: [.engineEndedEarly]
    case 10: [.engineFailed(failures.randomElement(using: &random)!)]
    case 11: [.interruptionBegan]
    case 12: [.interruptionEnded]
    default: [.play, .engineStarted]
    }
  }

  /// What the player was told and asked, kept beside the state the machine answers.
  struct Run {
    var state = PlaybackState.idle
    /// The engine was last told to play, not to be quiet.
    var sounding = false
    /// The person's last ask was for quiet: a pause, or a Set loaded without autoplay.
    var askedForQuiet = false
    /// The system took the sound and has not given it back, nor has the person played since.
    var interruptionOpen = false

    mutating func send(_ event: PlaybackEvent) -> (before: PlaybackState, effects: [PlaybackEffect]) {
      let before = state
      let next = PlaybackStateMachine.reduce(state, event)
      state = next.state
      for effect in next.effects {
        sounding = effect != .quiet
      }
      switch event {
      case .pause: askedForQuiet = true
      case .load(let autoplay): askedForQuiet = !autoplay
      case .play where before != .idle: askedForQuiet = false
      default: break
      }
      switch event {
      case .interruptionBegan where before.wantsSound: interruptionOpen = true
      case .interruptionEnded, .play, .load, .unload: interruptionOpen = false
      default: break
      }
      return (before, next.effects)
    }
  }

  @Test func everyRandomSequenceKeepsThePersonsAsk() {
    var reached: Set<String> = []
    var runsThatPlayed = 0
    for seed in Self.seeds {
      var random = SeededGenerator(seed: seed)
      var run = Run()
      var played = false
      let length = Int.random(in: 1...40, using: &random)
      var trace: [PlaybackEvent] = []
      for _ in 0..<length {
        for event in Self.events(using: &random) {
          trace.append(event)
          let (before, effects) = run.send(event)
          let after = run.state
          reached.insert(Self.name(after))
          if after == .playing { played = true }
          // `failed` is left only by the person's Play, a new Set, or an empty player.
          if case .failed = before, after != before {
            switch event {
            case .play, .load, .unload, .engineFailed: break
            default: Issue.record("\(event) left \(before) for \(after); seed \(seed): \(trace)")
            }
          }

          // No sound while the system holds the session.
          if run.interruptionOpen {
            #expect(after != .playing, "seed \(seed): \(trace)")
            #expect(!run.sounding, "seed \(seed): \(trace)")
          }

          // After the person's pause, no report from the engine or the session asks for sound.
          if run.askedForQuiet {
            #expect(!after.wantsSound, "seed \(seed): \(trace)")
          }

          // A start comes only with a state that wants sound, and a quiet state means the engine
          // was last told to stop.
          if effects.contains(where: { $0 != .quiet }) {
            #expect(after.wantsSound, "a start in \(after); seed \(seed): \(trace)")
          }
          switch after {
          case .paused, .interrupted, .failed:
            #expect(!run.sounding, "\(after) sounding; seed \(seed): \(trace)")
          case .idle, .loading, .playing: break
          }
        }
      }
      if played { runsThatPlayed += 1 }
    }
    // Properties that hold because nothing plays would prove nothing.
    #expect(reached == ["idle", "loading", "playing", "paused", "interrupted", "failed"])
    #expect(runsThatPlayed > Self.seeds.count / 2)
  }

  /// Play from a quiet or failed state must bring the audio session back; a state that only says
  /// `.loading` with no start would wait for sound forever.
  @Test(arguments: [PlaybackState.paused, .interrupted, .failed("The audio stopped loading.")])
  func playFromQuietStartsTheSession(_ state: PlaybackState) {
    let next = PlaybackStateMachine.reduce(state, .play)
    #expect(next.state == .loading)
    #expect(next.effects == [.startSession])
  }

  /// A held seek keeps the person's ask for sound, so the item plays again once it is ready.
  @Test(arguments: [PlaybackState.playing, .loading])
  func seekHeldKeepsTheAskForSound(_ state: PlaybackState) {
    let held = PlaybackStateMachine.reduce(state, .seekHeld)
    #expect(held.state == .loading)
    #expect(held.effects == [.quiet])
    let ready = PlaybackStateMachine.reduce(held.state, .engineReady)
    #expect(ready.state == .loading)
    #expect(ready.effects == [.playIfReady])
  }

  /// The player shows these sentences, and the UI tests read some of them.
  @Test func eachFailureNamesItsSentence() {
    #expect(
      Self.failures.map(\.message) == [
        "The audio stopped loading.",
        "Audio could not start on this device.",
        "This audio would not play.",
        "The audio could not move to that position.",
        "Audio was reset on this device. Press Play to resume.",
        "Orbis did not answer.",
      ])
    #expect(
      PlaybackStateMachine.reduce(.playing, .engineFailed(.seek)).state
        == .failed("The audio could not move to that position."))
  }

  static func name(_ state: PlaybackState) -> String {
    switch state {
    case .idle: "idle"
    case .loading: "loading"
    case .playing: "playing"
    case .paused: "paused"
    case .interrupted: "interrupted"
    case .failed: "failed"
    }
  }
}
