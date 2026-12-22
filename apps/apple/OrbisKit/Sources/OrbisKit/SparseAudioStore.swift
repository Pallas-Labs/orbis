import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// A crash-safe sparse byte-range cache for Retained Audio, with no AVFoundation dependency.
///
/// Entries are keyed by the Set id, the exact audio file size and a content fingerprint; a signed
/// grant URL or bearer token is never a key. Bytes live in immutable segment files committed by
/// write-temp/fsync/rename, and a sidecar range is published only after that commit. Reopening the
/// directory ignores temporary and invalid files, so a crash mid-write is a miss, never invented
/// bytes. Least-recently-used segments are evicted first when the global or per-Set cap is hit.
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

    public let maximumTotalBytes: Int
    public let maximumBytesPerSet: Int

    public init(
      maximumTotalBytes: Int = Limits.defaultMaximumTotalBytes,
      maximumBytesPerSet: Int = Limits.defaultMaximumBytesPerSet
    ) {
      self.maximumTotalBytes = maximumTotalBytes
      self.maximumBytesPerSet = maximumBytesPerSet
    }
  }

  public enum StoreError: Error, Equatable, Sendable {
    case invalidLimits
    case invalidKey
    case invalidRange
    case dataCountMismatch
    case io(String)
  }

  private struct Segment {
    let sequence: Int64
    let offset: Int64
    let length: Int64
    let fileURL: URL
    var accessTick: UInt64
  }

  private struct LoadedSegment {
    let key: Key
    let segment: Segment
    let modified: Date
  }

  private static let headerSize = 20
  private static let magic: [UInt8] = [0x4F, 0x52, 0x42, 0x31]  // ORB1

  public nonisolated static func defaultDirectory() -> URL {
    let base =
      FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    return base.appending(path: "OrbisAudio", directoryHint: .isDirectory)
  }

  private let directory: URL
  private let limits: Limits
  private var segments: [Key: [Segment]] = [:]
  private var totalBytes = 0
  private var nextSequence: Int64 = 1
  private var nextTick: UInt64 = 1

  public init(directory: URL = SparseAudioStore.defaultDirectory(), limits: Limits = Limits())
    throws
  {
    guard limits.maximumTotalBytes > 0, limits.maximumBytesPerSet > 0 else {
      throw StoreError.invalidLimits
    }
    self.directory = directory
    self.limits = limits
    let manager = FileManager.default
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    Self.applyAttributes(to: directory)
    let state = try Self.load(directory: directory, limits: limits)
    segments = state.segments
    totalBytes = state.totalBytes
    nextSequence = state.nextSequence
    nextTick = state.nextTick
  }

  public var totalBytesStored: Int {
    totalBytes
  }

  public func bytes(for key: Key) -> Int {
    (segments[key] ?? []).reduce(0) { $0 + Int($1.length) }
  }

  public var keys: [Key] {
    segments.keys.sorted {
      if $0.setId != $1.setId { return $0.setId < $1.setId }
      if $0.fileSize != $1.fileSize { return $0.fileSize < $1.fileSize }
      return $0.fingerprint < $1.fingerprint
    }
  }

  /// Returns the exact requested bytes if every byte was committed for this key, else nil.
  /// A missing or unreadable segment is dropped and reported as a miss rather than partial data.
  public func read(key: Key, range: Range<Int64>) throws -> Data? {
    guard key.fileSize >= 0, range.lowerBound >= 0, range.upperBound <= key.fileSize,
      range.lowerBound <= range.upperBound
    else {
      throw StoreError.invalidRange
    }
    if range.isEmpty {
      return Data()
    }
    guard let list = segments[key], !list.isEmpty else {
      return nil
    }
    let ordered = list.sorted { $0.offset < $1.offset }
    var cursor = range.lowerBound
    var output = Data()
    var used: [Int64] = []

    for segment in ordered {
      let segmentEnd = segment.offset + segment.length
      if segmentEnd <= cursor { continue }
      if segment.offset > cursor {
        return nil
      }
      let readStart = max(cursor, segment.offset)
      let readEnd = min(range.upperBound, segmentEnd)
      let startInPayload = readStart - segment.offset
      let count = readEnd - readStart
      guard
        let part = Self.readPayload(
          segment, start: startInPayload, count: count)
      else {
        dropSegment(key: key, sequence: segment.sequence)
        return nil
      }
      guard Int64(part.count) == count else {
        dropSegment(key: key, sequence: segment.sequence)
        return nil
      }
      output.append(part)
      used.append(segment.sequence)
      cursor = readEnd
      if cursor == range.upperBound {
        break
      }
    }

    guard cursor == range.upperBound else {
      return nil
    }
    touch(key: key, sequences: used)
    return output
  }

  /// Commits one contiguous range. Returns false when it cannot fit one Set's cap or the global
  /// cap; the caller still serves the bytes directly. Overlapping older segments are replaced.
  @discardableResult
  public func write(key: Key, range: Range<Int64>, data: Data) throws -> Bool {
    guard key.fileSize >= 0, range.lowerBound >= 0, range.upperBound <= key.fileSize,
      range.lowerBound <= range.upperBound
    else {
      throw StoreError.invalidRange
    }
    guard Int64(data.count) == range.count else {
      throw StoreError.dataCountMismatch
    }
    if data.isEmpty {
      return true
    }
    guard data.count <= limits.maximumBytesPerSet, data.count <= limits.maximumTotalBytes else {
      return false
    }

    let manager = FileManager.default
    let keyDirectory = directory.appending(
      path: Self.directoryName(for: key), directoryHint: .isDirectory)
    try manager.createDirectory(at: keyDirectory, withIntermediateDirectories: true)
    Self.applyAttributes(to: keyDirectory)

    let sequence = nextSequence
    nextSequence += 1
    let baseName = String(format: "%020lld", sequence)
    let temporary = keyDirectory.appending(path: "\(baseName).tmp")
    let final = keyDirectory.appending(path: "\(baseName).seg")

    do {
      let header = Self.header(offset: range.lowerBound, length: Int64(data.count))
      guard manager.createFile(atPath: temporary.path, contents: nil) else {
        throw StoreError.io("could not create \(temporary.path)")
      }
      let handle = try FileHandle(forWritingTo: temporary)
      do {
        try handle.write(contentsOf: header)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
      } catch {
        try? handle.close()
        throw error
      }
      guard Self.atomicRename(from: temporary.path, to: final.path) else {
        throw StoreError.io("could not rename \(temporary.path)")
      }
      Self.syncDirectory(keyDirectory)
    } catch {
      try? manager.removeItem(at: temporary)
      throw error
    }
    Self.applyAttributes(to: final)

    var list = segments[key] ?? []
    var kept: [Segment] = []
    for old in list {
      if Self.overlaps(offset: old.offset, length: old.length, other: range.lowerBound, otherLength: Int64(data.count))
      {
        try? manager.removeItem(at: old.fileURL)
        totalBytes -= Int(old.length)
      } else {
        kept.append(old)
      }
    }
    let newSegment = Segment(
      sequence: sequence, offset: range.lowerBound, length: Int64(data.count), fileURL: final,
      accessTick: nextTick)
    nextTick += 1
    kept.append(newSegment)
    kept.sort { $0.offset < $1.offset }
    list = kept
    segments[key] = list
    totalBytes += data.count
    enforceLimits()
    return true
  }

  public func remove(_ key: Key) throws {
    if let list = segments.removeValue(forKey: key) {
      for segment in list {
        totalBytes -= Int(segment.length)
      }
    }
    let keyDirectory = directory.appending(
      path: Self.directoryName(for: key), directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: keyDirectory)
  }

  public func remove(setId: String) throws {
    for key in Array(segments.keys) where key.setId == setId {
      try remove(key)
    }
    let manager = FileManager.default
    guard
      let children = try? manager.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
    else { return }
    for child in children {
      if let key = Self.decodeDirectoryName(child.lastPathComponent), key.setId == setId {
        try? manager.removeItem(at: child)
      }
    }
  }

  public func clear() throws {
    segments.removeAll()
    totalBytes = 0
    nextSequence = 1
    nextTick = 1
    let manager = FileManager.default
    guard
      let children = try? manager.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
    else { return }
    for child in children {
      try? manager.removeItem(at: child)
    }
  }

  // MARK: - Disk

  private struct LoadedState {
    var segments: [Key: [Segment]]
    var totalBytes: Int
    var nextSequence: Int64
    var nextTick: UInt64
  }

  private static func load(directory: URL, limits: Limits) throws -> LoadedState {
    let manager = FileManager.default
    let childDirectories = try manager.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
    var byKey: [Key: [LoadedSegment]] = [:]
    var maximumSequence: Int64 = 0

    for child in childDirectories {
      let values = try? child.resourceValues(forKeys: [.isDirectoryKey])
      guard values?.isDirectory == true,
        let key = Self.decodeDirectoryName(child.lastPathComponent)
      else {
        continue
      }
      let files = try manager.contentsOfDirectory(
        at: child, includingPropertiesForKeys: [.contentModificationDateKey], options: [])
      var candidates: [(sequence: Int64, file: URL)] = []
      for file in files {
        let name = file.lastPathComponent
        if name.hasSuffix(".tmp") {
          try? manager.removeItem(at: file)
          continue
        }
        if name.hasSuffix(".seg"), let sequence = Int64(name.dropLast(4)) {
          maximumSequence = max(maximumSequence, sequence)
          candidates.append((sequence, file))
        }
      }
      candidates.sort { $0.sequence < $1.sequence }
      var list: [Segment] = []
      var dates: [Int64: Date] = [:]
      for candidate in candidates {
        guard
          let segment = Self.loadSegment(
            file: candidate.file, key: key, sequence: candidate.sequence)
        else {
          try? manager.removeItem(at: candidate.file)
          continue
        }
        var surviving: [Segment] = []
        for old in list {
          if Self.overlaps(
            offset: old.offset, length: old.length, other: segment.offset,
            otherLength: segment.length)
          {
            try? manager.removeItem(at: old.fileURL)
            dates.removeValue(forKey: old.sequence)
          } else {
            surviving.append(old)
          }
        }
        surviving.append(segment)
        list = surviving
        dates[candidate.sequence] =
          (try? candidate.file.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate) ?? Date.distantPast
      }
      byKey[key] = list.map { segment in
        LoadedSegment(
          key: key, segment: segment, modified: dates[segment.sequence] ?? Date.distantPast)
      }
    }

    let loaded = byKey.values.flatMap { $0 }.sorted {
      if $0.modified != $1.modified { return $0.modified < $1.modified }
      return $0.segment.sequence < $1.segment.sequence
    }
    var segments: [Key: [Segment]] = [:]
    var totalBytes = 0
    for (index, item) in loaded.enumerated() {
      var segment = item.segment
      segment.accessTick = UInt64(index + 1)
      segments[item.key, default: []].append(segment)
      totalBytes += Int(segment.length)
    }
    for key in Array(segments.keys) {
      segments[key]?.sort { $0.offset < $1.offset }
    }
    Self.enforceLimits(segments: &segments, totalBytes: &totalBytes, limits: limits)
    return LoadedState(
      segments: segments, totalBytes: totalBytes,
      nextSequence: maximumSequence + 1, nextTick: UInt64(loaded.count + 1))
  }

  private static func loadSegment(file: URL, key: Key, sequence: Int64) -> Segment? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
      let size = attributes[.size] as? NSNumber,
      let headerData = Self.readHeader(url: file), headerData.count == headerSize
    else {
      return nil
    }
    let bytes = [UInt8](headerData)
    guard Array(bytes[0..<4]) == magic else {
      return nil
    }
    let offsetValue = Self.decodeUInt64(bytes, at: 4)
    let lengthValue = Self.decodeUInt64(bytes, at: 12)
    guard offsetValue <= UInt64(Int64.max), lengthValue <= UInt64(Int64.max) else {
      return nil
    }
    let offset = Int64(offsetValue)
    let length = Int64(lengthValue)
    guard key.fileSize >= 0, offset >= 0, offset <= key.fileSize,
      length >= 0, length <= key.fileSize - offset,
      length <= Int64(Int.max), size.int64Value == Int64(headerSize) + length
    else {
      return nil
    }
    return Segment(
      sequence: sequence, offset: offset, length: length, fileURL: file, accessTick: 0)
  }

  private static func readHeader(url: URL) -> Data? {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    return try? handle.read(upToCount: headerSize)
  }

  private static func readPayload(
    _ segment: Segment, start: Int64, count: Int64
  ) -> Data? {
    guard start >= 0, count >= 0, start + count <= segment.length,
      count <= Int64(Int.max)
    else {
      return nil
    }
    guard let handle = try? FileHandle(forReadingFrom: segment.fileURL) else {
      return nil
    }
    defer { try? handle.close() }
    do {
      try handle.seek(toOffset: UInt64(Int64(headerSize) + start))
      return try handle.read(upToCount: Int(count)) ?? Data()
    } catch {
      return nil
    }
  }

  private func touch(key: Key, sequences: [Int64]) {
    guard var list = segments[key] else { return }
    let wanted = Set(sequences)
    var changedURLs: [URL] = []
    for index in list.indices where wanted.contains(list[index].sequence) {
      list[index].accessTick = nextTick
      nextTick += 1
      changedURLs.append(list[index].fileURL)
    }
    segments[key] = list
    let now = Date()
    for url in changedURLs {
      try? FileManager.default.setAttributes(
        [.modificationDate: now], ofItemAtPath: url.path)
    }
  }

  private func dropSegment(key: Key, sequence: Int64) {
    guard var list = segments[key], let index = list.firstIndex(where: { $0.sequence == sequence })
    else {
      return
    }
    let segment = list.remove(at: index)
    totalBytes -= Int(segment.length)
    try? FileManager.default.removeItem(at: segment.fileURL)
    if list.isEmpty {
      segments.removeValue(forKey: key)
    } else {
      segments[key] = list
    }
  }

  private func enforceLimits() {
    var updated = segments
    var updatedTotal = totalBytes
    Self.enforceLimits(segments: &updated, totalBytes: &updatedTotal, limits: limits)
    segments = updated
    totalBytes = updatedTotal
  }

  private static func enforceLimits(
    segments: inout [Key: [Segment]], totalBytes: inout Int, limits: Limits
  ) {
    func bytes(for key: Key) -> Int {
      (segments[key] ?? []).reduce(0) { $0 + Int($1.length) }
    }
    while totalBytes > limits.maximumTotalBytes
      || segments.keys.contains(where: { bytes(for: $0) > limits.maximumBytesPerSet })
    {
      var victimKey: Key?
      var victimSequence: Int64?
      var victimTick = UInt64.max
      for (key, list) in segments {
        for segment in list {
          if segment.accessTick < victimTick
            || (segment.accessTick == victimTick
              && segment.sequence < (victimSequence ?? Int64.max))
          {
            victimKey = key
            victimSequence = segment.sequence
            victimTick = segment.accessTick
          }
        }
      }
      guard let key = victimKey, let sequence = victimSequence,
        var list = segments[key], let index = list.firstIndex(where: { $0.sequence == sequence })
      else { break }
      let removed = list.remove(at: index)
      totalBytes -= Int(removed.length)
      try? FileManager.default.removeItem(at: removed.fileURL)
      if list.isEmpty {
        segments.removeValue(forKey: key)
      } else {
        segments[key] = list
      }
    }
  }

  // MARK: - Encoding

  private static func header(offset: Int64, length: Int64) -> Data {
    var data = Data(magic)
    appendUInt64(UInt64(offset), to: &data)
    appendUInt64(UInt64(length), to: &data)
    return data
  }

  private static func appendUInt64(_ value: UInt64, to data: inout Data) {
    for shift in stride(from: 56, through: 0, by: -8) {
      data.append(UInt8((value >> UInt64(shift)) & 0xFF))
    }
  }

  private static func decodeUInt64(_ bytes: [UInt8], at start: Int) -> UInt64 {
    var value: UInt64 = 0
    for index in start..<(start + 8) {
      value = (value << 8) | UInt64(bytes[index])
    }
    return value
  }

  private static func overlaps(
    offset: Int64, length: Int64, other: Int64, otherLength: Int64
  ) -> Bool {
    offset < other + otherLength && other < offset + length
  }

  private static func directoryName(for key: Key) -> String {
    let raw = "\(key.setId.utf8.count):\(key.setId)\(key.fileSize):\(key.fingerprint)"
    return base64URL(raw)
  }

  private static func decodeDirectoryName(_ name: String) -> Key? {
    guard let raw = base64URLDecode(name) else { return nil }
    let bytes = Array(raw.utf8)
    var index = 0
    var idLength = 0
    while index < bytes.count, bytes[index] != 58 {
      guard bytes[index] >= 48, bytes[index] <= 57 else { return nil }
      idLength = idLength * 10 + Int(bytes[index] - 48)
      index += 1
    }
    guard index < bytes.count, bytes[index] == 58 else { return nil }
    index += 1
    guard index + idLength <= bytes.count else { return nil }
    let setId = String(decoding: bytes[index..<(index + idLength)], as: UTF8.self)
    index += idLength
    var size = 0
    while index < bytes.count, bytes[index] != 58 {
      guard bytes[index] >= 48, bytes[index] <= 57 else { return nil }
      size = size * 10 + Int(bytes[index] - 48)
      index += 1
    }
    guard index < bytes.count, bytes[index] == 58 else { return nil }
    index += 1
    let fingerprint = String(decoding: bytes[index...], as: UTF8.self)
    return Key(setId: setId, fileSize: Int64(size), fingerprint: fingerprint)
  }

  private static func base64URL(_ text: String) -> String {
    Data(text.utf8).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  private static func base64URLDecode(_ text: String) -> String? {
    var value = text.replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let remainder = value.count % 4
    if remainder > 0 {
      value += String(repeating: "=", count: 4 - remainder)
    }
    guard let data = Data(base64Encoded: value) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  // MARK: - Filesystem attributes

  private static func applyAttributes(to url: URL) {
    #if os(iOS) || os(tvOS) || os(visionOS)
      try? FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
        ofItemAtPath: url.path)
    #endif
    #if canImport(Darwin)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var mutable = url
      try? mutable.setResourceValues(values)
    #endif
  }

  private static func atomicRename(from source: String, to destination: String) -> Bool {
    #if canImport(Darwin)
      return source.withCString { from in
        destination.withCString { to in
          Darwin.rename(from, to) == 0
        }
      }
    #elseif canImport(Glibc)
      return source.withCString { from in
        destination.withCString { to in
          Glibc.rename(from, to) == 0
        }
      }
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
