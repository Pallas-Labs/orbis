import Foundation

/// The service's clock, as this launch knows it. It decides which of two devices' places is the later
/// one, so no device's own clock does: a person can set that one, and the network can move it.
///
/// Each answer says when the service wrote it, in whole seconds. This keeps how far that is from a
/// clock nobody sets, and that runs on while the device sleeps. An answer that took its time, or came
/// from a cache, only makes the service look further behind, so the furthest ahead is the closest.
@MainActor
public final class ServiceClock {
  private let origin = ContinuousClock.now
  /// The service's time at `origin`, in Unix milliseconds.
  private var atOrigin: Int?
  /// Hears that the clock is set, once: by the first answer.
  public var onSet: (@MainActor () -> Void)?

  public nonisolated init() {}

  /// Learns from an answer the service wrote at `date` and that arrived at `instant`.
  func learn(_ date: Date, at instant: ContinuousClock.Instant) {
    let isFirst = atOrigin == nil
    let found = Int(date.timeIntervalSince1970 * 1000) - Self.milliseconds(from: origin, to: instant)
    atOrigin = max(atOrigin ?? found, found)
    if isFirst { onSet?() }
  }

  /// The service's time at `instant`, in Unix milliseconds, or nil before its first answer.
  func time(at instant: ContinuousClock.Instant) -> Int? {
    atOrigin.map { $0 + Self.milliseconds(from: origin, to: instant) }
  }

  private static func milliseconds(
    from start: ContinuousClock.Instant, to end: ContinuousClock.Instant
  ) -> Int {
    Int(((end - start) / .milliseconds(1)).rounded(.down))
  }
}

/// A Playback Position as the service holds it.
public struct ServicePlace: Codable, Equatable, Sendable {
  public let seconds: Int
  /// When it was heard, by the service's clock in Unix milliseconds. Nil from an older service, and on
  /// a place saved before the service kept the time.
  public let savedAt: Int?

  public init(seconds: Int, savedAt: Int?) {
    self.seconds = seconds
    self.savedAt = savedAt
  }
}

extension SavedSet {
  public var place: ServicePlace {
    ServicePlace(seconds: playbackPositionSeconds, savedAt: playbackPositionSavedAt)
  }
}

/// A Playback Position heard on this device, until the service confirms it.
public struct UnsentPlace: Codable, Equatable, Sendable {
  enum CodingKeys: String, CodingKey { case seconds, known, heardAt }

  public let seconds: Int
  /// The place this device knew the service to hold when it heard this one.
  public let known: ServicePlace?
  /// When it was heard, by the service's clock in Unix milliseconds. Nil until that clock is set, and
  /// for good when the app ends before that or nobody knows.
  public private(set) var heardAt: Int?
  /// The same moment by this launch's own clock, which means nothing to the next launch.
  private var instant: ContinuousClock.Instant?

  /// A place heard at `heard`, or nil when nobody knows when.
  @MainActor
  public init(
    seconds: Int, known: ServicePlace?, heard: ContinuousClock.Instant?, clock: ServiceClock?
  ) {
    self.seconds = seconds
    self.known = known
    instant = heard
    if let clock { setTime(by: clock) }
  }

  /// A place the service confirmed.
  public init(confirmed place: ServicePlace) {
    seconds = place.seconds
    known = place
    heardAt = place.savedAt
  }

  /// Says when the place was heard, once `clock` can. It is never before the place known then, which a
  /// clock set by whole seconds could make it. A place the service showed since does not count: that
  /// one may be later.
  @MainActor
  public mutating func setTime(by clock: ServiceClock) {
    guard heardAt == nil, let instant, let time = clock.time(at: instant) else { return }
    heardAt = max(time, known?.savedAt ?? time)
  }

  /// Whether the service holds a place that was heard after this one, by the time of both.
  public func isOlder(than held: ServicePlace) -> Bool {
    guard let heardAt, let savedAt = held.savedAt else { return false }
    return savedAt > heardAt
  }

  /// Whether the place the service holds counts, and not this one: it was heard later. When one of
  /// them has no time, a place other than the one known before is another device's, and counts.
  public func yields(to held: ServicePlace) -> Bool {
    guard held.seconds != seconds else { return false }
    guard heardAt != nil, held.savedAt != nil else { return held.seconds != known?.seconds }
    return isOlder(than: held)
  }
}
