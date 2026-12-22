import Foundation
import Observation

/// What the app knows about the one Listening Queue. A queue request that never finished is
/// `idle`, and a failure keeps its reason and the address that was asked, so the queue screen can
/// say what went wrong and offer the retry where the answer belongs.
public enum QueueLoad: Equatable, Sendable {
  case idle
  case loaded(ListeningQueue)
  case failed(OrbisError, address: URL?)
}

/// How a queue action ended.
public enum QueueOutcome: Equatable, Sendable {
  /// The service applied the action and answered with this queue. It is the one on show unless
  /// a newer action was asked meanwhile, whose own answer follows it.
  case applied(ListeningQueue)
  /// A sign-out, a cancelled caller, or a caller that no longer wants the answer owns the queue
  /// now, so nothing changed here. Never shown to anyone.
  case superseded
  /// The service refused, or could not be reached. Nothing changed.
  case failed(OrbisError)
}

/// The Listening Queue's state and the rules that keep it true: the service's queue is the only
/// queue, so each answer replaces the one on show, and an answer that arrives after a newer
/// request began is dropped instead of published over it. Only the end of a Set moves the queue on
/// show ahead of the service (`advance(past:)`), until the answer to that end replaces it.
///
/// Mutations run one at a time, in the order they were asked. A play cancels the request of the
/// play it replaces, so a slow one never holds up the next. A refresh may overlap them, because it
/// only reads, but a refresh begun before a mutation never publishes after it. Signing out
/// ends every request still in flight. Nothing here knows about audio: the app starts and stops
/// playback from what a call answers.
@MainActor
@Observable
public final class ListeningQueueStore {
  public private(set) var state: QueueLoad = .idle {
    didSet { if case .loaded(let queue) = state { onLoaded?(queue) } }
  }
  /// Hears each queue the store shows, for the copy the app keeps on the device.
  @ObservationIgnored public var onLoaded: (@MainActor (ListeningQueue) -> Void)?
  /// The Sets that ended here and whose ends the service has not confirmed, the oldest first. Its
  /// queue still starts with them, so what the store shows of it is what follows them.
  @ObservationIgnored public var endedSets: [String] = []
  /// Sends the ends of `endedSets` and answers the service's queue after them.
  @ObservationIgnored public var sendEnds: (@MainActor () async throws -> ListeningQueue?)?
  /// Hears that a play landed, so the ends still held no longer count.
  @ObservationIgnored public var onEndsVoid: (@MainActor () -> Void)?
  /// How long a play waits for the ends before it. A person's tap comes before a count. A test
  /// shortens it.
  @ObservationIgnored public var endsBeforePlay = Duration.seconds(3)
  /// What the last queue action did, said where the action was taken.
  public var notice: String?

  /// Moves on at every refresh and every mutation, so a refresh that began first cannot publish.
  @ObservationIgnored private var readGeneration = 0
  /// Moves on at every mutation and at sign-out, so only the newest mutation's answer is published.
  @ObservationIgnored private var mutationRevision = 0
  @ObservationIgnored private var mutationChain: Task<Void, Never>?
  /// The newest play's request. Only the newest play counts, so the next one cancels it.
  @ObservationIgnored private var playRequest: Task<ListeningQueue, Error>?
  /// This launch, and how many plays it has made. A cancelled play may still reach the service, and
  /// after the newer one, so each says which it is.
  @ObservationIgnored private let playRun = UUID().uuidString
  @ObservationIgnored private var playNumber = 0
  /// By revision, how to cancel each request that carries the end of a Set.
  @ObservationIgnored private var endCuts: [Int: @Sendable () -> Void] = [:]

  public init() {}

  /// A mutation that was queued: wait for `request`, then publish what it answered with
  /// `publish(_:revision:)`.
  public struct Submission<Value: Sendable>: Sendable {
    public let request: Task<Value, Error>
    public let revision: Int
  }

  /// Queues `operation` behind the mutations already asked for. It runs only while `currentToken`
  /// still answers the key it answered when the mutation was queued, so a device that signed out,
  /// or in as someone else, in between never sends the request.
  public func submit<Value: Sendable>(
    currentToken: @escaping @MainActor () -> String?,
    _ operation: @escaping @MainActor () async throws -> Value
  ) -> Submission<Value> {
    readGeneration += 1
    mutationRevision += 1
    let preceding = mutationChain
    let token = currentToken()
    let request = Task { [weak self] in
      await preceding?.value
      try Task.checkCancellation()
      guard let self, let token, currentToken() == token else { throw CancellationError() }
      defer { self.readGeneration += 1 }
      return try await operation()
    }
    mutationChain = Task { _ = await request.result }
    return Submission(request: request, revision: mutationRevision)
  }

