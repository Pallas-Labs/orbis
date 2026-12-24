#if os(iOS)
  import BackgroundTasks
  import Foundation
  import Network
  import OrbisDesign
  import OrbisKit
  import os

  private let logger = Logger(subsystem: "app.orbis", category: "refresh")

  /// Reads the library while the app is closed, so a change made on another device is there the next
  /// time the app opens. iOS decides when, and may never.
  ///
  /// It reads lists and small covers only: never audio, and nothing that touches the player.
  @MainActor
  final class BackgroundRefresh {
    /// Also in Info.plist. Requests already booked on a phone carry it, so never rename it.
    nonisolated static let taskID = "app.orbis.client.refresh"
    /// The soonest one wake-up follows the booking before it, so there are at most 6 in a day.
    static let interval: TimeInterval = 4 * 60 * 60
    /// The most covers one wake-up fetches, and how many at once.
    static let coverLimit = 20
    static let coversAtOnce = 4

    /// Books and cancels the one request this app has.
    struct Scheduler: Sendable {
      var book: @Sendable (_ earliest: Date) async throws -> Void
      var cancel: @Sendable () -> Void
    }

    enum Reads {
      case nothing, lists, listsAndCovers
    }

    private unowned let model: AppModel
    private let scheduler: Scheduler
    private let network: @MainActor () async -> PlaybackDiagnostics.NetworkState?
    private let covers: ArtworkStore

    init(
      model: AppModel, scheduler: Scheduler = .system,
      network: @escaping @MainActor () async -> PlaybackDiagnostics.NetworkState? = currentNetwork,
      covers: ArtworkStore = .shared
    ) {
      self.model = model
      self.scheduler = scheduler
      self.network = network
      self.covers = covers
    }

    /// What iOS runs when it wakes the app. The next request is booked first, because iOS can stop
    /// the work at any point.
    func wake() async {
      model.wokenInBackground()
      await scheduleNext()
      await run()
    }

    /// Books the next wake-up in place of any still pending. iOS refuses while Background App
    /// Refresh is off, in Low Power Mode and on a simulator, and the next time the app leaves the
    /// screen asks again.
    func scheduleNext() async {
      guard holdsKey else { return }
      do {
        try await scheduler.book(.now + Self.interval)
      } catch {
        logger.notice("No refresh booked, code \((error as NSError).code, privacy: .public)")
      }
      // Signed out while iOS took the request.
      if !holdsKey { scheduler.cancel() }
    }

    func cancel() { scheduler.cancel() }

    /// A key the phone cannot read yet, before its first unlock, still belongs to somebody.
    private var holdsKey: Bool { model.isConfigured || model.isKeyUnreadable }

    func run() async {
      let model = model
      guard let token = model.client?.token else { return }
      let reads = await network().map(Self.reads) ?? .nothing
      guard reads != .nothing, !Task.isCancelled else { return }
      await model.readFirstScreens(listsOnly: true)
      guard reads == .listsAndCovers, !Task.isCancelled, model.client?.token == token,
        case .loaded(let sets) = model.library
      else { return }
      await fetchCovers(of: sets, token: token)
    }

    nonisolated static func reads(over network: PlaybackDiagnostics.NetworkState) -> Reads {
      // `constrained` is Low Data Mode.
      if network.path == .offline || network.constrained { return .nothing }
      // `expensive` is mobile data, or another phone's hotspot over Wi-Fi.
      let isFree = (network.path == .wifi || network.path == .wired) && !network.expensive
      return isFree ? .listsAndCovers : .lists
    }

    /// Keeps the covers the lists draw, for the newest Sets that have none on this device.
    private func fetchCovers(of sets: [SavedSet], token: String) async {
      let newestFirst = sets.sorted { $0.createdAt > $1.createdAt }
        .compactMap { $0.artworkUrl.flatMap(URL.init(string:)) }
      let missing = await covers.missing(from: newestFirst, limit: Self.coverLimit)
      let (ended, end) = AsyncStream<Void>.makeStream()
      let work = Task { [model, covers] in
        defer { end.finish() }
        await withTaskGroup(of: Void.self) { group in
          for (index, url) in missing.enumerated() {
            if index >= Self.coversAtOnce { _ = await group.next() }
            guard !Task.isCancelled, model.client?.token == token else { break }
            group.addTask { _ = try? await covers.data(for: url) }
          }
        }
        // A cover asked for just as the person signed out can land after the store was emptied.
        if model.client?.token != token { covers.empty() }
      }
      // The store finishes a cover it has begun, for anyone else who asked. This wait ends as soon
      // as iOS cancels it.
      for await _ in ended {}
      work.cancel()
    }

    /// The network at this moment. What the app last heard can be from before iOS suspended it.
    private static func currentNetwork() async -> PlaybackDiagnostics.NetworkState? {
      let (states, found) = AsyncStream<PlaybackDiagnostics.NetworkState>.makeStream()
      let monitor = NWPathMonitor()
      monitor.pathUpdateHandler = { found.yield(PlaybackDiagnostics.NetworkState($0)) }
      monitor.start(queue: .main)
      defer { monitor.cancel() }
      for await state in states { return state }
      return nil
    }
  }

  extension BackgroundRefresh.Scheduler {
    static let system = Self(
      book: { try await submit(earliest: $0) },
      cancel: {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: BackgroundRefresh.taskID)
      })

    /// `@concurrent`, because iOS 27 may hold the calling thread for a while.
    @concurrent private static func submit(earliest: Date) async throws {
      let request = BGAppRefreshTaskRequest(identifier: BackgroundRefresh.taskID)
      request.earliestBeginDate = earliest
      if #available(iOS 27, *) {
        try await BGTaskScheduler.shared.submitTaskRequest(request)
      } else {
        try BGTaskScheduler.shared.submit(request)
      }
    }
  }
#endif
