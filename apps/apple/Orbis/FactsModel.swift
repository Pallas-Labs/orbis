import OrbisDesign
import OrbisKit
import SwiftUI

/// What Orbis believes the Library's artists and series play and nobody has checked, one of them
/// at a time.
@MainActor
@Observable
final class FactsModel {
  struct Question: Identifiable, Equatable {
    let subject: AutoTagFact.Subject
    let facts: [AutoTagFact]

    var id: String { subject.id }
  }

  private let app: AppModel
  private(set) var questions: Loadable<[Question]> = .idle
  /// Why the last answer did not reach the service. Its question is asked again.
  private(set) var failure: OrbisFailure?

  init(app: AppModel) { self.app = app }

  /// The facts about what each subject plays, in the service's order: most Sets first.
  static func questions(from facts: [AutoTagFact]) -> [Question] {
    let plays = facts.filter { $0.relation == .plays }
    let bySubject = Dictionary(grouping: plays, by: \.subject.id)
    var asked: Set<String> = []
    return plays.compactMap { fact in
      guard asked.insert(fact.subject.id).inserted else { return nil }
      return Question(subject: fact.subject, facts: bySubject[fact.subject.id] ?? [])
    }
  }

  func load() async {
    questions = .loading
    let list = await settingsRequest(
      app, { if let failure = $0 { self.questions = .failed(failure) } },
      { try await $0.autoTagFacts() })
    if let list { questions = .loaded(Self.questions(from: list.facts)) }
  }

  /// Leaves a question for another day.
  func skip(_ question: Question) { remove(question) }

  /// Moves on at once and sends the word on each fact. Those the service did not take are asked
  /// again next.
  func answer(_ question: Question, wrong: Set<String>) async {
    remove(question)
    failure = nil
    var left = question.facts
    while let fact = left.first {
      let sent: Void? = await settingsRequest(
        app, { if let failure = $0 { self.failure = failure } },
        { try await $0.checkAutoTagFact(fact, isRight: !wrong.contains(fact.name)) })
      guard sent != nil else {
        guard case .loaded(let others) = questions else { return }
        questions = .loaded([Question(subject: question.subject, facts: left)] + others)
        return
      }
      left.removeFirst()
    }
  }

  private func remove(_ question: Question) {
    guard case .loaded(let all) = questions else { return }
    questions = .loaded(all.filter { $0.id != question.id })
  }
}

extension FactsModel.Question: Hashable {
  func hash(into hasher: inout Hasher) { hasher.combine(id) }
}
