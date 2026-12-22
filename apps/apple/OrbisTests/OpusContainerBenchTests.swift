import AVFoundation
import Foundation
import XCTest

/// Benchmarks how quickly a real AVPlayer starts after open, seek and play for each Opus
/// container variant. The Node helper `scripts/opus-format-server.mjs` serves byte ranges and
/// counts requests and bytes; this test drives it with environment variables:
///
///   ORBIS_FORMAT_SERVER=http://127.0.0.1:PORT
///   ORBIS_FORMAT_TAG=macos|simulator (label written in every result row)
///   ORBIS_FORMAT_RUNS=20 ORBIS_FORMAT_WORK=stream,floor
///   ORBIS_FORMAT_SETS=66cd3d46,8940b962,ac32593a
///   ORBIS_FORMAT_VARIANTS=A,B,C,D,E,F
///   ORBIS_FORMAT_PROFILES=wifi,lte,poor
///   ORBIS_FORMAT_POSITIONS=0,0.5,0.95
///   ORBIS_FORMAT_TIMEOUT=10 ORBIS_FORMAT_BUDGET=900
///   ORBIS_FORMAT_FLOOR_VARIANTS=C,F
///   ORBIS_FORMAT_PARALLEL=12 ORBIS_FORMAT_PARALLEL_THRESHOLD=2500
///
/// Without ORBIS_FORMAT_SERVER the test skips, so ordinary OrbisTests runs stay untouched.

private struct BenchSet {
  let id: String
  let seconds: Double
}

private struct BenchVariant {
  let key: String
  let file: String
  let extraFile: String?
  let formatLabel: String
}

private struct StreamTask {
  let profile: String
  let variant: BenchVariant
  let set: BenchSet
  let fraction: Double
  let firstRun: Int
  let lastRun: Int
}

private enum BenchError: Error, CustomStringConvertible {
  case message(String)

  var description: String {
    switch self {
    case .message(let text): text
    }
  }
}

/// A tiny thread-safe completion flag for AVPlayer's seek callback, which may be called on any
/// queue while this MainActor test polls the player.
private final class BenchFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false

  var isSet: Bool {
    lock.withLock { value }
  }

  func set() {
    lock.withLock { value = true }
  }
}

private struct PlaybackOutcome {
  var status = "ok"
  var error = ""
  var readyMs: Double?
  var seekMs: Double?
  var playMs: Double?
  var totalMs: Double?
  var landed: Double?
  var itemDuration: Double = -1
  var accessBytes: Int64 = -1
  var pollMaxGapMs = 0.0
  var untilDate = Date()
}

private struct RunSpec {
  let variant: BenchVariant
  let set: BenchSet
  let fraction: Double
  let run: Int
  let asked: Double
  let isStreaming: Bool
  let runId: String?
  let profile: String
  let mediaURL: URL
}

private func benchUptime() -> Double {
  ProcessInfo.processInfo.systemUptime
}

private func benchDescribeError(_ error: Error?) -> String {
  guard let error else {
    return ""
  }
  let nsError = error as NSError
  return "\(nsError.domain):\(nsError.code) \(nsError.localizedDescription)"
}

/// One open AVPlayer item moving through ready -> seek -> play. Several of these can be
/// advanced together when a slow combination runs its remaining repeats in parallel.
@MainActor
private final class BenchPlayback {
  enum Kind {
    case stream(runId: String, profile: String)
    case local
  }

  enum Phase {
    case ready
    case seek
    case play
    case done
  }

  let variant: BenchVariant
  let set: BenchSet
  let fraction: Double
  let run: Int
  let asked: Double
  let kind: Kind

  private let item: AVPlayerItem
  private let player: AVPlayer
  private let openStart: Double
  private let seekDone = BenchFlag()

  private var phase = Phase.ready
  private var status = ""
  private var error = ""
  private var readyMs: Double?
  private var seekMs: Double?
  private var playMs: Double?
  private var totalMs: Double?
  private var landed: Double?
  private var itemDuration = -1.0
  private var accessBytes: Int64 = -1
  private var pollMaxGapMs = 0.0
  private var untilDate = Date()
  private var baseTime = 0.0
  private var playStart = 0.0
  private var seekStart = 0.0
  private var lastPoll = 0.0

  var isDone: Bool {
    phase == .done
  }

