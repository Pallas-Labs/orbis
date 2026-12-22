import OrbisDesign
import OrbisKit
import SwiftUI

/// "What does Mira Vale play?" Every tag is a button to strike out, then one answer for the rest.
struct FactsView: View {
  private let app: AppModel
  @State private var model: FactsModel

  init(app: AppModel) {
    self.app = app
    _model = State(initialValue: FactsModel(app: app))
  }

  var body: some View {
    Group {
      switch model.questions {
      case .idle, .loading:
        LoadingState()
      case .failed(let failure):
        UnavailableState(failure: failure, context: "loading what to check") {
          Task { await model.load() }
        }
      case .loaded(let questions):
        if let question = questions.first {
          FactQuestion(
            question: question, artwork: artwork(of: question.subject), failure: model.failure,
            answer: { wrong in Task { await model.answer(question, wrong: wrong) } },
            skip: { model.skip(question) }
          )
          .id(question)
        } else {
          ContentUnavailableView(
            "Nothing to Check", systemImage: "checkmark.circle",
            description: Text("Orbis asks again when it learns about more artists.")
          )
          .accessibilityIdentifier("facts-done")
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.orbis.paper)
    .toolbarTitleDisplayMode(.inline)
    .task { await model.load() }
  }

  /// Three of the subject's Sets, as a reminder of who they are.
  private func artwork(of subject: AutoTagFact.Subject) -> [URL?] {
    guard case .loaded(let sets) = app.library else { return [] }
    return sets.lazy.filter { $0.autoTags.contains { $0.id == subject.id } }
      .prefix(3).map { $0.artworkUrl.flatMap(URL.init(string:)) }
  }
}

private struct FactQuestion: View {
  let question: FactsModel.Question
  let artwork: [URL?]
  let failure: OrbisFailure?
  let answer: (Set<String>) -> Void
  let skip: () -> Void
  @State private var wrong: Set<String> = []

  var body: some View {
    ScrollView {
      VStack(spacing: 14) {
        SleeveFan(
          seed: question.subject.name, artwork: artwork,
          category: SetPresentation.category(for: question.subject.name), width: 150
        )
        .padding(.vertical, 28)
        Text("What does \(question.subject.name) play?")
          .font(.orbis.title)
          .multilineTextAlignment(.center)
          .accessibilityAddTraits(.isHeader)
          .accessibilityIdentifier("facts-question")
        Text("Tap anything that’s wrong.")
          .foregroundStyle(.secondary)
        ChipFlow(spacing: 8, alignment: .center) {
          ForEach(question.facts, id: \.name) { fact in tag(fact.name) }
        }
        if let failure {
          Text(failure.message)
            .font(.orbis.detail)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .accessibilityIdentifier("facts-error")
        }
      }
      .padding()
    }
    .safeAreaInset(edge: .bottom) {
      VStack(spacing: 4) {
        Button {
          answer(wrong)
        } label: {
          Text(wrong.count == question.facts.count ? "None of These" : "Looks Right")
            .fontWeight(.semibold)
            .frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .tint(Color.orbis.tint)
        .accessibilityIdentifier("facts-right")
        Button(action: skip) {
          Text("Not Sure")
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("facts-skip")
      }
      .padding()
    }
  }

  private func tag(_ name: String) -> some View {
    let isWrong = wrong.contains(name)
    return Button {
      wrong.formSymmetricDifference([name])
    } label: {
      TagCapsule(name, look: isWrong ? .refused : .plain)
    }
    .buttonStyle(.plain)
    .accessibilityValue(isWrong ? "Wrong" : "Right")
    .accessibilityHint(isWrong ? "Marks it right" : "Marks it wrong")
    .accessibilityIdentifier("facts-tag-\(name)")
  }
}
