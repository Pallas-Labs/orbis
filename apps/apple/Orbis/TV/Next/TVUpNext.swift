import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// The Listening Queue over the whole screen: what plays next, in order, with the Set in the player
  /// marked. Pressing a Set plays it, and Menu closes the list.
  struct TVUpNext: View {
    @Bindable var model: AppModel
    let stage: TVStage
    @Environment(\.dismiss) private var dismiss

    private var entries: [SavedSet] {
      if case .loaded(let queue) = model.queue { queue.entries } else { [] }
    }

    var body: some View {
      ScrollView {
        LazyVStack(alignment: .leading, spacing: TVSpace.item) {
          HStack(alignment: .firstTextBaseline) {
            Text("Up Next")
              .font(.orbis.largeTitle)
              .accessibilityAddTraits(.isHeader)
            Spacer()
            // Only while no Set is listed, so the page always has something to focus.
            if entries.isEmpty {
              Button("Done") { dismiss() }
                .accessibilityIdentifier("queue-done")
            }
          }
          .padding(.bottom, TVSpace.heading)
          content
        }
        .padding(.vertical, TVSpace.controls)
      }
      .scrollClipDisabled()
      // The list covers the page it was opened from, which stays the one on the stage.
      .overlay(alignment: .topTrailing) {
        if let reason = stage.asked.line(above: stage.top) {
          TVPlayFailure(reason: reason)
            .lineLimit(1)
            .offset(y: -20)
        }
      }
      .background { TVBackground(stage: stage, showsPicture: false) }
      .preferredColorScheme(.dark)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("queue-screen")
      .task { await model.loadQueue() }
    }

    @ViewBuilder private var content: some View {
      switch model.queue {
      case .idle, .loading:
        TVPageState { TVLoading() }
      case .failed(let failure):
        UnavailableState(failure: failure, context: "loading the queue") {
          Task { await model.loadQueue() }
        }
        .accessibilityIdentifier("queue-unavailable")
      case .loaded(let queue):
        if queue.entries.isEmpty {
          TVPageState {
            ContentUnavailableView {
              Label("Nothing queued", systemImage: "list.bullet")
            } description: {
              Text("Play a Set, or add one with Play Next.")
            }
          }
          .accessibilityIdentifier("queue-empty")
        } else {
          ForEach(Array(queue.entries.enumerated()), id: \.element.id) { index, set in
            entry(set, position: index + 1, isActive: queue.isActive(set.id))
          }
        }
      }
    }

    /// One queued Set. The Set in the player carries a mark as well as the tint, because a colour
    /// alone says nothing to a person who cannot see it.
    private func entry(_ set: SavedSet, position: Int, isActive: Bool) -> some View {
      Button {
        stage.asked.ask(set.id, from: .tile, on: stage.top)
        Task { await model.playSet(set.id) }
      } label: {
        HStack(spacing: TVSpace.heading) {
          Group {
            if isActive {
              EqualizerBars(isPlaying: model.playbackWantsSound(for: set.id))
                .frame(height: 28)
            } else {
              Text(position, format: .number)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
          }
          .font(.title3)
          .frame(minWidth: 48, alignment: .trailing)
          Artwork(url: SetPresentation.row(set).artwork, seed: set.title, size: .lead)
          VStack(alignment: .leading, spacing: TVSpace.words) {
            Text(set.shownName.title)
              .font(.headline)
            Text(SetPresentation.subtitle(set) ?? "")
              .font(.body)
              .foregroundStyle(.secondary)
          }
          .lineLimit(1)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, TVSpace.heading)
        .padding(.vertical, TVSpace.item)
      }
      .buttonStyle(.card)
      .accessibilityLabel(isActive ? "\(set.shownName.title), playing" : "\(set.shownName.title), position \(position)")
      .accessibilityAddTraits(isActive ? .isSelected : [])
      .accessibilityIdentifier("queue-entry-\(set.id)")
    }
  }
#endif
