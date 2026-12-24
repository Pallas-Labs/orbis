import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  extension View {
    /// Asks before `play` replaces a queue that is playing. `pendingShuffle` holds whether the play
    /// asked for is shuffled.
    func tvAsksToPlay(
      _ question: String, pending pendingShuffle: Binding<Bool?>, play: @escaping (_ shuffled: Bool) async -> Void
    ) -> some View {
      confirmationDialog(
        question,
        isPresented: Binding(
          get: { pendingShuffle.wrappedValue != nil }, set: { if !$0 { pendingShuffle.wrappedValue = nil } }),
        titleVisibility: .visible, presenting: pendingShuffle.wrappedValue
      ) { shuffled in
        Button("Replace the queue") { Task { await play(shuffled) } }
        Button("Cancel", role: .cancel) {}
      } message: { _ in
        Text("This replaces what is playing now.")
      }
    }
  }

  /// The page of a Playlist or a Collection: its picture and name, the two ways to play it, then its
  /// Sets in order as tiles.
  struct TVSetsPage<Controls: View>: View {
    let model: AppModel
    let title: String
    let detail: String
    /// Why the page may be old, when it may.
    let notice: String?
    let sets: Loadable<[SavedSet]>
    /// Starts every accessibility identifier on the page.
    let identifier: String
    let emptyTitle: String
    let emptyMessage: String
    let reload: () async -> Void
    let play: (_ shuffled: Bool) async -> Void
    /// Buttons after Play and Shuffle.
    @ViewBuilder let controls: Controls

    /// The play a person asked for while something else plays, held until they confirm.
    @State private var pendingShuffle: Bool?
    @FocusState private var isOnPlay: Bool
    @Environment(TVStage.self) private var stage

    private var first: SavedSet? {
      if case .loaded(let sets) = sets { sets.first } else { nil }
    }

    private var isEmpty: Bool {
      if case .loaded(let sets) = sets { sets.isEmpty } else { false }
    }

    var body: some View {
      ScrollView {
        VStack(alignment: .leading, spacing: TVSpace.section) {
          header
          content
        }
        .padding(.vertical, TVSpace.controls)
        .tvNotice(notice)
      }
      .scrollClipDisabled()
      .tvPage(first)
      .toolbar(.hidden, for: .tabBar)
      .defaultFocus($isOnPlay, true)
      .tvAsksToPlay("Play \(title)?", pending: $pendingShuffle, play: start)
    }

    private var header: some View {
      HStack(spacing: TVSpace.section) {
        TVPicture(
          url: first.flatMap(SetPresentation.pageArtwork), isSquare: first?.hasSquareArtwork ?? false,
          nameplate: title
        )
        .containerRelativeFrame(.horizontal, count: 3, spacing: TVSpace.section)
        .shadow(color: .black.opacity(0.45), radius: 36, y: 20)
        .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: TVSpace.controls) {
          VStack(alignment: .leading, spacing: TVSpace.words) {
            Text(title)
              .font(.orbis.largeTitle)
              .lineLimit(2)
              .accessibilityAddTraits(.isHeader)
              .accessibilityIdentifier("\(identifier)-title")
            Text(detail)
              .font(.title3)
              .foregroundStyle(.white.opacity(0.7))
              .lineLimit(1)
          }
          HStack(spacing: TVSpace.heading) {
            // Offered while the Sets still load, because the service knows them and the remote
            // needs somewhere to be.
            if !isEmpty {
              TVPlayListButton(key: key(shuffled: false), word: "Play", symbol: "play.fill") { ask(shuffled: false) }
                .focused($isOnPlay)
                .accessibilityIdentifier("\(identifier)-play")
              TVPlayListButton(key: key(shuffled: true), word: "Shuffle", symbol: "shuffle") { ask(shuffled: true) }
                .accessibilityIdentifier("\(identifier)-shuffle")
            }
            controls
            TVPlayFailurePlace(keys: [key(shuffled: false), key(shuffled: true)])
          }
          .buttonBorderShape(.capsule)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .focusSection()
    }

    @ViewBuilder private var content: some View {
      switch sets {
      case .idle, .loading:
        TVPageState { TVLoading() }
          .accessibilityIdentifier("\(identifier)-loading")
      case .failed(let failure):
        TVPageState {
          UnavailableState(failure: failure, context: "loading \(title)") { Task { await reload() } }
        }
        .accessibilityIdentifier("\(identifier)-error")
      case .loaded(let sets):
        if sets.isEmpty {
          // As tall as its words: the remote is on it, so a taller one scrolls the title away.
          ContentUnavailableView {
            Label(emptyTitle, systemImage: "rectangle.stack")
          } description: {
            Text(emptyMessage)
          }
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity)
          .tvHoldsFocus()
          .accessibilityIdentifier("\(identifier)-empty")
        } else {
          TVGrid {
            ForEach(sets) { set in
              TVSetLockup(model: model, set: set)
                .accessibilityIdentifier("\(identifier)-member-\(set.id)")
            }
          }
        }
      }
    }

    private func ask(shuffled: Bool) {
      if model.isPlayingNow {
        pendingShuffle = shuffled
      } else {
        Task { await start(shuffled: shuffled) }
      }
    }

    private func start(shuffled: Bool) async {
      stage.asked.ask(key(shuffled: shuffled), from: .button, on: stage.top)
      await play(shuffled)
    }

    private func key(shuffled: Bool) -> String { "\(identifier)-\(title)-\(shuffled ? "shuffle" : "play")" }
  }
#endif
