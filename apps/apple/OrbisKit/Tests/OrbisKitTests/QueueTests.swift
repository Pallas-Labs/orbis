import Foundation
import OrbisKitTesting
import XCTest

@testable import OrbisKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// The Listening Queue is what makes playback shared state: playing makes a Set active on the
/// service, and the queue that comes back is what the app shows. These tests assert the request
/// each action makes and the state that follows it, with no player and no simulator.
@MainActor
final class QueueTests: XCTestCase {
  /// Every request a store made, in order. `StubProtocol` keeps only the last one, and the order
  /// matters to a test that finishes a Set and watches what starts next.
  final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ request: URLRequest) {
      lock.withLock {
        entries.append("\(request.httpMethod ?? "") \(request.url?.path ?? "")")
      }
    }

    var all: [String] { lock.withLock { entries } }
  }

  private nonisolated static func set(id: String, position: Int = 0) -> String {
    """
    {"id":"\(id)","url":"https://www.youtube.com/watch?v=\(id)abcdefg","title":"Set \(id)",
    "source":"youtube","tags":[],"createdAt":"2026-01-01T00:00:00.000Z","creator":null,
    "artworkUrl":null,"durationSeconds":5400,"metadataState":"enriched",
    "downloadState":"ready","playlistIds":[],"playbackPositionSeconds":\(position),
    "listenCount":0,"finishCount":0,"lastListenedAt":null}
    """
  }

  private nonisolated static func queueBody(active: String?, entries: [String]) -> String {
    let activeJson = active.map { "\"\($0)\"" } ?? "null"
    return "{\"queue\":{\"activeSetId\":\(activeJson),\"entries\":[\(entries.joined(separator: ","))]}}"
  }

  /// The JSON a request carried, as fields, because `JSONEncoder` decides the order of keys and a
  /// test that compares raw text is testing the encoder rather than the request. Without the turn of
  /// a play, which `testEachPlayCarriesTheNextNumberOfItsLaunch` reads.
  private func body(_ data: Data?) -> [String: String] {
    guard let data,
      var fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return [:] }
    fields["play"] = nil
    return fields as? [String: String] ?? [:]
  }

  private func client(
    log: RequestLog? = nil,
    holding: @Sendable @escaping (URLRequest) -> TimeInterval = { _ in 0 },
    responder: @Sendable @escaping (URLRequest) -> (Int, String)
  ) throws -> OrbisClient {
    OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")),
      token: "token",
      session: StubProtocol.session(
        responder: { request in
          log?.record(request)
          return responder(request)
        }, holding: holding))
  }

  private let signedIn: @MainActor () -> String? = { "token" }

  private func loaded(_ store: ListeningQueueStore) -> ListeningQueue? {
    guard case .loaded(let queue) = store.state else { return nil }
    return queue
  }

  func testPlayingASetMakesItTheActiveEntry() async throws {
    let client = try client { request in
      switch (request.httpMethod, request.url?.path) {
      case ("PUT", "/queue/active"):
        return (200, Self.queueBody(active: "a", entries: [Self.set(id: "a")]))
      default:
        return (200, "{}")
      }
    }
    let store = ListeningQueueStore()

    let outcome = await store.play("a", client: client, currentToken: signedIn)

    XCTAssertEqual(StubProtocol.lastRequest?.httpMethod, "PUT")
    XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/queue/active")
    XCTAssertEqual(body(StubProtocol.lastBody), ["setId": "a"])
    XCTAssertEqual(loaded(store)?.activeSetId, "a")
    XCTAssertEqual(loaded(store)?.entries.map(\.id), ["a"])
    guard case .applied(let queue) = outcome else { return XCTFail("\(outcome)") }
    XCTAssertEqual(queue.active?.id, "a")
  }

  func testPlayNextIsSentAsAnInsertAfterTheActiveSet() async throws {
    let client = try client { request in
      if request.url?.path == "/queue/entries" {
        return (
          201, Self.queueBody(active: "a", entries: [Self.set(id: "a"), Self.set(id: "b")])
        )
      }
      return (200, "{}")
    }
    let store = ListeningQueueStore()

    _ = await store.playNext("b", client: client, currentToken: signedIn)

    XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/queue/entries")
    XCTAssertEqual(body(StubProtocol.lastBody), ["placement": "next", "setId": "b"])
    XCTAssertEqual(loaded(store)?.entries.map(\.id), ["a", "b"])
    XCTAssertEqual(store.notice, "Plays next")
  }

  func testAddToQueueIsSentAsAnAppend() async throws {
    let client = try client { request in
      if request.url?.path == "/queue/entries" {
        return (
          201, Self.queueBody(active: "a", entries: [Self.set(id: "a"), Self.set(id: "b")])
        )
      }
      return (200, "{}")
    }
    let store = ListeningQueueStore()

    _ = await store.addToEnd("b", client: client, currentToken: signedIn)

    XCTAssertEqual(body(StubProtocol.lastBody), ["placement": "end", "setId": "b"])
    XCTAssertEqual(store.notice, "Added to the queue")
  }

  func testPlayingAPlaylistReplacesTheQueue() async throws {
    let client = try client { request in
      if request.url?.path == "/queue/playlist" {
        return (
          200, Self.queueBody(active: "a", entries: [Self.set(id: "a"), Self.set(id: "b")])
        )
      }
      return (200, "{}")
    }
    let store = ListeningQueueStore()

    _ = await store.playPlaylist("closing", client: client, currentToken: signedIn)

    XCTAssertEqual(StubProtocol.lastRequest?.httpMethod, "PUT")
    XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/queue/playlist")
    XCTAssertEqual(body(StubProtocol.lastBody), ["playlistId": "closing"])
    XCTAssertEqual(loaded(store)?.entries.map(\.id), ["a", "b"])
  }

  /// Shuffle asks the service for the whole Playlist in a random order in one request. Queueing
  /// the members one at a time behind `PUT /queue/active` kept the old queue around them.
  func testShufflingAPlaylistReplacesTheQueueInOneRequest() async throws {
    let log = RequestLog()
    let client = try client(log: log) { request in
      if request.url?.path == "/queue/playlist" {
        return (
          200,
          Self.queueBody(
            active: "c", entries: [Self.set(id: "c"), Self.set(id: "a"), Self.set(id: "b")])
        )
      }
      return (200, "{}")
    }
    let store = ListeningQueueStore()

    _ = await store.playPlaylist(
      "closing", shuffled: true, client: client, currentToken: signedIn)

    XCTAssertEqual(log.all.filter { $0.contains("/queue") }, ["PUT /queue/playlist"])
    XCTAssertEqual(body(StubProtocol.lastBody), ["order": "shuffled", "playlistId": "closing"])
    XCTAssertEqual(loaded(store)?.activeSetId, "c")
    XCTAssertEqual(loaded(store)?.entries.map(\.id), ["c", "a", "b"])
  }

  func testAPlaylistWithNothingPlayableLeavesTheQueueEmpty() async throws {
    let client = try client { request in
      if request.url?.path == "/queue/playlist" {
        return (200, Self.queueBody(active: nil, entries: []))
      }
      return (200, "{}")
    }
    let store = ListeningQueueStore()

    _ = await store.playPlaylist("empty", client: client, currentToken: signedIn)

    XCTAssertNil(loaded(store)?.activeSetId)
    XCTAssertEqual(loaded(store)?.text, "The queue is empty.")
  }

  func testARefusedQueueActionSaysWhatTheServiceSaid() async throws {
    let client = try client { _ in
      (400, #"{"message":"Only sets with audio can be added to the queue."}"#)
    }
    let store = ListeningQueueStore()

    let outcome = await store.playNext("d", client: client, currentToken: signedIn)

    XCTAssertEqual(
      outcome,
      .failed(.server(status: 400, message: "Only sets with audio can be added to the queue.")))
    XCTAssertNil(loaded(store), "a refusal changes nothing")
    XCTAssertNil(store.notice)
  }

  func testFinishingASetAdvancesTheQueue() async throws {
    let log = RequestLog()
    let client = try client(log: log) { request in
      switch (request.httpMethod, request.url?.path) {
      case ("POST", "/queue/completion"):
        return (200, Self.queueBody(active: "b", entries: [Self.set(id: "b")]))
      default:
        return (200, "{}")
      }
    }
    let store = ListeningQueueStore()

    let outcome = await store.finished("a", client: client, currentToken: signedIn)

    XCTAssertEqual(log.all, ["POST /queue/completion"])
    XCTAssertEqual(body(StubProtocol.lastBody), ["setId": "a"])
    guard case .applied(let queue) = outcome else { return XCTFail("\(outcome)") }
    XCTAssertEqual(queue.activeSetId, "b")
  }

  /// Answers handed out one at a time, the last one standing once the rest are used.
  final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [(Int, String)]

    init(_ answers: [(Int, String)]) { queue = answers }

    func next() -> (Int, String) {
      lock.withLock { queue.count > 1 ? queue.removeFirst() : queue[0] }
    }
  }

  private nonisolated static var nextQueue: (Int, String) {
    (200, queueBody(active: "b", entries: [set(id: "b")]))
  }

  /// A store whose completion meets `answers` in order, with the retry waits shortened: the
  /// order of the tries is what is tested, not the clock.
  private func finishing(
    log: RequestLog, answers: [(Int, String)]
  ) throws -> (ListeningQueueStore, OrbisClient) {
    let remaining = Answers(answers)
    let client = try client(log: log) { _ in remaining.next() }
    let store = ListeningQueueStore()
    store.completionWaits = [.milliseconds(1), .milliseconds(2), .milliseconds(4)]
    return (store, client)
  }

  func testACompletionRefusedWith503IsSentAgainAndTheQueueAdvances() async throws {
    let log = RequestLog()
    let (store, client) = try finishing(
      log: log, answers: [(503, #"{"message":"Try again."}"#), Self.nextQueue])

    let outcome = await store.finished("a", client: client, currentToken: signedIn)

    XCTAssertEqual(log.all, ["POST /queue/completion", "POST /queue/completion"])
    guard case .applied(let queue) = outcome else { return XCTFail("\(outcome)") }
    XCTAssertEqual(queue.activeSetId, "b")
    XCTAssertEqual(loaded(store)?.activeSetId, "b")
  }

  func testACompletionThatFailsFourTimesSaysSoAfterTheFourthRequest() async throws {
    let log = RequestLog()
    let failure = (503, #"{"message":"Try again."}"#)
    let (store, client) = try finishing(
      log: log, answers: [failure, failure, failure, failure, Self.nextQueue])

    let outcome = await store.finished("a", client: client, currentToken: signedIn)

    XCTAssertEqual(log.all.count, 4)
    XCTAssertEqual(outcome, .failed(.server(status: 503, message: "Try again.")))
    XCTAssertNil(loaded(store))
  }

  /// A store whose completion gets no answer `failures` times, then the next queue. Only the
  /// length of the waits is shortened, not their number.
  private func finishingUnanswered(
    failures: Int, with code: URLError.Code = .timedOut
  ) throws -> (ListeningQueueStore, OrbisClient) {
    var client = OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
      session: StubProtocol.session(
        failure: URLError(code), times: failures, then: Self.nextQueue.1))
    client.networkWait.interval = .milliseconds(1)
    let store = ListeningQueueStore()
    store.unansweredCompletionWaits = store.unansweredCompletionWaits.map { _ in .milliseconds(1) }
    return (store, client)
  }

  func testACompletionWithNoAnswerIsSentUpToEightTimes() async throws {
    let (store, client) = try finishingUnanswered(failures: 7)
    let saved = await store.finished("a", client: client, currentToken: signedIn)
    guard case .applied(let queue) = saved else { return XCTFail("\(saved)") }
    XCTAssertEqual(queue.activeSetId, "b")

    let (failing, unreachable) = try finishingUnanswered(failures: 8)
    let lost = await failing.finished("a", client: unreachable, currentToken: signedIn)
    XCTAssertEqual(lost, .failed(.unreachable))
  }

  func testATryWithNoNetworkIsNotCountedAndSendsTheLastPlaceAgain() async throws {
    for (code, failures, places) in [(URLError.Code.notConnectedToInternet, 20, 21), (.timedOut, 7, 1)] {
      let (store, client) = try finishingUnanswered(failures: failures, with: code)
      var reported = 0
      let saved = await store.finished(
        "a", client: client, currentToken: signedIn,
        after: {
          reported += 1
          return nil
        })
      guard case .applied = saved else { return XCTFail("\(code): \(saved)") }
      XCTAssertEqual(reported, places, "\(code)")
    }
  }

  func testTheTriesOfACompletionEndAtOneLimit() async throws {
    for (code, error) in [
      (URLError.Code.notConnectedToInternet, OrbisError.offline), (.timedOut, .unreachable),
    ] {
      let (store, client) = try finishingUnanswered(failures: .max, with: code)
      store.unansweredCompletionWaits = [.seconds(30), .seconds(30)]
      store.completionLimit = .milliseconds(100)
      let started = ContinuousClock.now
      let lost = await store.finished("a", client: client, currentToken: signedIn)
      XCTAssertEqual(lost, .failed(error))
      XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(100))
      XCTAssertLessThan(ContinuousClock.now - started, .seconds(10))
    }
  }

  func testACompletionWithNoNetworkDoesNotHoldUpTheNextChange() async throws {
    var (store, client) = try finishingUnanswered(failures: 1, with: .notConnectedToInternet)
    client.networkWait.interval = .seconds(30)
    let finishing = Task { [store, client] in
      await store.finished("a", client: client, currentToken: signedIn)
    }
    while StubProtocol.lastRequest == nil { await Task.yield() }

    let started = ContinuousClock.now
    let added = await store.addToEnd("b", client: client, currentToken: signedIn)
    guard case .applied = added else { return XCTFail("\(added)") }
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(10))

    finishing.cancel()
    let ended = await finishing.value
    XCTAssertEqual(ended, .superseded)
  }

  func testAnotherSetOrASignOutEndsTheTriesOfACompletionWithNoAnswer() async throws {
    // Each case ends while the first try is out, so a second one would be answered and applied.
    let (store, client) = try finishingUnanswered(failures: 1)
    var asked = 0
    let replaced = await store.finished(
      "a", client: client, currentToken: signedIn,
      isCurrent: {
        asked += 1
        return asked == 1
      })
    XCTAssertEqual(replaced, .superseded)

    let (signedOut, oldClient) = try finishingUnanswered(failures: 1)
    var isSignedIn = true
    let ended = await signedOut.finished(
      "a", client: oldClient, currentToken: { isSignedIn ? "token" : nil },
      isCurrent: {
        defer { isSignedIn = false }
        return true
      })
    XCTAssertEqual(ended, .superseded)
  }

  func testACompletionRefusedWith404IsSentOnce() async throws {
    let log = RequestLog()
    let (store, client) = try finishing(
      log: log, answers: [(404, #"{"message":"No such set."}"#), Self.nextQueue])

    let outcome = await store.finished("a", client: client, currentToken: signedIn)

    XCTAssertEqual(log.all, ["POST /queue/completion"])
    XCTAssertEqual(outcome, .failed(.server(status: 404, message: "No such set.")))
  }

  /// A completion that failed is not sent again once the person played something else.
  func testACompletionIsNotSentAgainOnceThePersonPlayedSomethingElse() async throws {
    let log = RequestLog()
    let (store, client) = try finishing(
      log: log, answers: [(503, #"{"message":"Try again."}"#), Self.nextQueue])
    final class Tries: @unchecked Sendable { var count = 0 }
    let tries = Tries()

    let outcome = await store.finished(
      "a", client: client, currentToken: signedIn,
      isCurrent: {
        tries.count += 1
        return tries.count == 1
      })

    XCTAssertEqual(log.all, ["POST /queue/completion"])
    XCTAssertEqual(outcome, .superseded)
  }

  /// A play the person already replaced never reaches the service.
  func testAMutationTheCallerReplacedIsNotSent() async throws {
    let log = RequestLog()
    let client = try client(log: log) { _ in
      (200, Self.queueBody(active: "a", entries: [Self.set(id: "a")]))
    }
    let store = ListeningQueueStore()

    let played = await store.play("a", client: client, currentToken: signedIn) { false }
    let replaced = await store.playPlaylist(
      "closing", client: client, currentToken: signedIn, isCurrent: { false })
    let finished = await store.finished(
      "a", client: client, currentToken: signedIn, isCurrent: { false })

    XCTAssertEqual(log.all, [])
    XCTAssertEqual([played, replaced, finished], [.superseded, .superseded, .superseded])
    XCTAssertNil(loaded(store))
  }

  /// A play whose answer is slow is cancelled by the next one, which goes out at once and wins.
  func testAPlayDoesNotWaitForTheOneItReplaces() async throws {
    let log = RequestLog()
    let client = try client(
      log: log, holding: { $0.url?.path == "/queue/playlist" ? 5 : 0 },
      responder: { request in
        let id = request.url?.path == "/queue/playlist" ? "slow" : "b"
        return (200, Self.queueBody(active: id, entries: [Self.set(id: id)]))
      })
    let store = ListeningQueueStore()
    let slow = Task {
      await store.playPlaylist("closing", client: client, currentToken: signedIn)
    }
    while log.all.isEmpty { await Task.yield() }

    let tapped = ContinuousClock.now
    let outcome = await store.play("b", client: client, currentToken: signedIn)
    let wait = ContinuousClock.now - tapped
    let replaced = await slow.value

    XCTAssertLessThan(wait, .seconds(2), "the second play waited for the first")
    XCTAssertEqual(log.all, ["PUT /queue/playlist", "PUT /queue/active"])
    guard case .applied = outcome else { return XCTFail("\(outcome)") }
    XCTAssertEqual(replaced, .superseded)
    XCTAssertEqual(loaded(store)?.activeSetId, "b")
  }

  /// The Sets a filtered list plays are a play like any other: the next filter's cancels them.
  func testAFilteredListsPlayDoesNotWaitForTheOneItReplaces() async throws {
    let log = RequestLog()
    let isSlow = { @Sendable (request: URLRequest) in
      request.httpBody.map { String(decoding: $0, as: UTF8.self).contains("slow") } ?? false
    }
    let client = try client(
      log: log, holding: { isSlow($0) ? 5 : 0 },
      responder: { request in
        let id = isSlow(request) ? "slow" : "b"
        return (200, Self.queueBody(active: id, entries: [Self.set(id: id)]))
      })
    let store = ListeningQueueStore()
    let slow = Task { await store.playSets(["slow"], client: client, currentToken: signedIn) }
    while log.all.isEmpty { await Task.yield() }

    let tapped = ContinuousClock.now
    let outcome = await store.playSets(["b"], client: client, currentToken: signedIn)
    let wait = ContinuousClock.now - tapped

    XCTAssertLessThan(wait, .seconds(2), "the second play waited for the first")
    guard case .applied = outcome else { return XCTFail("\(outcome)") }
    let replaced = await slow.value
    XCTAssertEqual(replaced, .superseded)
    XCTAssertEqual(loaded(store)?.activeSetId, "b")
  }

  /// A cancelled play may still reach the service, and after the newer one. The service knows it by
  /// its number, so each kind of play carries the next one of the same launch (PAL-4358).
  func testEachPlayCarriesTheNextNumberOfItsLaunch() async throws {
    let client = try client { _ in (200, Self.queueBody(active: nil, entries: [])) }
    let store = ListeningQueueStore()
    var turns: [[String: Any]] = []
    func note() throws {
      let fields = try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody))
      turns.append(try XCTUnwrap((fields as? [String: Any])?["play"] as? [String: Any]))
    }
    _ = await store.play("a", client: client, currentToken: signedIn)
    try note()
    _ = await store.playPlaylist("p", client: client, currentToken: signedIn)
    try note()
    _ = await store.playCollection("c", client: client, currentToken: signedIn)
    try note()
    _ = await store.playSets(["a"], client: client, currentToken: signedIn)
    try note()
    _ = await store.playHeavyRotation(.month, client: client, currentToken: signedIn)
    try note()
    XCTAssertEqual(turns.compactMap { $0["number"] as? Int }, [1, 2, 3, 4, 5])
    XCTAssertEqual(Set(turns.compactMap { $0["run"] as? String }).count, 1)

    _ = await store.addToEnd("a", client: client, currentToken: signedIn)
    XCTAssertEqual(body(StubProtocol.lastBody), ["setId": "a", "placement": "end"])

    let next = ListeningQueueStore()
    _ = await next.play("a", client: client, currentToken: signedIn)
    try note()
    XCTAssertEqual(turns.last?["number"] as? Int, 1)
    XCTAssertNotEqual(turns.last?["run"] as? String, turns.first?["run"] as? String)
  }

  /// A finished Set's Listen counts, so a play waits for its completion instead of cancelling it.
  func testAPlayLetsACompletionFinishFirst() async throws {
    let log = RequestLog()
    let client = try client(
      log: log, holding: { $0.url?.path == "/queue/completion" ? 0.3 : 0 },
      responder: { _ in (200, Self.queueBody(active: "b", entries: [Self.set(id: "b")])) })
    let store = ListeningQueueStore()
    let finished = Task { await store.finished("a", client: client, currentToken: signedIn) }
    while log.all.isEmpty { await Task.yield() }

    _ = await store.play("b", client: client, currentToken: signedIn)

    guard case .applied = await finished.value else { return XCTFail("the completion was cut") }
    XCTAssertEqual(log.all, ["POST /queue/completion", "PUT /queue/active"])
  }

  /// The queue moves on as the service's own `completed` does, before the service has answered.
  func testTheQueueMovesPastAnEndedSetBeforeTheServiceAnswers() async throws {
    let entries = ["z", "a", "b", "c"].map { Self.set(id: $0) }
    let client = try client { _ in (200, Self.queueBody(active: "a", entries: entries)) }
    let store = ListeningQueueStore()
    XCTAssertNil(store.advance(past: "a"), "no queue is known")
    await store.load(from: client)

    let next = store.advance(past: "a")
    XCTAssertEqual(next?.activeSetId, "b")
    XCTAssertEqual(next?.entries.map(\.id), ["z", "b", "c"])
    XCTAssertEqual(loaded(store), next)

    XCTAssertEqual(store.advance(past: "c"), next, "only the end of the active Set counts")
    _ = store.advance(past: "b")
    XCTAssertNil(store.advance(past: "c"), "nothing follows the last Set")
    XCTAssertEqual(loaded(store)?.activeSetId, "c")
  }

  /// Until the ends land, the service's queue still starts with the Sets that ended.
  func testAQueueReadWhileEndsAreHeldShowsWhatFollowsThem() async throws {
    let client = try client { _ in
      (200, Self.queueBody(active: "a", entries: ["a", "b", "c"].map { Self.set(id: $0) }))
    }
    let store = ListeningQueueStore()
    store.endedSets = ["a", "b"]
    await store.load(from: client)
    XCTAssertEqual(loaded(store)?.activeSetId, "c")
    XCTAssertEqual(loaded(store)?.entries.map(\.id), ["c"])
    _ = await store.addToEnd("c", client: client, currentToken: signedIn)
    XCTAssertEqual(loaded(store)?.activeSetId, "c", "the answer to an action shows it too")

    store.endedSets = ["b"]
    await store.load(from: client)
    XCTAssertEqual(loaded(store)?.activeSetId, "a", "the end of a Set that is not active changes nothing")
  }

  /// Held ends reach the service before a play, or never: they no longer count after it.
  func testHeldEndsGoOutBeforeAPlay() async throws {
    let log = RequestLog()
    let client = try client(log: log) { _ in
      (200, Self.queueBody(active: "b", entries: [Self.set(id: "b")]))
    }
    let store = ListeningQueueStore()
    store.sendEnds = { try await client.reportCompletion("a") }
    _ = await store.play("b", client: client, currentToken: signedIn)
    XCTAssertEqual(log.all, ["PUT /queue/active"], "there was no end to send")

    store.endedSets = ["a"]
    _ = await store.play("b", client: client, currentToken: signedIn)
    XCTAssertEqual(
      log.all, ["PUT /queue/active", "POST /queue/completion", "PUT /queue/active"])
  }

  /// The Set that ended is played again while its end is held: the end is void, and the answer to the
  /// play is shown as it came.
  func testAPlayOfTheSetWhoseEndIsHeldShowsThatSet() async throws {
    let client = try client { _ in
      (200, Self.queueBody(active: "a", entries: ["a", "b"].map { Self.set(id: $0) }))
    }
    let store = ListeningQueueStore()
    store.endedSets = ["a"]
    store.sendEnds = { throw OrbisError.unreachable }
    var voided = 0
    store.onEndsVoid = { voided += 1 }

    _ = await store.play("a", client: client, currentToken: signedIn)
    XCTAssertEqual(loaded(store)?.activeSetId, "a")
    XCTAssertEqual(loaded(store)?.entries.map(\.id), ["a", "b"])
    XCTAssertEqual(store.endedSets, [])
    XCTAssertEqual(voided, 1)
  }

  /// A person's tap comes before a count, also when the end was already on its way.
  func testAPlayDoesNotWaitLongForAnEndWithNoAnswer() async throws {
    for isOnItsWay in [true, false] {
      let log = RequestLog()
      let client = try client(
        log: log, holding: { $0.url?.path == "/queue/completion" ? 5 : 0 },
        responder: { _ in (200, Self.queueBody(active: "b", entries: [Self.set(id: "b")])) })
      let store = ListeningQueueStore()
      store.endsBeforePlay = .milliseconds(200)
      store.sendEnds = { try await client.reportCompletion("a") }
      let finished = Task {
        isOnItsWay
          ? await store.finished("a", client: client, currentToken: signedIn) : .superseded
      }
      if isOnItsWay { while log.all.isEmpty { await Task.yield() } } else { store.endedSets = ["a"] }

      let tapped = ContinuousClock.now
      let outcome = await store.play("b", client: client, currentToken: signedIn)
      XCTAssertLessThan(ContinuousClock.now - tapped, .seconds(2), "the tap waited for the end")
      guard case .applied = outcome else { return XCTFail("\(outcome)") }
      XCTAssertEqual(log.all, ["POST /queue/completion", "PUT /queue/active"])
      let ended = await finished.value
      XCTAssertEqual(ended, .superseded)
    }
  }

  /// An earlier end that got no answer keeps the later one back, and both go again.
  func testAnEarlierEndGoesOutBeforeEachTryOfALaterOne() async throws {
    let log = RequestLog()
    let (store, client) = try finishing(log: log, answers: [Self.nextQueue])
    var tries = 0
    let outcome = await store.finished(
      "b", client: client, currentToken: signedIn,
      sendEarlier: {
        tries += 1
        if tries == 1 { throw OrbisError.server(status: 503, message: "Try again.") }
      })
    guard case .applied = outcome else { return XCTFail("\(outcome)") }
    XCTAssertEqual(tries, 2)
    XCTAssertEqual(log.all, ["POST /queue/completion"])
  }

  func testTheQueueIsReadWithAGet() async throws {
    let client = try client { _ in
      (200, Self.queueBody(active: "a", entries: [Self.set(id: "a"), Self.set(id: "b")]))
    }
    let store = ListeningQueueStore()

    await store.load(from: client)

    XCTAssertEqual(StubProtocol.lastRequest?.httpMethod, "GET")
    XCTAssertEqual(StubProtocol.lastRequest?.url?.path, "/queue")
    XCTAssertEqual(loaded(store)?.text, "> a  Set a\n  b  Set b")
  }

  func testAFailedReadKeepsItsReasonAndTheAddress() async throws {
    let client = try client { _ in (500, #"{"message":"Broken."}"#) }
    let store = ListeningQueueStore()

    await store.load(from: client)

    XCTAssertEqual(
      store.state,
      .failed(.server(status: 500, message: "Broken."), address: client.address))
  }

  func testAReadCancelledByLeavingTheAppKeepsTheQueueOnShow() async throws {
    let good = try client { _ in (200, Self.queueBody(active: "a", entries: [Self.set(id: "a")])) }
    let store = ListeningQueueStore()
    await store.load(from: good)

    let cancelled = OrbisClient(
      address: good.address, token: "token",
      session: StubProtocol.session(failure: URLError(.cancelled)))
    await store.load(from: cancelled)

    XCTAssertEqual(loaded(store)?.activeSetId, "a")
  }

  func testResettingClearsTheQueueAndItsNotice() async throws {
    let client = try client { _ in
      (200, Self.queueBody(active: "a", entries: [Self.set(id: "a")]))
    }
    let store = ListeningQueueStore()
    _ = await store.playNext("a", client: client, currentToken: signedIn)
    XCTAssertNotNil(loaded(store))
    XCTAssertNotNil(store.notice)

    store.reset()

    XCTAssertEqual(store.state, .idle, "the queue belonged to the service that was forgotten")
    XCTAssertNil(store.notice)
  }

  /// Two mutations asked back to back run in the order asked: the service sees the first request
  /// finish before the second starts, and only the second, the newer, may publish its answer.
  func testMutationsRunOneAtATimeAndOnlyTheNewestPublishes() async throws {
    let log = RequestLog()
    let client = try client(log: log) { request in
      switch request.url?.path {
      case "/queue/active":
        return (200, Self.queueBody(active: "a", entries: [Self.set(id: "a")]))
      default:
        return (
          201, Self.queueBody(active: "a", entries: [Self.set(id: "a"), Self.set(id: "b")])
        )
      }
    }
    let store = ListeningQueueStore()

    let first = store.submit(currentToken: signedIn) { try await client.playSet("a") }
    let second = store.submit(currentToken: signedIn) {
      try await client.queueSet("b", placement: .end)
    }
    let firstAnswer = try await first.request.value
    let secondAnswer = try await second.request.value

    XCTAssertEqual(log.all, ["PUT /queue/active", "POST /queue/entries"])
    XCTAssertFalse(store.publish(firstAnswer, revision: first.revision), "the newer one owns it")
    XCTAssertNil(loaded(store))
    XCTAssertTrue(store.publish(secondAnswer, revision: second.revision))
    XCTAssertEqual(loaded(store)?.entries.map(\.id), ["a", "b"])
  }

  /// A key forgotten between the ask and the send must not reach the service: a device that
  /// signed out sends nothing with the old key.
  func testAMutationIsNotSentOnceTheDeviceSignedOut() async throws {
    let log = RequestLog()
    let client = try client(log: log) { _ in (200, "{}") }
    let store = ListeningQueueStore()
    final class Key: @unchecked Sendable { var token: String? = "token" }
    let key = Key()

    let reading: @MainActor () -> String? = { key.token }
    let submission = store.submit(currentToken: reading) { try await client.playSet("a") }
    key.token = nil

    do {
      _ = try await submission.request.value
      XCTFail("the request should not have been sent")
    } catch is CancellationError {
    }
    XCTAssertEqual(log.all, [])
  }

  /// Signing out ends every request in flight: an answer that arrives afterwards is not published.
  func testAnAnswerThatArrivesAfterSigningOutIsNotPublished() async throws {
    let client = try client { _ in
      (200, Self.queueBody(active: "a", entries: [Self.set(id: "a")]))
    }
    let store = ListeningQueueStore()
    let submission = store.submit(currentToken: signedIn) { try await client.playSet("a") }

    store.reset()
    let answer = try await submission.request.value

    XCTAssertFalse(store.publish(answer, revision: submission.revision))
    XCTAssertEqual(store.state, .idle)
  }
}
