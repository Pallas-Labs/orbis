import Foundation

/// What the app is doing, for the metrics Apple splits by state. Fixed names only: never an id or
/// a title.
public enum AppActivity: String, Codable, CaseIterable, Sendable {
  case playingInBackground, playingOnScreen, browsing

  /// The one activity these state names agree on. Apple does not say how it orders the states of a
  /// crash or hang, so two different ones name none.
  public init?(agreedBy names: [String]) {
    guard let name = names.first, names.allSatisfy({ $0 == name }) else { return nil }
    self.init(rawValue: name)
  }

  /// Nil in the background with no sound wanted, where the app has nothing to do.
  public init?(wantsSound: Bool, isOnScreen: Bool) {
    switch (wantsSound, isOnScreen) {
    case (true, true): self = .playingOnScreen
    case (true, false): self = .playingInBackground
    case (false, true): self = .browsing
    case (false, false): return nil
    }
  }
}

/// A number MetricKit reports. The raw value is its name on the wire.
public enum AppMetric: String, Codable, CaseIterable, CodingKeyRepresentable, Sendable {
  case foregroundSeconds, backgroundSeconds, backgroundAudioSeconds
  case cpuSeconds, gpuSeconds
  case cellularDownBytes, cellularUpBytes, wifiDownBytes, wifiUpBytes, diskWriteBytes
  case peakMemoryBytes
  /// Average pixel luminance, from 0 (black) to 100 (white).
  case pixelLuminance
  case foregroundMemoryExits, backgroundMemoryExits, backgroundCPUExits, backgroundPressureExits

  case launchMs, launchCount, prewarmedLaunchMs, prewarmedLaunchCount, resumeMs, resumeCount
  case hangMs, hangCount
  /// Milliseconds of hitching in each second of animation, or of scrolling.
  case hitchMsPerSecond, scrollHitchMsPerSecond
  case foregroundWatchdogExits, backgroundWatchdogExits, foregroundCrashes, backgroundCrashes

  /// The metrics of `app.daily_usage`. Every other metric is in `app.daily_speed`.
  static let usage: Set<AppMetric> = [
    .foregroundSeconds, .backgroundSeconds, .backgroundAudioSeconds, .cpuSeconds, .gpuSeconds,
    .cellularDownBytes, .cellularUpBytes, .wifiDownBytes, .wifiUpBytes, .diskWriteBytes,
    .peakMemoryBytes, .pixelLuminance, .foregroundMemoryExits, .backgroundMemoryExits,
    .backgroundCPUExits, .backgroundPressureExits,
  ]

  /// The metrics MetricKit also splits by state.
  static let byState: Set<AppMetric> = [
    .foregroundSeconds, .backgroundSeconds, .backgroundAudioSeconds, .hangMs, .hangCount,
    .hitchMsPerSecond, .foregroundMemoryExits, .backgroundMemoryExits, .backgroundCPUExits,
    .backgroundPressureExits, .foregroundWatchdogExits, .backgroundWatchdogExits,
    .foregroundCrashes, .backgroundCrashes,
  ]
}

/// The metrics of one period. One the payload lacks is left out, never kept as 0.
public struct AppMetricValues: Equatable, Sendable {
  /// A histogram bucket: `count` samples between `start` and `end` milliseconds.
  public struct Bucket: Sendable {
    let start: Double
    let end: Double
    let count: Int

    public init(start: Double, end: Double, count: Int) {
      self.start = start
      self.end = end
      self.count = count
    }

    fileprivate var middle: Double { (start + end) / 2 }
  }

  private(set) var values: [AppMetric: Double] = [:]

  public init() {}

  /// Leaves out NaN and infinity, which JSON cannot carry, and a negative value, which the
  /// service refuses: either would lose the whole report.
  public subscript(metric: AppMetric) -> Double? {
    get { values[metric] }
    set { values[metric] = newValue.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
  }

  /// The median sample, as the middle of its bucket, and how many samples there were. A histogram
  /// with no samples has a count of 0 and no median.
  public mutating func setMedian(_ metric: AppMetric, count: AppMetric, of buckets: [Bucket]) {
    let total = buckets.reduce(0) { $0 + $1.count }
    self[count] = Double(total)
    var seen = 0
    for bucket in buckets.sorted(by: { $0.start < $1.start }) {
      seen += bucket.count
      if seen > 0, seen * 2 >= total {
        self[metric] = bucket.middle
        return
      }
    }
  }

  /// The time all samples took together, from the middle of each bucket, and how many there were.
  /// Neither when a sample is in a bucket with no upper limit: a count without its time misleads.
  public mutating func setTotal(_ metric: AppMetric, count: AppMetric, of buckets: [Bucket]) {
    let filled = buckets.filter { $0.count > 0 }
    let total = filled.reduce(0) { $0 + $1.middle * Double($1.count) }
    guard total.isFinite else { return }
    self[count] = Double(filled.reduce(0) { $0 + $1.count })
    self[metric] = total
  }

  /// A version 26 hitch ratio in milliseconds per second. Apple's header calls the ratio
  /// dimensionless, and its newer unit is "ms per s", so the measurement's own unit decides.
  public static func hitchMsPerSecond(_ ratio: Double, unit symbol: String) -> Double {
    symbol == "ms per s" ? ratio : ratio * 1_000
  }

  fileprivate func only(_ metrics: Set<AppMetric>) -> [AppMetric: Double] {
    values.filter { metrics.contains($0.key) }
  }
}

/// One MetricKit report as the plain values `POST /diagnostics/metrics` takes.
public struct AppMetricsReport: Codable, Equatable, Sendable {
  /// What the report measured. The build that sends it can be newer.
  public struct Source: Codable, Equatable, Sendable {
    let appVersion: String
    let appBuild: String
    let osName: String
    let osVersion: String
    let device: String

