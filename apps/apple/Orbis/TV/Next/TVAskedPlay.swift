import Foundation
import Observation

/// The play the person last asked for on the TV, and where the page says why it failed: beside the
/// button they pressed, or in the line above the page when no such place is on screen.
@Observable final class TVAskedPlay {
  enum Source {
    /// A button that reads "Try Again" itself.
    case button
    /// A tile or a row, which has no word to change.
    case tile
    /// The menu of a tile, whose press does something else.
    case menu
    /// The remote's own play/pause button.
    case remote
  }

  /// The Set, or the button of a whole list, that was pressed.
  private(set) var key: String?
  private var source = Source.button
  private var askedPage: UUID?
  /// Whether the last thing asked for was a play, and not a change of the queue.
  private var isPlay = false

  private var reason: String?
  private var mayRetry = false
  /// Whether what failed was a play. The place in a Set is still true when something else did.
  private(set) var isFailedPlay = false
  /// The page whose line says the reason, or nil when it is said beside the button.
  private var linePage: UUID?
  /// The places beside a button that are on screen, and the plays they speak for.
  @ObservationIgnored private var places: [UUID: [String]] = [:]

  func ask(_ key: String?, from source: Source, on page: UUID?) {
    self.key = key
    self.source = source
    askedPage = page
    isPlay = true
  }

  /// The person asked for something else that can fail, such as Play Next.
  func askOther() { isPlay = false }

  func show(_ place: UUID, for keys: [String]) { places[place] = keys }

  func hide(_ place: UUID) { places[place] = nil }

  /// The answer can take 15 s, so the page is the one on screen now and not the one the play was
  /// asked for on.
  func failed(_ reason: String, mayRetry: Bool, on page: UUID?) {
    self.reason = reason
    self.mayRetry = mayRetry
    // Only a play is offered again, also when something else was asked for while it waited.
    isFailedPlay = isPlay || mayRetry
    linePage = places.values.contains(where: speaks) ? nil : page
  }

  func cleared() {
    reason = nil
    mayRetry = false
    isFailedPlay = false
    linePage = nil
  }

  /// Whether the button for `key` reads "Try Again".
  func offersRetry(_ key: String) -> Bool { mayRetry && self.key == key }

  /// The reason, for a place beside the buttons of `keys` on `page`.
  func beside(_ keys: [String], on page: UUID?) -> String? {
    guard speaks(for: keys), linePage == nil || linePage != page else { return nil }
    return reason
  }

  /// The reason, for the line above `page`.
  func line(above page: UUID?) -> String? {
    guard let reason, let page, linePage == page else { return nil }
    guard mayRetry else { return reason }
    switch source {
    case .tile where askedPage == page: return "\(reason) Press again to try again."
    case .menu where askedPage == page: return "\(reason) Hold the Set to try again."
    case .remote: return "\(reason) Press Play/Pause to try again."
    case .tile, .menu, .button: return reason
    }
  }

  private func speaks(for keys: [String]) -> Bool { key.map(keys.contains) ?? false }
}

#if os(tvOS)
  import OrbisDesign
  import OrbisKit
  import SwiftUI

  /// Why a play failed.
  struct TVPlayFailure: View {
    let reason: String

    var body: some View {
      TVPageLine(words: reason, symbol: "exclamationmark.triangle.fill")
        .accessibilityIdentifier("play-failure")
    }
  }

  /// How something ended that the person asked for. Dark behind the words, so they can be read over a
  /// bright cover.
  struct TVPageLine: View {
    let words: String
    let symbol: String

    var body: some View {
      Label(words, systemImage: symbol)
        .font(.callout)
        .foregroundStyle(.white)
        // The service's own words can be long, and what to do stands at their end.
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, TVSpace.item)
        .padding(.vertical, TVSpace.words)
        .background(.black.opacity(0.75), in: .rect(cornerRadius: Radius.cover))
    }
  }

  /// The place after a row's buttons where the page says why their play failed. It is always there and
  /// has no height of its own, so nothing moves when the words come.
  struct TVPlayFailurePlace: View {
    /// The plays that the buttons of the row ask for.
    let keys: [String]
    @Environment(TVStage.self) private var stage
    @State private var id = UUID()
    @State private var isVisible = true
    @State private var hasAppeared = false

    var body: some View {
      Color.clear
        .frame(maxWidth: .infinity)
        .frame(height: 1)
        .overlay(alignment: .leading) {
          if let reason = stage.asked.beside(keys, on: stage.top) {
            TVPlayFailure(reason: reason)
          }
        }
        .onAppear {
          hasAppeared = true
          register()
        }
        .onDisappear {
          hasAppeared = false
          register()
        }
        .onScrollVisibilityChange { isVisible in
          self.isVisible = isVisible
          register()
        }
        .onChange(of: keys) { register() }
    }

    private func register() {
      if hasAppeared, isVisible { stage.asked.show(id, for: keys) } else { stage.asked.hide(id) }
    }
  }

  /// A play button's glyph and word, as wide as the widest it can show, so the button beside it stays
  /// in place whatever it says.
  struct TVPlayLabel: View {
    let word: String
    let symbol: String
    var isLoading = false
    let words: [String]
    let symbols: [String]

    var body: some View {
      ZStack {
        ForEach(words, id: \.self) { word in
          ForEach(symbols, id: \.self) { symbol in label(word, symbol).hidden() }
        }
        label(word, symbol)
      }
    }

    private func label(_ word: String, _ symbol: String) -> some View {
      Label {
        Text(word)
          .monospacedDigit()
      } icon: {
        // A symbol, not a `ProgressView`: with one in its label the button reports no focus.
        Image(systemName: symbol)
          .symbolEffect(.variableColor.iterative, isActive: isLoading)
      }
      .lineLimit(1)
    }
  }

  /// Play or Shuffle for a whole list. It reads "Try Again" after its own play failed.
  struct TVPlayListButton: View {
    let key: String
    let word: String
    let symbol: String
    let action: () -> Void
    @Environment(TVStage.self) private var stage

    var body: some View {
      let shown = stage.asked.offersRetry(key) ? TVPlayButton.retry : word
      Button(action: action) {
        TVPlayLabel(word: shown, symbol: symbol, words: [word, TVPlayButton.retry], symbols: [symbol])
      }
      .accessibilityLabel(shown)
    }
  }
#endif
