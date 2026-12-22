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

  /// A menu for one group, or for several with a menu each inside it. It stays open so that several
  /// tags can be checked. Its button says what is chosen.
  struct TVFilterMenu: View {
    /// The row has room for this many menus.
    private static let limit = 3

    let name: String
    let groups: [TVFilterGroup]

    /// Every group, the last ones together under More when the row has no room for them.
    static func all(in model: AppModel) -> [TVFilterMenu] {
      let groups = TVFilterGroup.all(in: model)
      let own = groups.count > limit ? limit - 1 : groups.count
      let rest = Array(groups.dropFirst(own))
      return groups.prefix(own).map { TVFilterMenu(name: $0.name, groups: [$0]) }
        + (rest.isEmpty ? [] : [TVFilterMenu(name: "More", groups: rest)])
    }

    private var chosen: String { groups.flatMap(\.chosen).joined(separator: ", ") }

    var body: some View {
      Menu {
        if groups.count == 1 {
          rows(groups[0])
        } else {
          ForEach(groups) { group in
            Menu(group.chosen.isEmpty ? group.name : "\(group.name): \(group.chosen.joined(separator: ", "))") {
              rows(group)
            }
            .accessibilityIdentifier("library-menu-\(group.name)")
          }
        }
      } label: {
        TVMenuLabel(chosen.isEmpty ? name : chosen)
      }
      .buttonBorderShape(.capsule)
      .accessibilityLabel(chosen.isEmpty ? name : "\(name): \(chosen)")
      .accessibilityIdentifier("library-menu-\(name)")
    }

    private func rows(_ group: TVFilterGroup) -> some View {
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
        TVMenuLabel(title(selection))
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

  private struct TVMenuLabel: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
      HStack(spacing: 12) {
        Text(title)
          .lineLimit(1)
        Image(systemName: "chevron.down")
          .imageScale(.small)
      }
      .font(.body)
    }
  }
#endif
