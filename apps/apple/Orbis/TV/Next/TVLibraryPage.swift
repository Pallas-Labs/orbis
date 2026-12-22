import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// Stands in for the new Library: the switch between Sets, drawn with the new tile, and today's
  /// Playlists.
  struct TVLibraryPage: View {
    @Bindable var model: AppModel
    /// `.library` for the Sets or `.playlists`.
    @Binding var place: Destination

    var body: some View {
      Group {
        if place == .playlists {
          TVPlaylists(model: model)
        } else {
          sets
        }
      }
      // An inset rather than a row above, so the page's background runs up behind it.
      .safeAreaInset(edge: .top, spacing: 0) {
        Picker("Show", selection: $place) {
          Text("Sets").tag(Destination.library)
          Text("Playlists").tag(Destination.playlists)
        }
        .pickerStyle(.segmented)
        .fixedSize()
        .accessibilityIdentifier("library-place")
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusSection()
      }
    }

    private var sets: some View {
      ScrollView {
        VStack(alignment: .leading, spacing: 32) {
          if model.isFilteringLibrary {
            Button("Clear Filters", systemImage: "xmark") { model.clearLibraryFilters() }
              .accessibilityIdentifier("library-clear-filters")
          }
          content
        }
        .padding(.vertical, 40)
      }
      .background { TintGlow() }
      .tvSetDetail(model, in: .library)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tv-library")
    }

    @ViewBuilder private var content: some View {
      switch model.visibleSets {
      case .idle, .loading:
        TVPageState { TVLoading() }
      case .failed(let failure):
        TVPageState {
          UnavailableState(failure: failure, context: "loading the library") {
            Task { await model.loadLibrary() }
          }
        }
      case .loaded(let loaded):
        if !loaded.isEmpty {
          TVGrid {
            ForEach(model.librarySort.ordered(loaded)) { set in
              TVSetLockup(model: model, set: set)
                .accessibilityIdentifier("library-set-\(set.id)")
            }
          }
        } else if model.isFilteringLibrary {
          TVPageState {
            ContentUnavailableView("No matching Sets", systemImage: "magnifyingglass")
          }
        } else {
          TVPageState { TVEmptyLibrary() }
        }
      }
    }
  }
#endif
