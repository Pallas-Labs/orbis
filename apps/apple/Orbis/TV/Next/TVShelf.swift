#if os(tvOS)
  import SwiftUI

  /// Apple's four-column tvOS grid, which shelves share so a tile is one size on every screen.
  enum TVColumns {
    static let count = 4
    static let gap: CGFloat = 40
    static let rowGap: CGFloat = 100
  }

  /// A titled row of `TVLockup`s that scrolls sideways.
  struct TVShelf<Items: View>: View {
    let title: String
    @ViewBuilder let items: () -> Items

    var body: some View {
      VStack(alignment: .leading, spacing: 0) {
        Text(title)
          .font(.headline.bold())
          .accessibilityAddTraits(.isHeader)
        ScrollView(.horizontal) {
          LazyHStack(alignment: .top, spacing: TVColumns.gap) { items() }
            // Room for the focus lift, which `scrollClipDisabled` lets escape.
            .padding(.vertical, 28)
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
        alignment: .leading, spacing: TVColumns.rowGap
      ) { items() }
      .focusSection()
    }
  }
#endif
