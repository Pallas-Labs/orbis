import OrbisDesign
import OrbisKit
import SwiftUI

/// What a Set is, in two lines of tags at most, and under them what it might also be. The rest is
/// one tap away, so the Tracklist still starts on the first screen.
///
/// The suggestions asked about stay as they were when the page opened: an answered one keeps its
/// place, and a second tap takes the answer back.
struct SetTagLine: View {
  @Bindable var model: AppModel
  let set: SavedSet
  @State private var asked: [AutoTag] = []
  @State private var answers: [String: AutoTagDecision] = [:]
  @State private var isShowingAll = false

  private static let askedLimit = 3
  private static let spacing = 4.0

  /// Orbis has tagged the Set, so its page shows these tags in place of the Person's own section.
  static func isShown(for set: SavedSet) -> Bool {
    Flags.client.getBooleanValue(.automaticTags) && !set.autoTags.isEmpty
  }

  /// The artists and the series are in the Set's name already, and its kind says little.
  static func lineTags(of set: SavedSet) -> [AutoTag] {
    let facets: [AutoTagFacet] = [.vibe, .sound, .scene, .tempo]
    return facets.flatMap { facet in set.autoTags.filter { $0.facet == facet } }
  }

  var body: some View {
    VStack(spacing: 12) {
      if Self.isShown(for: set) || hasMoreSuggested { applied }
      if !asked.isEmpty { suggestions }
    }
    .padding(.top, 12)
    .orbisAnimation(.tracklistArrived, value: asked.isEmpty)
    .onChange(of: model.suggestedTags[set.id], initial: true) { _, suggested in
      if asked.isEmpty { asked = Self.firstAsked(suggested ?? []) }
    }
    .sheet(isPresented: $isShowingAll, onDismiss: readAnswers) {
      AllSetTags(model: model, setId: set.id)
    }
  }

  /// The best suggestion of each facet, then the next best of each, until there are enough: the
  /// service ranks tags only within a facet.
  static func firstAsked(_ suggested: [AutoTag]) -> [AutoTag] {
    let ranked = AutoTagFacet.allCases.flatMap { facet in
      suggested.filter { $0.facet == facet }.enumerated().map { (rank: $0.offset, tag: $0.element) }
    }
    let rounds = Set(ranked.map(\.rank)).sorted()
    let inTurn = rounds.flatMap { round in ranked.filter { $0.rank == round }.map(\.tag) }
    return Array(inTurn.prefix(askedLimit))
  }

  /// Whether the sheet holds suggestions that the page does not ask about.
  private var hasMoreSuggested: Bool {
    let askedIds = Set(asked.map(\.id))
    return (model.suggestedTags[set.id] ?? []).contains { !askedIds.contains($0.id) }
  }

  /// Takes over the answers given in the sheet.
  private func readAnswers() {
    let applied = Set((model.savedSet(set.id)?.autoTags ?? []).map(\.id))
    let open = Set((model.suggestedTags[set.id] ?? []).map(\.id))
    for tag in asked {
      answers[tag.id] =
        applied.contains(tag.id) ? .accepted : open.contains(tag.id) ? nil : .rejected
    }
  }

  // MARK: What it is

