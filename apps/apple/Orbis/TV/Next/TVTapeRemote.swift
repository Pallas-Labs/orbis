#if os(tvOS)
  import SwiftUI
  import UIKit

  /// Hears the remote's left and right edges go down and up, and swipes across its touch surface,
  /// while the tape has focus. SwiftUI's move command says neither how long an edge is held nor how
  /// far a thumb went.
  ///
  /// The recognizers sit on the window: presses and swipes go to the focused view and up from there,
  /// and SwiftUI does not say which view that is.
  struct TVTapeRemote: UIViewRepresentable {
    /// False leaves every swipe to the system, for moving focus.
    private static let hearsSwipes = true

    let isEnabled: Bool
    /// The edge that went down, or nil when it came up.
    let onPress: (TapeCursor.Direction?) -> Void
    /// Points moved since the last call, right being positive, and points a second.
    let onSwipe: (_ points: CGFloat, _ speed: CGFloat) -> Void

    func makeUIView(context: Context) -> RemoteView { RemoteView() }

    func updateUIView(_ view: RemoteView, context: Context) {
      view.onPress = onPress
      view.onSwipe = onSwipe
      view.isListening = isEnabled
    }

    final class RemoteView: UIView, UIGestureRecognizerDelegate {
      var onPress: ((TapeCursor.Direction?) -> Void)?
      var onSwipe: ((CGFloat, CGFloat) -> Void)?
      var isListening = false {
        didSet {
          // Turning a recognizer off ends what it is hearing, which releases a held edge.
          guard isListening != oldValue else { return }
          for recognizer in recognizers { recognizer.isEnabled = isListening }
        }
      }

      private lazy var left = edge(.leftArrow)
      private lazy var right = edge(.rightArrow)
      private lazy var swipe: UIPanGestureRecognizer = {
        let swipe = UIPanGestureRecognizer(target: self, action: #selector(swiped))
        swipe.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        return swipe
      }()
      private lazy var recognizers: [UIGestureRecognizer] = {
        let all = TVTapeRemote.hearsSwipes ? [left, right, swipe] : [left, right]
        for recognizer in all {
          recognizer.cancelsTouchesInView = false
          recognizer.delegate = self
          recognizer.isEnabled = isListening
        }
        return all
      }()

      private func edge(_ type: UIPress.PressType) -> UILongPressGestureRecognizer {
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed))
        press.allowedPressTypes = [NSNumber(value: type.rawValue)]
        press.minimumPressDuration = 0
        return press
      }

      override func willMove(toWindow next: UIWindow?) {
        super.willMove(toWindow: next)
        for recognizer in recognizers {
          window?.removeGestureRecognizer(recognizer)
          next?.addGestureRecognizer(recognizer)
        }
      }

      @objc private func pressed(_ press: UILongPressGestureRecognizer) {
        switch press.state {
        case .began: onPress?(press === left ? .back : .ahead)
        case .ended, .cancelled, .failed: onPress?(nil)
        default: break
        }
      }

      @objc private func swiped(_ swipe: UIPanGestureRecognizer) {
        guard swipe.state == .changed else { return }
        onSwipe?(swipe.translation(in: nil).x, abs(swipe.velocity(in: nil).x))
        swipe.setTranslation(.zero, in: nil)
      }

      /// A swipe up or down is the system's, to move focus.
      override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer === swipe else { return true }
        let velocity = swipe.velocity(in: nil)
        return abs(velocity.x) > abs(velocity.y)
      }

      func gestureRecognizer(
        _ recognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
      ) -> Bool { true }
    }
  }
#endif
