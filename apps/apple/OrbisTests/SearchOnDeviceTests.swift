import Foundation
import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// A search answers from the loaded library and adds what the service finds (PAL-4388).
@MainActor
final class SearchOnDeviceTests: XCTestCase {
  private nonisolated static func json(_ id: String, _ title: String, tags: [String] = []) -> String {
    Fixtures.savedSet(title: title, tags: tags)
      .replacingOccurrences(of: "\"id\":\"1\"", with: "\"id\":\"\(id)\"")
  }

  private nonisolated static func body(_ sets: [String]) -> String {
    "{\"sets\":[\(sets.joined(separator: ","))]}"
  }

  /// Newest first, as the service lists them.
  private nonisolated static let library = [
    json("a", "Night ferry"), json("b", "Harbour"), json("c", "Late night"),
    json("d", "Attic hours", tags: ["night"]),
  ]

  /// A model that holds the library, over a session that answers searches with `search`.
  private func model(
    holding: @escaping @Sendable (URLRequest) -> TimeInterval = { _ in 0 },
    search: @escaping @Sendable (URLRequest) -> (Int, String)
  ) async throws -> AppModel {
    let model = AppModel(
      client: OrbisClient(
        address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
        session: StubProtocol.session(
          responder: { request in
            request.url?.query()?.contains("q=") == true
              ? search(request) : (200, Self.body(Self.library))
          },
          holding: { $0.url?.query()?.contains("q=") == true ? holding($0) : 0 })),
      settings: MemoryClientSettings())
    await model.loadLibrary()
    return model
  }

  private func shown(_ model: AppModel) -> [String]? {
    if case .loaded(let sets) = model.search { sets.map(\.id) } else { nil }
  }

  func testAServiceThatNeverAnswersHoldsNothingBack() async throws {
    let asked = expectation(description: "the service is asked")
    let model = try await model(
      holding: { _ in 3600 },
      search: { _ in
        asked.fulfill()
        return (200, Self.body([]))
      })
    model.searchQuery = "night"
    let search = Task { await model.runSearch() }
    await fulfillment(of: [asked], timeout: 5)

    XCTAssertEqual(shown(model), ["a", "c", "d"], "names first, then the Person's own Tag")
    XCTAssertEqual(model.searchResultsFor, "night")

    // Opening a result ends the page's request. The results are there when the person comes back.
    search.cancel()
    await search.value
    XCTAssertEqual(shown(model), ["a", "c", "d"])
  }

  func testTheServicesAnswerJoinsWithoutMovingARow() async throws {
    let answer = [
      Self.json("e", "Night bus"), Self.json("c", "Late night"), Self.json("a", "Night ferry, again"),
    ]
    let model = try await model { _ in (200, Self.body(answer)) }
    model.searchQuery = "night"
    await model.runSearch()

    XCTAssertEqual(shown(model), ["a", "c", "d", "e"], "the rows stay, and the new one follows")
    guard case .loaded(let sets) = model.search else { return XCTFail("the search must be loaded") }
    XCTAssertEqual(sets.first?.title, "Night ferry, again", "the service's copy is the newer one")

    await model.runSearch()
    XCTAssertEqual(shown(model), ["a", "c", "d", "e"], "asking again moves nothing")
  }

  func testARowTheServiceNoLongerFindsGoes() async throws {
    let model = try await model { _ in (200, Self.body([Self.json("a", "Night ferry")])) }
    model.searchQuery = "night"
    await model.runSearch()
    XCTAssertEqual(shown(model), ["a", "d"], "c has another name now; the own Tag still finds d")
  }

  func testAFailureKeepsWhatTheDeviceFound() async throws {
    let model = try await model { _ in (503, "{}") }
    model.searchQuery = "night"
    await model.runSearch()
    XCTAssertEqual(shown(model), ["a", "c", "d"])
  }

  func testAFailureWithNothingFoundHereSaysSo() async throws {
    let model = try await model { _ in (503, "{}") }
    model.searchQuery = "sunrise"
    await model.runSearch()
    guard case .failed = model.search else { return XCTFail("nothing was searched but this device") }
  }
}