  private var applied: some View {
    let askedIds = asked.map(\.id)
    let tags = Self.lineTags(of: set).filter { !askedIds.contains($0.id) }
    // Until Orbis has tagged the Set, the Person's own Tags have their section further down.
    let own = Self.isShown(for: set) ? set.tags : []
    let count = tags.count + own.count
    return TagLines(2, spacing: Self.spacing) {
      TagCapsule("•••").hidden()
      ViewThatFits(in: .vertical) {
        ForEach((0...count).reversed(), id: \.self) { shown in
          ChipFlow(spacing: Self.spacing, alignment: .center) {
            ForEach(tags.prefix(shown)) { tag in chip(tag) }
            ForEach(own.prefix(max(shown - tags.count, 0)), id: \.self) { tag in ownChip(tag) }
            allButton
          }
        }
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("detail-auto-tags")
  }

  private func chip(_ tag: AutoTag) -> some View {
    let label = SetPresentation.tagLabel(tag, on: set)
    return Button {
      model.showAutoTags([tag])
    } label: {
      TagCapsule(label)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(tag.facet.title), \(label)")
    .accessibilityHint("Shows the Library filtered by it")
    .accessibilityIdentifier("detail-auto-tag-\(tag.id)")
  }

  private func ownChip(_ tag: String) -> some View {
    Button {
      model.showTag(tag)
    } label: {
      TagCapsule(tag)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Your Tag, \(tag)")
    .accessibilityHint("Shows the Library filtered by it")
    .accessibilityIdentifier("detail-tag-\(tag)")
  }

  private var allButton: some View {
    Button {
      isShowingAll = true
    } label: {
      TagCapsule("•••")
    }
    .buttonStyle(.plain)
    .accessibilityLabel("All tags")
    .accessibilityIdentifier("detail-all-tags")
  }

  // MARK: What it might also be

  private var suggestions: some View {
    VStack(spacing: 2) {
      Text("Is it also…")
        .font(.footnote)
        .foregroundStyle(.secondary)
      ChipFlow(spacing: Self.spacing, alignment: .center) {
        ForEach(asked) { tag in suggestion(tag) }
        refuseButton
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("detail-suggested-tags")
  }

  private func suggestion(_ tag: AutoTag) -> some View {
    let answer = answers[tag.id]
    return Button {
      answers[tag.id] = answer == nil ? .accepted : nil
      send([tag.id: answer == nil ? .accepted : .undecided], undoing: [tag.id: answer])
    } label: {
      TagCapsule(
        tag.name,
        look: answer == .accepted ? .added : answer == .rejected ? .refused : .suggested)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(tag.facet.title), \(tag.name)")
    .accessibilityValue(
      answer == .accepted ? "Added" : answer == .rejected ? "Refused" : "Suggested"
    )
    .accessibilityHint(answer == nil ? "Adds it to this Set" : "Takes your answer back")
    .accessibilityIdentifier("detail-suggested-\(tag.id)")
  }

  /// Refuses every suggestion not added, or takes that back. The two words share one width, so the
  /// tags beside them stay where they are.
  @ViewBuilder private var refuseButton: some View {
    let refused = asked.filter { answers[$0.id] == .rejected }
    let open = asked.filter { answers[$0.id] == nil }
    let word = asked.count == 1 ? "No" : asked.count == 2 ? "Neither" : "None"
    let acts = refused.isEmpty ? open : refused
    Button {
      let answer: AutoTagDecision? = refused.isEmpty ? .rejected : nil
      let before = answers
      for tag in acts { answers[tag.id] = answer }
      send(
        Dictionary(uniqueKeysWithValues: acts.map { ($0.id, answer ?? .undecided) }),
        undoing: Dictionary(uniqueKeysWithValues: acts.map { ($0.id, before[$0.id]) }))
    } label: {
      ZStack {
        Text(word).opacity(refused.isEmpty ? 1 : 0)
        Text("Undo").opacity(refused.isEmpty ? 0 : 1)
      }
      .animation(nil, value: refused.isEmpty)
      .font(.subheadline.weight(.medium))
      .foregroundStyle(.secondary)
      .padding(.horizontal, 14)
      .frame(minHeight: 44)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .opacity(acts.isEmpty ? 0 : 1)
    .disabled(acts.isEmpty)
    .accessibilityHidden(acts.isEmpty)
    .accessibilityLabel(
      "\(refused.isEmpty ? "Refuse" : "Undo refusing") \(acts.map(\.name).formatted(.list(type: .and)))"
    )
    .accessibilityIdentifier("detail-refuse-suggested")
  }

  /// Sends what the tap already shows. An answer the service refuses goes back to how it was, and
  /// the page says why.
  private func send(
    _ decisions: [String: AutoTagDecision], undoing earlier: [String: AutoTagDecision?]
  ) {
    let shown = answers
    Task {
      guard await !model.decideTags(set.id, decisions) else { return }
      for (id, answer) in earlier where answers[id] == shown[id] { answers[id] = answer }
    }
  }
}

/// Every tag of one Set by facet, with the Person's own, and the place to take a wrong one off.
private struct AllSetTags: View {
  @Bindable var model: AppModel
  let setId: String
  @State private var isEditingOwn = false
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Group {
        if let set = model.savedSet(setId) { list(set) }
      }
      .navigationTitle("Tags")
      .toolbarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() }
            .tint(Color.orbis.tint)
            .accessibilityIdentifier("all-tags-done")
        }
      }
    }
    .setChangeStatus(model)
    .presentationDetents([.medium, .large])
    .presentationBackground(Color.orbis.paperRaised)
  }

  private func list(_ set: SavedSet) -> some View {
    List {
      // First, because these wait for an answer.
      if let suggested = model.suggestedTags[set.id], !suggested.isEmpty {
        Section("Suggested") {
          ForEach(AutoTagFacet.allCases, id: \.self) { facet in
            ForEach(suggested.filter { $0.facet == facet }) { tag in suggestion(tag, on: set) }
          }
        }
      }
      ForEach(AutoTagFacet.allCases, id: \.self) { facet in
        let tags = set.autoTags.filter { $0.facet == facet }
        if !tags.isEmpty {
          Section(facet.title) {
            ForEach(tags) { tag in row(tag, on: set) }
          }
        }
      }
      Section("Yours") {
        ForEach(set.tags, id: \.self) { tag in
          Button(tag) { leave { model.showTag(tag) } }
            .foregroundStyle(.primary)
        }
        Button(set.tags.isEmpty ? "Add Tags" : "Edit Tags") { isEditingOwn = true }
          .accessibilityIdentifier("all-tags-edit")
      }
    }
    .sheet(isPresented: $isEditingOwn) {
      TagSheet(tags: set.tags, suggestions: model.availableTags) { tags in
        Task { await model.replaceTags(set.id, with: tags) }
      }
    }
  }

  private func row(_ tag: AutoTag, on set: SavedSet) -> some View {
    Button(SetPresentation.tagLabel(tag, on: set)) { leave { model.showAutoTags([tag]) } }
      .foregroundStyle(.primary)
      .accessibilityHint("Shows the Library filtered by it")
      .accessibilityIdentifier("all-tags-\(tag.id)")
      .swipeActions(edge: .trailing) {
        // The tempo is measured, so there is nothing to refuse.
        if tag.facet != .tempo, model.mayDecide(on: tag) {
          Button("Wrong", systemImage: "xmark", role: .destructive) {
            Task { _ = await model.decideTags(set.id, [tag.id: .rejected]) }
          }
        }
      }
  }

  private func suggestion(_ tag: AutoTag, on set: SavedSet) -> some View {
    Button {
      Task { _ = await model.decideTags(set.id, [tag.id: .accepted]) }
    } label: {
      LabeledContent {
        Image(systemName: "plus").fontWeight(.semibold)
      } label: {
        Text(tag.name)
        Text(tag.facet.title)
      }
      .contentShape(.rect)
    }
    .foregroundStyle(.primary)
    .accessibilityLabel("\(tag.facet.title), \(tag.name)")
    .accessibilityHint("Adds it to this Set")
    .accessibilityIdentifier("all-suggested-\(tag.id)")
    .swipeActions(edge: .trailing) {
      Button("Wrong", systemImage: "xmark", role: .destructive) {
        Task { _ = await model.decideTags(set.id, [tag.id: .rejected]) }
      }
    }
  }

  private func leave(_ show: () -> Void) {
    dismiss()
    show()
  }
}
