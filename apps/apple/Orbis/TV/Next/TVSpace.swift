#if os(tvOS)
  import SwiftUI

  /// Every gap on the TV. The sides are the system's safe area, 80 points. A page takes its gaps from
  /// here, so pages stay alike and are tuned together.
  enum TVSpace {
    /// Between a title and its detail. The system sets the gap from a picture to its title, which it
    /// needs for the lift on focus.
    static let words: CGFloat = 8
    /// Between the rows of a list, and between small things that belong together.
    static let item: CGFloat = 16
    /// Between a heading and its tiles, and between two buttons.
    static let heading: CGFloat = 24
    /// Between two columns of tiles.
    static let column: CGFloat = 40
    /// Between a page's head, its row of controls, and what follows; and from the tab bar's area to the
    /// first line of a page.
    static let controls: CGFloat = 40
    /// From the words of one row to the pictures of the next.
    static let row: CGFloat = 48
    /// Between two sections.
    static let section: CGFloat = 64
    /// Between two shelves. The system rests a tile at one height, and with less than this the heading
    /// of the shelf above would lie half over the top edge.
    static let shelf: CGFloat = 80
    /// Between the two halves of a page.
    static let halves: CGFloat = 80
  }

  /// The words over a shelf or a grid.
  struct TVHeading: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
      Text(title)
        .font(.headline.bold())
        .accessibilityAddTraits(.isHeader)
    }
  }
#endif
