import OrbisDesign
import OrbisKit
import SwiftUI

extension TagFilter {
  /// Whether this device filters by Automatic Tags with the sheet: an iPhone, with the flag on.
  @MainActor static var usesSheet: Bool {
    Flags.client.getBooleanValue(.automaticTags) && SetDetailScreen.usesPageV2
  }
}

/// What leads the Library's list: the most used vibes and the Person's own Tags while nothing is
/// filtered, or the choice in words with Play and Shuffle for exactly the Sets under it.
struct LibraryFilterHeader: View {
  @Bindable var model: AppModel
  /// The Sets on screen, in their order.
  let sets: [SavedSet]
  let openFilter: () -> Void
  /// The order asked for while something else is playing; nil when nothing is asked.
  @State private var pendingShuffle: Bool?
  @Environment(\.dynamicTypeSize) private var typeSize

  private static let vibeLimit = 8

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let creator = model.activeCreator {
        CreatorFilterChip(creator: creator) { model.activeCreator = nil }
      }
      if model.isFilteringLibrary {
        if !model.libraryFilter.tags.isEmpty { choice }
        playButtons
      } else {
        tagRow
      }
    }
    .confirmationDialog(
      "Play these sets?", isPresented: isConfirmingPlay, titleVisibility: .visible
    ) {
      Button("Replace the Queue") { startPlayback() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("This replaces what is playing now.")
    }
  }

  private var tagRow: some View {
    let options = model.tagOptions
    let vibes = Array(
      options.offered.filter { $0.choice.facet == .vibe && !$0.isCommon }.prefix(Self.vibeLimit))
    return ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(vibes) { option in
          Button {
            model.toggleAutoTag(option.choice)
          } label: {
            TagCapsule(option.choice.name, count: option.setCount)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("\(option.choice.name), \(option.setCount) sets")
          .accessibilityHint("Shows only these sets")
          .accessibilityIdentifier("library-vibe-\(option.id)")
        }
        ForEach(options.ownTags(after: vibes), id: \.self) { tag in
          let count = options.tagCounts[tag] ?? 0
          Button {
            model.toggleTagFilter(tag)
          } label: {
            TagCapsule(tag, count: count)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Your Tag, \(tag), \(count == 1 ? "1 set" : "\(count) sets")")
          .accessibilityHint("Shows only these sets")
          .accessibilityIdentifier("library-tag-\(tag)")
        }
      }
      .padding(.horizontal, 16)
    }
    .padding(.horizontal, -16)
    .scrollClipDisabled()
  }

  private var choice: some View {
    let summary = model.libraryFilter.summary
    return HStack(spacing: 0) {
      Button(action: openFilter) {
        Text(summary)
          .fontWeight(.medium)
          .lineLimit(1)
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .padding(.leading, 16)
          .contentShape(.rect)
      }
      .accessibilityLabel("Filter: \(summary)")
      .accessibilityHint("Changes the filter")
      .accessibilityIdentifier("library-filter-choice")
      Button {
        model.clearLibraryFilters()
      } label: {
        Image(systemName: "xmark")
          .font(.footnote.weight(.bold))
          .dynamicTypeSize(...DynamicTypeSize.accessibility1)
          .frame(width: 44, height: 44)
          .padding(.trailing, 4)
          .contentShape(.rect)
      }
      .accessibilityLabel("Clear filters")
      .accessibilityIdentifier("library-clear-filters")
    }
    .buttonStyle(.plain)
    .foregroundStyle(Color.orbis.paper)
    .background(Color.orbis.ink, in: .capsule)
  }

  @ViewBuilder private var playButtons: some View {
    let count = sets.count(where: \.isPlayable)
    if count > 0 {
      let layout =
        typeSize.isAccessibilitySize
        ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
      layout {
        Button {
          play(shuffled: false)
        } label: {
          Label(count == 1 ? "Play 1 Set" : "Play \(count) Sets", systemImage: "play.fill")
            .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color.orbis.tint)
        .accessibilityIdentifier("library-play-shown")
        Button {
          play(shuffled: true)
        } label: {
          Text("Shuffle").frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.bordered)
        .tint(Color.orbis.ink)
        .accessibilityIdentifier("library-shuffle-shown")
      }
      .fontWeight(.semibold)
      .lineLimit(1)
      .minimumScaleFactor(0.7)
      .buttonBorderShape(.capsule)
    }
  }

  private var isConfirmingPlay: Binding<Bool> {
    Binding(get: { pendingShuffle != nil }, set: { if !$0 { pendingShuffle = nil } })
  }

  /// Plays now, or asks first when something is playing, as a Playlist does: the queue is replaced.
  private func play(shuffled: Bool) {
    if model.isPlayingNow {
      pendingShuffle = shuffled
    } else {
      Task { await model.playSets(sets, shuffled: shuffled) }
    }
  }

  private func startPlayback() {
    let shuffled = pendingShuffle ?? false
    pendingShuffle = nil
    Task { await model.playSets(sets, shuffled: shuffled) }
  }
}

