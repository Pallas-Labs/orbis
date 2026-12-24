import Foundation
import OrbisKitTesting
import XCTest

@testable import OrbisKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// The ways a kept copy can go wrong, one test for each: a damaged file, an older version, two
/// People on one device, a sign-out while a write is out, an empty Library taken for no copy, a
/// folder that cannot be written, and a value that does not survive the round trip. A copy may be
/// missing; it may never be someone else's, half written, or a crash.
@MainActor
final class LibraryCopyStoreTests: XCTestCase {
  private var directory = URL.temporaryDirectory

  override func setUp() async throws {
    directory = URL.temporaryDirectory.appending(path: "orbis-copy-\(UUID().uuidString)")
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: directory)
  }

  private var file: URL { directory.appending(path: "library.json") }

  private func sets(_ titles: String...) throws -> [SavedSet] {
    try titles.map {
      try JSONDecoder().decode(
        SavedSet.self, from: Data(Fixtures.savedSet(title: $0, tags: ["techno"]).utf8))
    }
  }

  private func copy(_ titles: String...) throws -> LibraryCopy {
    var copy = LibraryCopy()
    copy.sets = try titles.flatMap { try sets($0) }
    return copy
  }

  /// A store that has read nothing, as after a relaunch. Reading waits for writes on the store
  /// that made them, so `writer` is read first.
  private func relaunched(after writer: LibraryCopyStore, owner: String) -> LibraryCopy? {
    _ = writer.read(owner: owner)
    return LibraryCopyStore(directory: directory).read(owner: owner)
  }

  func testAPlaylistsMembersKeepTheirOrderAndLeaveOutSetsNoLongerHeld() throws {
    let set = Fixtures.savedSet(title: "Night session", tags: [])
    var copy = LibraryCopy()
    copy.playlistMembers = ["p1": ["2", "gone", "1"], "empty": []]
    XCTAssertNil(copy.members(ofPlaylist: "p1"), "there are no Sets to name")
    copy.sets = try ["1", "2"].map { id in
      let json = set.replacingOccurrences(of: "\"id\":\"1\"", with: "\"id\":\"\(id)\"")
      return try JSONDecoder().decode(SavedSet.self, from: Data(json.utf8))
    }

    XCTAssertEqual(copy.members(ofPlaylist: "p1")?.map(\.id), ["2", "1"])
    XCTAssertEqual(copy.members(ofPlaylist: "empty"), [])
    XCTAssertNil(copy.members(ofPlaylist: "p2"), "never read is not the same as empty")
  }

  func testEveryPartComesBackAsTheServiceSentIt() throws {
    let decoder = JSONDecoder()
    let plain = Fixtures.savedSet(title: "Night session", tags: ["techno", "live"])
    let odd = plain.replacingOccurrences(of: "\"source\":\"youtube\"", with: "\"source\":\"mixcloud\"")
      .replacingOccurrences(of: "\"playlistIds\":[]", with: "\"playlistIds\":[\"p1\"]")
      .replacingOccurrences(of: "\"creator\":", with: "\"tracklistState\":\"ready\",\"creatorId\":\"c1\",\"creator\":")
    var copy = LibraryCopy()
    copy.sets = try decoder.decode(LibraryResponse.self, from: Data("{\"sets\":[\(plain),\(odd)]}".utf8)).sets
    copy.playlists = [Playlist(id: "p1", name: "Long drives", setCount: 4)]
    copy.queue = try decoder.decode(
      ListeningQueue.self, from: Data("{\"activeSetId\":\"1\",\"entries\":[\(plain)]}".utf8))
    copy.collections = try decoder.decode(
      CollectionsResponse.self,
      from: Data(
        #"{"collections":[{"id":"k","name":"Long","range":"year","source":"apple-music","minimumMinutes":60}]}"#
          .utf8)
    ).collections
    copy.heavyRotation = []
    copy.playlistMembers = ["p1": ["1"]]
    XCTAssertEqual(copy.sets?.last?.source, .unknown("mixcloud"))
    XCTAssertEqual(copy.sets?.last?.tracklistState, .ready)

    let store = LibraryCopyStore(directory: directory)
    store.write(copy, owner: "ada")

    XCTAssertEqual(relaunched(after: store, owner: "ada"), copy)
  }

  /// The Library filters, and the car lists, from the kept Sets alone.
  func testAKeptSetKeepsItsTagsAndItsCleanName() throws {
    let plain = Fixtures.savedSet(title: "FULL SET #12", tags: ["live"])
    let json: String =
      plain.dropLast()
      + #","cleanTitle":"Night Session 12","artistLine":"Ada","bpm":134,"autoTags":[{"id":"dark","#
      + #""facet":"vibe","name":"Dark","origin":"title","state":"accepted"}],"leadSuggestions":["#
      + #"{"id":"rave","facet":"vibe","name":"Rave","origin":"proposed","state":"suggested"}]}"#
    let set = try JSONDecoder().decode(SavedSet.self, from: Data(json.utf8))
    var kept = LibraryCopy()
    kept.sets = [set]
    let store = LibraryCopyStore(directory: directory)
    store.write(kept, owner: "ada")
    let back = try XCTUnwrap(relaunched(after: store, owner: "ada")?.sets?.first)
    XCTAssertEqual(back, set)
    XCTAssertEqual(back.autoTags.map(\.name), ["Dark"])
    XCTAssertEqual(back.leadSuggestions?.map(\.name), ["Rave"])
    XCTAssertEqual(back.name(clean: true), SetName(title: "Night Session 12", byline: "Ada"))
  }

  func testAnEmptyLibraryIsACopyAndAnUnansweredOneIsNot() throws {
    let store = LibraryCopyStore(directory: directory)
    XCTAssertNil(store.read(owner: "ada"), "nothing was kept yet")
    store.write(try copy(), owner: "ada")

    let kept = relaunched(after: store, owner: "ada")
    XCTAssertEqual(kept?.sets, [])
    XCTAssertNil(kept?.playlists, "Playlists that never arrived are not \"no Playlists\"")
  }

  func testADamagedFileIsNoCopyAndTheNextAnswerReplacesIt() throws {
    let store = LibraryCopyStore(directory: directory)
    store.write(try copy("Night session"), owner: "ada")
    _ = store.read(owner: "ada")
    let whole = try Data(contentsOf: file)

    for damaged in [Data(), Data("{".utf8), whole.prefix(whole.count / 2), Data([0xFF, 0x00])] {
      try damaged.write(to: file)
      let opened = LibraryCopyStore(directory: directory)
      XCTAssertNil(opened.read(owner: "ada"))
      opened.write(try copy("Fresh"), owner: "ada")
      XCTAssertEqual(relaunched(after: opened, owner: "ada")?.sets?.map(\.title), ["Fresh"])
    }
  }

  func testAnotherVersionIsNoCopy() throws {
    let store = LibraryCopyStore(directory: directory)
    store.write(try copy("Night session"), owner: "ada")
    _ = store.read(owner: "ada")
    let current = try String(contentsOf: file, encoding: .utf8)
    let version = "\"version\":\(LibraryCopyStore.version)"
    XCTAssertTrue(current.contains(version))

    for other in [LibraryCopyStore.version - 1, LibraryCopyStore.version + 1] {
      try Data(current.replacingOccurrences(of: version, with: "\"version\":\(other)").utf8).write(to: file)
      XCTAssertNil(LibraryCopyStore(directory: directory).read(owner: "ada"))
    }
  }

  func testAnotherPersonNeverSeesTheCopyAndItIsRemoved() throws {
    let store = LibraryCopyStore(directory: directory)
    store.write(try copy("Ada's"), owner: "ada")

    XCTAssertNil(relaunched(after: store, owner: "grace"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path()))
    XCTAssertNil(LibraryCopyStore(directory: directory).read(owner: "ada"))
  }

  /// Signing out while writes are out must win over all of them: when `erase` returns there is no
  /// file, and no write asked for before it makes one later.
  func testErasingWinsOverWritesStillOut() throws {
    let store = LibraryCopyStore(directory: directory)
    let large = try copy("Night session")
    for round in 0..<50 {
      var next = large
      next.heavyRotation = try sets("Round \(round)")
      store.write(next, owner: "ada")
      store.erase()
      XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path()))
    }
    XCTAssertNil(store.read(owner: "ada"))

    store.write(large, owner: "grace")
    XCTAssertEqual(store.read(owner: "grace"), large, "the next Person's copy is kept")
  }

  func testTheNewestOfManyWritesIsTheOneKept() throws {
    let store = LibraryCopyStore(directory: directory)
    for index in 0..<200 { store.write(try copy("Edit \(index)"), owner: "ada") }

    XCTAssertEqual(relaunched(after: store, owner: "ada")?.sets?.map(\.title), ["Edit 199"])
  }

  func testTheSameContentIsNotWrittenAgain() throws {
    let writer = LibraryCopyStore(directory: directory)
    writer.write(try copy("Night session"), owner: "ada")
    _ = writer.read(owner: "ada")
    let store = LibraryCopyStore(directory: directory)
    _ = store.read(owner: "ada")
    // An atomic write replaces the file, so a file still holding this mark was not written.
    let marked = try Data(contentsOf: file) + Data(" ".utf8)
    try marked.write(to: file)

    store.write(try copy("Night session"), owner: "ada")
    XCTAssertNotNil(store.read(owner: "ada"))
    XCTAssertEqual(try Data(contentsOf: file), marked)

    store.write(try copy("Renamed"), owner: "ada")
    XCTAssertEqual(store.read(owner: "ada")?.sets?.map(\.title), ["Renamed"])
  }

  /// A Set that plays with no network changes its place every 5 s for as long as the drive lasts, so
  /// a place must not write the whole copy again.
  func testAnUnsentPlaceLeavesTheCopyAloneAndGoesWithItAtSignOut() throws {
    let store = LibraryCopyStore(directory: directory)
    store.write(try copy("Night session"), owner: "ada")
    _ = store.read(owner: "ada")
    let marked = try Data(contentsOf: file) + Data(" ".utf8)
    try marked.write(to: file)

    let places = ["1": UnsentPlace(confirmed: ServicePlace(seconds: 702, savedAt: 1_798_027_200_000))]
    store.writeUnsentPlaces(places, owner: "ada")
    XCTAssertEqual(store.readUnsentPlaces(owner: "ada"), places)
    XCTAssertEqual(try Data(contentsOf: file), marked)
    let next = LibraryCopyStore(directory: directory)
    XCTAssertEqual(next.readUnsentPlaces(owner: "ada"), places, "lost at a relaunch")
    XCTAssertEqual(next.read(owner: "ada")?.sets?.count, 1)

    let ends = ["2", "1"].map {
      UnsentEnd(setId: $0, place: UnsentPlace(confirmed: ServicePlace(seconds: 5400, savedAt: nil)))
    }
    next.writeUnsentEnds(ends, owner: "ada")
    XCTAssertEqual(next.readUnsentEnds(owner: "ada"), ends)
    XCTAssertEqual(LibraryCopyStore(directory: directory).readUnsentEnds(owner: "ada"), ends)

    next.writeUnsentPlaces([:], owner: "ada")
    next.writeUnsentEnds([], owner: "ada")
    next.erase()
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path()))
    XCTAssertEqual(next.readUnsentPlaces(owner: "ada"), [:])
    XCTAssertEqual(next.readUnsentEnds(owner: "ada"), [])
    store.writeUnsentPlaces(places, owner: "ada")
    XCTAssertEqual(store.readUnsentPlaces(owner: "grace"), [:], "another Person's place")
  }

  func testAFolderThatCannotBeMadeIsNoCopyAndNoCrash() throws {
    try Data("in the way".utf8).write(to: directory)
    let store = LibraryCopyStore(directory: directory)
    store.write(try copy("Night session"), owner: "ada")
    XCTAssertNil(store.read(owner: "ada"))
  }

  // MARK: - The queue starts from the copy

  private func queue(active: String) throws -> ListeningQueue {
    let set = Fixtures.savedSet(title: "Night session", tags: [])
    return try JSONDecoder().decode(
      ListeningQueue.self, from: Data("{\"activeSetId\":\"\(active)\",\"entries\":[\(set)]}".utf8))
  }

  private func client(status: Int, body: String) throws -> OrbisClient {
    OrbisClient(
      address: try XCTUnwrap(URL(string: "https://orbis.example.test")), token: "token",
      session: StubProtocol.session(status: status, body: body))
  }

  func testTheServicesQueueReplacesTheSavedOneAndAFailedReadKeepsIt() async throws {
    let saved = try queue(active: "1")
    let store = ListeningQueueStore()
    var heard: [ListeningQueue] = []
    store.onLoaded = { heard.append($0) }
    store.showSaved(saved)
    XCTAssertEqual(store.state, .loaded(saved))

    await store.load(from: try client(status: 500, body: #"{"message":"Broken."}"#))
    XCTAssertEqual(store.state, .loaded(saved), "a failed read keeps the queue on show")

    await store.load(from: try client(status: 200, body: #"{"queue":{"activeSetId":null,"entries":[]}}"#))
    let answered = ListeningQueue(activeSetId: nil, entries: [])
    XCTAssertEqual(store.state, .loaded(answered))
    XCTAssertEqual(heard, [saved, answered])

    store.showSaved(saved)
    XCTAssertEqual(store.state, .loaded(answered), "a saved queue never replaces an answer")
  }
}
