import OrbisKitTesting
import XCTest

@testable import Orbis
@testable import OrbisKit

/// A Playlist change sends a whole list, and the service keeps exactly that list. So a list built
/// on old memory takes back what was changed since.
@MainActor
final class PlaylistMembershipTests: XCTestCase {
  /// A service with four Sets and the members of its Playlists, which a test can change the way
  /// another device does.
  private final class Service: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [String: [String]]

    init(_ members: [String: [String]]) { held = members }

    var members: [String: [String]] {
      get { lock.withLock { held } }
      set { lock.withLock { held = newValue } }
    }

    private func set(_ id: String) -> String {
      let playlistIds = held.filter { $0.value.contains(id) }.keys.sorted()
      return Fixtures.savedSet(title: "Set \(id)", tags: [])
        .replacingOccurrences(of: "\"id\":\"1\"", with: "\"id\":\"\(id)\"")
        .replacingOccurrences(of: "\"playlistIds\":[]", with: "\"playlistIds\":\(playlistIds)")
    }

    private func list(_ ids: [String]) -> (Int, String) {
      (200, "{\"sets\":[\(ids.map(set).joined(separator: ","))]}")
    }

    func answer(_ request: URLRequest) -> (Int, String) {
      // The route, without the address's own `/api`.
      let parts = (request.url?.path() ?? "").split(separator: "/").map(String.init)
        .filter { $0 != "api" }
      let id = parts.count > 1 ? parts[1] : ""
      let shape = parts.enumerated().map { $0 == 1 ? ":id" : $1 }.joined(separator: "/")
      let body = request.httpBody ?? Data()
      let sent = (try? JSONDecoder().decode([String: [String]].self, from: body)) ?? [:]
      return lock.withLock {
        switch "\(request.httpMethod ?? "GET") \(shape)" {
        case "GET sets":
          guard let playlist = request.url?.query()?.split(separator: "=").last else {
            return list(["1", "2", "3", "4"])
          }
          return list(held[String(playlist)] ?? [])
        case "GET sets/:id":
          return (200, set(id))
        case "PUT sets/:id/playlists":
          let wanted = sent["playlistIds"] ?? []
          guard wanted.allSatisfy({ held[$0] != nil }) else {
            return (404, #"{"message":"Playlist not found."}"#)
          }
          for (playlist, members) in held where members.contains(id) != wanted.contains(playlist) {
            held[playlist] = members.filter { $0 != id } + (wanted.contains(playlist) ? [id] : [])
          }
          return (200, set(id))
        case "GET playlists":
          let playlists = held.keys.sorted().map(playlist).joined(separator: ",")
          return (200, "{\"playlists\":[\(playlists)]}")
        case "PUT playlists/:id/sets":
          held[id] = sent["setIds"] ?? []
          return list(held[id] ?? [])
        case "DELETE playlists/:id":
          let deleted = playlist(id)
          held[id] = nil
          return (200, deleted)
        default:
          return (404, "{}")
        }
      }
    }

    private func playlist(_ id: String) -> String {
      "{\"id\":\"\(id)\",\"name\":\"Playlist \(id)\",\"setCount\":\(held[id]?.count ?? 0)}"
    }
  }

  /// The app with its Library read and, when named, a Playlist's page open.
  private func launch(_ service: Service, opening playlistId: String? = nil) async -> AppModel {
    let settings = MemoryClientSettings()
    settings.store(deviceToken: "ada-key")
    let model = AppModel(
      settings: settings, session: StubProtocol.session(responder: { service.answer($0) }))
    await model.loadLibrary()
    await model.loadPlaylists()
    if let playlistId {
      model.openPlaylist(playlistId)
      await model.loadPlaylistMembers(playlistId)
    }
    return model
  }

  func testAChangeOnAnOpenPageKeepsWhatWasAddedElsewhereSince() async {
    let service = Service(["a": ["1", "2"]])
    let model = await launch(service, opening: "a")
    service.members = ["a": ["1", "2", "3", "4"]]

    await model.removeSetFromPlaylist("a", setId: "1")

    XCTAssertNil(model.playlistFailure)
    XCTAssertEqual(service.members["a"], ["2", "3", "4"])
  }

  func testASetTakenOutOfAPlaylistStaysOutWhenItGoesIntoAnother() async {
    let service = Service(["a": ["1", "2"], "b": []])
    let model = await launch(service, opening: "a")

    await model.removeSetFromPlaylist("a", setId: "1")
    XCTAssertEqual(model.savedSet("1")?.playlistIds, [])
    await model.setMembership("1", in: "b", true)

    XCTAssertNil(model.setFailure)
    XCTAssertEqual(service.members, ["a": ["2"], "b": ["1"]])
  }

  func testASetOfADeletedPlaylistCanGoIntoAnother() async {
    let service = Service(["a": ["1", "2"], "b": []])
    let model = await launch(service)

    await model.deletePlaylist("a")
    XCTAssertEqual(model.savedSet("1")?.playlistIds, [])
    await model.setMembership("1", in: "b", true)

    XCTAssertNil(model.setFailure)
    XCTAssertEqual(service.members, ["b": ["1"]])
  }

  func testTwoQuickRemovalsBothStay() async {
    let service = Service(["a": ["1", "2", "3"]])
    let model = await launch(service, opening: "a")

    async let first: Void = model.removeSetFromPlaylist("a", setId: "1")
    async let second: Void = model.removeSetFromPlaylist("a", setId: "2")
    _ = await (first, second)

    XCTAssertEqual(service.members["a"], ["3"])
  }

  /// A Set can also leave a Playlist on another device, which this one has not read yet.
  func testAMembershipStartsFromWhatTheServiceHoldsNow() async {
    let service = Service(["a": ["1"], "b": []])
    let model = await launch(service)
    service.members = ["b": [], "c": ["1"]]

    await model.setMembership("1", in: "b", true)

    XCTAssertNil(model.setFailure)
    XCTAssertEqual(service.members, ["b": ["1"], "c": ["1"]])
  }
}
