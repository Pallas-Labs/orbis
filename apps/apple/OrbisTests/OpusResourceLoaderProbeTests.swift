import AVFoundation
import Foundation
import UniformTypeIdentifiers
import XCTest

/// Smallest Mac probe: does AVPlayer play Ogg through our `AVAssetResourceLoaderDelegate` at
/// 0 and 50 %, for the 19 s file and a full 2.6 h Set? A failure fails this test.
@MainActor
final class OpusResourceLoaderProbeTests: XCTestCase {
  private final class ProbeLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let data: Data
    let contentType: String
    private let lock = NSLock()
    private var requestCount = 0
    private var byteCount = 0
    private var eventLog: [String] = []

    init(data: Data, contentType: String) {
      self.data = data
      self.contentType = contentType
    }

    struct Snapshot {
      let requests: Int
      let bytes: Int
      let events: [String]
    }

    var snapshot: Snapshot {
      lock.withLock { Snapshot(requests: requestCount, bytes: byteCount, events: eventLog) }
    }

    // Exact optional protocol selector: resourceLoader(_:shouldWaitForLoadingOfRequestedResource:).
    func resourceLoader(
      _ resourceLoader: AVAssetResourceLoader,
      shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
      handle(loadingRequest)
      return true
    }

    func resourceLoader(
      _ resourceLoader: AVAssetResourceLoader,
      shouldWaitForRenewalOfRequestedResource renewalRequest: AVAssetResourceRenewalRequest
    ) -> Bool {
      handle(renewalRequest)
      return true
    }

    func resourceLoader(
      _ resourceLoader: AVAssetResourceLoader,
      didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
      lock.withLock { eventLog.append("CANCEL") }
    }