  /// Shows `queue` when nothing newer has been asked since `revision`. Reports whether it did.
  @discardableResult
  public func publish(_ queue: ListeningQueue, revision: Int) -> Bool {
    guard revision == mutationRevision else { return false }
    show(queue)
    return true
  }

  private func show(_ answer: ListeningQueue) {
    state = .loaded(endedSets.reduce(answer) { $0.past(ended: $1) })
  }

  /// The revision the latest mutation holds, for a caller that publishes on its own.
  public var revision: Int { mutationRevision }

  /// Ends every request still in flight: none of them publishes after this.
  public func invalidate() {
    readGeneration += 1
    mutationRevision += 1
  }

  /// The queue belonged to a service or a Person this device has forgotten.
  public func reset() {
    invalidate()
    state = .idle
    notice = nil
  }

  /// Shows the queue this device kept until the service answers. It only fills an empty store, and
  /// is never sent anywhere.
  public func showSaved(_ queue: ListeningQueue) {
    if state == .idle { state = .loaded(queue) }
  }

  /// A Set ended here, and the service does not know yet: shows the queue the service will answer
  /// with, and returns it. Nil, and nothing changes, when the queue on show does not say what plays
  /// next.
  public func advance(past id: String) -> ListeningQueue? {
    guard case .loaded(let queue) = state else { return nil }
    let next = queue.past(ended: id)
    guard next.active != nil else { return nil }
    readGeneration += 1
    state = .loaded(next)
    return next
  }

  /// One try for the ends the service has not confirmed. Answers its queue after them, or nil when
  /// there are none or one got no answer.
  public func sendHeldEnds(currentToken: @escaping @MainActor () -> String?) async -> ListeningQueue? {
    guard let ends = submitEnds(currentToken: currentToken) else { return nil }
    defer { endCuts[ends.revision] = nil }
    guard let queue = try? await ends.request.value else { return nil }
    publish(queue, revision: ends.revision)
    return queue
  }

  private func submitEnds(
    currentToken: @escaping @MainActor () -> String?
  ) -> Submission<ListeningQueue?>? {
    guard !endedSets.isEmpty, let sendEnds else { return nil }
    let ends = submit(currentToken: currentToken) { try await sendEnds() }
    endCuts[ends.revision] = { ends.request.cancel() }
    return ends
  }

  /// Cuts off the ends that a play has waited for long enough. Cancelled once the play is over.
  private func cutEnds(ifPlay isPlay: Bool) async {
    guard isPlay, (try? await Task.sleep(for: endsBeforePlay)) != nil else { return }
    for cut in endCuts.values { cut() }
  }

  /// Reads the one Listening Queue. A refresh that a newer request overtook publishes nothing,
  /// and one that fails, or is cancelled by leaving the app, keeps the queue already on show.
  public func load(from client: OrbisClient) async {
    readGeneration += 1
    let generation = readGeneration
    do {
      let loaded = try await client.listeningQueue()
      guard generation == readGeneration, !Task.isCancelled else { return }
      show(loaded)
    } catch {
      guard generation == readGeneration else { return }
      if case .loaded = state { return }
      let error = error as? OrbisError ?? .unreachable
      state = error == .cancelled ? .idle : .failed(error, address: client.address)
    }
  }

  // MARK: - Actions

  /// Makes a Set the active entry, so every device agrees on what is playing.
  ///
  /// `isCurrent` says whether the caller still wants the answer: the store sends nothing, and
  /// answers `.superseded`, once it says no, so a play the person already replaced never reaches
  /// the service.
  public func play(
    _ id: String, client: OrbisClient, currentToken: @escaping @MainActor () -> String?,
    isCurrent: @escaping @MainActor () -> Bool = { true }
  ) async -> QueueOutcome {
    await run(
      client: client, currentToken: currentToken, isCurrent: isCurrent, notice: nil, isPlay: true
    ) {
      try await $0.playSet(id, turn: $1)
    }
  }

  /// Puts a Set in the queue to play after the one playing now.
  public func playNext(
    _ id: String, client: OrbisClient, currentToken: @escaping @MainActor () -> String?
  ) async -> QueueOutcome {
    await add(id, placement: .next, notice: "Plays next", client: client, currentToken: currentToken)
  }

  /// Adds a Set to the end of the queue.
  public func addToEnd(
    _ id: String, client: OrbisClient, currentToken: @escaping @MainActor () -> String?
  ) async -> QueueOutcome {
    await add(
      id, placement: .end, notice: "Added to the queue", client: client, currentToken: currentToken)
  }

  /// Puts a Set in the queue at `placement`, and says `notice` where the action was taken.
  public func add(
    _ id: String, placement: QueuePlacement, notice: String, client: OrbisClient,
    currentToken: @escaping @MainActor () -> String?
  ) async -> QueueOutcome {
    await run(client: client, currentToken: currentToken, notice: notice) { client, _ in
      try await client.queueSet(id, placement: placement)
    }
  }

