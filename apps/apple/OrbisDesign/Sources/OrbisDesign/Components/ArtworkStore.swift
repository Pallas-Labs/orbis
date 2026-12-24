import CryptoKit
import Foundation
import ImageIO

/// Covers kept on the device, so a page, a backdrop or a row in the car draws them with no network.
/// Every surface reads this one store, and callers that ask for one cover together share its read.
///
/// A kept cover is used whatever its age. A provider that puts a new picture under an old address
/// is rare, and the old picture then stays until the store drops it or the person signs out.
///
/// Files are read, written and swept outside the actor's turn, so no cover waits for another's.
public actor ArtworkStore {
  public typealias Fetch = @Sendable (URL) async throws -> (Data, URLResponse)

  /// The folder `shared` opens at its first use. A process that must not touch the app's covers,
  /// such as a test run, sets one of its own before that.
  nonisolated(unsafe) public static var folder = URL.cachesDirectory.appending(
    path: "OrbisArtwork", directoryHint: .isDirectory)

  public static let shared = ArtworkStore(
    directory: folder,
    capacity: 200 * 1024 * 1024, fetch: { [session = makeSession()] in try await session.data(from: $0) })

  private let directory: URL
  private let capacity: Int
  private let fetch: Fetch
  /// Not cancelled when one asker goes away, because another may still be waiting on it.
  private var reads: [URL: Task<Data?, any Error>] = [:]
  /// What the files hold, near enough: a sweep counts them, and each write adds to the count.
  private var keptBytes: Int?
  private var sweep: Task<Void, Never>?
  /// Rises when the store is emptied, so a download that began before then is not kept.
  private var generation = 0

  init(directory: URL, capacity: Int, fetch: @escaping Fetch) {
    self.directory = directory
    self.capacity = capacity
    self.fetch = fetch
  }

  /// No `URLCache`, which would hold each cover a second time.
  private static func makeSession() -> URLSession {
    let configuration = URLSessionConfiguration.default
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 15
    return URLSession(configuration: configuration)
  }

  /// The cover as `decode` makes it, or nil when there is none. A kept file that does not decode is
  /// damaged, so it is dropped and fetched again.
  public nonisolated func picture<Picture>(
    for url: URL, decode: @Sendable (Data) async -> sending Picture?
  ) async throws -> sending Picture? {
    for _ in 0..<2 {
      guard let data = try await data(for: url) else { return nil }
      if let picture = await decode(data) { return picture }
      guard Self.remove(file(for: url)) else { return nil }
    }
    return nil
  }

  /// The cover's bytes, or nil when its address has none. Throws when another try may get them.
  public func data(for url: URL) async throws -> Data? {
    if let read = reads[url] { return try await read.value }
    let read = Task {
      defer { reads[url] = nil }
      return try await load(url)
    }
    reads[url] = read
    return try await read.value
  }

  /// The cover's bytes if they are on this device. Never fetches, and does not count as a use, so a
  /// reader of the whole library leaves the sweep's order alone.
  @concurrent public nonisolated func kept(for url: URL) async -> Data? {
    try? Data(contentsOf: file(for: url))
  }

  /// The first `limit` of `urls` that have no kept cover, in order.
  @concurrent public nonisolated func missing(from urls: [URL], limit: Int) async -> [URL] {
    Array(
      urls.lazy.filter { !FileManager.default.fileExists(atPath: self.file(for: $0).path) }
        .prefix(limit))
  }

  /// Forgets every cover, for a sign-out.
  public nonisolated func empty() {
    Task { await removeAll() }
  }

  func removeAll() async {
    generation += 1
    reads = [:]
    keptBytes = nil
    let directory = directory
    await Task.detached { _ = Self.remove(directory) }.value
  }

  /// Returns once no sweep is running.
  func swept() async { await sweep?.value }

  private func load(_ url: URL) async throws -> Data? {
    let file = file(for: url)
    if let kept = await Self.read(file) { return kept }
    let asked = generation
    let (data, response) = try await fetch(url)
    if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
      if status >= 500 || status == 408 || status == 429 { throw URLError(.badServerResponse) }
      return nil
    }
    guard asked == generation, await Self.write(data, to: file) else { return data }
    // Emptied while the file was being written.
    guard asked == generation else {
      _ = Self.remove(file)
      return data
    }
    keptBytes? += data.count
    if keptBytes.map({ $0 > capacity }) ?? true { startSweep() }
    return data
  }

  private func startSweep() {
    guard sweep == nil else { return }
    sweep = Task {
      keptBytes = await Self.dropLeastUsed(in: directory, over: capacity)
      sweep = nil
    }
  }

  private nonisolated func file(for url: URL) -> URL {
    let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
    return directory.appending(path: digest.map { String(format: "%02x", $0) }.joined())
  }

  // MARK: The disk

  @concurrent private static func read(_ file: URL) async -> Data? {
    guard let data = try? Data(contentsOf: file) else { return nil }
    var used = file
    var values = URLResourceValues()
    values.contentAccessDate = .now
    try? used.setResourceValues(values)
    return data
  }

  /// Keeps a picture, and answers whether it did. A full disk keeps nothing: the cover is still
  /// drawn, and the next time it is asked for tries again.
  @concurrent private static func write(_ data: Data, to file: URL) async -> Bool {
    guard isPicture(data) else { return false }
    do {
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      // Readable on a locked iPhone once it was unlocked after a restart, as the key is: CarPlay
      // draws covers there.
      try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      return true
    } catch {
      return false
    }
  }

  /// A network's sign-in page also answers 200, and must not be kept as a cover.
  private static func isPicture(_ data: Data) -> Bool {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
    return CGImageSourceGetCount(source) > 0 && CGImageSourceGetStatus(source) == .statusComplete
  }

  /// Answers whether there was anything to remove.
  private static func remove(_ item: URL) -> Bool {
    (try? FileManager.default.removeItem(at: item)) != nil
  }

  /// Counts the files, and when they hold too much drops the least used ones until a tenth of the
  /// room is free, so a full store is not swept at every write. Answers the bytes left.
  @concurrent private static func dropLeastUsed(in directory: URL, over capacity: Int) async -> Int {
    let keys: Set<URLResourceKey> = [.fileSizeKey, .contentAccessDateKey]
    let urls = try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: Array(keys))
    let files = (urls ?? []).map { url in
      let values = try? url.resourceValues(forKeys: keys)
      return (url: url, bytes: values?.fileSize ?? 0, used: values?.contentAccessDate ?? .distantPast)
    }
    var total = files.reduce(0) { $0 + $1.bytes }
    guard total > capacity else { return total }
    for file in files.sorted(by: { $0.used < $1.used }) where total > capacity / 10 * 9 {
      if remove(file.url) { total -= file.bytes }
    }
    return total
  }
}