/// The creator the Library shows, with the way out of it.
struct CreatorFilterChip: View {
  let creator: CreatorFilter
  let clear: () -> Void

  var body: some View {
    Button(action: clear) {
      Label(creator.name, systemImage: "xmark.circle.fill")
        .font(.orbis.detail)
    }
    .buttonStyle(.bordered)
    .tint(Color.orbis.tint)
    .accessibilityLabel("Showing sets by \(creator.name). Clear.")
    .accessibilityIdentifier("creator-filter")
  }
}

/// The filter: half the screen, so the list it changes stays in view. Pulled up, it also searches.
/// No tag changes place while it is open; only counts and colours change.
struct LibraryFilterSheet: View {
  @Bindable var model: AppModel
  @State private var detent = PresentationDetent.medium
  @State private var path: [Page] = []
  @State private var query = ""
  @Environment(\.dismiss) private var dismiss

  enum Page: Hashable {
    case facet(AutoTagFacet)
    /// The Tags the Person typed.
    case own

    /// The order of the row under the first tags.
    static let all: [Page] =
      [.own, .facet(.vibe), .facet(.sound), .facet(.artist), .facet(.series), .facet(.scene)]
      + [.facet(.tempo), .facet(.kind)]

    var title: String {
      switch self {
      case .facet(.vibe): "All Vibes"
      case .facet(.sound): "All Sounds"
      case .facet(.artist): "Artists"
      case .facet(.series): "Series"
      case .facet(.scene): "Scenes"
      case .facet(.tempo): "Tempo"
      case .facet(.kind): "Kinds"
      case .own: "Yours"
      }
    }
  }

  var body: some View {
    NavigationStack(path: $path) {
      Group {
        if words.isEmpty { first } else { TagRows(rows: found) }
      }
      .toolbar { bar }
      .toolbarTitleDisplayMode(.inline)
      .navigationDestination(for: Page.self) { page in
        FilterPage(rows: rows(of: page), page: page).toolbar { bar }
      }
      .safeAreaInset(edge: .bottom) {
        if detent == .large {
          TextField("Find a tag", text: $query)
            .textFieldStyle(.plain)
            .autocorrectionDisabled()
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
            .background(.primary.opacity(0.1), in: .capsule)
            .padding()
            .accessibilityIdentifier("filter-search")
        }
      }
    }
    .presentationDetents([.medium, .large], selection: $detent)
    .presentationBackgroundInteraction(.enabled(upThrough: .medium))
    .presentationDragIndicator(.visible)
    .presentationBackground(Color.orbis.paperRaised)
    .onChange(of: path) { _, path in if !path.isEmpty { detent = .large } }
    .onChange(of: detent) { _, detent in if detent == .medium { query = "" } }
  }

  private var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

  @ToolbarContentBuilder private var bar: some ToolbarContent {
    if path.isEmpty {
      ToolbarItem(placement: .cancellationAction) {
        Button("Clear") { model.clearLibraryFilters() }
          .disabled(!model.isFilteringLibrary)
          .accessibilityIdentifier("filter-clear")
      }
    }
    ToolbarItem(placement: .principal) {
      Text(model.visibleCount == 1 ? "1 Set" : "\(model.visibleCount) Sets")
        .font(.headline)
        .monospacedDigit()
        .contentTransition(.numericText(value: Double(model.visibleCount)))
        .orbisAnimation(.tagToggled, value: model.visibleCount)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("filter-count")
    }
    ToolbarItem(placement: .confirmationAction) {
      Button("Done") { dismiss() }
        .accessibilityIdentifier("filter-done")
    }
  }

  // MARK: The first view

