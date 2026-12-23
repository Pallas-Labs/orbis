import SwiftUI

/// A heading over a section of cards, the size Apple Music gives its own, with an optional line
/// under it.
public struct SectionHeading: View {
  let title: String
  let subtitle: String?

  public init(_ title: String, subtitle: String? = nil) {
    self.title = title
    self.subtitle = subtitle
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
        .font(.orbis.sectionTitle)
        .accessibilityAddTraits(.isHeader)
      if let subtitle {
        Text(subtitle)
          .font(.orbis.detail)
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// A short label over a title, in small capitals.
public struct Eyebrow: View {
  let text: String

  public init(_ text: String) {
    self.text = text
  }

  public var body: some View {
    Text(text.uppercased())
      .font(.caption.weight(.bold))
      .tracking(1.2)
      .foregroundStyle(.secondary)
  }
}

/// A Set as a card in a rail: the artwork, then its title and who made it.
public struct SetCard: View {
  let title: String
  let detail: String?
  let artwork: URL?
  let progress: Double?
  let isCurrent: Bool
  let isPlaying: Bool

  public init(
    title: String, detail: String? = nil, artwork: URL?, progress: Double? = nil,
    isCurrent: Bool = false, isPlaying: Bool = false
  ) {
    self.title = title
    self.detail = detail
    self.artwork = artwork
    self.progress = progress
    self.isCurrent = isCurrent
    self.isPlaying = isPlaying
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Artwork(url: artwork, seed: title, size: .card, progress: progress)
        .overlay(alignment: .bottomTrailing) {
          if isCurrent {
            EqualizerBars(isPlaying: isPlaying, color: .white)
              .frame(height: 12)
              .padding(8)
              .background(.black.opacity(0.45), in: .circle)
              .padding(6)
          }
        }
      VStack(alignment: .leading, spacing: 1) {
        Text(title)
          .font(.subheadline.weight(.medium))
          .lineLimit(1)
          .foregroundStyle(isCurrent ? Color.orbis.tint : Color.primary)
        if let detail {
          Text(detail)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
    }
    .frame(width: Artwork.Size.card.width, alignment: .leading)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityLabel)
  }

  /// Announces playback and how far listening got, as a row does, because the bars and the
  /// progress bar are drawn on artwork that VoiceOver skips.
  private var accessibilityLabel: String {
    var parts = [title]
    if let detail { parts.append(detail) }
    if isCurrent { parts.append(isPlaying ? "Now playing" : "Paused") }
    if Artwork.showsProgress(progress), let progress {
      parts.append("\(progress.formatted(.percent.precision(.fractionLength(0)))) played")
    }
    return parts.joined(separator: ", ")
  }
}

/// Up to three pieces of a Playlist's artwork, fanned out like sleeves pulled from a folder.
/// With no artwork, a tinted card stands in.
public struct SleeveFan: View {
  let seed: String
  let artwork: [URL?]
  let category: OrbisColor.Category
  let width: CGFloat

  public init(seed: String, artwork: [URL?], category: OrbisColor.Category, width: CGFloat) {
    self.seed = seed
    self.artwork = Array(artwork.prefix(3))
    self.category = category
    self.width = width
  }

  private static let angles: [Double] = [-8, 5, -2]
  /// Offsets as fractions of the width, so a large fan keeps the small one's shape.
  private static let offsets: [CGSize] = [
    .init(width: -0.2, height: 0.05), .init(width: 0.18, height: 0.02), .init(width: 0, height: -0.05),
  ]

  public var body: some View {
    ZStack {
      if artwork.isEmpty {
        RoundedRectangle(cornerRadius: width / 8)
          .fill(category.dot.opacity(0.3))
          .frame(width: width, height: width * 9 / 16)
      }
      ForEach(Array(artwork.enumerated()), id: \.offset) { index, url in
        let fraction = Self.offsets[index]
        let shift = CGSize(width: fraction.width * width, height: fraction.height * width)
        Artwork(url: url, seed: "\(seed)-\(index)", size: .header)
          .frame(width: width)
          .shadow(color: .black.opacity(0.3), radius: width / 18, y: width / 36)
          .rotationEffect(.degrees(Self.angles[index]))
          .offset(shift)
      }
    }
    .accessibilityHidden(true)
  }
}

/// A Tag as a chip of tinted glass: its colour's dot, its name, and how many Sets carry it.
/// Selected, the glass fills with the colour. Every screen that shows a Tag as a control draws
/// this chip; `accessory` names a trailing symbol for what a tap does, such as removing it.
public struct GlassTagChip: View {
  let name: String
  let count: Int?
  let category: OrbisColor.Category
  let selected: Bool
  let accessory: String?

  public init(
    _ name: String, count: Int? = nil, category: OrbisColor.Category, selected: Bool = false,
    accessory: String? = nil
  ) {
    self.name = name
    self.count = count
    self.category = category
    self.selected = selected
    self.accessory = accessory
  }

  public var body: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(selected ? Color.white : category.dot)
        .frame(width: 8, height: 8)
      Text(name)
        .font(.subheadline.weight(.semibold))
      if let count {
        Text(count, format: .number)
          .font(.caption.weight(.semibold))
          .monospacedDigit()
          .opacity(0.7)
      }
      if let accessory {
        Image(systemName: accessory)
          .font(.caption.weight(.bold))
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
    }
    .foregroundStyle(selected ? Color.white : Color.primary)
    .padding(.horizontal, 14)
    .frame(minHeight: 40)
    .glassEffect(
      .regular.tint(selected ? category.dot : category.dot.opacity(0.18)).interactive(),
      in: .capsule
    )
    .contentShape(.capsule)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

/// A Set's artwork in a stack of sleeves, or the tone its row shows when it has none.
public struct Cover: Equatable, Sendable {
  public let url: URL?
  /// What the tone is drawn from: the title the Set's row shows.
  public let seed: String

  public init(url: URL?, seed: String) {
    self.url = url
    self.seed = seed
  }
}

/// A Playlist's Sets as a stack of sleeves: the first Set's artwork in front, as wide as the stack,
/// with the edges of up to two more above it. Its height is the same whatever it holds and however
/// late the artwork arrives, so nothing under it moves.
public struct SleeveStack: View {
  let covers: [Cover]
  let count: Int
  /// How far each sleeve behind stands above the one in front of it.
  let peek: CGFloat
  let radius: CGFloat
  /// What the front sleeve shows when there is no Set to draw.
  let symbol: String
  @Environment(\.artworkTransition) private var transition

  public init(
    covers: [Cover], count: Int = 0, peek: CGFloat = 7, radius: CGFloat = Radius.cover,
    symbol: String = "music.note.list"
  ) {
    self.covers = Array(covers.prefix(Self.most))
    self.count = count
    self.peek = peek
    self.radius = radius
    self.symbol = symbol
  }

  private static let most = 3
  /// How much of the page's colour lies over each sleeve, front to back, so the front one leads.
  private static let veils: [Double] = [0, 0.25, 0.45]

  /// The sleeves drawn, which the count gives before the Sets arrive.
  private var sleeves: Int { min(max(covers.count, count, 1), Self.most) }

  public var body: some View {
    sleeve(0)
      .transitionSource(transition, radius: radius)
      .shadow(color: .black.opacity(0.25), radius: 3)
      .background(alignment: .top) {
        ZStack(alignment: .top) {
          ForEach((1..<Self.most).reversed(), id: \.self) { index in
            if index < sleeves {
              sleeve(index)
                .scaleEffect(1 - 0.09 * Double(index), anchor: .top)
                .offset(y: -peek * CGFloat(index))
            }
          }
        }
      }
      .padding(.top, peek * CGFloat(Self.most - 1))
      .accessibilityHidden(true)
  }

  private func sleeve(_ index: Int) -> some View {
    Artwork.box(size: .header, radius: radius) {
      Color.orbis.paperRaised
        .overlay {
          if covers.indices.contains(index) {
            Artwork.picture(url: covers[index].url, seed: covers[index].seed)
          } else if count == 0 {
            Image(systemName: symbol)
              .font(.title2.weight(.semibold))
              .foregroundStyle(.secondary)
          }
        }
        .overlay { Color.orbis.paper.opacity(Self.veils[index]) }
    }
    .overlay {
      // The box's own edge is white, which light paper hides.
      RoundedRectangle(cornerRadius: radius)
        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
    }
  }
}

/// A Playlist in a grid: its Sets' artwork as a stack, then its name and how many it holds, the way
/// `SetCard` lays out a Set. On a television it is a folder with the artwork fanned out of a pocket.
public struct PlaylistSleeve: View {
  let name: String
  let count: Int
  let covers: [Cover]
  /// The colour of the television folder's pocket. Elsewhere the artwork is the only colour.
  let category: OrbisColor.Category
  /// How wide each piece of artwork in the television's fan is drawn, and how tall its folder
  /// stands. Elsewhere the card is as wide as its column.
  let fanWidth: CGFloat
  let height: CGFloat
  /// The line under the name in place of the count, for a folder whose Sets are not counted.
  let detail: String?
  let detailIdentifier: String
  @Environment(\.dynamicTypeSize) private var typeSize

  public init(
    name: String, count: Int, covers: [Cover], category: OrbisColor.Category,
    fanWidth: CGFloat = 112, height: CGFloat = 150, detail: String? = nil,
    detailIdentifier: String = ""
  ) {
    self.name = name
    self.count = count
    self.detail = detail
    self.detailIdentifier = detailIdentifier
    self.covers = Array(covers.prefix(3))
    self.category = category
    self.fanWidth = fanWidth
    self.height = height
  }

  #if os(tvOS)
    /// The television's fan colours a missing piece by the folder's name, so it needs no seeds.
    public init(
      name: String, count: Int, artwork: [URL?], category: OrbisColor.Category,
      fanWidth: CGFloat = 112, height: CGFloat = 150
    ) {
      self.init(
        name: name, count: count, covers: artwork.map { Cover(url: $0, seed: name) },
        category: category, fanWidth: fanWidth, height: height)
    }
  #endif

  public var body: some View {
    #if os(tvOS)
      folder
    #else
      card
    #endif
  }

  private var caption: String { detail ?? (count == 1 ? "1 set" : "\(count) sets") }

  #if os(tvOS)
    private var scale: CGFloat { height / 150 }

    private var folder: some View {
      ZStack(alignment: .bottom) {
        SleeveFan(
          seed: name, artwork: covers.map(\.url), category: category, width: fanWidth
        )
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.top, 4 * scale)
        VStack(alignment: .leading, spacing: 2) {
          Text(name)
            .font(scale > 1 ? .title3.weight(.semibold) : .subheadline.weight(.semibold))
            .lineLimit(1)
          Text(caption)
            .font(scale > 1 ? .body : .caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(12 * scale)
        .frame(maxWidth: .infinity, minHeight: 74 * scale, alignment: .bottomLeading)
        // Not glass: the folder sits inside a focus platter that is glass already.
        .background {
          RoundedRectangle(cornerRadius: 20 * scale).fill(category.dot.opacity(0.3))
        }
      }
      .frame(height: height)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("\(name), \(caption)")
    }
  #else
    private var card: some View {
      VStack(alignment: .leading, spacing: 8) {
        SleeveStack(covers: covers, count: count)
        VStack(alignment: .leading, spacing: 1) {
          Text(name)
            .fontWeight(.medium)
          Text(caption)
            .monospacedDigit()
            // On a page lit by artwork the system's secondary grey falls under 4.5:1.
            .foregroundStyle(Color.orbis.muted)
            .accessibilityIdentifier(detail == nil ? "" : detailIdentifier)
        }
        .font(.subheadline)
        .multilineTextAlignment(.leading)
        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
      }
      // The button round the card reads the two lines as one; merged here, the detail's own
      // identifier would be lost in it.
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  #endif
}

#Preview("Playlist cards") {
  let columns = [GridItem(.adaptive(minimum: 160), spacing: 14, alignment: .top)]
  LazyVGrid(columns: columns, spacing: 22) {
    PlaylistSleeve(
      name: "Morning Coffee", count: 8,
      covers: ["Objekt", "Ben UFO", "DJ Stingray 313"].map { Cover(url: nil, seed: $0) },
      category: .pink)
    PlaylistSleeve(
      name: "One Set", count: 1, covers: [Cover(url: nil, seed: "Objekt")], category: .green)
    PlaylistSleeve(name: "To File", count: 0, covers: [], category: .blue)
  }
  .padding()
  .background(Color.orbis.paper)
}

#Preview("Cards") {
  ScrollView {
    VStack(alignment: .leading, spacing: 24) {
      SectionHeading("Recently Filed")
      HStack(alignment: .top, spacing: 12) {
        SetCard(title: "DJ Heartstring — SECTION.", detail: "DJ Heartstring", artwork: nil)
        SetCard(
          title: "Objekt — Live at Freerotation", detail: "Objekt", artwork: nil, progress: 0.4,
          isCurrent: true, isPlaying: true)
      }
      HStack {
        GlassTagChip("techno", count: 12, category: .pink)
        GlassTagChip("house", count: 9, category: .green, selected: true)
      }
    }
    .padding()
  }
}
