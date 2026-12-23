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

  private func makeSet(id: String, duration: Int?) throws -> SavedSet {
    let durationText = duration.map(String.init) ?? "null"
    let json = """
      {"id":"\(id)","url":"https://www.youtube.com/watch?v=proof-\(id)","title":"Proof \(id)",
      "source":"youtube","tags":[],"createdAt":"2026-01-01T00:00:00.000Z",
      "metadataState":"enriched","downloadState":"ready","playlistIds":[],
      "playbackPositionSeconds":0,"listenCount":0,"finishCount":0,"durationSeconds":\(durationText)}
      """
    return try JSONDecoder().decode(SavedSet.self, from: Data(json.utf8))
  }

  private func setOffline(_ base: URL, _ offline: Bool) async throws {
    _ = try await control(
      base, "offline", query: [URLQueryItem(name: "on", value: offline ? "1" : "0")])
  }

  private func setTruncatePages(_ base: URL, _ on: Bool) async throws {
    _ = try await control(
      base, "truncate-pages", query: [URLQueryItem(name: "on", value: on ? "1" : "0")])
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
    player.isMuted = true
    player.volume = 0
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

  private func waitPlaying(
    _ player: AudioPlayer, startAt: Double = 0, timeout: Double = 20
  ) async -> String? {
    let started = uptime()
    while uptime() - started < timeout {
      if case .failed(let message) = player.state { return message }
      if player.state == .playing, let av = player.player, av.timeControlStatus == .playing {
        let media = av.currentTime().seconds
        if media.isFinite, media >= max(0, startAt - 1), media <= startAt + 5 { return nil }
      }
      await pause(ms: 10)
    }
    return "timeout state=\(player.state) time=\(player.player?.currentTime().seconds ?? .nan)"
  }

  private func watchPlayback(
    _ player: AudioPlayer,
    wallSeconds: Double,
    expectedRate: Double,
    toleranceLag: Double,
    sampleMs: Double = 100,
    tick: (@MainActor (Double) async throws -> Bool)? = nil
  ) async throws -> [String: Any] {
    let initialItem = player.player?.currentItem.map { ObjectIdentifier($0) }
    let startedWall = uptime()
    let startedMedia = player.player?.currentTime().seconds ?? .nan
    let firstMedia = startedMedia.isFinite ? startedMedia : 0
    var lastMedia = firstMedia
    var lastAdvanceWall = startedWall
    var maxStalled = 0.0
    var maxLag = -Double.infinity
    var failure: String?
    var stoppedEarly = false
    while uptime() - startedWall < wallSeconds {
      let wall = uptime()
      let elapsed = wall - startedWall
      if case .failed(let message) = player.state {
        failure = message
        break
      }
      if let av = player.player {
        let media = av.currentTime().seconds
        if media.isFinite {
          if media > lastMedia + 0.001 {
            lastMedia = media
            lastAdvanceWall = wall
          }
          maxStalled = max(maxStalled, wall - lastAdvanceWall)
          maxLag = max(maxLag, (firstMedia + elapsed * expectedRate) - media)
        }
      }
      if let tick, try await tick(elapsed) {
        stoppedEarly = true
        break
      }
      await pause(ms: sampleMs)
    }
    let currentItem = player.player?.currentItem.map { ObjectIdentifier($0) }
    return [
      "failure": failure ?? "",
      "maxLag": maxLag.isFinite ? maxLag : 0,
      "maxStalled": maxStalled,
      "toleranceLag": toleranceLag,
      "itemChanged": currentItem != initialItem,
      "finalMedia": lastMedia,
      "elapsed": uptime() - startedWall,
      "finalState": String(describing: player.state),
      "finalTimeControl": player.player?.timeControlStatus == .playing,
      "stoppedEarly": stoppedEarly,
    ]
  }

  private func runDisabledCleanup() async throws -> [String: Any] {
    let directory = FileManager.default.temporaryDirectory.appending(
      path: "orbis-audio-cache-cleanup-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer {
      AudioCache.debugDirectory = nil
      AudioCache.debugStore = nil
      try? FileManager.default.removeItem(at: directory)
    }
    AudioCache.debugDirectory = directory
    AudioCache.debugOverrideEnabled = false
    AudioCache.debugStore = nil
    let marker = directory.appending(path: "marker")
    func createMarker() throws {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data("x".utf8).write(to: marker)
    }
    func waitGone(_ condition: () async -> Bool) async -> Bool {
      let deadline = uptime() + 3
      while uptime() < deadline {
        if await condition() { return true }
        await pause(ms: 20)
      }
      return await condition()
    }
    try createMarker()
    AudioCache.prepare()
    let prepareRemoved = await waitGone {
      !FileManager.default.fileExists(atPath: directory.path)
    }
    try createMarker()
    AudioCache.clear()
    let clearRemoved = await waitGone {
      !FileManager.default.fileExists(atPath: directory.path)
    }

    let page = Int(SparseAudioStore.pageBytes)
    let set = try makeSet(id: "cleanup-set", duration: 60)
    let store = try makeStore(directory)
    let key = SparseAudioStore.Key(
      setId: set.id, fileSize: Int64(page * 2),
      fingerprint: AudioResourceLoader.fingerprint(for: set))
    let wrote = try await store.write(page: 0, of: key, data: Data(repeating: 7, count: page))
    AudioCache.debugStore = nil
    AudioCache.remove(setId: set.id)
    let removeRemoved = await waitGone {
      guard let checker = try? SparseAudioStore(directory: directory) else { return false }
      return (try? await checker.read(key: key, range: 0..<Int64(page))) == nil
    }
    return [
      "prepareRemoved": prepareRemoved,
      "clearRemoved": clearRemoved,
      "wrote": wrote,
      "removeRemoved": removeRemoved,
    ]
  }

  private func makeStore(_ directory: URL) throws -> SparseAudioStore {
    try SparseAudioStore(directory: directory)
  }

  private func prefillWarmCache(
    directory: URL, path: String, pages: [Int], set: SavedSet
  ) async throws {
    let store = try makeStore(directory)
    let url = URL(fileURLWithPath: path)
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    let pageBytes = Int(SparseAudioStore.pageBytes)
    let key = SparseAudioStore.Key(
      setId: set.id, fileSize: Int64(data.count),
      fingerprint: AudioResourceLoader.fingerprint(for: set))
    for page in pages {
      let start = page * pageBytes
      let count = min(pageBytes, data.count - start)
      _ = try await store.write(page: page, of: key, data: data.subdata(in: start..<(start + count)))
    }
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
      _ = try await control(controlBase, "bad-range")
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
            _ = try await control(controlBase, "bad-range")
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

  private func runNetworkAway(
    set: SavedSet, apiBase: URL, controlBase: URL, token: String,
    profile: String = "wifi", beforeOffline: Double, offlineSeconds: Double,
    afterReturn: Double
  ) async throws -> [String: Any] {
    let storeDirectory = FileManager.default.temporaryDirectory.appending(
      path: "orbis-audio-cache-network-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: storeDirectory) }
    let store = try makeStore(storeDirectory)
    try await reset(controlBase)
    try await setProfile(controlBase, profile)
    AudioCache.debugOverrideEnabled = true
    AudioCache.debugStore = store
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    player.play(set: set, baseURL: apiBase, token: token, startAt: 0, autoplay: true)
    if let failure = await waitPlaying(player) {
      player.stop()
      return ["failure": "never played: \(failure)"]
    }
    var offline = false
    var backOnline = false
    var resumed = false
    var offlineAt: Double?
    var onlineAt: Double?
    var resumedAt: Double?
    var requestsAtOffline = 0
    var bytesBeforeOffline = 0
    var nextResumeCheck = 0.0
    let totalBudget = beforeOffline + offlineSeconds + afterReturn + 60
    let watch = try await watchPlayback(
      player, wallSeconds: totalBudget, expectedRate: 1, toleranceLag: 1.0
    ) { elapsed in
      if !offline, !backOnline, elapsed >= beforeOffline {
        try await self.setOffline(controlBase, true)
        offline = true
        offlineAt = elapsed
        let snapshot = try await self.stats(controlBase)
        requestsAtOffline = snapshot.requests
        bytesBeforeOffline = snapshot.bytesSent
      } else if offline, !backOnline, elapsed >= beforeOffline + offlineSeconds {
        try await self.setOffline(controlBase, false)
        backOnline = true
        onlineAt = elapsed
        nextResumeCheck = elapsed
      }
      if backOnline, !resumed, elapsed >= nextResumeCheck {
        nextResumeCheck = elapsed + 0.5
        let snapshot = try await self.stats(controlBase)
        if snapshot.requests > requestsAtOffline {
          resumed = true
          resumedAt = elapsed
        }
      }
      if let resumedAt, elapsed >= resumedAt + afterReturn { return true }
      return false
    }
    let finalStats = try await stats(controlBase)
    player.stop()
    await pause(ms: 50)
    var result = watch
    result["offlineTriggered"] = offline
    result["backOnline"] = backOnline
    result["resumed"] = resumed
    result["offlineAt"] = offlineAt ?? -1
    result["onlineAt"] = onlineAt ?? -1
    result["resumedAt"] = resumedAt ?? -1
    result["requestsAtOffline"] = requestsAtOffline
    result["bytesBeforeOffline"] = bytesBeforeOffline
    result["finalRequests"] = finalStats.requests
    result["failedRequests"] = finalStats.failed
    return result
  }

  private func runSignalDrops(
    set: SavedSet, apiBase: URL, controlBase: URL, token: String,
    dropInterval: Double = 30, dropSeconds: Double = 5, drops: Int = 9,
    wallSeconds: Double = 300, checkBytesPerSecond: String = "signal"
  ) async throws -> [String: Any] {
    let storeDirectory = FileManager.default.temporaryDirectory.appending(
      path: "orbis-audio-cache-signal-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: storeDirectory) }
    let store = try makeStore(storeDirectory)
    try await reset(controlBase)
    try await setProfile(controlBase, checkBytesPerSecond)
    AudioCache.debugOverrideEnabled = true
    AudioCache.debugStore = store
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    player.play(set: set, baseURL: apiBase, token: token, startAt: 0, autoplay: true)
    if let failure = await waitPlaying(player) {
      player.stop()
      return ["failure": "never played: \(failure)"]
    }
    var offline = false
    var dropsStarted = 0
    let watch = try await watchPlayback(
      player, wallSeconds: wallSeconds + 30, expectedRate: 1, toleranceLag: 1.0
    ) { elapsed in
      let desired = (1...max(1, drops)).contains { index in
        let start = Double(index) * dropInterval
        return index <= drops && elapsed >= start && elapsed < start + dropSeconds
      }
      if desired != offline {
        try await self.setOffline(controlBase, desired)
        offline = desired
        if desired { dropsStarted += 1 }
      }
      return elapsed >= wallSeconds
    }
    if offline { try await setOffline(controlBase, false) }
    let finalStats = try await stats(controlBase)
    player.stop()
    await pause(ms: 50)
    var result = watch
    result["dropsStarted"] = dropsStarted
    result["failedRequests"] = finalStats.failed
    result["requests"] = finalStats.requests
    result["bytesSent"] = finalStats.bytesSent
    return result
  }

  private func runSkips(
    set: SavedSet, apiBase: URL, controlBase: URL, token: String,
    cycles: Int = 5, playbackSeconds: Double = 180, rate: Float = 4
  ) async throws -> [String: Any] {
    let storeDirectory = FileManager.default.temporaryDirectory.appending(
      path: "orbis-audio-cache-skips-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: storeDirectory) }
    let store = try makeStore(storeDirectory)
    try await reset(controlBase)
    try await setProfile(controlBase, "wifi")
    AudioCache.debugOverrideEnabled = true
    AudioCache.debugStore = store
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    player.play(set: set, baseURL: apiBase, token: token, startAt: 0, autoplay: true)
    if let failure = await waitPlaying(player) {
      player.stop()
      return ["failure": "never played: \(failure)"]
    }
    await pause(ms: 300)
    var target = player.player?.currentTime().seconds ?? 0
    var seekFailure: String?
    for _ in 0..<cycles {
      for delta in [15.0, 30.0, -15.0, 15.0] {
        target += delta
        player.seek(to: target)
        await pause(ms: 80)
        if case .failed(let message) = player.state {
          seekFailure = message
          break
        }
      }
      if seekFailure != nil { break }
    }
    if let seekFailure {
      player.stop()
      return ["failure": "seek failed: \(seekFailure)"]
    }
    if let failure = await waitPlaying(player, startAt: target, timeout: 10) {
      player.stop()
      return ["failure": "after skips: \(failure)"]
    }
    player.player?.rate = rate
    let mediaAtStart = player.player?.currentTime().seconds ?? .nan
    let wallBudget = playbackSeconds / Double(rate) + 30
    let watch = try await watchPlayback(
      player, wallSeconds: wallBudget, expectedRate: Double(rate),
      toleranceLag: max(2.0, Double(rate) * 0.5), sampleMs: 50
    ) { _ in
      let media = player.player?.currentTime().seconds ?? .nan
      return media.isFinite && media >= mediaAtStart + playbackSeconds
    }
    let mediaAtEnd = player.player?.currentTime().seconds ?? .nan
    player.stop()
    await pause(ms: 50)
    var result = watch
    result["targetAfterSkips"] = target
    result["mediaAtStart"] = mediaAtStart
    result["mediaAtEnd"] = mediaAtEnd
    result["playbackRate"] = Double(rate)
    result["mediaSeconds"] = mediaAtEnd - mediaAtStart
    return result
  }

  private func runNoDuration(
    apiBase: URL, controlBase: URL, token: String,
    mediaSeconds: Double = 300, rate: Float = 4
  ) async throws -> [String: Any] {
    let set = try makeSet(id: "large", duration: nil)
    let storeDirectory = FileManager.default.temporaryDirectory.appending(
      path: "orbis-audio-cache-noduration-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: storeDirectory) }
    let store = try makeStore(storeDirectory)
    try await reset(controlBase)
    try await setProfile(controlBase, "wifi")
    AudioCache.debugOverrideEnabled = true
    AudioCache.debugStore = store
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    player.play(set: set, baseURL: apiBase, token: token, startAt: 0, autoplay: true)
    if let failure = await waitPlaying(player) {
      player.stop()
      return ["failure": "never played: \(failure)"]
    }
    player.player?.rate = rate
    let mediaAtStart = player.player?.currentTime().seconds ?? .nan
    let wallBudget = mediaSeconds / Double(rate) + 30
    let watch = try await watchPlayback(
      player, wallSeconds: wallBudget, expectedRate: Double(rate),
      toleranceLag: max(2.0, Double(rate) * 0.5), sampleMs: 50
    ) { _ in
      let media = player.player?.currentTime().seconds ?? .nan
      return media.isFinite && media >= mediaAtStart + mediaSeconds
    }
    let mediaAtEnd = player.player?.currentTime().seconds ?? .nan
    let finalStats = try await stats(controlBase)
    player.stop()
    await pause(ms: 50)
    var result = watch
    result["mediaAtStart"] = mediaAtStart
    result["mediaAtEnd"] = mediaAtEnd
    result["mediaSeconds"] = mediaAtEnd - mediaAtStart
    result["playbackRate"] = Double(rate)
    result["requests"] = finalStats.requests
    result["bytesSent"] = finalStats.bytesSent
    return result
  }

  private func runMp3(
    set: SavedSet, apiBase: URL, controlBase: URL, token: String
  ) async throws -> [String: Any] {
    let storeDirectory = FileManager.default.temporaryDirectory.appending(
      path: "orbis-audio-cache-mp3-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: storeDirectory) }
    let store = try makeStore(storeDirectory)
    try await reset(controlBase)
    try await setProfile(controlBase, "wifi")
    AudioCache.debugOverrideEnabled = true
    AudioCache.debugStore = store
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    let started = uptime()
    player.play(set: set, baseURL: apiBase, token: token, startAt: 0, autoplay: true)
    var sawLoader = false
    var scheme = ""
    var landed: Double?
    var failure: String?
    while uptime() - started < 15 {
      if case .failed(let message) = player.state {
        failure = message
        break
      }
      if let asset = player.player?.currentItem?.asset as? AVURLAsset {
        let current = asset.url.scheme ?? ""
        if current == "orbis-audio-cache" { sawLoader = true }
        scheme = current
      }
      if scheme == "http", player.state == .playing, let av = player.player {
        let media = av.currentTime().seconds
        if media.isFinite, media > 0.05 {
          landed = media
          break
        }
      }
      await pause(ms: 10)
    }
    if landed == nil, failure == nil {
      failure = "mp3 did not play via direct URL; scheme=\(scheme) state=\(player.state)"
    }
    await pause(ms: 400)
    let stillPlaying = player.state == .playing
    let finalMedia = player.player?.currentTime().seconds ?? .nan
    let finalStats = try await stats(controlBase)
    player.stop()
    await pause(ms: 50)
    return [
      "sawLoader": sawLoader,
      "scheme": scheme,
      "landed": landed ?? -1,
      "finalMedia": finalMedia,
      "stillPlaying": stillPlaying,
      "failure": failure ?? "",
      "ranges": finalStats.ranges,
      "requests": finalStats.requests,
    ]
  }

  private func runBackoffHold(
    set: SavedSet, apiBase: URL, controlBase: URL, token: String
  ) async throws -> [String: Any] {
    let storeDirectory = FileManager.default.temporaryDirectory.appending(
      path: "orbis-audio-cache-backoff-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: storeDirectory) }
    let store = try makeStore(storeDirectory)
    try await reset(controlBase)
    try await setProfile(controlBase, "wifi")
    AudioCache.debugOverrideEnabled = true
    AudioCache.debugStore = store
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    player.play(set: set, baseURL: apiBase, token: token, startAt: 0, autoplay: true)
    if let failure = await waitPlaying(player) {
      player.stop()
      return ["failure": "never played: \(failure)"]
    }
    let offlineAt = uptime()
    try await setOffline(controlBase, true)
    var lastFailed = 0
    var attemptTimes: [Double] = []
    while uptime() - offlineAt < 15 {
      let snapshot = try await stats(controlBase)
      if snapshot.failed > lastFailed {
        for _ in 0..<(snapshot.failed - lastFailed) {
          attemptTimes.append(uptime() - offlineAt)
        }
        lastFailed = snapshot.failed
      }
      await pause(ms: 50)
    }
    var scheme = ""
    if let asset = player.player?.currentItem?.asset as? AVURLAsset {
      scheme = asset.url.scheme ?? ""
    }
    let state = String(describing: player.state)
    player.stop()
    await pause(ms: 50)
    try await setOffline(controlBase, false)
    let intervals = zip(attemptTimes.dropFirst(), attemptTimes).map(-)
    return [
      "attempts": attemptTimes,
      "intervals": intervals,
      "count": attemptTimes.count,
      "minInterval": intervals.min() ?? -1,
      "maxInterval": intervals.max() ?? -1,
      "scheme": scheme,
      "state": state,
    ]
  }

  private func runConnectionFaultRetry(
    set: SavedSet, apiBase: URL, controlBase: URL, token: String
  ) async throws -> [String: Any] {
    let storeDirectory = FileManager.default.temporaryDirectory.appending(
      path: "orbis-audio-cache-connection-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: storeDirectory) }
    let store = try makeStore(storeDirectory)
    try await reset(controlBase)
    try await setProfile(controlBase, "wifi")
    AudioCache.debugOverrideEnabled = true
    AudioCache.debugStore = store
    _ = try await control(controlBase, "fail-next-page")
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    player.play(set: set, baseURL: apiBase, token: token, startAt: 0, autoplay: true)
    await pause(ms: 3000)
    let duringStats = try await stats(controlBase)
    var duringScheme = ""
    if let asset = player.player?.currentItem?.asset as? AVURLAsset {
      duringScheme = asset.url.scheme ?? ""
    }
    let duringState = String(describing: player.state)
    _ = try await control(controlBase, "clear-fail")
    let failure = await waitPlaying(player, timeout: 20)
    var afterScheme = ""
    if let asset = player.player?.currentItem?.asset as? AVURLAsset {
      afterScheme = asset.url.scheme ?? ""
    }
    let landed = player.player?.currentTime().seconds ?? .nan
    let finalStats = try await stats(controlBase)
    player.stop()
    await pause(ms: 50)
    return [
      "duringFailed": duringStats.failed,
      "duringScheme": duringScheme,
      "duringState": duringState,
      "failure": failure ?? "",
      "afterScheme": afterScheme,
      "landed": landed.isFinite ? landed : -1,
      "finalFailed": finalStats.failed,
    ]
  }

  private func runEarlyEndFallback(
    set: SavedSet, apiBase: URL, controlBase: URL, token: String
  ) async throws -> [String: Any] {
    let storeDirectory = FileManager.default.temporaryDirectory.appending(
      path: "orbis-audio-cache-early-end-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: storeDirectory) }
    let store = try makeStore(storeDirectory)
    try await reset(controlBase)
    try await setProfile(controlBase, "wifi")
    try await setTruncatePages(controlBase, true)
    AudioCache.debugOverrideEnabled = true
    AudioCache.debugStore = store
    let player = AudioPlayer()
    player.player?.volume = 0
    player.player?.isMuted = true
    let started = uptime()
    player.play(set: set, baseURL: apiBase, token: token, startAt: 0, autoplay: true)
    var failure: String?
    var scheme = ""
    var landed: Double?
    while uptime() - started < 25 {
      if case .failed(let message) = player.state {
        failure = message
        break
      }
      if let asset = player.player?.currentItem?.asset as? AVURLAsset {
        scheme = asset.url.scheme ?? ""
      }
      if scheme == "http", player.state == .playing, let av = player.player {
        let media = av.currentTime().seconds
        if media.isFinite, media > 0.05 {
          landed = media
          break
        }
      }
      await pause(ms: 20)
    }
    if landed == nil, failure == nil { failure = "no direct fallback; scheme=\(scheme)" }
    await pause(ms: 400)
    let stillPlaying = player.state == .playing
    let statsAtEnd = try await stats(controlBase)
    player.stop()
    await pause(ms: 50)
    try await setTruncatePages(controlBase, false)
    let pageRequests = statsAtEnd.ranges.filter { $0.hasSuffix("-262143") }.count
    return [
      "failure": failure ?? "",
      "scheme": scheme,
      "landed": landed ?? -1,
      "stillPlaying": stillPlaying,
      "loaderPageAttempts": pageRequests,
      "elapsed": uptime() - started,
    ]
  }

  func testRetryFixes() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let baseString = environment["ORBIS_PROOF_BASE_URL"], let base = URL(string: baseString),
      environment["ORBIS_PROOF_OUT"] != nil
    else { throw XCTSkip("Run with proof environment") }
    let apiBase = base.appending(path: "api")
    let token = "proof-token"
    let large = try makeSet(id: "large", duration: 9493)
    let backoff = try await runBackoffHold(
      set: large, apiBase: apiBase, controlBase: base, token: token)
    let connection = try await runConnectionFaultRetry(
      set: large, apiBase: apiBase, controlBase: base, token: token)
    let earlyEnd = try await runEarlyEndFallback(
      set: large, apiBase: apiBase, controlBase: base, token: token)
    let report: [String: Any] = [
      "backoff": backoff, "connectionFault": connection, "earlyEnd": earlyEnd,
    ]
    let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    print("RETRY_FIXES \(String(data: data, encoding: .utf8) ?? "{}")")
    if let out = environment["ORBIS_PROOF_OUT"] {
      try data.write(to: URL(fileURLWithPath: out), options: .atomic)
    }
    XCTAssertGreaterThanOrEqual(backoff["count"] as? Int ?? 0, 4, "\(backoff)")
    XCTAssertLessThanOrEqual(backoff["count"] as? Int ?? 99, 6, "\(backoff)")
    XCTAssertGreaterThanOrEqual(backoff["minInterval"] as? Double ?? -1, 0.6, "\(backoff)")
    XCTAssertLessThanOrEqual(backoff["maxInterval"] as? Double ?? 99, 6.5, "\(backoff)")
    XCTAssertEqual(backoff["scheme"] as? String, "orbis-audio-cache", "\(backoff)")
    XCTAssertEqual(connection["failure"] as? String, "", "\(connection)")
    XCTAssertGreaterThan(connection["duringFailed"] as? Int ?? 0, 0, "\(connection)")
    XCTAssertEqual(connection["duringScheme"] as? String, "orbis-audio-cache", "\(connection)")
    XCTAssertEqual(connection["afterScheme"] as? String, "orbis-audio-cache", "\(connection)")
    XCTAssertNotEqual(connection["duringState"] as? String, "failed", "\(connection)")
    XCTAssertEqual(earlyEnd["failure"] as? String, "", "\(earlyEnd)")
    XCTAssertEqual(earlyEnd["scheme"] as? String, "http", "\(earlyEnd)")
    XCTAssertEqual(earlyEnd["stillPlaying"] as? Bool, true, "\(earlyEnd)")
    XCTAssertEqual(earlyEnd["loaderPageAttempts"] as? Int, 4, "\(earlyEnd)")
  }

  func testAudioCacheProof() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard environment["ORBIS_PROOF_BASE_URL"] != nil,
      let baseString = environment["ORBIS_PROOF_BASE_URL"],
      let base = URL(string: baseString),
      let smallPath = environment["ORBIS_PROOF_SMALL_PATH"],
      let largePath = environment["ORBIS_PROOF_LARGE_PATH"],
      environment["ORBIS_PROOF_MP3_PATH"] != nil,
      let outPath = environment["ORBIS_PROOF_OUT"]
    else {
      throw XCTSkip("Run with ORBIS_PROOF_BASE_URL, the three fixtures and ORBIS_PROOF_OUT")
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
            let pageBytes = Int(SparseAudioStore.pageBytes)
            let fileSize = Int64(
              (try FileManager.default.attributesOfItem(atPath: fixture.path)[.size] as? NSNumber)?.int64Value
                ?? 0)
            let ahead = Int64(
              (AudioResourceLoader.readAheadSeconds * Double(fileSize) / fixture.duration).rounded(.up))
            let windowPages = Int((ahead + Int64(pageBytes) - 1) / Int64(pageBytes))
            var pages = Array(0..<windowPages)
            if fraction != 0 {
              let startPage = 61_341_696 / pageBytes
              pages += Array(startPage..<(startPage + windowPages))
            }
            try await prefillWarmCache(
              directory: warmDirectory, path: fixture.path, pages: pages, set: fixture.set)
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

    // Cache folder cleanup while the flag is off.
    let cleanup = try await runDisabledCleanup()
    let cleanupPassed =
      (cleanup["prepareRemoved"] as? Bool == true)
      && (cleanup["clearRemoved"] as? Bool == true)
      && (cleanup["wrote"] as? Bool == true)
      && (cleanup["removeRemoved"] as? Bool == true)
    if !cleanupPassed { failures.append("disabledCleanup: \(cleanup)") }

    // Network away for a long interval, then back; no gap and no item reload.
    let networkAway = try await runNetworkAway(
      set: large, apiBase: apiBase, controlBase: base, token: token,
      beforeOffline: 120, offlineSeconds: 600, afterReturn: 15)
    let networkAwayPassed =
      (networkAway["failure"] as? String == "")
      && (networkAway["itemChanged"] as? Bool == false)
      && (networkAway["offlineTriggered"] as? Bool == true)
      && (networkAway["backOnline"] as? Bool == true)
      && (networkAway["resumed"] as? Bool == true)
      && ((networkAway["maxLag"] as? Double) ?? 99) <= 1.0
      && ((networkAway["maxStalled"] as? Double) ?? 99) <= 1.0
      && (networkAway["finalState"] as? String == "playing")
    if !networkAwayPassed { failures.append("networkAway: \(networkAway)") }

    // Signal drops 5 s in every 30 s for 5 min at 200 KB/s.
    let signalDrops = try await runSignalDrops(
      set: large, apiBase: apiBase, controlBase: base, token: token)
    let signalDropsPassed =
      (signalDrops["failure"] as? String == "")
      && (signalDrops["itemChanged"] as? Bool == false)
      && ((signalDrops["dropsStarted"] as? Int) ?? 0) == 9
      && ((signalDrops["failedRequests"] as? Int) ?? 0) > 0
      && ((signalDrops["maxLag"] as? Double) ?? 99) <= 1.0
      && ((signalDrops["maxStalled"] as? Double) ?? 99) <= 1.0
      && (signalDrops["finalState"] as? String == "playing")
    if !signalDropsPassed { failures.append("signalDrops: \(signalDrops)") }

    // Quick skips inside the buffer, then 3 min of media at 4x.
    let skips = try await runSkips(
      set: large, apiBase: apiBase, controlBase: base, token: token,
      cycles: 5, playbackSeconds: 180, rate: 4)
    let skipsPassed =
      (skips["failure"] as? String == "")
      && (skips["itemChanged"] as? Bool == false)
      && (skips["stoppedEarly"] as? Bool == true)
      && ((skips["mediaSeconds"] as? Double) ?? 0) >= 180
      && ((skips["maxStalled"] as? Double) ?? 99) <= 1.0
      && (skips["finalState"] as? String == "playing")
    if !skipsPassed { failures.append("skips: \(skips)") }

    // A Set with no duration plays 5 min of media at 4x.
    let noDuration = try await runNoDuration(
      apiBase: apiBase, controlBase: base, token: token, mediaSeconds: 300, rate: 4)
    let noDurationPassed =
      (noDuration["failure"] as? String == "")
      && (noDuration["itemChanged"] as? Bool == false)
      && (noDuration["stoppedEarly"] as? Bool == true)
      && ((noDuration["mediaSeconds"] as? Double) ?? 0) >= 300
      && ((noDuration["maxStalled"] as? Double) ?? 99) <= 1.0
      && (noDuration["finalState"] as? String == "playing")
    if !noDurationPassed { failures.append("noDuration: \(noDuration)") }

    // mp3 response content type sends the loader to the direct URL.
    let mp3Set = try makeSet(id: "mp3", duration: 60)
    let mp3 = try await runMp3(
      set: mp3Set, apiBase: apiBase, controlBase: base, token: token)
    let mp3Passed =
      (mp3["failure"] as? String == "")
      && (mp3["sawLoader"] as? Bool == true)
      && (mp3["scheme"] as? String == "http")
      && ((mp3["landed"] as? Double) ?? -1) > 0
      && (mp3["stillPlaying"] as? Bool == true)
    if !mp3Passed { failures.append("mp3: \(mp3)") }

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
      "disabledCleanup": cleanup,
      "networkAway": networkAway,
      "signalDrops": signalDrops,
      "skips": skips,
      "noDuration": noDuration,
      "mp3": mp3,
      "failures": failures,
      "passed": failures.isEmpty,
    ]
    let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: URL(fileURLWithPath: outPath), options: .atomic)
    let summary: [String: Any] = [
      "passed": failures.isEmpty, "failures": failures, "gates": gates,
      "holdback60s": holdback, "seekDuringLoading": seek,
      "fallbackMidPlayback": fallbackMid, "fallbackEarly": fallbackEarly,
      "disabledCleanup": cleanup, "networkAway": networkAway, "signalDrops": signalDrops,
      "skips": skips, "noDuration": noDuration, "mp3": mp3,
      "out": outPath,
    ]
    let summaryData = try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
    print("AUDIO_CACHE_PROOF \(String(data: summaryData, encoding: .utf8) ?? "{}")")
    XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
  }
}
