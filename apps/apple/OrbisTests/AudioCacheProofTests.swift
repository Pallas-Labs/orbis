import AVFoundation
import Foundation
import XCTest

@testable import Orbis
@testable import OrbisKit

/// PAL-4295 Mac proof for the audio cache slice. Run on a leased Mac with the scratch proof
/// server, the two Ogg variants and `-only-testing:OrbisTests/AudioCacheProofTests/testAudioCacheProof`.
/// Without the proof environment it skips, so ordinary unit runs stay green.
@MainActor
final class AudioCacheProofTests: XCTestCase {
  private struct Stats: Decodable {
    let requests: Int
    let redirects: Int
    let pageRequests: Int
    let bytesSent: Int
    let aborted: Int
    let failed: Int
    let completed: Int
    let profile: String
    let failNextPage: Bool
    let ranges: [String]

    static func zero(profile: String) -> Stats {
      Stats(
        requests: 0, redirects: 0, pageRequests: 0, bytesSent: 0, aborted: 0,
        failed: 0, completed: 0, profile: profile, failNextPage: false, ranges: [])
    }
  }

  private struct Measurement {
    let mode: String
    let set: String
    let profile: String
    let position: Double
    let milliseconds: Double?
    let failure: String?
    let landed: Double?
    let stats: Stats
  }

  private struct Failure: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  private func url(_ base: URL, _ path: String) -> URL {
    base.appending(path: path)
  }