    public init(appVersion: String, appBuild: String, osName: String, osVersion: String, device: String) {
      self.appVersion = Self.clipped(appVersion)
      self.appBuild = Self.clipped(appBuild)
      self.osName = Self.clipped(osName)
      self.osVersion = Self.clipped(osVersion)
      self.device = Self.clipped(device)
    }

    /// A system version as `ProcessInfo` writes it, so it reads the same as in the playback
    /// diagnostics of the same device. `MXMetaData` writes "iPhone OS 26.2 (23C55)".
    public static func osVersion(fromMetaData text: String) -> String {
      guard let match = text.firstMatch(of: /(\S+) \((\S+)\)$/) else { return text }
      return osVersion(number: String(match.1), build: String(match.2))
    }

    public static func osVersion(number: String, build: String) -> String {
      "Version \(number) (Build \(build))"
    }

    /// The service takes 64 UTF-16 units.
    private static func clipped(_ text: String) -> String {
      String(decoding: text.utf16.prefix(64), as: UTF16.self)
    }
  }

  /// The metrics of the time the app spent in one state.
  public struct StateEntry: Codable, Equatable, Sendable {
    let state: AppActivity
    let seconds: Double
    let values: [AppMetric: Double]

    public init?(state: AppActivity, seconds: Double, values: AppMetricValues) {
      guard seconds.isFinite, seconds >= 0 else { return nil }
      self.state = state
      self.seconds = seconds
      self.values = values.only(AppMetric.byState)
    }
  }

  /// A crash without its call stack, exception message or memory map.
  public struct Crash: Codable, Equatable, Sendable {
    public enum Category: String, Codable, Sendable {
      case badAccess, abnormal, illegalInstruction, watchdog, taskTimeout, fileLock
    }

    let signal: Int?
    let exceptionType: Int?
    let category: Category?
    let state: AppActivity?

    public init(signal: Int?, exceptionType: Int?, category: Category? = nil, state: AppActivity? = nil) {
      self.signal = signal
      self.exceptionType = exceptionType
      self.category = category
      self.state = state
    }
  }

  public struct Hang: Codable, Equatable, Sendable {
    let ms: Double
    let state: AppActivity?

    public init?(ms: Double, state: AppActivity? = nil) {
      guard ms.isFinite, ms >= 0 else { return nil }
      self.ms = ms
      self.state = state
    }
  }

  /// Names the copies of a report that arrived twice. Random, so it links nothing else.
  let id: UUID
  let source: Source
  let begin: Date
  let end: Date
  let multipleVersions: Bool
  private(set) var usage: [AppMetric: Double]?
  private(set) var speed: [AppMetric: Double]?
  private(set) var states: [StateEntry]?
  private(set) var stateLimitExceeded: Bool?
  private(set) var crash: Crash?
  private(set) var hang: Hang?

  private init(id: UUID, source: Source, period: DateInterval, multipleVersions: Bool) {
    self.id = id
    self.source = source
    begin = period.start
    end = period.end
    self.multipleVersions = multipleVersions
  }

  /// A daily report, or nil when it holds none of these metrics: MetricKit can split one day over
  /// several payloads.
  public init?(
    id: UUID = UUID(), source: Source, period: DateInterval, multipleVersions: Bool,
    day: AppMetricValues, states: [StateEntry] = [], stateLimitExceeded: Bool? = nil
  ) {
    self.init(id: id, source: source, period: period, multipleVersions: multipleVersions)
    let usage = day.only(AppMetric.usage)
    let speed = day.only(Set(AppMetric.allCases).subtracting(AppMetric.usage))
    guard !usage.isEmpty || !speed.isEmpty || !states.isEmpty else { return nil }
    self.usage = usage.isEmpty ? nil : usage
    self.speed = speed.isEmpty ? nil : speed
    self.states = states.isEmpty ? nil : Array(states.prefix(AppActivity.allCases.count))
    self.stateLimitExceeded = stateLimitExceeded
  }

  public init(id: UUID = UUID(), source: Source, period: DateInterval, crash: Crash) {
    self.init(id: id, source: source, period: period, multipleVersions: false)
    self.crash = crash
  }

  public init(id: UUID = UUID(), source: Source, period: DateInterval, hang: Hang) {
    self.init(id: id, source: source, period: period, multipleVersions: false)
    self.hang = hang
  }
}

/// The body of one request.
struct AppMetricsUpload: Encodable, Sendable {
  static let version = 1
  /// The service takes 8 reports and 32 KiB; eight full reports are under half of that.
  static let maxReports = 8

  let schemaVersion: Int
  let reports: [AppMetricsReport]

  /// Keeps the newest reports.
  init(_ reports: [AppMetricsReport]) {
    schemaVersion = Self.version
    self.reports = reports.suffix(Self.maxReports)
  }

  func encoded() throws -> Data {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .millisecondsSince1970
    return try encoder.encode(self)
  }
}