  private var first: some View {
    let starters = model.tagOptions.starters
    return ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        ForEach([AutoTagFacet.vibe, .sound], id: \.self) { facet in
          let options = starters.filter { $0.choice.facet == facet }
          if !options.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
              Text(facet.title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
              ChipFlow(spacing: 6) {
                ForEach(options) { option in tag(option) }
              }
            }
          }
        }
        pages(besides: starters)
      }
      .padding(.horizontal)
      .padding(.bottom)
    }
  }

  private func tag(_ option: TagFilter.Option) -> some View {
    let isChosen = model.libraryFilter.tags.isChosen(option.id)
    return Button {
      model.toggleAutoTag(option.choice)
    } label: {
      TagCapsule(option.choice.name, count: option.matchCount, look: isChosen ? .chosen : .plain)
        .opacity(option.matchCount == 0 && !isChosen ? 0.4 : 1)
    }
    .buttonStyle(.plain)
    .disabled(option.matchCount == 0 && !isChosen)
    .accessibilityLabel(
      "\(option.choice.facet.title), \(option.choice.name), \(option.matchCount) sets"
    )
    .accessibilityAddTraits(isChosen ? .isSelected : [])
    .accessibilityIdentifier("filter-tag-\(option.id)")
  }

  /// One row that leads to every other tag. A page wears the chosen look when something is chosen
  /// there that the first view does not show.
  private func pages(besides starters: [TagFilter.Option]) -> some View {
    let shown = Set(starters.map(\.id))
    return ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(Page.all.filter { !rows(of: $0).isEmpty }, id: \.self) { page in
          let isChosen = rows(of: page).contains { $0.isChosen && !shown.contains($0.id) }
          NavigationLink(value: page) {
            TagCapsule(page.title, look: isChosen ? .chosen : .outlined)
          }
          .buttonStyle(.plain)
          .accessibilityAddTraits(isChosen ? .isSelected : [])
          .accessibilityIdentifier("filter-page-\(page.title)")
        }
      }
      .padding(.horizontal, 16)
    }
    .padding(.horizontal, -16)
  }

  // MARK: Every tag

  private func rows(of page: Page) -> [TagRow] {
    switch page {
    case .facet(let facet):
      model.tagOptions.offered.filter { $0.choice.facet == facet }.map { row($0, detail: nil) }
    case .own:
      model.availableTags.map(ownRow)
    }
  }

  private func row(_ option: TagFilter.Option, detail: String?) -> TagRow {
    TagRow(
      id: option.id, name: option.choice.name, detail: detail, count: option.matchCount,
      isChosen: model.libraryFilter.tags.isChosen(option.id)
    ) { model.toggleAutoTag(option.choice) }
  }

  private func ownRow(_ tag: String) -> TagRow {
    TagRow(
      id: "own-\(tag)", name: tag, detail: nil, count: model.tagOptions.tagCounts[tag] ?? 0,
      isChosen: model.activeTags.contains(tag)
    ) { model.toggleTagFilter(tag) }
  }

  private var found: [TagRow] {
    model.tagOptions.offered.filter { $0.choice.name.localizedStandardContains(words) }
      .map { row($0, detail: $0.choice.facet.title) }
      + model.availableTags.filter { $0.localizedStandardContains(words) }.map(ownRow)
  }
}

private struct TagRow: Identifiable {
  let id: String
  let name: String
  let detail: String?
  let count: Int
  let isChosen: Bool
  let toggle: () -> Void
}

/// Every tag of one kind, with its own search.
private struct FilterPage: View {
  let rows: [TagRow]
  let page: LibraryFilterSheet.Page

  var body: some View {
    TagRows(
      rows: rows, title: page.title,
      note: page == .own
        ? "Shows sets with every Tag you choose." : "Shows sets with any one you choose.")
  }
}

private struct TagRows: View {
  let rows: [TagRow]
  var title: String?
  var note: String?

  var body: some View {
    List {
      Section {
        ForEach(rows) { row in
          Button(action: row.toggle) {
            HStack {
              Image(systemName: "checkmark")
                .fontWeight(.semibold)
                .opacity(row.isChosen ? 1 : 0)
                .accessibilityHidden(true)
              VStack(alignment: .leading) {
                Text(row.name)
                if let detail = row.detail {
                  Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
              }
              Spacer()
              Text(row.count, format: .number)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
            }
            .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .disabled(row.count == 0 && !row.isChosen)
          .opacity(row.count == 0 && !row.isChosen ? 0.4 : 1)
          .accessibilityLabel("\(row.name), \(row.count) sets")
          .accessibilityAddTraits(row.isChosen ? .isSelected : [])
          .accessibilityIdentifier("filter-row-\(row.id)")
        }
      } header: {
        if let title { Text(title) }
      } footer: {
        if let note { Text(note) }
      }
    }
    .overlay {
      if rows.isEmpty { ContentUnavailableView.search }
    }
  }
}
