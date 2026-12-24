#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// One track of a bar that is cut where the tracks begin, or the whole of a plain one, filled as far
  /// as it has played and at its place along the bar's width.
  struct TVTapePiece: View {
    private static let gap: CGFloat = 6

    let track: TapeTrack
    let elapsed: TimeInterval
    /// Of the whole Set, over `width`.
    let length: TimeInterval
    let width: CGFloat
    let height: CGFloat
    let isPlain: Bool
    var isPicked = false

    var body: some View {
      let scale = width / length
      let isLast = track.end == length
      let own = max((track.end - track.start) * scale - (isLast ? 0 : Self.gap), 2)
      let played = min(max((elapsed - track.start) / (track.end - track.start), 0), 1)
      Rectangle()
        .fill(isPicked ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.25)))
        .overlay(alignment: .leading) {
          if !isPicked {
            Rectangle()
              .fill(isPlain ? Color.white : Color.orbis.tint)
              .frame(width: own * played)
          }
        }
        .clipShape(.rect(cornerRadius: isPlain ? 7 : min(8, own / 2)))
        .frame(width: own, height: height)
        .shadow(color: .black.opacity(isPicked ? 0.4 : 0), radius: 12, y: 6)
        .offset(x: track.start * scale)
    }
  }
#endif