  var outcome: PlaybackOutcome {
    var value = PlaybackOutcome()
    value.status = status
    value.error = error
    value.readyMs = readyMs
    value.seekMs = seekMs
    value.playMs = playMs
    value.totalMs = totalMs
    value.landed = landed
    value.itemDuration = itemDuration
    value.accessBytes = accessBytes
    value.pollMaxGapMs = pollMaxGapMs
    value.untilDate = untilDate
    return value
  }

  init(spec: RunSpec) {
    variant = spec.variant
    set = spec.set
    fraction = spec.fraction
    run = spec.run
    asked = spec.asked
    kind =
      spec.isStreaming
      ? .stream(runId: spec.runId ?? "", profile: spec.profile) : .local
    let asset = AVURLAsset(url: spec.mediaURL)
    let item = AVPlayerItem(asset: asset)
    let player = AVPlayer(playerItem: item)
    player.volume = 0
    player.isMuted = true
    // AVPlayerEngine keeps AVPlayer's default true; set it explicitly so the start matches.
    player.automaticallyWaitsToMinimizeStalling = true
    self.item = item
    self.player = player
    self.openStart = benchUptime()
  }

  func advance(now: Double, timeout: Double) {
    switch phase {
    case .ready:
      if item.status == .readyToPlay {
        readyMs = (now - openStart) * 1000
        seekStart = now
        player.seek(
          to: CMTime(seconds: asked, preferredTimescale: 600),
          toleranceBefore: .zero,
          toleranceAfter: .zero
        ) { [seekDone] _ in
          seekDone.set()
        }
        phase = .seek
      } else if item.status == .failed {
        status = "failed_ready"
        error = benchDescribeError(item.error)
        untilDate = Date()
        totalMs = (now - openStart) * 1000
        finish(now: now)
      } else if now - openStart >= timeout {
        status = "timeout_ready"
        error = benchDescribeError(item.error)
        untilDate = Date()
        totalMs = (now - openStart) * 1000
        finish(now: now)
      }
    case .seek:
      if seekDone.isSet {
        seekMs = (now - seekStart) * 1000
        let before = player.currentTime().seconds
        baseTime = before.isFinite ? before : asked
        playStart = now
        lastPoll = now
        player.play()
        phase = .play
      } else if now - seekStart >= timeout {
        status = "timeout_seek"
        error = benchDescribeError(item.error)
        untilDate = Date()
        totalMs = (now - openStart) * 1000
        finish(now: now)
      }
    case .play:
      pollMaxGapMs = max(pollMaxGapMs, (now - lastPoll) * 1000)
      lastPoll = now
      let media = player.currentTime().seconds
      if media.isFinite, abs(media - baseTime) > 0.001 {
        landed = media
        playMs = (now - playStart) * 1000
        totalMs = (now - openStart) * 1000
        untilDate = Date()
        status = "ok"
        finish(now: now)
      } else if item.status == .failed {
        status = "failed_play"
        error = benchDescribeError(item.error)
        untilDate = Date()
        totalMs = (now - openStart) * 1000
        finish(now: now)
      } else if now - playStart >= timeout {
        status = "timeout_play"
        error = benchDescribeError(item.error)
        untilDate = Date()
        totalMs = (now - openStart) * 1000
        finish(now: now)
      }
    case .done:
      break
    }
  }

  private func finish(now: Double) {
    if totalMs == nil {
      totalMs = (now - openStart) * 1000
    }
    let duration = item.duration.seconds
    if duration.isFinite {
      itemDuration = duration
    }
    let events = item.accessLog()?.events ?? []
    if !events.isEmpty {
      accessBytes = events.reduce(Int64(0)) { $0 + $1.numberOfBytesTransferred }
    }
    player.pause()
    player.replaceCurrentItem(with: nil)
    phase = .done
  }
}

@MainActor
final class OpusContainerBenchTests: XCTestCase {
  private static let allSets: [BenchSet] = [
    BenchSet(id: "66cd3d46-c7b5-41f8-832d-ec061a8761c7", seconds: 12766.0135),
    BenchSet(id: "8940b962-d52f-4586-8bf0-d2683fa5a6fd", seconds: 9492.6735),
    BenchSet(id: "ac32593a-9a3e-407f-bfcf-acaac5ee3c39", seconds: 19.0135),
  ]

