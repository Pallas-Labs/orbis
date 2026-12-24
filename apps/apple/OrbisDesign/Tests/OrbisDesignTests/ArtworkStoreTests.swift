import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import OrbisDesign

/// Which covers the device keeps, and which one it lets go of first.
@Suite struct ArtworkStoreTests {
  /// A provider that answers every address, until it is taken away.
  nonisolated private final class Provider: Sendable {
    private struct State {
      var isReachable = true
      var status = 200
      var body: Data
      var asked: [URL] = []
      var held: CheckedContinuation<Void, Never>?
      var holdsNext = false
    }
    private let state: Mutex<State>

    init(_ body: Data) { state = Mutex(State(body: body)) }

    var asked: [URL] { state.withLock { $0.asked } }
    func goAway() { state.withLock { $0.isReachable = false } }
    func answer(_ status: Int, _ body: Data) {
      state.withLock {
        $0.status = status
        $0.body = body
      }
    }
    func holdNextAnswer() { state.withLock { $0.holdsNext = true } }
    var isHolding: Bool { state.withLock { $0.held != nil } }
    func release() {
      state.withLock { state in
        defer { state.held = nil }
        return state.held
      }?.resume()
    }

    func fetch(_ url: URL) async throws -> (Data, URLResponse) {
      let (isReachable, holds) = state.withLock { state in
        state.asked.append(url)
        defer { state.holdsNext = false }
        return (state.isReachable, state.holdsNext)
      }
      guard isReachable else { throw URLError(.notConnectedToInternet) }
      if holds { await withCheckedContinuation { held in state.withLock { $0.held = held } } }
      let (status, body) = state.withLock { ($0.status, $0.body) }
      guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
      else { throw URLError(.badServerResponse) }
      return (body, response)
    }
  }

  private let directory = FileManager.default.temporaryDirectory.appending(path: "artwork-\(UUID())")

  private func store(_ provider: Provider, capacity: Int = 1_000_000) -> ArtworkStore {
    ArtworkStore(directory: directory, capacity: capacity, fetch: { try await provider.fetch($0) })
  }

  private func cover(_ name: String) throws -> URL {
    try #require(URL(string: "https://images.example.test/\(name).jpg"))
  }

  private func picture() throws -> Data {
    let context = try #require(
      CGContext(
        data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(red: 0.1, green: 0.2, blue: 0.7, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(
      CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
    return data as Data
  }

  @Test func `a kept cover outlives the launch and the network`() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let picture = try picture()
    let provider = Provider(picture)
    let url = try cover("a")
    #expect(try await store(provider).data(for: url) == picture)
    provider.goAway()

    let next = store(provider)
    #expect(try await next.data(for: url) == picture)
    #expect(provider.asked.count == 1, "a kept cover was asked for again")
    await #expect(throws: URLError.self) { try await next.data(for: try cover("b")) }
  }

  @Test func `asking for what is kept fetches nothing`() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let picture = try picture()
    let provider = Provider(picture)
    let store = store(provider)
    #expect(await store.kept(for: try cover("a")) == nil)
    #expect(provider.asked.isEmpty)

    _ = try await store.data(for: try cover("a"))
    #expect(await store.kept(for: try cover("a")) == picture)
    #expect(provider.asked.count == 1)
  }

  @Test func `a page's tone is read from the kept cover`() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let provider = Provider(try picture())
    let url = try cover("a")
    _ = try await store(provider).data(for: url)
    provider.goAway()

    let field = await ArtworkFieldCache(store: store(provider)).load(url)
    #expect(field != nil && field != .brand)
  }

  @Test func `a damaged file is dropped and fetched again`() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let picture = try picture()
    let provider = Provider(picture)
    let url = try cover("a")
    _ = try await store(provider).data(for: url)
    let file = try #require(
      try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
    try Data("damaged".utf8).write(to: file)

    let field = await ArtworkFieldCache(store: store(provider)).load(url)
    #expect(field != nil)
    #expect(provider.asked.count == 2)
    #expect(try Data(contentsOf: file) == picture)
  }

  @Test func `the least used cover goes first`() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let picture = try picture()
    let provider = Provider(picture)
    // Room for three covers and a half.
    let store = store(provider, capacity: picture.count * 7 / 2)
    let (a, b, c, d) = (try cover("a"), try cover("b"), try cover("c"), try cover("d"))
    for url in [a, b, c, a, d] { _ = try await store.data(for: url) }
    await store.swept()
    provider.goAway()

    #expect(try await store.data(for: a) == picture, "a cover used since was dropped")
    #expect(try await store.data(for: c) == picture)
    #expect(try await store.data(for: d) == picture)
    await #expect(throws: URLError.self) { try await store.data(for: b) }
  }

  @Test func `views that ask together share one download`() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let picture = try picture()
    let provider = Provider(picture)
    let store = store(provider)
    let url = try cover("a")
    let answers = try await withThrowingTaskGroup(of: Data?.self) { group in
      for _ in 0..<20 { group.addTask { try await store.data(for: url) } }
      var answers: [Data?] = []
      for try await answer in group { answers.append(answer) }
      return answers
    }
    #expect(answers.count == 20 && answers.allSatisfy { $0 == picture })
    #expect(provider.asked.count == 1)
  }

  @Test func `only a picture is kept`() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let picture = try picture()
    let provider = Provider(Data("<html>Sign in to this network</html>".utf8))
    let store = store(provider)
    let url = try cover("a")
    _ = try await store.data(for: url)
    provider.answer(404, picture)
    #expect(try await store.data(for: url) == nil)
    provider.answer(503, picture)
    await #expect(throws: URLError.self) { try await store.data(for: url) }

    provider.answer(200, picture)
    #expect(try await store.data(for: url) == picture)
  }

  @Test func `signing out forgets the covers and one still on its way`() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let provider = Provider(try picture())
    let store = store(provider)
    let (kept, late) = (try cover("kept"), try cover("late"))
    _ = try await store.data(for: kept)
    provider.holdNextAnswer()
    async let arriving = store.data(for: late)
    while !provider.isHolding { await Task.yield() }

    await store.removeAll()
    provider.release()
    _ = try await arriving
    provider.goAway()

    for url in [kept, late] {
      await #expect(throws: URLError.self) { try await store.data(for: url) }
    }
  }
}