  /// Replaces the queue with a Playlist's playable members, in Playlist order or shuffled.
  public func playPlaylist(
    _ id: String, shuffled: Bool = false, client: OrbisClient,
    currentToken: @escaping @MainActor () -> String?,
    isCurrent: @escaping @MainActor () -> Bool = { true }
  ) async -> QueueOutcome {
    await run(
      client: client, currentToken: currentToken, isCurrent: isCurrent, notice: nil, isPlay: true
    ) {
      try await $0.playPlaylist(id, shuffled: shuffled, turn: $1)
    }
  }

  /// Replaces the queue with a saved Collection's Sets, ranked or shuffled.
  public func playCollection(
    _ id: String, shuffled: Bool = false, client: OrbisClient,
    currentToken: @escaping @MainActor () -> String?,
    isCurrent: @escaping @MainActor () -> Bool = { true }
  ) async -> QueueOutcome {
    await run(
      client: client, currentToken: currentToken, isCurrent: isCurrent, notice: nil, isPlay: true
    ) {
      try await $0.playCollection(id, shuffled: shuffled, turn: $1)
    }
  }

  /// Replaces the queue with the playable Sets among these, in their order or shuffled.
  public func playSets(
    _ ids: [String], shuffled: Bool = false, client: OrbisClient,
    currentToken: @escaping @MainActor () -> String?,
    isCurrent: @escaping @MainActor () -> Bool = { true }
  ) async -> QueueOutcome {
    await run(
      client: client, currentToken: currentToken, isCurrent: isCurrent, notice: nil, isPlay: true
    ) {
      try await $0.playSets(ids, shuffled: shuffled, turn: $1)
    }
  }

  /// Replaces the queue with the Sets in Heavy Rotation over a range, ranked or shuffled.
  public func playHeavyRotation(
    _ range: ListeningRange, shuffled: Bool = false, client: OrbisClient,
    currentToken: @escaping @MainActor () -> String?,
    isCurrent: @escaping @MainActor () -> Bool = { true }
  ) async -> QueueOutcome {
    await run(
      client: client, currentToken: currentToken, isCurrent: isCurrent, notice: nil, isPlay: true
    ) {
      try await $0.playHeavyRotation(range, shuffled: shuffled, turn: $1)
    }
  }

  /// How long `finished` waits before each further try of a completion the service answered with
  /// a 429 or a 5xx, as the web player does. The service counts a completion once, by whether the
  /// Set is still the active one, so a repeat is safe. A test shortens the waits.
  @ObservationIgnored public var completionWaits: [Duration] = [
    .seconds(1), .seconds(2), .seconds(4),
  ]

  /// The same for a completion that got no answer. A weak signal can last minutes, and the
  /// completion is lost once the tries end, so there are more of them.
  @ObservationIgnored public var unansweredCompletionWaits: [Duration] = [
    .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(60),
  ]

  /// How long the tries of one completion may go on, whatever they meet. The last wait is cut to
  /// it, so one more try goes out as it ends.
  @ObservationIgnored public var completionLimit = Duration.seconds(240)

  /// The active Set reached its natural end: the Listen finishes on the service, and the queue
  /// that comes back holds what plays next.
  ///
  /// A completion that got no answer is sent again after each of `unansweredCompletionWaits`, and
  /// one that got a 429 or a 5xx after each of `completionWaits`. With no network a try never
  /// leaves the device, so it counts as none of these and is made again each second. All of it
  /// ends at `completionLimit`. Each try queues behind the mutations asked for since and never
  /// waits for a network in the queue, so nothing the person does meanwhile is held up by the
  /// waits, and the tries stop once `isCurrent` says the person played something else.
  ///
  /// `reportLastPlace` sends the Set's last place. The try waits for it in the queue, so the
  /// completion's reset to the start lands after it. It is sent again with a try that follows one
  /// made with no network, and must not wait for a network itself. `sendEarlier` runs in each try,
  /// before the completion, and its failure is the try's.
  public func finished(
    _ id: String, client: OrbisClient, currentToken: @escaping @MainActor () -> String?,
    isCurrent: @escaping @MainActor () -> Bool = { true },
    after reportLastPlace: @MainActor () -> Task<Bool, Never>? = { nil },
    sendEarlier: @escaping @MainActor () async throws -> Void = {}
  ) async -> QueueOutcome {
    let deadline = ContinuousClock.now + completionLimit
    var answered = completionWaits[...]
    var unanswered = unansweredCompletionWaits[...]
    var lastPlace = reportLastPlace()
    while true {
      let outcome = await run(
        client: client.withoutNetworkWait, currentToken: currentToken, isCurrent: isCurrent,
        notice: nil, isEnd: true
      ) { [lastPlace] client, _ in
        try await sendEarlier()
        _ = await lastPlace?.value
        return try await client.reportCompletion(id)
      }
      guard case .failed(let error) = outcome, Self.mayOutlast(error) else { return outcome }
      let wait: Duration? =
        switch error {
        case .offline: client.networkWait.interval
        case .unreachable: unanswered.popFirst()
        default: answered.popFirst()
        }
      let now = ContinuousClock.now
      guard let wait, now < deadline else { return outcome }
      do {
        try await Task.sleep(for: min(wait, deadline - now))
      } catch {
        return .superseded
      }
      guard isCurrent(), currentToken() == client.token else { return .superseded }
      lastPlace = error == .offline ? reportLastPlace() : nil
    }
  }