  private static let allVariants: [BenchVariant] = [
    BenchVariant(
      key: "A", file: "A_ogg.ogg", extraFile: nil,
      formatLabel: "Ogg Opus (today's baseline)"),
    BenchVariant(
      key: "B", file: "B_mp4.mp4", extraFile: nil,
      formatLabel: "progressive MP4, moov index at front"),
    BenchVariant(
      key: "C", file: "C_fmp4_6s.mp4", extraFile: nil,
      formatLabel: "fragmented MP4 6s + global sidx"),
    BenchVariant(
      key: "D", file: "D_caf.caf", extraFile: nil,
      formatLabel: "CAF Opus (kuki OpusHead + pakt)"),
    BenchVariant(
      key: "E", file: "hls.m3u8", extraFile: "hls.mp4",
      formatLabel: "HLS byte ranges over one fMP4, 6s segments"),
    BenchVariant(
      key: "F", file: "F_fmp4_sidx_group10.mp4", extraFile: nil,
      formatLabel: "fragmented MP4 6s, sidx grouped 60s refs"),
  ]

  private struct Config {
    let server: URL
    let tag: String
    let runs: Int
    let timeout: Double
    let budget: Double
    let work: [String]
    let sets: [BenchSet]
    let variants: [BenchVariant]
    let profiles: [String]
    let positions: [Double]
    let floorVariants: [BenchVariant]
    let parallel: Int
    let parallelThresholdMs: Double
  }

