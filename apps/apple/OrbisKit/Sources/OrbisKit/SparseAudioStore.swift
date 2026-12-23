import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Fixed 256 KiB page cache keyed by (Set id, file size, content fingerprint), never a URL/token.
/// Per-Set overflow evicts that Set first and head pages last (11 pinned from past head reads).
public actor SparseAudioStore {
  public struct Key: Hashable, Sendable {
    public let setId: String
    public let fileSize: Int64
    public let fingerprint: String
    public init(setId: String, fileSize: Int64, fingerprint: String) {
      self.setId = setId
      self.fileSize = fileSize
      self.fingerprint = fingerprint
    }
  }
  public struct Limits: Equatable, Sendable {
    public static let defaultMaximumTotalBytes = 1 << 30
    public static let defaultMaximumBytesPerSet = 32 << 20
    public static let defaultPinnedHeadPages = 11
    public let maximumTotalBytes: Int
    public let maximumBytesPerSet: Int
    public let pinnedHeadPages: Int
    public init(
      maximumTotalBytes: Int = Limits.defaultMaximumTotalBytes,
      maximumBytesPerSet: Int = Limits.defaultMaximumBytesPerSet,
      pinnedHeadPages: Int = Limits.defaultPinnedHeadPages
    ) {
      self.maximumTotalBytes = maximumTotalBytes
      self.maximumBytesPerSet = maximumBytesPerSet
      self.pinnedHeadPages = pinnedHeadPages
    }
  }
  /// The cache and Set epochs a page write carries. `clear` moves the cache epoch on and
  /// `remove(setId:)` moves that Set's epoch on, so a write that outlived either is dropped.
  public struct WriteEpoch: Sendable, Equatable {
    fileprivate let cache: UInt64
    fileprivate let set: UInt64
  }
  public enum StoreError: Error, Equatable, Sendable {
    case invalidLimits, invalidKey, invalidRange, dataCountMismatch
    case io(String)
  }
  public nonisolated static let pageBytes = 256 * 1024
  private typealias Page = (length: Int, url: URL, tick: UInt64)
  private struct State {
    var pages: [Key: [Int: Page]] = [:]
    var totalBytes = 0
    var nextTick: UInt64 = 1
  }
  private let directory: URL
  private let limits: Limits
  private var state: State
  private var cacheEpoch: UInt64 = 0
  private var setEpochs: [String: UInt64] = [:]

  public nonisolated static func defaultDirectory() -> URL {
    let base =
      FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    return base.appending(path: "OrbisAudio", directoryHint: .isDirectory)
  }
  public init(directory: URL = SparseAudioStore.defaultDirectory(), limits: Limits = Limits())
    throws
  {
    guard limits.maximumTotalBytes > 0, limits.maximumBytesPerSet > 0,
      limits.pinnedHeadPages >= 0
    else { throw StoreError.invalidLimits }
    self.directory = directory
    self.limits = limits
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    Self.applyAttributes(to: directory)
    state = try Self.load(directory: directory, limits: limits)
  }
  public var totalBytesStored: Int { state.totalBytes }
  public func bytes(for key: Key) -> Int { Self.bytes(in: state, for: key) }

  /// The cached Key for a Set and fingerprint, if any pages are held; nil when cold.
  public func cachedKey(setId: String, fingerprint: String) -> Key? {
    var best: (Key, UInt64)?
    for (key, pages) in state.pages where key.setId == setId && key.fingerprint == fingerprint {
      let tick = pages.values.map(\.tick).max() ?? 0
      if best == nil || tick > best!.1 { best = (key, tick) }
    }
    return best?.0
  }
  public func read(key: Key, range: Range<Int64>) throws -> Data? {
    guard key.fileSize >= 0, key.fileSize <= Int64(Int.max) else { throw StoreError.invalidKey }
    guard range.lowerBound >= 0, range.upperBound <= key.fileSize, range.lowerBound <= range.upperBound
    else { throw StoreError.invalidRange }
    if range.isEmpty { return Data() }
    return collect(key, range.lowerBound, range.upperBound, requireAll: true)
  }
  /// Bytes from `offset` until the first missing page boundary (or `end`, default file end).
  public func cachedBytes(key: Key, from offset: Int64, upTo end: Int64? = nil) throws -> Data {
    guard key.fileSize >= 0, key.fileSize <= Int64(Int.max) else { throw StoreError.invalidKey }
    let upper = end ?? key.fileSize
    guard offset >= 0, offset <= upper, upper <= key.fileSize else { throw StoreError.invalidRange }
    return collect(key, offset, upper, requireAll: false) ?? Data()
  }
  /// How far ahead of a playhead a Set may be read with every page of it kept: the Set's room, less
  /// its pinned head pages and the page the playhead is in.
  public nonisolated func readAheadRoom(for key: Key) -> Int64 {
    let pages = Self.cap(key, limits) / Self.pageBytes - Self.pinnedPages(key, limits) - 1
    return Int64(max(0, pages) * Self.pageBytes)
  }
  /// The epoch a page write for `setId` must carry to be stored.
  public func epoch(for setId: String) -> WriteEpoch {
    WriteEpoch(cache: cacheEpoch, set: setEpochs[setId] ?? 0)
  }
  @discardableResult
  public func write(page index: Int, of key: Key, data: Data, epoch: WriteEpoch) throws -> Bool {
    guard epoch.cache == cacheEpoch, epoch.set == (setEpochs[key.setId] ?? 0) else {
      return false
    }
    return try writePage(page: index, of: key, data: data)
  }
  @discardableResult
  public func write(page index: Int, of key: Key, data: Data) throws -> Bool {
    try write(page: index, of: key, data: data, epoch: epoch(for: key.setId))
  }
  private func writePage(page index: Int, of key: Key, data: Data) throws -> Bool {
    guard key.fileSize >= 0, key.fileSize <= Int64(Int.max) else { throw StoreError.invalidKey }
    guard index >= 0, index < Self.pageCount(key.fileSize) else { throw StoreError.invalidRange }
    let expected = Self.pageLength(index, key.fileSize)
    guard data.count == expected else { throw StoreError.dataCountMismatch }
    guard expected <= Self.cap(key, limits), expected <= limits.maximumTotalBytes else {
      return false
    }
    let keyDirectory = directory.appending(path: Self.directoryName(key), directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: keyDirectory, withIntermediateDirectories: true)
    Self.applyAttributes(to: keyDirectory)
    let final = keyDirectory.appending(path: "\(index).page")
    try Self.commit(data, to: final)
    Self.applyAttributes(to: final)
    let existed = state.pages[key]?[index] != nil
    state.pages[key, default: [:]][index] = (length: expected, url: final, tick: state.nextTick)
    state.nextTick += 1
    if !existed { state.totalBytes += expected }
    Self.enforceLimits(&state, limits: limits)
    return state.pages[key]?[index] != nil
  }
  public func remove(setId: String) throws {
    setEpochs[setId, default: 0] &+= 1
    for key in Array(state.pages.keys) where key.setId == setId {
      state.totalBytes -= Self.bytes(in: state, for: key)
      state.pages.removeValue(forKey: key)
      try? FileManager.default.removeItem(
        at: directory.appending(path: Self.directoryName(key), directoryHint: .isDirectory))
    }
  }
  public func clear() throws {
    cacheEpoch &+= 1
    state = State()
    try? FileManager.default.removeItem(at: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    Self.applyAttributes(to: directory)
  }
  private func collect(_ key: Key, _ from: Int64, _ to: Int64, requireAll: Bool) -> Data? {
    guard let pages = state.pages[key] else { return requireAll ? nil : Data() }
    var output = Data()
    var cursor = from
    var touched: [Int] = []
    while cursor < to {
      let index = Int(cursor / Int64(Self.pageBytes))
      guard let page = pages[index] else { return requireAll ? nil : output }
      let start = Int(cursor - Int64(index) * Int64(Self.pageBytes))
      let end = min(to, Int64((index + 1) * Self.pageBytes))
      guard let part = Self.readFile(page.url, offset: start, count: Int(end - cursor)) else {
        Self.dropPage(index, key, &state)
        return requireAll ? nil : output
      }
      output.append(part)
      touched.append(index)
      cursor = end
    }
    touch(key, touched)
    return output
  }
  private func touch(_ key: Key, _ indices: [Int]) {
    guard var pages = state.pages[key] else { return }
    let now = Date()
    for index in indices {
      guard var page = pages[index] else { continue }
      page.tick = state.nextTick
      state.nextTick += 1
      pages[index] = page
      try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: page.url.path)
    }
    state.pages[key] = pages
  }
  private static func cap(_ k: Key, _ l: Limits) -> Int { max(0, min(l.maximumBytesPerSet, Int(k.fileSize / 2))) }
  private static func pageCount(_ n: Int64) -> Int { n > 0 ? Int((n + Int64(pageBytes) - 1) / Int64(pageBytes)) : 0 }
  private static func pageLength(_ i: Int, _ n: Int64) -> Int {
    Int(min(Int64(pageBytes), n - Int64(i) * Int64(pageBytes)))
  }
  private static func bytes(in s: State, for k: Key) -> Int { (s.pages[k] ?? [:]).values.reduce(0) { $0 + $1.length } }
  private static func dropPage(_ index: Int, _ key: Key, _ state: inout State) {
    guard var pages = state.pages[key], let page = pages.removeValue(forKey: index) else { return }
    state.totalBytes -= page.length
    try? FileManager.default.removeItem(at: page.url)
    if pages.isEmpty { state.pages.removeValue(forKey: key) } else { state.pages[key] = pages }
  }
  private static func pinnedPages(_ key: Key, _ limits: Limits) -> Int {
    min(limits.pinnedHeadPages, (cap(key, limits) / 4) / pageBytes)
  }
  private static func isHead(_ index: Int, _ key: Key, _ limits: Limits) -> Bool {
    index < pinnedPages(key, limits)
  }
  private static func perSetVictim(in state: State, key: Key, limits: Limits) -> Int? {
    var nonHead: (Int, UInt64)?
    var head: (Int, UInt64)?
    for (index, page) in state.pages[key] ?? [:] {
      if isHead(index, key, limits) {
        if head == nil || page.tick < head!.1 { head = (index, page.tick) }
      } else if nonHead == nil || page.tick < nonHead!.1 {
        nonHead = (index, page.tick)
      }
    }
    return (nonHead ?? head)?.0
  }
  private static func globalVictim(in state: State, limits: Limits) -> (Key, Int)? {
    var headBytes = 0
    var nonHead: (Key, Int, UInt64)?
    var head: (Key, Int, UInt64)?
    for (key, pages) in state.pages {
      for (index, page) in pages {
        if isHead(index, key, limits) {
          headBytes += page.length
          if head == nil || page.tick < head!.2 { head = (key, index, page.tick) }
        } else if nonHead == nil || page.tick < nonHead!.2 {
          nonHead = (key, index, page.tick)
        }
      }
    }
    if headBytes * 2 >= limits.maximumTotalBytes, let head { return (head.0, head.1) }
    if let nonHead { return (nonHead.0, nonHead.1) }
    if let head { return (head.0, head.1) }
    return nil
  }
  private static func enforceLimits(_ state: inout State, limits: Limits) {
    for key in Array(state.pages.keys) {
      let limit = cap(key, limits)
      while bytes(in: state, for: key) > limit {
        guard let index = perSetVictim(in: state, key: key, limits: limits) else { break }
        dropPage(index, key, &state)
      }
    }
    while state.totalBytes > limits.maximumTotalBytes {
      guard let victim = globalVictim(in: state, limits: limits) else { break }
      dropPage(victim.1, victim.0, &state)
    }
  }

  private static func load(directory: URL, limits: Limits) throws -> State {
    let manager = FileManager.default
    let children = try manager.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
    var loaded: [(key: Key, index: Int, page: Page, date: Date)] = []
    for child in children {
      guard (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
        let key = decodeDirectoryName(child.lastPathComponent)
      else { continue }
      let files = try manager.contentsOfDirectory(at: child, includingPropertiesForKeys: nil, options: [])
      for file in files {
        let name = file.lastPathComponent
        if name.hasSuffix(".tmp") {
          try? manager.removeItem(at: file)
          continue
        }
        guard name.hasSuffix(".page"), let index = Int(name.dropLast(5)), index >= 0,
          index < pageCount(key.fileSize)
        else { continue }
        let expected = pageLength(index, key.fileSize)
        guard let attributes = try? manager.attributesOfItem(atPath: file.path),
          (attributes[.size] as? NSNumber)?.intValue == expected
        else {
          try? manager.removeItem(at: file)
          continue
        }
        let date = attributes[.modificationDate] as? Date ?? Date.distantPast
        loaded.append((key, index, (length: expected, url: file, tick: 0), date))
      }
    }
    loaded.sort { ($0.date, $0.key.setId, $0.index) < ($1.date, $1.key.setId, $1.index) }
    var state = State()
    for (offset, item) in loaded.enumerated() {
      var page = item.page
      page.tick = UInt64(offset + 1)
      state.pages[item.key, default: [:]][item.index] = page
      state.totalBytes += page.length
    }
    state.nextTick = UInt64(loaded.count + 1)
    enforceLimits(&state, limits: limits)
    return state
  }
  private static func commit(_ data: Data, to final: URL) throws {
    let temporary = final.appendingPathExtension("tmp")
    do {
      guard FileManager.default.createFile(atPath: temporary.path, contents: data) else {
        throw StoreError.io("could not create \(temporary.path)")
      }
      let handle = try FileHandle(forWritingTo: temporary)
      try handle.synchronize()
      try handle.close()
      guard atomicRename(from: temporary.path, to: final.path) else {
        throw StoreError.io("could not rename \(temporary.path)")
      }
      syncDirectory(final.deletingLastPathComponent())
    } catch {
      try? FileManager.default.removeItem(at: temporary)
      throw error
    }
  }
  private static func readFile(_ url: URL, offset: Int, count: Int) -> Data? {
    guard offset >= 0, count >= 0,
      let data = try? Data(contentsOf: url, options: .mappedIfSafe),
      offset + count <= data.count
    else { return nil }
    return data.subdata(in: offset..<(offset + count))
  }
  private static func directoryName(_ key: Key) -> String {
    base64URL("\(key.setId)\0\(key.fileSize)\0\(key.fingerprint)")
  }
  private static func decodeDirectoryName(_ name: String) -> Key? {
    guard let raw = base64URLDecode(name) else { return nil }
    let parts = raw.split(separator: "\0", omittingEmptySubsequences: false)
    guard parts.count == 3, let size = Int64(parts[1]) else { return nil }
    return Key(setId: String(parts[0]), fileSize: size, fingerprint: String(parts[2]))
  }
  private static func base64URL(_ text: String) -> String {
    Data(text.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
  }
  private static func base64URLDecode(_ text: String) -> String? {
    let value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    guard let data = Data(base64Encoded: value) else { return nil }
    return String(data: data, encoding: .utf8)
  }
  private static func applyAttributes(to url: URL) {
    #if os(iOS) || os(tvOS) || os(visionOS)
      try? FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
        ofItemAtPath: url.path)
    #endif
    #if canImport(Darwin)
      try? (url as NSURL).setResourceValue(true, forKey: .isExcludedFromBackupKey)
    #endif
  }
  private static func atomicRename(from source: String, to destination: String) -> Bool {
    #if canImport(Darwin) || canImport(Glibc)
      return source.withCString { from in destination.withCString { to in rename(from, to) == 0 } }
    #else
      return false
    #endif
  }
  private static func syncDirectory(_ url: URL) {
    #if canImport(Darwin) || canImport(Glibc)
      let descriptor = open(url.path, O_RDONLY)
      if descriptor >= 0 {
        fsync(descriptor)
        close(descriptor)
      }
    #endif
  }
}
