import OrbisDesign
import OrbisKit
import SwiftUI

/// What a Set is, in two lines of tags at most, and under them what it might also be. The rest is
/// one tap away, so the Tracklist still starts on the first screen.
struct SetTagLine: View {
  let model: AppModel
  let set: SavedSet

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
    OpenedTagLine(model: model, set: set).id(set.id)
  }
}

/// The tags of one open page, which decides once, when it opens, what stands here and how tall it
/// is: whatever arrives later must not move the Tracklist under a finger. A suggestion that comes
/// later waits for the next opening, an answered one keeps its place, where a second tap takes the
/// answer back, and a new tag takes only the lines that are already there.
private struct OpenedTagLine: View {
  @Bindable var model: AppModel
  let set: SavedSet
  @State private var opened: Opened
  @State private var answers: [String: AutoTagDecision] = [:]
  /// The suggestions answered on this page, whose answers here are newer than a page read earlier.
  @State private var answeredHere: Set<String> = []
  @State private var isShowingAll = false

  private static let spacing = 4.0

  /// What the device knew when the page opened.
  private struct Opened {
    let asked: [AutoTag]
    let tags: [AutoTag]
    let own: [String]
    let isTagged: Bool
    /// Whether the sheet holds suggestions that the page does not ask about.
    let hasMoreSuggested: Bool
  }

  init(model: AppModel, set: SavedSet) {
    self.model = model
    self.set = set
    let asked = model.leadSuggestions(of: set)
    let isTagged = SetTagLine.isShown(for: set)
    _opened = State(
      initialValue: Opened(
        asked: asked, tags: SetTagLine.lineTags(of: set), own: isTagged ? set.tags : [],
        isTagged: isTagged,
        hasMoreSuggested: (model.suggestedTags[set.id] ?? []).contains { tag in
          !asked.contains { $0.id == tag.id }
        }))
  }

  private var asked: [AutoTag] { opened.asked }

  var body: some View {
    VStack(spacing: 12) {
      if opened.isTagged || opened.hasMoreSuggested { applied }
      if !asked.isEmpty { suggestions }
    }
    .padding(.top, 12)
    // The page read may know of an answer given on another device.
    .onChange(of: model.suggestedTags[set.id]) {
      readAnswers(to: asked.filter { !answeredHere.contains($0.id) })
    }
    .sheet(isPresented: $isShowingAll, onDismiss: readAllAnswers) {
      AllSetTags(model: model, setId: set.id)
    }
  }

  private func readAllAnswers() { readAnswers(to: asked) }

  /// Takes over the answers given in the sheet or on another device.
  private func readAnswers(to tags: [AutoTag]) {
    let applied = Set((model.savedSet(set.id)?.autoTags ?? []).map(\.id))
    let refused = model.refusedTags[set.id] ?? []
    for tag in tags {
      answers[tag.id] =
        applied.contains(tag.id) ? .accepted : refused.contains(tag.id) ? .rejected : nil
    }
  }

  // MARK: What it is

  /// The tags as they are now, in the lines that those of the opening take.
  private var applied: some View {
    let askedIds = asked.map(\.id)
    let tags = SetTagLine.lineTags(of: set).filter { !askedIds.contains($0.id) }
    return TagLines(2, spacing: Self.spacing) {
      TagCapsule("•••")
      fitting(opened.tags, own: opened.own)
    }
    .hidden()
    .overlay(alignment: .top) {
      // Until Orbis has tagged the Set, the Person's own Tags have their section further down.
      fitting(tags, own: opened.isTagged ? set.tags : [])
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("detail-auto-tags")
  }

  /// As many tags as the height offered has room for, and the way to the rest.
  private func fitting(_ tags: [AutoTag], own: [String]) -> some View {
    ViewThatFits(in: .vertical) {
      ForEach((0...tags.count + own.count).reversed(), id: \.self) { shown in
        ChipFlow(spacing: Self.spacing, alignment: .center) {
          ForEach(tags.prefix(shown)) { tag in chip(tag) }
          ForEach(own.prefix(max(shown - tags.count, 0)), id: \.self) { tag in ownChip(tag) }
          allButton
        }
      }
    }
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
    answeredHere.formUnion(decisions.keys)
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
