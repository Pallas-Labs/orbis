#if os(tvOS)
  import SwiftUI

  /// Apple's four-column tvOS grid, which shelves share so a tile is one size on every screen.
  enum TVColumns {
    static let count = 4
    static let gap = TVSpace.column
  }

  /// A titled row of `TVLockup`s that scrolls sideways.
  struct TVShelf<Items: View>: View {
    let title: String
    @ViewBuilder let items: () -> Items

    var body: some View {
      VStack(alignment: .leading, spacing: TVSpace.heading) {
        TVHeading(title)
        ScrollView(.horizontal) {
          LazyHStack(alignment: .top, spacing: TVColumns.gap) { items() }
        }
        .scrollClipDisabled()
        .scrollIndicators(.hidden)
        .focusSection()
      }
      .accessibilityElement(children: .contain)
    }
  }

  /// `TVLockup`s in rows, for a page that shows all of something.
  struct TVGrid<Items: View>: View {
    @ViewBuilder let items: () -> Items

    var body: some View {
      LazyVGrid(
        columns: Array(
          repeating: GridItem(.flexible(), spacing: TVColumns.gap, alignment: .top), count: TVColumns.count),
        alignment: .leading, spacing: TVSpace.row
      ) { items() }
      .focusSection()
    }
  }
#endif