  /// Whether a request that failed this way may succeed when sent again: no answer came, or the
  /// service was busy or broken rather than refusing the request.
  public static func mayOutlast(_ error: OrbisError) -> Bool {
    switch error {
    case .unreachable, .offline: true
    case .server(let status, _): status == 429 || status >= 500
    default: false
    }
  }

  /// Whether the service itself said no, so the same request would get the same answer.
  public static func isRefusal(_ error: OrbisError) -> Bool {
    switch error {
    case .notSignedIn: true
    case .server: !mayOutlast(error)
    default: false
    }
  }

  /// Sends `call` behind the mutations already asked for, while the key and `isCurrent` still
  /// hold. An answer the caller still wants is `.applied`, and is shown when no newer mutation
  /// was asked since; a newer one answers after it and shows its own. A play first cancels the
  /// play before it, and goes out behind the held ends, which no longer count once it lands; it
  /// waits for them no longer than `endsBeforePlay`. `call` hears which play it is, or nil when it is
  /// none.
  private func run(
    client: OrbisClient,
    currentToken: @escaping @MainActor () -> String?,
    isCurrent: @escaping @MainActor () -> Bool = { true },
    notice message: String?,
    isPlay: Bool = false,
    isEnd: Bool = false,
    _ call: @escaping @Sendable (OrbisClient, PlayTurn?) async throws -> ListeningQueue
  ) async -> QueueOutcome {
    notice = nil
    var turn: PlayTurn?
    if isPlay {
      playRequest?.cancel()
      playNumber += 1
      turn = PlayTurn(run: playRun, number: playNumber)
    }
    let ends = isPlay ? submitEnds(currentToken: currentToken) : nil
    let submission = submit(currentToken: currentToken) { [turn] in
      guard isCurrent() else { throw CancellationError() }
      return try await call(client, turn)
    }
    if isPlay { playRequest = submission.request }
    if isEnd { endCuts[submission.revision] = { submission.request.cancel() } }
    defer { for revision in [ends?.revision, submission.revision] { revision.map { endCuts[$0] = nil } } }
    async let _ = cutEnds(ifPlay: isPlay)
    do {
      let loaded = try await withTaskCancellationHandler {
        try await submission.request.value
      } onCancel: {
        submission.request.cancel()
      }
      guard !Task.isCancelled, isCurrent() else { return .superseded }
      // Before the answer is shown: it may start with a Set that ended and is played again.
      if isPlay, !endedSets.isEmpty {
        endedSets = []
        onEndsVoid?()
      }
      if publish(loaded, revision: submission.revision) { notice = message }
      return .applied(loaded)
    } catch is CancellationError {
      return .superseded
    } catch OrbisError.cancelled {
      return .superseded
    } catch let error as OrbisError {
      guard currentToken() == client.token, isCurrent(), !Task.isCancelled else {
        return .superseded
      }
      return .failed(error)
    } catch {
      guard currentToken() == client.token, isCurrent(), !Task.isCancelled else {
        return .superseded
      }
      return .failed(.unreachable)
    }
  }
}

extension ListeningQueue {
  /// The queue once the end of a Set counts, by the service's own rule: the active Set leaves, and
  /// what followed it plays. The end of any other Set changes nothing.
  public func past(ended id: String) -> ListeningQueue {
    guard isActive(id), let at = entries.firstIndex(where: { $0.id == id }) else { return self }
    return ListeningQueue(
      activeSetId: at + 1 < entries.count ? entries[at + 1].id : nil,
      entries: entries.filter { $0.id != id })
  }

  /// The queue as plain text, one entry to a line, with `>` before the Set playing now.
  public var text: String {
    guard !entries.isEmpty else { return "The queue is empty." }
    return entries.map { entry in
      let marker = isActive(entry.id) ? ">" : " "
      return "\(marker) \(entry.id)  \(entry.title)"
    }.joined(separator: "\n")
  }
}