  private func list(_ text: String?, fallback: [String]) -> [String] {
    guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return fallback
    }
    return text.split(separator: ",").map {
      String($0).trimmingCharacters(in: .whitespacesAndNewlines)
    }.filter { !$0.isEmpty }
  }

  private func makeConfig() throws -> Config {
    let environment = ProcessInfo.processInfo.environment
    guard
      let serverText = environment["ORBIS_FORMAT_SERVER"],
      let server = URL(string: serverText)
    else {
      throw XCTSkip("Set ORBIS_FORMAT_SERVER and start scripts/opus-format-server.mjs")
    }

    let setTokens = list(environment["ORBIS_FORMAT_SETS"], fallback: Self.allSets.map(\.id))
    let sets = Self.allSets.filter { set in
      setTokens.contains { token in set.id == token || set.id.hasPrefix(token) }
    }
    guard !sets.isEmpty else {
      throw BenchError.message("no bench Set matched \(setTokens)")
    }

    let variantMap = Dictionary(uniqueKeysWithValues: Self.allVariants.map { ($0.key, $0) })
    let variantTokens = list(
      environment["ORBIS_FORMAT_VARIANTS"], fallback: Self.allVariants.map(\.key))
    let variants = try variantTokens.map { token in
      guard let variant = variantMap[token] else {
        throw BenchError.message("unknown variant \(token)")
      }
      return variant
    }

    let profiles = list(environment["ORBIS_FORMAT_PROFILES"], fallback: ["wifi", "lte", "poor"])
    for profile in profiles where !["wifi", "lte", "poor"].contains(profile) {
      throw BenchError.message("unknown profile \(profile)")
    }

    let positionTokens = list(environment["ORBIS_FORMAT_POSITIONS"], fallback: ["0", "0.5", "0.95"])
    let positions = try positionTokens.map { token in
      guard let value = Double(token), value >= 0, value <= 1 else {
        throw BenchError.message("bad position \(token)")
      }
      return value
    }

    let work = list(environment["ORBIS_FORMAT_WORK"], fallback: ["stream", "floor"])
    let floorTokens = list(
      environment["ORBIS_FORMAT_FLOOR_VARIANTS"], fallback: variantTokens
    ).filter { $0 != "-" }
    let floorVariants = try floorTokens.map { token in
      guard let variant = variantMap[token] else {
        throw BenchError.message("unknown floor variant \(token)")
      }
      return variant
    }
    if work.contains("floor"), floorVariants.isEmpty {
      throw BenchError.message("floor work needs ORBIS_FORMAT_FLOOR_VARIANTS")
    }

    let runs = Int(environment["ORBIS_FORMAT_RUNS"] ?? "") ?? 20
    let timeout = Double(environment["ORBIS_FORMAT_TIMEOUT"] ?? "") ?? 10
    let budget = Double(environment["ORBIS_FORMAT_BUDGET"] ?? "") ?? 0
    let parallel = Int(environment["ORBIS_FORMAT_PARALLEL"] ?? "") ?? 12
    let threshold = Double(environment["ORBIS_FORMAT_PARALLEL_THRESHOLD"] ?? "") ?? 2500

    return Config(
      server: server,
      tag: environment["ORBIS_FORMAT_TAG"] ?? "apple",
      runs: max(1, runs),
      timeout: max(0.5, timeout),
      budget: max(0, budget),
      work: work,
      sets: sets,
      variants: variants,
      profiles: profiles,
      positions: positions,
      floorVariants: floorVariants,
      parallel: max(1, parallel),
      parallelThresholdMs: max(0, threshold)
    )
  }

  private func finite(_ value: Double) -> Any {
    value.isFinite ? value : NSNull()
  }

  private func endpoint(_ server: URL, _ path: String, query: [String: String] = [:]) -> URL {
    var components = URLComponents(
      url: server.appending(path: path), resolvingAgainstBaseURL: false)!
    components.queryItems = query.keys.sorted().map {
      URLQueryItem(name: $0, value: query[$0])
    }
    return components.url!
  }

  private func getJSON(_ url: URL) throws -> [String: Any] {
    let data = try Data(contentsOf: url)
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw BenchError.message("not a JSON object from \(url)")
    }
    return object
  }

  private func postResult(_ server: URL, row: [String: Any]) {
    guard
      let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
      let text = String(data: data, encoding: .utf8),
      var components = URLComponents(
        url: server.appending(path: "__result"), resolvingAgainstBaseURL: false)
    else {
      return
    }
    components.queryItems = [URLQueryItem(name: "data", value: text)]
    guard let url = components.url else {
      return
    }
    _ = try? Data(contentsOf: url)
  }

  private func pump(_ seconds: TimeInterval = 0.002) {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
  }

  private func pageURL(
    server: URL, runId: String, variant: BenchVariant, set: BenchSet
  ) -> URL {
    server
      .appending(path: "r")
      .appending(path: runId)
      .appending(path: variant.key)
      .appending(path: set.id)
      .appending(path: variant.file)
  }

  private func streamingRow(
    config: Config,
    spec: RunSpec,
    outcome: PlaybackOutcome,
    stats: [String: Any]
  ) -> [String: Any] {
    let intStat: (String) -> Any = { key in
      (stats[key] as? NSNumber)?.int64Value ?? NSNull()
    }
    let doubleStat: (String) -> Any = { key in
      (stats[key] as? NSNumber)?.doubleValue ?? NSNull()
    }
    return [
      "tag": config.tag,
      "kind": "stream",
      "platform": ProcessInfo.processInfo.operatingSystemVersionString,
      "variant": spec.variant.key,
      "variantFormat": spec.variant.formatLabel,
      "set": spec.set.id,
      "profile": spec.profile,
      "position": spec.fraction,
      "askedSeconds": spec.asked,
      "run": spec.run,
      "status": outcome.status,
      "error": outcome.error,
      "readyMs": outcome.readyMs.map(finite) ?? NSNull(),
      "seekMs": outcome.seekMs.map(finite) ?? NSNull(),
      "playToMovingMs": outcome.playMs.map(finite) ?? NSNull(),
      "totalMs": outcome.totalMs.map(finite) ?? NSNull(),
      "landedSeconds": outcome.landed.map(finite) ?? NSNull(),
      "landedDeltaMs": outcome.landed.map { finite(($0 - spec.asked) * 1000) } ?? NSNull(),
      "requestsBeforeSound": intStat("requestsBeforeSound"),
      "bytesBeforeSound": intStat("bytesBeforeSound"),
      "requestsTotal": intStat("requestsTotal"),
      "bytesTotal": intStat("bytesTotal"),
      "serverUntil": doubleStat("until"),
      "accessLogBytes": outcome.accessBytes,
      "itemDuration": finite(outcome.itemDuration),
      "pollMaxGapMs": finite(outcome.pollMaxGapMs),
    ]
  }

  private func floorRow(
    config: Config,
    spec: RunSpec,
    outcome: PlaybackOutcome
  ) -> [String: Any] {
    [
      "tag": config.tag,
      "kind": "floor",
      "platform": ProcessInfo.processInfo.operatingSystemVersionString,
      "variant": spec.variant.key,
      "variantFormat": spec.variant.formatLabel,
      "set": spec.set.id,
      "profile": "local",
      "position": spec.fraction,
      "askedSeconds": spec.asked,
      "run": spec.run,
      "status": outcome.status,
      "error": outcome.error,
      "readyMs": outcome.readyMs.map(finite) ?? NSNull(),
      "seekMs": outcome.seekMs.map(finite) ?? NSNull(),
      "playToMovingMs": outcome.playMs.map(finite) ?? NSNull(),
      "totalMs": outcome.totalMs.map(finite) ?? NSNull(),
      "landedSeconds": outcome.landed.map(finite) ?? NSNull(),
      "landedDeltaMs": outcome.landed.map { finite(($0 - spec.asked) * 1000) } ?? NSNull(),
      "requestsBeforeSound": NSNull(),
      "bytesBeforeSound": NSNull(),
      "requestsTotal": NSNull(),
      "bytesTotal": NSNull(),
      "serverUntil": NSNull(),
      "accessLogBytes": outcome.accessBytes,
      "itemDuration": finite(outcome.itemDuration),
      "pollMaxGapMs": finite(outcome.pollMaxGapMs),
    ]
  }

  private func logLine(_ row: [String: Any]) {
    func show(_ key: String) -> String {
      guard let value = row[key], !(value is NSNull) else { return "-" }
      if let number = value as? NSNumber {
        return number.doubleValue.rounded() == number.doubleValue
          ? String(number.int64Value) : String(format: "%.1f", number.doubleValue)
      }
      if let text = value as? String { return text }
      return "\(value)"
    }
    print(
      "BENCH \(show("kind")) tag=\(show("tag")) var=\(show("variant")) set=\(String(show("set").prefix(8))) prof=\(show("profile")) pos=\(show("position")) run=\(show("run")) status=\(show("status")) ready=\(show("readyMs")) seek=\(show("seekMs")) play=\(show("playToMovingMs")) delta=\(show("landedDeltaMs")) req=\(show("requestsBeforeSound")) bytes=\(show("bytesBeforeSound"))"
    )
  }

  private func makeStreamSpec(
    config: Config,
    variant: BenchVariant,
    set: BenchSet,
    profile: String,
    fraction: Double,
    run: Int
  ) -> RunSpec {
    let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)
    let runId =
      "\(config.tag)-\(variant.key)-\(String(set.id.prefix(8)))-\(profile)-p\(Int((fraction * 100).rounded()))-r\(run)-\(token)"
    return RunSpec(
      variant: variant, set: set, fraction: fraction, run: run, asked: set.seconds * fraction,
      isStreaming: true, runId: runId, profile: profile,
      mediaURL: pageURL(server: config.server, runId: runId, variant: variant, set: set))
  }

  private func runBatch(config: Config, specs: [RunSpec]) throws -> [[String: Any]] {
    // Begin every server run before creating the players so parallel runs start together.
    for spec in specs where spec.isStreaming {
      let begun = try getJSON(
        endpoint(
          config.server, "__begin",
          query: ["id": spec.runId ?? "", "profile": spec.profile]))
      guard begun["ok"] as? Bool == true else {
        throw BenchError.message("server refused begin: \(begun)")
      }
    }

    let sessions = specs.map { BenchPlayback(spec: $0) }
    var remaining = sessions.count
    while remaining > 0 {
      let now = benchUptime()
      for session in sessions where !session.isDone {
        session.advance(now: now, timeout: config.timeout)
        if session.isDone {
          remaining -= 1
        }
      }
      if remaining > 0 {
        pump(0.002)
      }
    }

    var rows: [[String: Any]] = []
    for (spec, session) in zip(specs, sessions) {
      let outcome = session.outcome
      var row: [String: Any]
      if spec.isStreaming {
        let untilMs = Int64((outcome.untilDate.timeIntervalSince1970 * 1000).rounded())
        let stats =
          (try? getJSON(
            endpoint(
              config.server, "__stats",
              query: ["id": spec.runId ?? "", "until": String(untilMs)]))) ?? [:]
        row = streamingRow(config: config, spec: spec, outcome: outcome, stats: stats)
      } else {
        row = floorRow(config: config, spec: spec, outcome: outcome)
      }
      postResult(config.server, row: row)
      logLine(row)
      rows.append(row)
    }
    return rows
  }

  private func runStreamingCombo(
    config: Config,
    variant: BenchVariant,
    set: BenchSet,
    profile: String,
    fraction: Double,
    firstRun: Int,
    lastRun: Int,
    started: Double
  ) throws {
    guard firstRun <= lastRun else {
      return
    }
    func overBudget() -> Bool {
      config.budget > 0 && benchUptime() - started > config.budget
    }
    let firstSpec = makeStreamSpec(
      config: config, variant: variant, set: set, profile: profile, fraction: fraction,
      run: firstRun)
    let firstRows = try runBatch(config: config, specs: [firstSpec])
    guard firstRun < lastRun else {
      return
    }
    let firstRow = firstRows.first ?? [:]
    let firstStatus = firstRow["status"] as? String ?? ""
    let firstTotal = (firstRow["totalMs"] as? NSNumber)?.doubleValue ?? config.timeout * 1000
    let slow = firstStatus != "ok" || firstTotal > config.parallelThresholdMs
    let batchSize = slow ? config.parallel : 1
    var next = firstRun + 1
    while next <= lastRun {
      if overBudget() {
        print("BENCH_BUDGET_STOP inside combo")
        return
      }
      let end = min(lastRun, next + batchSize - 1)
      let specs = (next...end).map { run in
        makeStreamSpec(
          config: config, variant: variant, set: set, profile: profile, fraction: fraction,
          run: run)
      }
      _ = try runBatch(config: config, specs: specs)
      next = end + 1
    }
  }

  private func downloadLocal(
    server: URL, variant: BenchVariant, set: BenchSet, to directory: URL
  ) throws {
    func download(name: String) throws {
      let url =
        server
        .appending(path: "local")
        .appending(path: variant.key)
        .appending(path: set.id)
        .appending(path: name)
      let data = try Data(contentsOf: url)
      let destination = directory.appending(path: name)
      try? FileManager.default.removeItem(at: destination)
      try data.write(to: destination, options: .atomic)
    }

    try download(name: variant.file)
    if let extra = variant.extraFile {
      try download(name: extra)
    }
  }

  func testOpusContainerBench() throws {
    let config = try makeConfig()
    XCTAssertTrue(Thread.isMainThread, "the bench needs the main run loop to drain AVPlayer state")
    let started = benchUptime()
    let overBudget = { config.budget > 0 && benchUptime() - started > config.budget }
    print(
      "BENCH_START tag=\(config.tag) sets=\(config.sets.map(\.id).joined(separator: ",")) variants=\(config.variants.map(\.key).joined(separator: ",")) profiles=\(config.profiles.joined(separator: ",")) runs=\(config.runs) timeout=\(config.timeout) budget=\(config.budget) work=\(config.work.joined(separator: ","))"
    )

    if config.work.contains("stream") {
      let priorityVariants = ["A", "F", "C", "D", "E"]
      let priorityProfiles = ["wifi", "lte"]
      let wantedPriorityPositions: [Double] = [0, 0.5]
      let quickRuns = min(5, config.runs)
      func comboKey(
        _ profile: String, _ variant: BenchVariant, _ set: BenchSet, _ fraction: Double
      ) -> String {
        "\(profile)|\(variant.key)|\(set.id)|\(fraction)"
      }
      func matchingPosition(_ wanted: Double) -> Double? {
        config.positions.first { abs($0 - wanted) < 1e-9 }
      }

      var priorityCombos: [(String, BenchVariant, BenchSet, Double)] = []
      for profile in priorityProfiles where config.profiles.contains(profile) {
        for key in priorityVariants {
          guard let variant = config.variants.first(where: { $0.key == key }) else {
            continue
          }
          for wantedPosition in wantedPriorityPositions {
            guard let fraction = matchingPosition(wantedPosition) else {
              continue
            }
            for set in config.sets {
              priorityCombos.append((profile, variant, set, fraction))
            }
          }
        }
      }

      var tasks: [StreamTask] = []
      for (profile, variant, set, fraction) in priorityCombos {
        tasks.append(
          StreamTask(
            profile: profile, variant: variant, set: set, fraction: fraction,
            firstRun: 1, lastRun: quickRuns))
      }
      let priorityKeys = Set(
        priorityCombos.map { comboKey($0.0, $0.1, $0.2, $0.3) })

      // Breadth second: give every remaining combination its first quickRuns runs.
      for profile in config.profiles {
        for variant in config.variants {
          for set in config.sets {
            for fraction in config.positions {
              if priorityKeys.contains(comboKey(profile, variant, set, fraction)) {
                continue
              }
              tasks.append(
                StreamTask(
                  profile: profile, variant: variant, set: set, fraction: fraction,
                  firstRun: 1, lastRun: quickRuns))
            }
          }
        }
      }

      // Then fill every combination to the requested runs.
      if quickRuns < config.runs {
        for profile in config.profiles {
          for variant in config.variants {
            for set in config.sets {
              for fraction in config.positions {
                tasks.append(
                  StreamTask(
                    profile: profile, variant: variant, set: set, fraction: fraction,
                    firstRun: quickRuns + 1, lastRun: config.runs))
              }
            }
          }
        }
      }

      taskLoop: for task in tasks {
        if overBudget() {
          print("BENCH_BUDGET_STOP before stream task")
          break taskLoop
        }
        do {
          try runStreamingCombo(
            config: config, variant: task.variant, set: task.set, profile: task.profile,
            fraction: task.fraction, firstRun: task.firstRun, lastRun: task.lastRun,
            started: started)
        } catch {
          let row: [String: Any] = [
            "tag": config.tag,
            "kind": "stream",
            "platform": ProcessInfo.processInfo.operatingSystemVersionString,
            "variant": task.variant.key,
            "variantFormat": task.variant.formatLabel,
            "set": task.set.id,
            "profile": task.profile,
            "position": task.fraction,
            "askedSeconds": task.set.seconds * task.fraction,
            "run": task.firstRun,
            "status": "harness_error",
            "error": "\(error)",
          ]
          postResult(config.server, row: row)
          logLine(row)
        }
      }
    }

    if config.work.contains("floor") {
      floorLoop: for variant in config.floorVariants {
        for set in config.sets {
          if overBudget() {
            print("BENCH_BUDGET_STOP before floor")
            break floorLoop
          }
          let directory = FileManager.default.temporaryDirectory
            .appending(path: "orbis-format-bench-\(UUID().uuidString)")
          do {
            try FileManager.default.createDirectory(
              at: directory, withIntermediateDirectories: true)
            do {
              try downloadLocal(
                server: config.server, variant: variant, set: set, to: directory)
            } catch {
              let row: [String: Any] = [
                "tag": config.tag,
                "kind": "floor",
                "platform": ProcessInfo.processInfo.operatingSystemVersionString,
                "variant": variant.key,
                "variantFormat": variant.formatLabel,
                "set": set.id,
                "profile": "local",
                "position": 0,
                "askedSeconds": 0,
                "run": 0,
                "status": "download_error",
                "error": "\(error)",
              ]
              postResult(config.server, row: row)
              logLine(row)
              try? FileManager.default.removeItem(at: directory)
              continue
            }

            let localURL = directory.appending(path: variant.file)
            for fraction in config.positions {
              for run in 1...config.runs {
                if overBudget() {
                  print("BENCH_BUDGET_STOP during floor")
                  try? FileManager.default.removeItem(at: directory)
                  break floorLoop
                }
                let spec = RunSpec(
                  variant: variant, set: set, fraction: fraction, run: run,
                  asked: set.seconds * fraction, isStreaming: false, runId: nil, profile: "local",
                  mediaURL: localURL)
                _ = try runBatch(config: config, specs: [spec])
              }
            }
            try? FileManager.default.removeItem(at: directory)
          } catch {
            try? FileManager.default.removeItem(at: directory)
            let row: [String: Any] = [
              "tag": config.tag,
              "kind": "floor",
              "platform": ProcessInfo.processInfo.operatingSystemVersionString,
              "variant": variant.key,
              "set": set.id,
              "profile": "local",
              "position": 0,
              "askedSeconds": 0,
              "run": 0,
              "status": "harness_error",
              "error": "\(error)",
            ]
            postResult(config.server, row: row)
            logLine(row)
          }
        }
      }
    }

    print(String(format: "BENCH_DONE elapsed=%.1fs", benchUptime() - started))
  }
}
