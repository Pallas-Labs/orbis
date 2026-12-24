import Foundation
import Observation
import OrbisKit

/// What the Apple TV's page of a Set shows of its Tracklist and of the place in it.
struct SetPlace: Equatable {
  /// The track at the place, or what the page has to say in its stead.
  var line: String?
  var elapsed: TimeInterval
  /// Nil while it is unknown.
  var length: TimeInterval?
  var cues: [Cue] = []
  /// Not in the player: the place where it was stopped, or the beginning.
  var isStill = false

  /// There is no place yet, so the bar and the times would only say again how long the Set is.
  var isUnplayed: Bool { isStill && elapsed == 0 }

  var spoken: String {
    if isUnplayed { return line ?? "" }
    let place =
      length.map { "\(SetPresentation.spoken(elapsed)) of \(SetPresentation.spoken($0))" }
      ?? SetPresentation.spoken(elapsed)
    return [place, line].compactMap { $0 }.joined(separator: ", ")
  }

  /// The track that plays at `seconds`, or nil before the first and at the very beginning.
  static func cue(at seconds: TimeInterval, in cues: [Cue]) -> Cue? {
    guard seconds > 0 else { return nil }
    return cues.last { ($0.startSeconds ?? .infinity) <= seconds }
  }

  /// Whether why something failed takes the place of the bar and the times too. Only where they say
  /// nothing: the play itself failed, or the Set cannot be played yet. The rest is said in the line.
  static func failureTakesAll(isFailedPlay: Bool, isPlayable: Bool, wantsSound: Bool) -> Bool {
    !isPlayable || (isFailedPlay && !wantsSound)
  }

  static func words(for cue: Cue) -> String {
    [cue.title, cue.artist].filter { !$0.isEmpty }.joined(separator: " · ")
  }

  /// Whether half of the page is the Tracklist's: it has tracks, or the Library knows of some that
  /// are not read yet, so that the page does not change a moment after it opens.
  static func hasTracklist(_ tracklist: Tracklist?, saved: TracklistState) -> Bool {
    guard let tracklist else { return saved == .ready }
    return !tracklist.cues.isEmpty
  }

  /// What the page says of a Tracklist it does not have. How a search ended is only for a person who
  /// asked for it here.
  static func note(on state: TracklistState, isAsking: Bool, hasAsked: Bool) -> String? {
    if isAsking || state == .pending { return "Finding Tracklist…" }
    guard hasAsked else { return nil }
    return switch state {
    case .none: "No Tracklist found"
    case .failed: "Could not look for a Tracklist"
    case .pending, .ready: nil
    }
  }
}

/// Words that only confirm a press, such as "Plays next", so what they stand in for comes back. The
/// page runs `end()` in a `.task` keyed on `turn`.
@MainActor @Observable final class BriefWords {
  static let time = Duration.seconds(5)

  private(set) var words: String?
  /// Counts what was said, so the same words said again have their whole time too.
  private(set) var turn = 0
  @ObservationIgnored private let sleep: @MainActor (Duration) async -> Void

  init(sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
    self.sleep = sleep
  }

  /// Shows `words` in place of any before. Nil takes them away at once.
  func say(_ words: String?) {
    self.words = words
    turn += 1
  }

  /// Takes the words away after their time, unless others came.
  func end() async {
    guard words != nil else { return }
    await sleep(Self.time)
    if !Task.isCancelled { words = nil }
  }
}

#if os(tvOS)
  import OrbisDesign
  import SwiftUI
  import UIKit

  /// Where the person is in a Set: the track, the bar, and the time played and left. Always as high,
  /// whatever it shows, so nothing on the page moves with it. The remote passes it by: a place is
  /// chosen on Now Playing.
  struct TVSetPlace: View {
    static let height: CGFloat = 110
    private static let barHeight: CGFloat = 14

    /// Nil while the Set cannot be played. Of a Set that was never played only the line shows.
    let place: SetPlace?

    var body: some View {
      VStack(alignment: .leading, spacing: TVSpace.words) {
        if let place {
          // An empty text gets less room than a line, so the bar would move when words come.
          Text(place.line ?? " ")
            .foregroundStyle(.white.opacity(0.7))
            .lineLimit(1, reservesSpace: true)
          bar(place)
            .frame(height: Self.barHeight)
            .opacity(place.isUnplayed ? 0 : place.isStill ? 0.6 : 1)
          HStack {
            Text(SetPresentation.timestamp(place.elapsed))
            Spacer()
            Text(place.length.map { "-\(SetPresentation.timestamp(max($0 - place.elapsed, 0)))" } ?? "--:--")
          }
          .monospacedDigit()
          .foregroundStyle(.white.opacity(place.isUnplayed ? 0 : 0.7))
        }
      }
      .font(.callout)
      .frame(maxWidth: .infinity, alignment: .leading)
      .frame(height: Self.height)
      .accessibilityElement(children: .ignore)
      .accessibilityHidden(place?.spoken.isEmpty ?? true)
      .accessibilityLabel(place?.isUnplayed == true ? "" : "Position")
      .accessibilityValue(place?.spoken ?? "")
      .accessibilityIdentifier("detail-place")
    }

    /// Cut where the tracks begin, as the tape on Now Playing is.
    private func bar(_ place: SetPlace) -> some View {
      let length = place.length ?? 0
      let tracks = TapeTrack.tracks(cues: place.cues, length: length)
      return GeometryReader { proxy in
        ZStack(alignment: .leading) {
          if tracks.isEmpty {
            Capsule().fill(.white.opacity(0.25))
          }
          ForEach(tracks) { track in
            TVTapePiece(
              track: track, elapsed: place.elapsed, length: length, width: proxy.size.width,
              // White, which can be read over the colours of any cover.
              height: Self.barHeight, isPlain: true)
          }
        }
      }
    }
  }

  /// Knows whether the remote is on something over the page, such as an open menu.
  @MainActor final class TVPageFocus {
    fileprivate weak var marker: UIView?

    var isElsewhere: Bool {
      guard let marker, let item = UIFocusSystem.focusSystem(for: marker)?.focusedItem else { return false }
      let responders = sequence(first: marker as UIResponder, next: \.next)
      guard let page = responders.lazy.compactMap({ $0 as? UIViewController }).first else { return false }
      let environments = sequence(first: item as any UIFocusEnvironment, next: \.parentFocusEnvironment)
      return !environments.contains { $0 === page || $0 === page.viewIfLoaded }
    }
  }

  /// Lies behind the page that `focus` is about.
  struct TVPageFocusMarker: UIViewRepresentable {
    let focus: TVPageFocus

    func makeUIView(context: Context) -> UIView {
      let view = UIView()
      view.isUserInteractionEnabled = false
      focus.marker = view
      return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
  }
#endif
