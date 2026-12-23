import SwiftUI

/// Keeps the room at a page's end that the mini player took once the last Set has ended, or a page
/// near its end would drop by that much in one frame (PAL-4451). It goes when a Set plays again or
/// the person changes tab. Each page of a tab wears it itself: a tab's stack does not hand padding
/// put around it to the pages inside.
private struct MiniPlayerRoom: ViewModifier {
  let model: AppModel
  @State private var hadMiniPlayer = false

  /// A little more than the 56 points that the tab bar grows by. Spare room moves nothing, and too
  /// little would.
  private static let height: CGFloat = 64

  func body(content: Content) -> some View {
    content
      .safeAreaPadding(.bottom, hadMiniPlayer && !model.showsMiniPlayer ? Self.height : 0)
      .onChange(of: model.showsMiniPlayer, initial: true) { _, shows in
        if shows { hadMiniPlayer = true }
      }
      .onChange(of: model.destination) { hadMiniPlayer = model.showsMiniPlayer }
  }
}

extension View {
  @ViewBuilder func keepsMiniPlayerRoom(_ model: AppModel) -> some View {
    #if os(iOS)
      modifier(MiniPlayerRoom(model: model))
    #else
      self
    #endif
  }
}