    private func handle(_ loadingRequest: AVAssetResourceLoadingRequest) {
      let information = loadingRequest.contentInformationRequest
      if let information {
        information.contentType = contentType
        information.contentLength = Int64(data.count)
        information.isByteRangeAccessSupported = true
      }
      guard let dataRequest = loadingRequest.dataRequest else {
        let number = lock.withLock { () -> Int in
          requestCount += 1
          eventLog.append("req infoOnly=\(information != nil)")
          return requestCount
        }
        loadingRequest.finishLoading()
        _ = number
        return
      }
      let offset = Int(dataRequest.requestedOffset)
      let requestedLength = dataRequest.requestedLength
      let all = dataRequest.requestsAllDataToEndOfResource
      lock.withLock {
        requestCount += 1
        eventLog.append(
          "req info=\(information != nil) offset=\(offset) length=\(requestedLength) all=\(all) contentType=\(contentType)"
        )
      }
      let length = all ? max(0, data.count - offset) : requestedLength
      let end = min(data.count, offset + length)
      if offset < 0 || offset > data.count || end < offset {
        loadingRequest.finishLoading(with: NSError(domain: "OpusProbe", code: 1))
        return
      }
      if end > offset {
        let chunk = data.subdata(in: offset..<end)
        dataRequest.respond(with: chunk)
        lock.withLock { byteCount += chunk.count }
      }
      loadingRequest.finishLoading()
    }
  }

  private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
  }

  private struct Attempt {
    let contentType: String
    let fraction: Double
    let played: Bool
    let requests: Int
    let bytes: Int
    let readyMs: Double
    let seekMs: Double
    let playMs: Double?
    let landed: Double?
    let asked: Double
    let failure: String
    let events: [String]

    var summary: String {
      let playText = playMs.map { String(format: "%.1f", $0) } ?? "-1"
      let landedText = landed.map { String(format: "%.3f", $0) } ?? "nil"
      return
        "contentType=\(contentType) pos=\(fraction) played=\(played) requests=\(requests) bytes=\(bytes) readyMs=\(String(format: "%.1f", readyMs)) seekMs=\(String(format: "%.1f", seekMs)) playMs=\(playText) asked=\(String(format: "%.3f", asked)) landed=\(landedText) failure=\(failure)"
    }
  }

  private func pump(_ seconds: TimeInterval = 0.002) {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
  }

  private func attempt(
    data: Data, contentType: String, fraction: Double, duration: Double, timeout: TimeInterval
  ) -> Attempt {
    let loader = ProbeLoader(data: data, contentType: contentType)
    let url = URL(string: "orbis-probe://audio")!
    let asset = AVURLAsset(url: url)
    let queue = DispatchQueue(label: "orbis.probe.loader")
    asset.resourceLoader.setDelegate(loader, queue: queue)
    let item = AVPlayerItem(asset: asset)
    let player = AVPlayer(playerItem: item)
    player.volume = 0
    player.isMuted = true
    player.automaticallyWaitsToMinimizeStalling = true
    let asked = duration * fraction
    defer {
      player.pause()
      player.replaceCurrentItem(with: nil)
      pump(0.02)
      asset.resourceLoader.setDelegate(nil, queue: nil)
    }
    let start = ProcessInfo.processInfo.systemUptime
    while ProcessInfo.processInfo.systemUptime - start < timeout {
      if item.status == .readyToPlay || item.status == .failed { break }
      pump()
    }
    let readyMs = (ProcessInfo.processInfo.systemUptime - start) * 1000
    let snapshot = loader.snapshot
    if item.status != .readyToPlay {
      return Attempt(
        contentType: contentType, fraction: fraction, played: false,
        requests: snapshot.requests, bytes: snapshot.bytes, readyMs: readyMs, seekMs: -1,
        playMs: nil, landed: nil, asked: asked,
        failure: "item status=\(item.status.rawValue) error=\(item.error?.localizedDescription ?? "none")",
        events: snapshot.events)
    }
    let seekDone = Flag()
    player.seek(
      to: CMTime(seconds: asked, preferredTimescale: 600),
      toleranceBefore: .zero,
      toleranceAfter: .zero
    ) { _ in seekDone.set() }
    let seekStart = ProcessInfo.processInfo.systemUptime
    while !seekDone.isSet, ProcessInfo.processInfo.systemUptime - seekStart < timeout {
      pump()
    }
    let seekMs = (ProcessInfo.processInfo.systemUptime - seekStart) * 1000
    guard seekDone.isSet else {
      return Attempt(
        contentType: contentType, fraction: fraction, played: false,
        requests: snapshot.requests, bytes: snapshot.bytes, readyMs: readyMs, seekMs: seekMs,
        playMs: nil, landed: nil, asked: asked, failure: "seek timeout",
        events: snapshot.events)
    }
    let before = player.currentTime().seconds
    let playStart = ProcessInfo.processInfo.systemUptime
    player.play()
    var landed: Double?
    var playMs: Double?
    while ProcessInfo.processInfo.systemUptime - playStart < timeout {
      pump()
      let media = player.currentTime().seconds
      if media.isFinite, abs(media - before) > 0.001 {
        landed = media
        playMs = (ProcessInfo.processInfo.systemUptime - playStart) * 1000
        break
      }
    }
    let final = loader.snapshot
    return Attempt(
      contentType: contentType, fraction: fraction, played: landed != nil,
      requests: final.requests, bytes: final.bytes, readyMs: readyMs, seekMs: seekMs,
      playMs: playMs, landed: landed, asked: asked,
      failure: landed == nil ? "no moving media time" : "", events: final.events)
  }

  private func contentTypes() -> [String] {
    var candidates = ["org.xiph.ogg-audio"]
    for value in [
      UTType(mimeType: "audio/ogg")?.identifier,
      UTType(filenameExtension: "ogg")?.identifier,
    ] {
      if let value, !candidates.contains(value) { candidates.append(value) }
    }
    return candidates
  }

  func testResourceLoaderPlaysOggAtZeroAndHalf() throws {
    let environment = ProcessInfo.processInfo.environment
    guard let smallPath = environment["ORBIS_PROBE_AUDIO_PATH"],
      let largePath = environment["ORBIS_PROBE_LARGE_AUDIO_PATH"]
    else {
      throw XCTSkip("Run with ORBIS_PROBE_AUDIO_PATH and ORBIS_PROBE_LARGE_AUDIO_PATH")
    }
    let fixtures = [
      (name: "small", path: smallPath, duration: 19.0135, timeout: 8.0),
      (name: "large", path: largePath, duration: 9492.6735, timeout: 20.0),
    ]
    let candidates = contentTypes()
    print("PROBE_START candidates=\(candidates) main=\(Thread.isMainThread)")
    var failures: [String] = []
    for fixture in fixtures {
      let data = try Data(contentsOf: URL(fileURLWithPath: fixture.path))
      print("PROBE_FILE \(fixture.name) bytes=\(data.count) duration=\(fixture.duration)")
      var working: String?
      for contentType in candidates {
        let result = attempt(
          data: data, contentType: contentType, fraction: 0, duration: fixture.duration,
          timeout: fixture.timeout)
        print("PROBE_TRY \(fixture.name) \(result.summary)")
        for event in result.events { print("PROBE_REQ \(fixture.name) \(event)") }
        if result.requests == 0 {
          failures.append("\(fixture.name) \(contentType): delegate never called")
        } else if result.played {
          working = contentType
          break
        } else {
          failures.append(
            "\(fixture.name) \(contentType): asked \(result.requests) but \(result.failure)")
        }
      }
      guard let working else {
        failures.append("\(fixture.name): no content type played at 0")
        continue
      }
      let half = attempt(
        data: data, contentType: working, fraction: 0.5, duration: fixture.duration,
        timeout: fixture.timeout)
      print("PROBE_HALF \(fixture.name) \(half.summary)")
      for event in half.events { print("PROBE_HALF_REQ \(fixture.name) \(event)") }
      if half.requests == 0 {
        failures.append("\(fixture.name) working type \(working): half delegate never called")
      } else if !half.played {
        failures.append("\(fixture.name) working type \(working): half \(half.failure)")
      }
      print("PROBE_FILE_RESULT \(fixture.name) contentType=\(working) played=\(half.played)")
    }
    print("PROBE_RESULT \(failures.isEmpty ? "PASSED" : "FAILED") \(failures)")
    XCTAssertTrue(failures.isEmpty, failures.joined(separator: "; "))
  }
}
