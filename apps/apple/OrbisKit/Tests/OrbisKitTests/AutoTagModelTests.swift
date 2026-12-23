import Foundation
import OrbisKitTesting
import XCTest

@testable import OrbisKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

final class AutoTagModelTests: XCTestCase {
  private func set(_ fields: String) throws -> SavedSet {
    let plain = Fixtures.savedSet(title: "Uploader's title | FULL SET", tags: [])
    return try JSONDecoder().decode(SavedSet.self, from: Data((plain.dropLast() + fields + "}").utf8))
  }

  private let garage =
    #"{"id":"ukgarage","facet":"sound","name":"UK garage","origin":"title","state":"applied"}"#

  /// The clean title needs both lines, the flag, and a title nobody wrote. Anything else is the
  /// name the app has always shown.
  func testTheCleanTitleNamesASetOnlyWhenBothLinesAreThere() throws {
    let source = SetName(title: "Uploader's title | FULL SET", byline: "Ada Lovelace")
    let clean = #","cleanTitle":"Night Session 12","artistLine":"Ada b2b Grace""#
    XCTAssertEqual(
      try set(clean).name(clean: true),
      SetName(title: "Night Session 12", byline: "Ada b2b Grace"))
    XCTAssertEqual(try set(clean).name(clean: false), source)
    XCTAssertEqual(try set(clean + #","titleEditedByUser":true"#).name(clean: true), source)
    for partial in [
      "", #","cleanTitle":"Night Session 12""#, #","cleanTitle":"Night Session 12","artistLine":null"#,
      #","cleanTitle":"Night Session 12","artistLine":"""#, #","artistLine":"Ada b2b Grace""#,
      #","cleanTitle":"","artistLine":"Ada b2b Grace""#,
    ] {
      XCTAssertEqual(try set(partial).name(clean: true), source, partial)
    }
  }

  /// A facet, a state or an origin that a newer service adds must not lose the Set.
  func testATagThisBuildDoesNotKnowIsLeftOut() throws {
    let tags = try set(
      #","autoTags":["# + garage + ","
        + #"{"id":"m","facet":"mood","name":"Blue","origin":"title","state":"applied"},"#
        + #"{"id":"s","facet":"sound","name":"Wave","origin":"title","state":"pinned"},"#
        + #"{"id":"d","facet":"vibe","name":"Dark","origin":"lyrics","state":"accepted"}]"#
    ).autoTags
    XCTAssertEqual(tags.map(\.name), ["UK garage", "Dark"])
    XCTAssertEqual(tags.map(\.origin.rawValue), ["title", "lyrics"])
    XCTAssertEqual(try set("").autoTags, [])
    XCTAssertEqual(try set(#","bpm":133.6"#).bpm, 133.6)
  }

  /// Nil says that nothing is known, so the page can ask what an older service told it later.
  func testTheLibraryBringsWhatThePageAsks() throws {
    let suggested = garage.replacingOccurrences(of: "applied", with: "suggested")
    let unknown = garage.replacingOccurrences(of: #""sound""#, with: #""mood""#)
    XCTAssertEqual(
      try set(#","leadSuggestions":["# + suggested + "," + unknown + "]").leadSuggestions?.map(\.id),
      ["ukgarage"])
    XCTAssertEqual(try set(#","leadSuggestions":[]"#).leadSuggestions, [])
    XCTAssertNil(try set("").leadSuggestions)
  }

  func testADecisionAnswersWithTheSetsPage() async throws {
    let page =
      Fixtures.savedSet(title: "A", tags: []).dropLast()
      + #","analysis":null,"autoTags":["# + garage + #"],"suggestedAutoTags":["#
      + garage.replacingOccurrences(of: "applied", with: "suggested") + #"],"rejectedAutoTags":[]}"#
    let answer = try await client(answering: String(page)).decideAutoTags("1", ["ukgarage": .accepted])
    XCTAssertEqual(answer.set.autoTags.map(\.state), [.applied])
    XCTAssertEqual(answer.suggestedAutoTags.map(\.state), [.suggested])
    XCTAssertEqual(answer.rejectedAutoTags, [])
    XCTAssertEqual(StubProtocol.lastRequest?.httpMethod, "PUT")
    XCTAssertEqual(StubProtocol.lastRequest?.url?.path(), "/api/sets/1/auto-tags")
    XCTAssertEqual(
      try sent(), ["decisions": [["id": "ukgarage", "state": "accepted"]]] as NSDictionary)
  }

  func testAFactIsReadAndCheckedAsTheServiceNamesIt() async throws {
    let facts =
      #"{"total":3,"facts":[{"subject":{"id":"artist:ada","facet":"artist","name":"Ada"},"#
      + #""relation":"is-not","name":"Ada (rapper)","value":"Ada (rapper)","known":"unverified","#
      + #""wrong":false,"checkedAt":null,"sources":["https://example.com/ada"],"setCount":9},"#
      + #"{"relation":"knows"}]}"#
    let list = try await client(answering: facts).autoTagFacts()
    XCTAssertEqual(StubProtocol.lastRequest?.url?.path(), "/api/auto-tag-facts")
    XCTAssertEqual(list.total, 3)
    XCTAssertEqual(list.facts.map(\.setCount), [9])

    let fact = try XCTUnwrap(list.facts.first)
    try await client(answering: "{}").checkAutoTagFact(fact, isRight: false)
    XCTAssertEqual(StubProtocol.lastRequest?.httpMethod, "PUT")
    XCTAssertEqual(StubProtocol.lastRequest?.url?.path(), "/api/auto-tags/artist:ada/facts")
    XCTAssertEqual(
      try sent(),
      ["name": "Ada (rapper)", "relation": "is-not", "verdict": "wrong"] as NSDictionary)
  }

  func testAListPlaysInItsOrderAndNeverAsksForMoreThanTheServiceTakes() async throws {
    let queue = #"{"queue":{"activeSetId":null,"entries":[]}}"#
    _ = try await client(answering: queue).playSets(["b", "a"], shuffled: true)
    XCTAssertEqual(StubProtocol.lastRequest?.url?.path(), "/api/queue/sets")
    XCTAssertEqual(try sent(), ["setIds": ["b", "a"], "order": "shuffled"] as NSDictionary)

    let ids = (0..<501).map(String.init)
    _ = try await client(answering: queue).playSets(ids)
    XCTAssertEqual(try sent(), ["setIds": Array(ids.prefix(500))] as NSDictionary)
  }

  private func client(answering body: String) throws -> OrbisClient {
    OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example/api")), token: "token",
      session: StubProtocol.session(status: 200, body: body))
  }

  private func sent() throws -> NSDictionary? {
    try JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? NSDictionary
  }
}
