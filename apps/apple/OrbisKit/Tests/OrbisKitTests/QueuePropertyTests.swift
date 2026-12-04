import Foundation
import OrbisKitTesting
import Testing

@testable import OrbisKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Property tests for the Listening Queue store. Each property runs one case per seed from a
/// fixed range, so a failure names the seed that reproduces it on any machine.
///
/// Ways it could fail:
/// - An answer to an older queue action, or one that arrives after sign-out, is shown over the
///   answer to a newer action, so the queue jumps back (8d10d06c).
/// - A completion refused with a 4xx is sent again, one that got a 429 or a 5xx is not, or the
///   tries go past the last wait (PAL-2137).
/// - A completion's outcome is not the answer to its last try.
///
/// The suite runs serialized: the completion property answers through `StubProtocol`, whose
/// stub is shared by every test in the process.
@MainActor
@Suite(.serialized)
struct QueuePropertyTests {
  /// SplitMix64: a small generator whose sequence is fixed by its seed on every platform.
  struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var mixed = state
      mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
      mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
      return mixed ^ (mixed >> 31)
    }
  }

  static let seeds: ClosedRange<UInt64> = 1...200

  nonisolated static func setJSON(_ id: String) -> String {
    """
    {"id":"\(id)","url":"https://www.youtube.com/watch?v=\(id)abcdefg","title":"Set \(id)",
    "source":"youtube","tags":[],"createdAt":"2026-01-01T00:00:00.000Z","creator":null,
    "artworkUrl":null,"durationSeconds":5400,"metadataState":"enriched",
    "downloadState":"ready","playlistIds":[],"playbackPositionSeconds":0,
    "listenCount":0,"finishCount":0,"lastListenedAt":null}
    """
  }

  nonisolated static func queueJSON(active: String) -> String {
    "{\"queue\":{\"activeSetId\":\"\(active)\",\"entries\":[\(setJSON(active))]}}"
  }

  static func queue(active: String) throws -> ListeningQueue {
    try JSONDecoder().decode(QueueResponse.self, from: Data(queueJSON(active: active).utf8)).queue
  }

  // MARK: - Stale answers

  /// One step of a run: ask for a queue action, or sign out, which ends every action in flight.
  enum Step { case submit, signOut }

  /// Submits actions and sign-outs in a random order, then hands every answer to `publish` in a
  /// random order. Only the newest action's answer shows, and only when no sign-out came after it.
  @Test func onlyTheNewestActionsAnswerIsShown() async throws {
    for seed in Self.seeds {
      var random = SeededGenerator(seed: seed)
      let steps = (0..<Int.random(in: 1...8, using: &random)).map { _ in
        Int.random(in: 0..<5, using: &random) == 0 ? Step.signOut : Step.submit
      }
      let store = ListeningQueueStore()
      var submissions: [(index: Int, submission: ListeningQueueStore.Submission<ListeningQueue>)] =
        []
      for (index, step) in steps.enumerated() {
        switch step {
        case .signOut:
          store.invalidate()
        case .submit:
          let answer = try Self.queue(active: "s\(index)")
          submissions.append(
            (index, store.submit(currentToken: { "token" }) { answer }))
        }
      }
      var published: [Int] = []
      for (index, submission) in submissions.shuffled(using: &random) {
        let answer = try await submission.request.value
        if store.publish(answer, revision: submission.revision) { published.append(index) }
      }

      let lastSignOut = steps.lastIndex(of: .signOut) ?? -1
      let shows = steps.lastIndex(of: .submit).flatMap { $0 > lastSignOut ? $0 : nil }
      #expect(published == shows.map { [$0] } ?? [], "seed \(seed): \(steps)")
      let expected: QueueLoad = try shows.map { .loaded(try Self.queue(active: "s\($0)")) } ?? .idle
      #expect(store.state == expected, "seed \(seed): \(steps)")
    }
  }

  // MARK: - Completion retries

  /// Every request the store sent, in order.
  final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ request: URLRequest) {
      lock.withLock { entries.append("\(request.httpMethod ?? "") \(request.url?.path ?? "")") }
    }

    var all: [String] { lock.withLock { entries } }
  }

  /// Answers handed out in order, the last one standing once the rest are used.
  final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: [(Int, String)]

    init(_ answers: [(Int, String)]) { remaining = answers }

    func next() -> (Int, String) {
      lock.withLock { remaining.count > 1 ? remaining.removeFirst() : remaining[0] }
    }
  }

  static let statuses = [200, 400, 404, 409, 429, 500, 502, 503]

  static func mayOutlast(_ status: Int) -> Bool { status == 429 || status >= 500 }

  /// A completion meets a random run of answers. It is sent again only after a 429 or a 5xx,
  /// at most once for each wait, and its outcome is the answer to its last try.
  @Test func aCompletionIsSentAgainOnlyWhileTheServiceMayRecover() async throws {
    for seed in Self.seeds {
      var random = SeededGenerator(seed: seed)
      let statuses = (0..<Int.random(in: 1...6, using: &random)).map { _ in
        Self.statuses.randomElement(using: &random) ?? 200
      }
      let log = RequestLog()
      let answers = Answers(
        statuses.map { status in
          status == 200 ? (200, Self.queueJSON(active: "b")) : (status, #"{"message":"No."}"#)
        })
      let client = OrbisClient(
        address: try #require(URL(string: "https://orbis.example.test")),
        token: "token",
        session: StubProtocol.session(responder: { request in
          log.record(request)
          return answers.next()
        }))
      let store = ListeningQueueStore()
      store.completionWaits = [.zero, .zero, .zero]

      let outcome = await store.finished("a", client: client, currentToken: { "token" })

      // The answer to attempt `n`: the run in order, then its last answer for every later one.
      let answer = { (attempt: Int) in statuses[min(attempt, statuses.count - 1)] }
      let allowed = store.completionWaits.count + 1
      let tries = (0..<allowed).first { !Self.mayOutlast(answer($0)) }.map { $0 + 1 } ?? allowed
      let last = answer(tries - 1)
      #expect(
        log.all == Array(repeating: "POST /queue/completion", count: tries),
        "seed \(seed): \(statuses)")
      let expected: QueueOutcome =
        last == 200
        ? .applied(try Self.queue(active: "b"))
        : .failed(.server(status: last, message: "No."))
      #expect(outcome == expected, "seed \(seed): \(statuses)")
    }
  }
}
