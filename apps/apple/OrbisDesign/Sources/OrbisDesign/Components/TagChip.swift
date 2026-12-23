import SwiftUI

/// A Tag on a row: colored dot plus the name. `active` marks the tag the view is filtered by.
public struct TagChip: View {
  public let name: String
  public let category: OrbisColor.Category
  public let active: Bool

  public init(_ name: String, category: OrbisColor.Category, active: Bool = false) {
    self.name = name
    self.category = category
    self.active = active
  }

  public var body: some View {
    HStack(spacing: 5) {
      Circle()
        .fill(category.dot)
        .frame(width: 7, height: 7)
      Text(name)
        .font(.orbis.detail)
        .fontWeight(active ? .medium : .regular)
    }
    .foregroundStyle(active ? AnyShapeStyle(category.text) : AnyShapeStyle(.primary))
    .padding(.horizontal, 9)
    .padding(.vertical, 4)
    .background(active ? category.soft : Color.primary.opacity(0.07), in: .capsule)
    .accessibilityLabel(active ? "\(name), active filter" : name)
  }
}

/// A Tag as a filter control. Capsule, toggles on and off, tints in the tag's color when on.
public struct TagPill: View {
  public let name: String
  public let category: OrbisColor.Category
  @Binding public var isOn: Bool

  public init(_ name: String, category: OrbisColor.Category, isOn: Binding<Bool>) {
    self.name = name
    self.category = category
    _isOn = isOn
  }

  public var body: some View {
    Toggle(isOn: $isOn) {
      Label {
        Text(name)
      } icon: {
        Circle().fill(category.dot).frame(width: 8, height: 8)
      }
      .labelStyle(.titleAndIcon)
    }
    #if !os(tvOS)
      .toggleStyle(.button)
    #endif
    .buttonStyle(.bordered)
    .buttonBorderShape(.capsule)
    .tint(isOn ? category.dot : nil)
    .foregroundStyle(isOn ? AnyShapeStyle(category.text) : AnyShapeStyle(.primary))
    .orbisAnimation(.tagToggled, value: isOn)
  }
}

/// An Automatic Tag as a control, drawn in one neutral tone: how a Set feels is not a colour. Its
/// weight and width are the same in every look, so a tap never moves the tags beside it. Drawn 40
/// points tall inside a target of 44.
public struct TagCapsule: View {
  public enum Look: Equatable, Sendable {
    case plain
    /// Chosen in a filter: the page's ink, with the page's paper for the words.
    case chosen
    /// Not on the Set yet; a tap adds it.
    case suggested
    /// A suggestion that was just added.
    case added
    /// A suggestion that was just refused.
    case refused
    /// On the Set, and said to be wrong. It has no icon, as it had none before.
    case wrong
    /// Leads to more tags.
    case outlined
  }

  let name: String
  let count: Int?
  let look: Look
  @ScaledMetric(relativeTo: .subheadline) private var iconWidth = 14.0

  public init(_ name: String, count: Int? = nil, look: Look = .plain) {
    self.name = name
    self.count = count
    self.look = look
  }

  public var body: some View {
    HStack(spacing: 6) {
      if let icon {
        Image(systemName: icon)
          .font(.caption.weight(.semibold))
          .frame(width: iconWidth)
      }
      Text(name)
        .strikethrough(isStruck)
        .lineLimit(1)
      if let count {
        Text(count, format: .number)
          .monospacedDigit()
          .contentTransition(.numericText())
          .opacity(0.65)
      }
    }
    .font(.subheadline.weight(.medium))
    // The page's own colours, not `.primary`: a sheet's glass washes that one out.
    .foregroundStyle(look == .chosen ? Color.orbis.paper : Color.orbis.ink)
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .frame(minHeight: 40)
    .background {
      switch look {
      case .chosen: Capsule().fill(Color.orbis.ink)
      case .plain, .added: Capsule().fill(Color.orbis.ink.opacity(0.1))
      case .suggested:
        Capsule().strokeBorder(Color.orbis.muted, style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
      case .refused, .wrong: Capsule().fill(Color.orbis.ink.opacity(0.04))
      case .outlined: Capsule().strokeBorder(Color.orbis.ink.opacity(0.25))
      }
    }
    .opacity(isStruck ? 0.55 : 1)
    .frame(minHeight: 44)
    .contentShape(.rect)
  }

  /// Every answer to a suggestion has one, so the chip stays as wide as it was asked.
  private var icon: String? {
    switch look {
    case .suggested: "plus"
    case .added: "checkmark"
    case .refused: "xmark"
    case .plain, .chosen, .wrong, .outlined: nil
    }
  }

  private var isStruck: Bool { look == .refused || look == .wrong }
}

/// Offers its content the height of `lines` rows of capsules and takes only what the content then
/// uses, so a `ViewThatFits` inside picks the most tags that fit and leaves no empty row.
public struct TagLines: Layout {
  let lines: Int
  let spacing: CGFloat

  public init(_ lines: Int, spacing: CGFloat) {
    self.lines = lines
    self.spacing = spacing
  }

  /// The first subview is a capsule to measure, which is not shown; the second is the content.
  private func offered(_ proposal: ProposedViewSize, _ subviews: Subviews) -> ProposedViewSize {
    let row = subviews[0].sizeThatFits(.unspecified).height
    return ProposedViewSize(
      width: proposal.width, height: row * CGFloat(lines) + spacing * CGFloat(lines - 1))
  }

  public func sizeThatFits(
    proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) -> CGSize {
    subviews[1].sizeThatFits(offered(proposal, subviews))
  }

  public func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    subviews[0].place(at: bounds.origin, proposal: .unspecified)
    subviews[1].place(at: bounds.origin, proposal: offered(proposal, subviews))
  }
}

#Preview("Tag capsules") {
  ChipFlow(spacing: 8) {
    TagCapsule("Night drive", count: 14, look: .chosen)
    TagCapsule("Euphoric", count: 12)
    TagCapsule("Bassline", look: .suggested)
    TagCapsule("Warehouse", look: .added)
    TagCapsule("Electronica", look: .refused)
  }
  .padding()
  .background(Color.orbis.paper)
}

#Preview("Chips and pills") {
  @Previewable @State var techno = true
  @Previewable @State var house = false
  VStack(alignment: .leading) {
    HStack {
      TagChip("techno", category: .pink, active: true)
      TagChip("festival", category: .purple)
      TagChip("breaks", category: .green)
    }
    HStack {
      TagPill("techno", category: .pink, isOn: $techno)
      TagPill("house", category: .yellow, isOn: $house)
    }
  }
  .padding()
  .background(Color.orbis.paper)
}

/// Both chip shapes at the sizes the matrix covers, where a row that will not wrap shows itself.
private struct ChipsAndPillsSample: View {
  @State private var techno = true
  @State private var house = false

  var body: some View {
    VStack(alignment: .leading) {
      ChipFlow {
        TagChip("techno", category: .pink, active: true)
        TagChip("festival", category: .purple)
        TagChip("breaks", category: .green)
      }
      ChipFlow {
        TagPill("techno", category: .pink, isOn: $techno)
        TagPill("house", category: .yellow, isOn: $house)
      }
    }
    .padding()
  }
}

#Preview("Chips and pills, xxxLarge and accessibility5, RTL, Mac") {
  AccessibilitySizeMatrix(width: AccessibilityPreview.macWidth) { ChipsAndPillsSample() }
}

#Preview("Chips and pills, xxxLarge and accessibility5, RTL, iPhone") {
  AccessibilitySizeMatrix(width: AccessibilityPreview.phoneWidth) { ChipsAndPillsSample() }
}
