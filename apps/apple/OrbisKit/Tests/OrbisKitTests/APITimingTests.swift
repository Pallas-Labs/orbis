import Foundation
import OrbisKitTesting
import XCTest

@testable import OrbisKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// The three requests the player waits on report their route template, outcome and status to a
/// timed client, before the caller hears the answer. Other requests, and an untimed client,
/// report nothing.
final class APITimingTests: XCTestCase {
  final class Timings: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [APITiming] = []
    var all: [APITiming] { lock.withLock { recorded } }
    func record(_ timing: APITiming) { lock.withLock { recorded.append(timing) } }
  }

  private let address = URL(string: "https://orbis.example.test/api")!
  private let queue = #"{"queue":{"activeSetId":null,"entries":[]}}"#

  func testEachTimedRouteReportsItsTemplateAndStatus() async throws {
    let timings = Timings()
    let client = OrbisClient(
      address: address, token: "secret-token",
      session: StubProtocol.session(responder: { [queue] request in
        switch (request.httpMethod, request.url?.path()) {
        case ("POST", "/api/sets/set-42/audio/download"): (503, #"{"message":"Busy."}"#)
        default: (200, queue)
        }
      })
    ).timing { timings.record($0) }

    _ = try await client.listeningQueue()
    XCTAssertEqual(timings.all.count, 1, "the timing must land before the caller resumes")
    _ = try await client.playSet("set-42")
    await assertThrowsAsync(try await client.requestAudioDownload("set-42"))
    _ = try? await client.library()

    XCTAssertEqual(timings.all.map(\.route), [.queue, .activeQueue, .download])
    XCTAssertEqual(timings.all.map(\.outcome), [.ok, .ok, .httpError])
    XCTAssertEqual(timings.all.map(\.status), [200, 200, 503])
    XCTAssertTrue(timings.all.allSatisfy { $0.milliseconds >= 0 })
    XCTAssertEqual(
      timings.all.map(\.route.rawValue),
      ["GET /queue", "PUT /queue/active", "POST /sets/:id/audio/download"])
  }

  func testAFailedConnectionReportsNoStatus() async throws {
    for (failure, outcome) in [
      (URLError(.timedOut), APITiming.Outcome.timeout),
      (URLError(.notConnectedToInternet), .transport),
      (URLError(.cancelled), .cancelled),
    ] {
      let timings = Timings()
      let client = OrbisClient(
        address: address, token: "token", session: StubProtocol.session(failure: failure)
      ).timing { timings.record($0) }
      _ = try? await client.listeningQueue()
      XCTAssertEqual(timings.all.map(\.outcome), [outcome])
      XCTAssertEqual(timings.all.first?.status, nil)
    }
  }

  func testAnUntimedClientReportsNothing() async throws {
    let timings = Timings()
    let session = StubProtocol.session(status: 200, body: queue)
    let timed = OrbisClient(address: address, token: "token", session: session)
      .timing { timings.record($0) }
    let untimed = OrbisClient(address: address, token: "token", session: session)
    _ = try await untimed.listeningQueue()
    XCTAssertEqual(timings.all, [])
    _ = try await timed.listeningQueue()
    XCTAssertEqual(timings.all.count, 1)
  }
}

private func assertThrowsAsync<T>(
  _ expression: @autoclosure () async throws -> T, file: StaticString = #filePath, line: UInt = #line
) async {
  do {
    _ = try await expression()
    XCTFail("expected an error", file: file, line: line)
  } catch {}
}
