import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// What the TV pages ask about Automatic Tags.
  @MainActor enum TVTags {
    static var isAutomatic: Bool { Flags.client.getBooleanValue(.automaticTags) }

    /// The Automatic Tags on a Set's page. Its artists and series are in its name already, and its
    /// kind says little.
    static func line(of set: SavedSet) -> [AutoTag] {
      guard isAutomatic else { return [] }
      return [AutoTagFacet.vibe, .sound, .scene, .tempo].flatMap { facet in
        set.autoTags.filter { $0.facet == facet }
      }
    }

    static func automatic(_ id: String, in sets: [SavedSet]) -> AutoTag? {
      sets.lazy.compactMap { $0.autoTags.first { $0.id == id } }.first
    }
  }

  /// One thing the Library can be filtered by.
  struct TVFilterGroup: Identifiable {
    struct Choice: Identifiable {
      let id: String
      let name: String
      /// The Sets that this choice would show with the rest of the filter.
      let count: Int
      let isChosen: Bool
      let toggle: () -> Void
    }

    let name: String
    let choices: [Choice]

    var id: String { name }
    var chosen: [String] { choices.filter(\.isChosen).map(\.name) }

    /// The groups that have something to choose: each kind of Automatic Tag, then the Tags a person
    /// typed.
    @MainActor static func all(in model: AppModel) -> [TVFilterGroup] {
      let facets: [AutoTagFacet] = TVTags.isAutomatic ? [.vibe, .sound, .artist, .series, .scene, .tempo, .kind] : []
      let automatic = facets.map { facet in
        TVFilterGroup(
          name: facet.title,
          choices: model.tagOptions.offered.filter { $0.choice.facet == facet }.map { option in
            Choice(
              id: option.id, name: option.choice.name, count: option.matchCount,
              isChosen: model.libraryFilter.tags.isChosen(option.id)
            ) { model.toggleAutoTag(option.choice) }
          })
      }.filter { !$0.choices.isEmpty }
      let typed = TVFilterGroup(
        name: automatic.isEmpty ? "Tags" : "Yours",
        choices: model.availableTags.map { tag in
          Choice(
            id: tag, name: tag, count: model.tagOptions.tagCounts[tag, default: 0],
            isChosen: model.activeTags.contains(tag)
          ) { model.toggleTagFilter(tag) }
        })
      return automatic + (typed.choices.isEmpty ? [] : [typed])
    }
  }

  /// The one filter button, which says what is chosen. One group is the menu itself; several are a
  /// submenu each, so the button stays the same.
  struct TVFilterMenu: View {
    let groups: [TVFilterGroup]
    let isFiltering: Bool
    let clear: () -> Void

    private var chosen: String? {
      let names = groups.flatMap(\.chosen)
      return names.count > 1 ? "\(names.count) Tags" : names.first
    }

    var body: some View {
      Menu {
        // Always there, or it would push the rows down under the remote with the first choice.
        Button("Clear Filters", systemImage: "xmark", action: clear)
          .disabled(!isFiltering)
          .accessibilityIdentifier("library-clear-filters")
        if groups.count == 1 {
          choices(groups[0])
        } else {
          ForEach(groups) { group in
            Menu(group.chosen.isEmpty ? group.name : "\(group.name): \(group.chosen.joined(separator: ", "))") {
              choices(group)
            }
            .accessibilityIdentifier("library-menu-\(group.name)")
          }
        }
      } label: {
        TVMenuLabel("Filter", value: chosen, symbol: "line.3.horizontal.decrease")
      }
      .buttonBorderShape(.capsule)
      .accessibilityLabel(chosen.map { "Filter: \($0)" } ?? "Filter")
      .accessibilityIdentifier("library-filter")
    }

    /// The menu stays open, so that several can be checked.
    private func choices(_ group: TVFilterGroup) -> some View {
      ForEach(group.choices) { choice in
        // The system draws no value at the end of a menu's row, so the count follows the name.
        Toggle(
          "\(choice.name) (\(choice.count))",
          isOn: Binding(get: { choice.isChosen }, set: { _ in choice.toggle() })
        )
        // In its place, but not to choose, when it would leave no Set.
        .disabled(choice.count == 0 && !choice.isChosen)
        .accessibilityIdentifier("library-filter-\(choice.id)")
      }
      .menuActionDismissBehavior(.disabled)
    }
  }

  /// A menu to choose one of a few, whose button says which.
  struct TVChoiceMenu<Value: Hashable>: View {
    let name: String
    var symbol: String?
    let options: [Value]
    @Binding var selection: Value
    let title: (Value) -> String

    var body: some View {
      Menu {
        Picker(name, selection: $selection) {
          ForEach(options, id: \.self) { Text(title($0)) }
        }
        .pickerStyle(.inline)
      } label: {
        TVMenuLabel(name, value: title(selection), symbol: symbol)
      }
      .buttonBorderShape(.capsule)
      .accessibilityLabel("\(name): \(title(selection))")
    }
  }

  /// Words to press, in a capsule only as tall as they need: a tag, or a name in a line of text. They
  /// turn dark on white under the remote, because the system's button would be twice the line.
  struct TVWordButtonStyle: ButtonStyle {
    static let inset: CGFloat = 16

    /// Draws no capsule until the remote is on it.
    var isPlain = false

    func makeBody(configuration: Configuration) -> some View {
      TVWords(label: configuration.label, isPlain: isPlain)
    }
  }

  private struct TVWords<Words: View>: View {
    let label: Words
    let isPlain: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
      label
        .lineLimit(1)
        .foregroundStyle(isFocused ? .black : .white)
        .padding(.horizontal, TVWordButtonStyle.inset)
        .padding(.vertical, 6)
        .background(isFocused ? .white : .white.opacity(isPlain ? 0 : 0.16), in: .capsule)
        .orbisAnimation(.pressed, value: isFocused)
    }
  }

  /// What a menu is for, then what is chosen in it.
  private struct TVMenuLabel: View {
    let name: String
    let value: String?
    let symbol: String?

    init(_ name: String, value: String?, symbol: String?) {
      self.name = name
      self.value = value
      self.symbol = symbol
    }

    var body: some View {
      HStack(spacing: TVSpace.words) {
        if let symbol { Image(systemName: symbol).imageScale(.small) }
        Text(name)
        if let value {
          Text(value)
            .opacity(0.6)
        }
      }
      .lineLimit(1)
      .font(.body)
    }
  }

  /// Two or more buttons joined into one control, the chosen one filled. Buttons, not a segmented
  /// picker: that one switches as the remote moves over it, and the way from Sets to Filter goes
  /// over Playlists.
  struct TVJoinedButtons<Value: Hashable>: View {
    let options: [Value]
    @Binding var selection: Value
    let title: (Value) -> String
    let identifier: (Value) -> String

    var body: some View {
      HStack(spacing: 0) {
        ForEach(options, id: \.self) { option in
          Button(title(option)) { selection = option }
            .buttonStyle(TVJoinedButtonStyle(isChosen: selection == option))
            .accessibilityAddTraits(selection == option ? .isSelected : [])
            .accessibilityIdentifier(identifier(option))
        }
      }
      .background(.white.opacity(0.1), in: .capsule)
    }
  }

  private struct TVJoinedButtonStyle: ButtonStyle {
    let isChosen: Bool

    func makeBody(configuration: Configuration) -> some View { Half(configuration: configuration, isChosen: isChosen) }

    private struct Half: View {
      let configuration: Configuration
      let isChosen: Bool
      @Environment(\.isFocused) private var isFocused

      var body: some View {
        configuration.label
          .font(.body.weight(.medium))
          .lineLimit(1)
          .foregroundStyle(isFocused ? .black : .white.opacity(isChosen ? 1 : 0.6))
          .padding(.horizontal, 36)
          .frame(height: 66)
          .background(.white.opacity(isFocused ? 1 : isChosen ? 0.22 : 0), in: .capsule)
          .scaleEffect(isFocused && !configuration.isPressed ? 1.06 : 1)
          .animation(.easeOut(duration: 0.15), value: isFocused)
      }
    }
  }
#endif