  private func control(
    _ base: URL, _ path: String, method: String = "POST", query: [URLQueryItem] = []
  ) async throws -> Data {
    var components = URLComponents(url: url(base, "control/" + path), resolvingAgainstBaseURL: false)!
    if !query.isEmpty { components.queryItems = query }
    var request = URLRequest(url: components.url!)
    request.httpMethod = method
    request.timeoutInterval = 10
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      throw Failure(message: "control \(path) failed")
    }
    return data
  }

  private func reset(_ base: URL) async throws {
    _ = try await control(base, "reset")
  }

  private func setProfile(_ base: URL, _ name: String) async throws {
    _ = try await control(base, "profile", query: [URLQueryItem(name: "name", value: name)])
  }

  private func stats(_ base: URL) async throws -> Stats {
    let data = try await control(base, "stats", method: "GET")
    return try JSONDecoder().decode(Stats.self, from: data)
  }

  private func makeSet(id: String, duration: Int) throws -> SavedSet {
    let json = """
      {"id":"\(id)","url":"https://www.youtube.com/watch?v=proof-\(id)","title":"Proof \(id)",
      "source":"youtube","tags":[],"createdAt":"2026-01-01T00:00:00.000Z",
      "metadataState":"enriched","downloadState":"ready","playlistIds":[],
      "playbackPositionSeconds":0,"listenCount":0,"finishCount":0,"durationSeconds":\(duration)}
      """
    return try JSONDecoder().decode(SavedSet.self, from: Data(json.utf8))
  }

  private func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

  /// Polling pause for this proof harness; keeps the main actor free for AVPlayer callbacks.
  private func pause(ms: Double) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      DispatchQueue.main.asyncAfter(deadline: .now() + ms / 1000) {
        continuation.resume()
      }
    }
  }

  /// Starts one player and measures from the play command until the engine actually reports
  /// playing, with the requested seek landed and media time advancing.
  private func measure(
    mode: String,
    set: SavedSet,
    base: URL,
    token: String,
    startAt: Double,
    profile: String,
    controlBase: URL?,
    timeout: Double = 20
  ) async throws -> Measurement {
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    let started = uptime()
    player.play(set: set, baseURL: base, token: token, startAt: startAt, autoplay: true)
    var failure: String?
    var milliseconds: Double?
    var landed: Double?
    while uptime() - started < timeout {
      if case .failed(let message) = player.state {
        failure = message
        break
      }
      if player.state == .playing, let av = player.player, av.timeControlStatus == .playing {
        let media = av.currentTime().seconds
        if media.isFinite, media >= max(0, startAt - 1), media <= startAt + 5 {
          milliseconds = (uptime() - started) * 1000
          landed = media
          break
        }
      }
      await pause(ms: 5)
    }
    if milliseconds == nil, failure == nil {
      failure = "timeout state=\(player.state) time=\(player.player?.currentTime().seconds ?? .nan)"
    }
    player.stop()
    await pause(ms: 25)
    let serverStats: Stats
    if let controlBase {
      serverStats = try await stats(controlBase)
    } else {
      serverStats = .zero(profile: profile)
    }
    return Measurement(
      mode: mode, set: set.id, profile: profile, position: startAt,
      milliseconds: milliseconds, failure: failure, landed: landed, stats: serverStats)
  }

  /// Local-file floor with no network and no service: seek after the item is ready, then
  /// play, timing from the command until AVPlayer reports the file playing at its place.
  private func measureLocalFile(
    path: String, startAt: Double, timeout: Double = 10
  ) async throws -> (ms: Double?, failure: String?, landed: Double?) {
    let item = AVPlayerItem(url: URL(fileURLWithPath: path))
    let player = AVPlayer(playerItem: item)
    player.volume = 0
    player.isMuted = true
    let started = uptime()
    while uptime() - started < timeout {
      if item.status == .failed {
        return (nil, "local item failed: \(item.error?.localizedDescription ?? "none")", nil)
      }
      if item.status == .readyToPlay { break }
      await pause(ms: 2)
    }
    guard item.status == .readyToPlay else { return (nil, "local item timeout", nil) }
    if startAt > 0.01 {
      player.seek(
        to: CMTime(seconds: startAt, preferredTimescale: 600),
        toleranceBefore: .zero, toleranceAfter: .zero
      ) { _ in }
      let seekDeadline = uptime() + 5
      while uptime() < seekDeadline {
        let media = player.currentTime().seconds
        if media.isFinite, abs(media - startAt) < 0.25 { break }
        await pause(ms: 2)
      }
    }
    player.play()
    while uptime() - started < timeout {
      if item.status == .failed {
        return (nil, "local item failed after play: \(item.error?.localizedDescription ?? "none")", nil)
      }
      if player.timeControlStatus == .playing {
        let media = player.currentTime().seconds
        if media.isFinite, media >= max(0, startAt - 1), media <= startAt + 5 {
          let elapsed = (uptime() - started) * 1000
          player.pause()
          return (elapsed, nil, media)
        }
      }
      await pause(ms: 2)
    }
    player.pause()
    return (nil, "local play timeout", nil)
  }

  private func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return .nan }
    let middle = sorted.count / 2
    if sorted.count % 2 == 0 {
      return (sorted[middle - 1] + sorted[middle]) / 2
    }
    return sorted[middle]
  }

  private func makeStore(_ directory: URL) throws -> SparseAudioStore {
    try SparseAudioStore(directory: directory)
  }

  private func warmUp(
    store: SparseAudioStore, set: SavedSet, base: URL, token: String, startAt: Double,
    threshold: Int
  ) async throws {
    AudioCache.debugOverrideEnabled = true
    AudioCache.debugStore = store
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    player.play(set: set, baseURL: base, token: token, startAt: startAt, autoplay: true)
    let deadline = uptime() + 15
    while uptime() < deadline {
      if case .failed = player.state { break }
      if player.state == .playing, let av = player.player {
        let media = av.currentTime().seconds
        if media.isFinite, media >= max(0, startAt - 1), media <= startAt + 5 { break }
      }
      await pause(ms: 10)
    }
    // Let the 60 s page window finish, then let its asynchronous store writes land.
    let storedDeadline = uptime() + 8
    while uptime() < storedDeadline {
      let stored = await store.totalBytesStored
      if stored >= threshold { break }
      await pause(ms: 20)
    }
    await pause(ms: 350)
    player.stop()
    await pause(ms: 100)
  }

  private func measureHoldback60(
    mode: String, set: SavedSet, apiBase: URL, controlBase: URL, token: String, startAt: Double,
    profile: String
  ) async throws -> Measurement {
    let storeDirectory = FileManager.default.temporaryDirectory.appending(
      path: "orbis-audio-cache-proof-holdback-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: storeDirectory) }
    let store = try makeStore(storeDirectory)
    AudioCache.debugOverrideEnabled = mode == "loader"
    AudioCache.debugStore = mode == "loader" ? store : nil
    try await reset(controlBase)
    try await setProfile(controlBase, profile)
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    let started = uptime()
    player.play(set: set, baseURL: apiBase, token: token, startAt: startAt, autoplay: true)
    var failure: String?
    while uptime() - started < 60 {
      if case .failed(let message) = player.state {
        failure = message
        break
      }
      await pause(ms: 100)
    }
    let serverStats = try await stats(controlBase)
    player.stop()
    await pause(ms: 40)
    return Measurement(
      mode: mode, set: set.id, profile: profile, position: startAt,
      milliseconds: 60_000, failure: failure, landed: nil, stats: serverStats)
  }

  private func runSeekDuringLoading(
    set: SavedSet, apiBase: URL, controlBase: URL, token: String, duration: Double
  ) async throws -> [String: Any] {
    let storeDirectory = FileManager.default.temporaryDirectory.appending(
      path: "orbis-audio-cache-proof-seek-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: storeDirectory) }
    let store = try makeStore(storeDirectory)
    try await reset(controlBase)
    try await setProfile(controlBase, "poor")
    AudioCache.debugOverrideEnabled = true
    AudioCache.debugStore = store
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    player.play(set: set, baseURL: apiBase, token: token, startAt: 0, autoplay: true)
    // Wait until the loader's first range task is in flight, then seek while loading.
    let requestDeadline = uptime() + 5
    var sawLoadingRequest = false
    while uptime() < requestDeadline {
      let current = try await stats(controlBase)
      if current.requests > 0 {
        sawLoadingRequest = true
        break
      }
      await pause(ms: 10)
    }
    let target = duration * 0.5
    await pause(ms: 80)
    let stateBeforeSeek = String(describing: player.state)
    player.seek(to: target)
    let deadline = uptime() + 20
    var landed: Double?
    var failure: String?
    var aborted = 0
    while uptime() < deadline {
      if case .failed(let message) = player.state {
        failure = message
        break
      }
      if player.state == .playing, let av = player.player {
        let media = av.currentTime().seconds
        if media.isFinite, media >= target - 1, media <= target + 5 {
          landed = media
          aborted = try await stats(controlBase).aborted
          break
        }
      }
      await pause(ms: 20)
    }
    if failure == nil, landed == nil { failure = "timeout seek" }
    let finalStats = try await stats(controlBase)
    player.stop()
    await pause(ms: 100)
    return [
      "sawLoadingRequest": sawLoadingRequest,
      "stateBeforeSeek": stateBeforeSeek,
      "landed": landed ?? -1,
      "desired": target,
      "aborted": max(aborted, finalStats.aborted),
      "failure": failure ?? "",
      "pageRequests": finalStats.pageRequests,
      "requests": finalStats.requests,
    ]
  }

  private func runFallback(
    set: SavedSet, apiBase: URL, controlBase: URL, token: String, profile: String,
    midPlayback: Bool
  ) async throws -> [String: Any] {
    let storeDirectory = FileManager.default.temporaryDirectory.appending(
      path: "orbis-audio-cache-proof-fallback-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: storeDirectory) }
    let store = try makeStore(storeDirectory)
    try await reset(controlBase)
    try await setProfile(controlBase, profile)
    AudioCache.debugOverrideEnabled = true
    AudioCache.debugStore = store
    if !midPlayback {
      _ = try await control(controlBase, "fail-next-page")
    }
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    let started = uptime()
    player.play(set: set, baseURL: apiBase, token: token, startAt: 0, autoplay: true)
    var positionBeforeFailure: Double?
    var failure: String?
    if midPlayback {
      let playingDeadline = uptime() + 15
      while uptime() < playingDeadline {
        if case .failed(let message) = player.state {
          failure = message
          break
        }
        if player.state == .playing, let av = player.player {
          let media = av.currentTime().seconds
          if media.isFinite, media > 0.25 {
            positionBeforeFailure = media
            _ = try await control(controlBase, "fail-next-page")
            break
          }
        }
        await pause(ms: 10)
      }
      if positionBeforeFailure == nil, failure == nil {
        failure = "never reached playing before arming failure"
      }
    }
    let fallbackDeadline = uptime() + 20
    var directScheme = ""
    var directLanded: Double?
    while uptime() < fallbackDeadline {
      if case .failed(let message) = player.state {
        failure = message
        break
      }
      if let asset = player.player?.currentItem?.asset as? AVURLAsset {
        directScheme = asset.url.scheme ?? ""
      }
      if directScheme == "http", player.state == .playing, let av = player.player {
        let media = av.currentTime().seconds
        if media.isFinite, media > 0.05 {
          directLanded = media
          break
        }
      }
      await pause(ms: 20)
    }
    if failure == nil, directLanded == nil {
      failure = "no direct fallback; scheme=\(directScheme) state=\(player.state)"
    }
    await pause(ms: 400)
    let stillPlaying = player.state == .playing
    let finalMedia = player.player?.currentTime().seconds ?? .nan
    let finalStats = try await stats(controlBase)
    player.stop()
    await pause(ms: 80)
    return [
      "profile": profile,
      "midPlayback": midPlayback,
      "positionBeforeFailure": positionBeforeFailure ?? -1,
      "scheme": directScheme,
      "landed": directLanded ?? -1,
      "finalMedia": finalMedia,
      "stillPlaying": stillPlaying,
      "seconds": uptime() - started,
      "failedRequests": finalStats.failed,
      "pageRequests": finalStats.pageRequests,
      "requests": finalStats.requests,
      "ranges": finalStats.ranges,
      "failure": failure ?? "",
    ]
  }

  func testAudioCacheProof() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard environment["ORBIS_PROOF_BASE_URL"] != nil,
      let baseString = environment["ORBIS_PROOF_BASE_URL"],
      let base = URL(string: baseString),
      let smallPath = environment["ORBIS_PROOF_SMALL_PATH"],
      let largePath = environment["ORBIS_PROOF_LARGE_PATH"],
      let outPath = environment["ORBIS_PROOF_OUT"]
    else {
      throw XCTSkip("Run with ORBIS_PROOF_BASE_URL, ORBIS_PROOF_SMALL_PATH, ORBIS_PROOF_LARGE_PATH and ORBIS_PROOF_OUT")
    }
    let apiBase = base.appending(path: "api")
    let token = "proof-token"
    let small = try makeSet(id: "small", duration: 19)
    let large = try makeSet(id: "large", duration: 9493)
    let fixtures: [(set: SavedSet, duration: Double, path: String)] = [
      (small, 19.0135, smallPath), (large, 9492.6735, largePath),
    ]
    let profileNames = ["wifi", "lte", "poorLte"]
    let serverProfiles = ["wifi", "lte", "poor"]
    let positions = [0.0, 0.5]
    var measurements: [Measurement] = []
    var localMeasurements: [[String: Any]] = []
    var warmStatsZero: [String: Bool] = [:]
    var failures: [String] = []

    // Local floor with no network: a file URL played by AVPlayer itself.
    AudioCache.debugOverrideEnabled = false
    AudioCache.debugStore = nil
    for fixture in fixtures {
      for fraction in positions {
        let startAt = fixture.duration * fraction
        for _ in 0..<10 {
          let result = try await measureLocalFile(path: fixture.path, startAt: startAt)
          if let failure = result.failure {
            failures.append("local \(fixture.set.id) \(fraction): \(failure)")
          }
          localMeasurements.append([
            "set": fixture.set.id, "position": fraction,
            "ms": result.ms ?? -1,
          ])
        }
      }
    }

    // Direct, loader empty and loader warm; 10 sequential runs each, one player at a time.
    for (profileIndex, profile) in profileNames.enumerated() {
      let serverProfile = serverProfiles[profileIndex]
      try await setProfile(base, serverProfile)
      for fixture in fixtures {
        for fraction in positions {
          let startAt = fixture.duration * fraction
          let warmDirectory = FileManager.default.temporaryDirectory.appending(
            path: "orbis-audio-cache-proof-warm-\(fixture.set.id)-\(profile)-\(fraction)-\(UUID().uuidString)",
            directoryHint: .isDirectory)
          let warmCacheable = fixture.set.id != "small"
          var warmStore: SparseAudioStore?
          if warmCacheable {
            let firstThreshold = 786_432
            let totalThreshold = fraction == 0 ? 786_432 : 1_572_864
            let seedStore = try makeStore(warmDirectory)
            try await warmUp(
              store: seedStore, set: fixture.set, base: apiBase, token: token, startAt: 0,
              threshold: firstThreshold)
            if fraction != 0 {
              try await warmUp(
                store: seedStore, set: fixture.set, base: apiBase, token: token, startAt: startAt,
                threshold: totalThreshold)
            }
            warmStore = try makeStore(warmDirectory)
          }

          for run in 0..<10 {
            // Direct URL, exactly today's asset.
            AudioCache.debugOverrideEnabled = false
            AudioCache.debugStore = nil
            try await reset(base)
            var result = try await measure(
              mode: "direct", set: fixture.set, base: apiBase, token: token, startAt: startAt,
              profile: profile, controlBase: base)
            measurements.append(result)
            if let failure = result.failure {
              failures.append("direct \(fixture.set.id) \(profile) \(fraction): \(failure)")
            }

            // Loader, cold/empty cache.
            let emptyDirectory = FileManager.default.temporaryDirectory.appending(
              path: "orbis-audio-cache-proof-empty-\(UUID().uuidString)",
              directoryHint: .isDirectory)
            let emptyStore = try makeStore(emptyDirectory)
            AudioCache.debugOverrideEnabled = true
            AudioCache.debugStore = emptyStore
            try await reset(base)
            result = try await measure(
              mode: "loaderEmpty", set: fixture.set, base: apiBase, token: token,
              startAt: startAt, profile: profile, controlBase: base)
            measurements.append(result)
            if let failure = result.failure {
              failures.append("loaderEmpty \(fixture.set.id) \(profile) \(fraction): \(failure)")
            }
            try? FileManager.default.removeItem(at: emptyDirectory)

            // Loader, warm cache loaded from disk in a fresh SparseAudioStore. The 247 KB
            // file fits no 256 KiB page under the half-file per-Set cap, so only the large
            // file has a warm-cache gate.
            if let warmStore {
              AudioCache.debugOverrideEnabled = true
              AudioCache.debugStore = warmStore
              try await reset(base)
              result = try await measure(
                mode: "loaderWarm", set: fixture.set, base: apiBase, token: token,
                startAt: startAt, profile: profile, controlBase: base)
              measurements.append(result)
              if let failure = result.failure {
                failures.append("loaderWarm \(fixture.set.id) \(profile) \(fraction): \(failure)")
              }
              let key = "\(fixture.set.id)/\(profile)/\(fraction)"
              let zeroNetwork =
                result.stats.requests == 0 && result.stats.bytesSent == 0
                && result.stats.redirects == 0 && result.stats.pageRequests == 0
              warmStatsZero[key] = (warmStatsZero[key] ?? true) && zeroNetwork
              if !zeroNetwork {
                failures.append(
                  "loaderWarm \(fixture.set.id) \(profile) \(fraction) run \(run): network requests=\(result.stats.requests) bytes=\(result.stats.bytesSent)"
                )
              }
            }
          }
          try? FileManager.default.removeItem(at: warmDirectory)
        }
      }
    }

    // Holdback: bytes the server sends during the first 60 s of playback.
    var holdback: [[String: Any]] = []
    for (profileIndex, profile) in profileNames.enumerated() {
      let serverProfile = serverProfiles[profileIndex]
      for fraction in positions {
        let startAt = 9492.6735 * fraction
        let direct = try await measureHoldback60(
          mode: "direct", set: large, apiBase: apiBase, controlBase: base, token: token,
          startAt: startAt, profile: serverProfile)
        let loader = try await measureHoldback60(
          mode: "loader", set: large, apiBase: apiBase, controlBase: base, token: token,
          startAt: startAt, profile: serverProfile)
        let ratio =
          direct.stats.bytesSent > 0
          ? Double(loader.stats.bytesSent) / Double(direct.stats.bytesSent) : .nan
        let passed =
          direct.failure == nil && loader.failure == nil && loader.stats.bytesSent > 0
          && Double(loader.stats.bytesSent) <= Double(direct.stats.bytesSent) * 1.10
        holdback.append([
          "profile": profile, "position": fraction,
          "directBytes": direct.stats.bytesSent, "loaderBytes": loader.stats.bytesSent,
          "ratio": ratio, "passed": passed,
          "directFailure": direct.failure ?? "", "loaderFailure": loader.failure ?? "",
        ])
        if !passed {
          failures.append(
            "holdback \(profile) \(fraction): loader \(loader.stats.bytesSent) vs direct \(direct.stats.bytesSent)")
        }
      }
    }

    // Seek while loading on the long Ogg.
    let seek = try await runSeekDuringLoading(
      set: large, apiBase: apiBase, controlBase: base, token: token, duration: 9492.6735)
    let seekPassed =
      (seek["sawLoadingRequest"] as? Bool == true)
      && (seek["failure"] as? String == "")
      && ((seek["aborted"] as? Int) ?? 0) > 0
      && ((seek["landed"] as? Double) ?? -1) > 4000
    if !seekPassed { failures.append("seekDuringLoading: \(seek)") }

    // A server failure halfway through loading, while the first page is still arriving.
    let fallbackMid = try await runFallback(
      set: large, apiBase: apiBase, controlBase: base, token: token, profile: "poorLte",
      midPlayback: true)
    let fallbackMidPassed =
      (fallbackMid["failure"] as? String == "")
      && (fallbackMid["scheme"] as? String == "http")
      && (fallbackMid["stillPlaying"] as? Bool == true)
      && ((fallbackMid["positionBeforeFailure"] as? Double) ?? -1) > 0
      && ((fallbackMid["landed"] as? Double) ?? -1) > 0
    if !fallbackMidPassed { failures.append("fallbackMid: \(fallbackMid)") }

    // A failure before playback starts also falls back directly, once.
    let fallbackEarly = try await runFallback(
      set: small, apiBase: apiBase, controlBase: base, token: token, profile: "wifi",
      midPlayback: false)
    let fallbackEarlyPassed =
      (fallbackEarly["failure"] as? String == "")
      && (fallbackEarly["scheme"] as? String == "http")
      && (fallbackEarly["stillPlaying"] as? Bool == true)
      && ((fallbackEarly["landed"] as? Double) ?? -1) > 0
    if !fallbackEarlyPassed { failures.append("fallbackEarly: \(fallbackEarly)") }

    // Summaries and the two timing gates.
    func medianFor(_ mode: String, _ set: String, _ profile: String, _ startAt: Double) -> Double? {
      let values = measurements.filter {
        $0.mode == mode && $0.set == set && $0.profile == profile
          && abs($0.position - startAt) < 0.001
      }.compactMap(\.milliseconds)
      guard values.count >= 10 else { return nil }
      return median(values)
    }
    func localMedian(_ set: String, _ fraction: Double) -> Double? {
      let values = localMeasurements.filter {
        ($0["set"] as? String) == set && abs((($0["position"] as? Double) ?? -1) - fraction) < 0.001
      }.compactMap { ($0["ms"] as? Double).flatMap { $0 >= 0 ? $0 : nil } }
      guard values.count >= 10 else { return nil }
      return median(values)
    }
    var medians: [[String: Any]] = []
    var gates: [[String: Any]] = []
    for fixture in fixtures {
      for fraction in positions {
        let local = localMedian(fixture.set.id, fraction) ?? .nan
        let startAt = fixture.duration * fraction
        let warmCacheable = fixture.set.id != "small"
        for profile in profileNames {
          guard
            let direct = medianFor("direct", fixture.set.id, profile, startAt),
            let empty = medianFor("loaderEmpty", fixture.set.id, profile, startAt)
          else {
            failures.append("missing medians \(fixture.set.id) \(profile) \(fraction)")
            continue
          }
          let warm =
            warmCacheable
            ? medianFor("loaderWarm", fixture.set.id, profile, startAt) : nil
          if warmCacheable, warm == nil {
            failures.append("missing warm median \(fixture.set.id) \(profile) \(fraction)")
            continue
          }
          var row: [String: Any] = [
            "set": fixture.set.id, "profile": profile, "position": fraction,
            "directMs": direct, "emptyMs": empty, "localMs": local,
          ]
          row["warmMs"] = warm.map { $0 as Any } ?? NSNull()
          medians.append(row)
          let emptyWithin50 = empty <= direct + 50
          var gate: [String: Any] = [
            "set": fixture.set.id, "profile": profile, "position": fraction,
            "emptyDeltaMs": empty - direct, "emptyWithin50": emptyWithin50,
          ]
          if !emptyWithin50 {
            failures.append(
              "empty-cache median slower by \(String(format: "%.1f", empty - direct)) ms: \(fixture.set.id) \(profile) \(fraction)"
            )
          }
          if let warm {
            let warmWithin50 = warm <= local + 50
            gate["warmDeltaMs"] = warm - local
            gate["warmWithin50"] = warmWithin50
            if !warmWithin50 {
              failures.append(
                "warm median vs local by \(String(format: "%.1f", warm - local)) ms: \(fixture.set.id) \(profile) \(fraction)"
              )
            }
          } else {
            gate["warmGate"] =
              "not applicable: 247109-byte file fits no 256 KiB page under the half-file per-Set cap"
          }
          gates.append(gate)
        }
      }
    }

    let report: [String: Any] = [
      "generatedAt": ISO8601DateFormatter().string(from: Date()),
      "measurements": measurements.map { row -> [String: Any] in
        [
          "mode": row.mode, "set": row.set, "profile": row.profile,
          "position": row.position, "ms": row.milliseconds ?? -1,
          "landed": row.landed ?? -1, "failure": row.failure ?? "",
          "bytesSent": row.stats.bytesSent, "requests": row.stats.requests,
        ]
      },
      "local": localMeasurements,
      "medians": medians,
      "gates": gates,
      "warmZeroNetwork": warmStatsZero,
      "holdback60s": holdback,
      "seekDuringLoading": seek,
      "fallbackMidPlayback": fallbackMid,
      "fallbackEarly": fallbackEarly,
      "failures": failures,
      "passed": failures.isEmpty,
    ]
    let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: URL(fileURLWithPath: outPath), options: .atomic)
    let summary: [String: Any] = [
      "passed": failures.isEmpty, "failures": failures, "gates": gates,
      "holdback60s": holdback, "seekDuringLoading": seek,
      "fallbackMidPlayback": fallbackMid, "fallbackEarly": fallbackEarly,
      "out": outPath,
    ]
    let summaryData = try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
    print("AUDIO_CACHE_PROOF \(String(data: summaryData, encoding: .utf8) ?? "{}")")
    XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
  }
}
