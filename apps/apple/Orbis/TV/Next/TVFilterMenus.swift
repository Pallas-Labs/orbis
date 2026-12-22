import OrbisKit
#if os(tvOS)
  import SwiftUI

  /// One thing the Library can be filtered by, with a menu of its own.
  struct TVFilterGroup: Identifiable {
    struct Choice: Identifiable {
      let name: String
      let count: Int
      let isChosen: Bool

      var id: String { name }
    }

    let name: String
    let choices: [Choice]
    let toggle: (String) -> Void

    var id: String { name }

    /// The groups that have something to choose. Only typed Tags exist so far; each kind of
    /// automatic Tag is one more group here.
    @MainActor static func all(in model: AppModel) -> [TVFilterGroup] {
      [
        TVFilterGroup(
          name: "Tags",
          choices: model.availableTags.map {
            Choice(name: $0, count: model.tagCounts[$0, default: 0], isChosen: model.activeTags.contains($0))
          },
          toggle: model.toggleTagFilter)
      ].filter { !$0.choices.isEmpty }
    }
  }

  /// A group's menu, which stays open so that several can be checked. Its button says what is
  /// chosen.
  struct TVFilterMenu: View {
    let group: TVFilterGroup

    private var label: String {
      let chosen = group.choices.filter(\.isChosen).map(\.name)
      return chosen.isEmpty ? group.name : chosen.joined(separator: ", ")
    }

    var body: some View {
      Menu {
        ForEach(group.choices) { choice in
          // The system draws no value at the end of a menu's row, so the count follows the name.
          Toggle(
            "\(choice.name) (\(choice.count))",
            isOn: Binding(get: { choice.isChosen }, set: { _ in group.toggle(choice.name) })
          )
          .accessibilityIdentifier("library-filter-\(choice.name)")
        }
        .menuActionDismissBehavior(.disabled)
      } label: {
        TVMenuLabel(label)
      }
      .buttonBorderShape(.capsule)
      .accessibilityLabel(label == group.name ? group.name : "\(group.name): \(label)")
      .accessibilityIdentifier("library-menu-\(group.name)")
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
