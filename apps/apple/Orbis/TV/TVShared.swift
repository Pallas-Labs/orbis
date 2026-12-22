#if os(tvOS)
  import SwiftUI

  func openedSet(_ model: AppModel, _ destination: Destination) -> Binding<String?> {
    Binding(
      get: { model.openedSets[destination] },
      set: { model.openedSets[destination] = $0 }
    )
  }

  struct TVLoading: View {
    var body: some View {
      ProgressView()
        .accessibilityLabel("Loading")
    }
  }

  /// A state the TV pages show in the space a grid would take.
  struct TVPageState<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
      content()
        .frame(maxWidth: .infinity, minHeight: 600)
    }
  }

  /// A Library with nothing in it yet.
  struct TVEmptyLibrary: View {
    var body: some View {
      ContentUnavailableView {
        Label("Nothing filed yet", systemImage: "music.note.list")
      } description: {
        Text("File a set from Orbis on your iPhone or Mac, and it appears here.")
      }
    }
  }
#endif
