import OrbisDesign
import OrbisKit
import SwiftUI

/// The Listening Queue: what plays next, in order, with the Set playing now marked.
///
/// A sheet from the Library rather than a destination, because the queue is a fact about playback
/// rather than a place in the library. A person opens it to see what is coming, and tapping an
/// entry is what starts it.
struct QueueScreen: View {
  @Bindable var model: AppModel
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      QueueList(model: model)
        .navigationTitle("Queue")
        #if os(iOS)
          .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }
              .accessibilityIdentifier("queue-done")
          }
        }
    }
    .accessibilityIdentifier("queue-screen")
  }
}

/// The queue's entries, in the Queue sheet and in Now Playing's Up Next panel.
struct QueueList: View {
  @Bindable var model: AppModel
  /// The sheet draws the page's paper; the panel lets Now Playing's backdrop show through.
  var background: Color = Color.orbis.paper

  var body: some View {
    content
      // Read again on open: the other device may be the one that changed it.
      .task { await model.loadQueue() }
  }

  @ViewBuilder private var content: some View {
    switch model.queue {
    case .idle, .loading:
      ProgressView()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(background)
    case .failed(let failure):
      UnavailableState(failure: failure, context: "loading the queue") {
        Task { await model.loadQueue() }
      }
      .accessibilityIdentifier("queue-unavailable")
    case .loaded(let queue):
      if queue.entries.isEmpty {
        ContentUnavailableView {
          Label("Nothing queued", systemImage: "list.bullet")
        } description: {
          Text("Play a set, or add one with Play next.")
        }
        .background(background)
        .accessibilityIdentifier("queue-empty")
      } else {
        listing(queue)
      }
    }
  }

  private func listing(_ queue: ListeningQueue) -> some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        ListingLabel(countLabel(queue))
          .padding(.bottom, 8)
        ListingRule()
        ForEach(Array(queue.entries.enumerated()), id: \.element.id) { position, set in
          entry(set, position: position + 1, isActive: model.isPlayingNow(set.id, in: queue))
        }
      }
      .padding()
    }
    .background(background)
    .accessibilityIdentifier("queue-list")
  }

  /// One queued Set. The Set playing now carries a mark as well as the tint, because a colour
  /// alone says nothing to a person who cannot see it.
  private func entry(_ set: SavedSet, position: Int, isActive: Bool) -> some View {
    Button {
      Task { await model.playSet(set.id) }
    } label: {
      HStack(alignment: .center, spacing: 10) {
        Image(systemName: isActive ? "speaker.wave.2.fill" : "\(position).circle")
          .font(.orbis.caption)
          .foregroundStyle(isActive ? Color.orbis.tint : Color.secondary)
          .frame(width: 20)
        SetRow(
          title: set.shownName.title,
          source: set.source.label,
          artwork: set.artworkUrl.flatMap(URL.init(string:)),
          creator: set.shownName.byline,
          length: set.durationSeconds.map(SetPresentation.length),
          tags: set.tags.map { SetRow.Tag($0, SetPresentation.category(for: $0)) },
          state: SetRow.State(remaining: SetPresentation.timeLeft(set)),
          progress: SetPresentation.progress(of: set)
        )
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(
      isActive
        ? "\(set.shownName.title), playing" : "\(set.shownName.title), position \(position)"
    )
    .accessibilityIdentifier("queue-entry-\(set.id)")
  }

  private func countLabel(_ queue: ListeningQueue) -> String {
    let count = queue.entries.count
    if count == 1 {
      return "1 set"
    }
    return "\(count) sets"
  }
}
