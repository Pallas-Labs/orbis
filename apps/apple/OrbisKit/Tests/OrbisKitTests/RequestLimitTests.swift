import Foundation
import OrbisKitTesting
import XCTest

@testable import OrbisKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif
#if canImport(Glibc)
  import Glibc
#endif

/// How long a request may take when nothing answers it, and which requests wait for a network.
final class RequestLimitTests: XCTestCase {
  func testARefusedRequestFailsAtOnce() async throws {
    let port = try LoopbackSocket().port
    let client = OrbisClient(address: try address(port), token: "token")
    let started = ContinuousClock.now
    await assertUnreachable(client)
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(10))
  }

  func testASilentServiceEndsWithTheRequestsOwnLimit() async throws {
    let silent = try LoopbackSocket(listening: true)
    // Set as the client sets it: on Linux the initializer's own limit is not kept.
    var request = URLRequest(url: try address(silent.port))
    request.timeoutInterval = 2
    let started = ContinuousClock.now
    do {
      _ = try await URLSession.orbisAPI.data(for: request)
      XCTFail("nothing answers this request")
    } catch let error as URLError {
      XCTAssertEqual(error.code, .timedOut)
    }
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(15))
    withExtendedLifetime(silent) {}
  }

  func testARequestMadeWithNoNetworkIsSentWhenOneReturns() async throws {
    var client = try offlineClient(
      StubProtocol.session(
        failure: URLError(.notConnectedToInternet), times: 3, then: #"{"sets":[]}"#))
    client.networkWait = (.seconds(30), .milliseconds(1))
    let sets = try await client.library()
    XCTAssertEqual(sets, [])
  }

  func testARequestStopsWaitingForANetworkAtItsLimit() async throws {
    var client = try offlineClient(StubProtocol.session(failure: URLError(.notConnectedToInternet)))
    client.networkWait = (.milliseconds(50), .milliseconds(1))
    await assertUnreachable(client)
  }

  func testARequestThatMayHaveBeenSentIsNotSentAgain() async throws {
    let client = try offlineClient(
      StubProtocol.session(
        failure: URLError(.networkConnectionLost), times: 1, then: #"{"sets":[]}"#))
    await assertUnreachable(client)
  }

  func testCancellingEndsTheWaitForANetworkAtOnce() async throws {
    var client = try offlineClient(StubProtocol.session(failure: URLError(.notConnectedToInternet)))
    client.networkWait.interval = .seconds(30)
    let request = Task { [client] in try await client.library() }
    try await Task.sleep(for: .milliseconds(50))
    let cancelled = ContinuousClock.now
    request.cancel()
    do {
      _ = try await request.value
      XCTFail("expected a cancellation")
    } catch {
      XCTAssertEqual(error as? OrbisError, .cancelled)
    }
    XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(5))
  }

  func testNoTryGoesOutWithAKeyTheDeviceLetGo() async throws {
    var client = try offlineClient(StubProtocol.session(failure: URLError(.notConnectedToInternet)))
    client.networkWait.interval = .milliseconds(200)
    // A timed copy, because the player's requests use one.
    let copy = client.timing { _ in }
    let read = Task { try await copy.library() }
    let write = Task { try await copy.save(url: "https://youtu.be/abcdefghijk") }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNotNil(StubProtocol.lastRequest)
    client.forgetAnswers()
    StubProtocol.lastRequest = nil

    for result in [await read.result.map { _ in }, await write.result.map { _ in }] {
      guard case .failure(let error) = result else { return XCTFail("a request was answered") }
      XCTAssertEqual(error as? OrbisError, .cancelled)
    }
    XCTAssertNil(StubProtocol.lastRequest)
  }

  private func offlineClient(_ session: URLSession) throws -> OrbisClient {
    OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
      session: session)
  }

  private func address(_ port: UInt16) throws -> URL {
    try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
  }

  private func assertUnreachable(
    _ client: OrbisClient, file: StaticString = #filePath, line: UInt = #line
  ) async {
    do {
      _ = try await client.library()
      XCTFail("expected no answer", file: file, line: line)
    } catch {
      XCTAssertEqual(error as? OrbisError, .unreachable, file: file, line: line)
    }
  }
}

/// A loopback port of this test's own. Listening, it takes a connection and never answers; not
/// listening, it is closed again at once and refuses one.
private final class LoopbackSocket {
  let port: UInt16
  private let descriptor: Int32

  init(listening: Bool = false) throws {
    #if canImport(Glibc)
      let made = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #else
      let made = socket(AF_INET, SOCK_STREAM, 0)
    #endif
    descriptor = made
    var name = sockaddr_in()
    name.sin_family = sa_family_t(AF_INET)
    name.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let isBound = withUnsafeMutablePointer(to: &name) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(made, $0, length) == 0 && getsockname(made, $0, &length) == 0
      }
    }
    port = UInt16(bigEndian: name.sin_port)
    guard isBound, !listening || listen(made, 8) == 0 else {
      throw URLError(.cannotConnectToHost)
    }
  }

  deinit { close(descriptor) }
}
