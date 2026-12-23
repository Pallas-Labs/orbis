import Foundation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// A Set opened from another Set's page lies over it (PAL-4391). What follows the one open Set of a
/// tab follows the page on top: links, the mini player, and a Set that is removed.
@MainActor
final class SetsAboveTests: XCTestCase {
  private nonisolated static func body(_ id: String) -> String {
    Fixtures.savedSet(title: "Set \(id)", tags: [], downloadState: "ready")
      .replacingOccurrences(of: "\"id\":\"1\"", with: "\"id\":\"\(id)\"")
  }

  /// The Library holds a, b and c, and shows a's page with b and then c opened over it.
  private func modelWithThreePages() async throws -> AppModel {
    let model = AppModel(
      client: OrbisClient(
        address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
        session: StubProtocol.session { request in
          let path = request.url?.path() ?? ""
          if request.httpMethod == "DELETE" { return (200, Self.body(String(path.suffix(1)))) }
          if path.hasSuffix("/sets") {
            return (200, "{\"sets\":[\(["a", "b", "c"].map(Self.body).joined(separator: ","))]}")
          }
          return (200, #"{"queue":{"activeSetId":null,"entries":[]}}"#)
        }), settings: MemoryClientSettings())
    await model.loadLibrary()
    model.destination = .library
    model.openSet("a")
    model.openSet("b", above: 0, in: .library)
    model.openSet("c", above: 1, in: .library)
    XCTAssertEqual(pages(model), ["a", "b", "c"])
    return model
  }

  private func pages(_ model: AppModel, in place: Destination = .library) -> [String] {
    [model.openedSets[place]].compactMap(\.self) + (model.setsAbove[place] ?? [])
  }

  func testBackClosesOnePageAtATime() async throws {
    let model = try await modelWithThreePages()
    XCTAssertEqual(model.openedSetId, "c", "the page on top is the open one")

    model.closeSets(above: 1, in: .library)
    XCTAssertEqual(model.openedSetId, "b")
    model.closeSets(above: 0, in: .library)
    XCTAssertEqual(model.openedSetId, "a")
    XCTAssertEqual(pages(model), ["a"])
  }

  func testAnotherTabKeepsItsOwnPages() async throws {
    let model = try await modelWithThreePages()
    model.destination = .home
    XCTAssertNil(model.openedSetId)

    model.openSet("b")
    XCTAssertEqual(pages(model, in: .home), ["b"])
    XCTAssertEqual(pages(model), ["a", "b", "c"])
  }

  func testALinkClosesThePagesOverTheFirst() async throws {
    for id in ["a", "b"] {
      let model = try await modelWithThreePages()
      await model.open(try XCTUnwrap(URL(string: "orbis://s/\(id)")))
      XCTAssertEqual(pages(model), [id], "a link shows its Set and nothing over it")
    }
  }

  func testLeavingTheFirstPageLeavesNoneOverIt() async throws {
    let filtered = try await modelWithThreePages()
    filtered.showTag("techno")
    XCTAssertEqual(pages(filtered), [])

    let atRoot = try await modelWithThreePages()
    atRoot.returnToRoot()
    XCTAssertEqual(pages(atRoot), [])
  }

  func testARemovedSetClosesItsPageWhereverItLies() async throws {
    let top = try await modelWithThreePages()
    await top.remove("c")
    XCTAssertEqual(pages(top), ["a", "b"], "Back to the page it was opened from")

    let middle = try await modelWithThreePages()
    await middle.remove("b")
    XCTAssertEqual(pages(middle), ["a", "c"])

    let first = try await modelWithThreePages()
    await first.remove("a")
    XCTAssertEqual(pages(first), ["b", "c"], "the pages over it stay open")
  }
}
