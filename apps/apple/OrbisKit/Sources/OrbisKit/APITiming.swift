import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// How long one request to the service took and how it ended, for playback diagnostics. Only the
/// routes the player waits on are timed, and each is named by its template: never an id, a token
/// or an address.
public struct APITiming: Equatable, Sendable {
  public enum Route: String, Codable, Sendable {
    case activeQueue = "PUT /queue/active"
    case queue = "GET /queue"
    case download = "POST /sets/:id/audio/download"
  }

  public enum Outcome: String, Codable, Sendable {
    /// A 2xx answer.
    case ok
    /// An answer with another status, or one that was not Orbis's.
    case httpError
    /// No answer: the connection failed.
    case transport
    /// No answer within the request's time limit.
    case timeout
    /// The caller gave up on the request.
    case cancelled
  }

  public let route: Route
  /// From the moment the request was handed to the session to its answer or failure.
  public let milliseconds: Double
  public let outcome: Outcome
  /// The HTTP status, absent when no answer arrived.
  public let status: Int?

  public init(route: Route, milliseconds: Double, outcome: Outcome, status: Int?) {
    self.route = route
    self.milliseconds = milliseconds
    self.outcome = outcome
    self.status = status
  }

  /// The outcome of a request that failed before an answer arrived.
  static func outcome(of error: any Error) -> Outcome {
    switch (error as? URLError)?.code {
    case .cancelled: .cancelled
    case .timedOut: .timeout
    default: error is CancellationError ? .cancelled : .transport
    }
  }
}

extension OrbisClient {
  /// This client, also telling `observer` how each timed request went before the request's
  /// caller hears the answer. The caller's own copy stays untimed.
  public func timing(_ observer: @escaping @Sendable (APITiming) async -> Void) -> OrbisClient {
    var copy = self
    copy.timingObserver = observer
    return copy
  }
}
