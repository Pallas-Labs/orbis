import Foundation

/// Assembles one fixed 256 KiB page from network chunks as they arrive. Each `append` returns the
/// bytes inside the page's requested delivery window immediately (so AVPlayer never waits for a
/// whole page) and the complete page once the last byte arrives, for the store to commit off the
/// delivery path.
public struct AudioPageAssembler: Sendable, Equatable {
  public enum AssemblerError: Error, Equatable, Sendable {
    case invalidPage
    case invalidDeliveryRange
    case overflow
  }

  public let index: Int
  public let pageStart: Int64
  public let pageLength: Int
  public let deliver: Range<Int64>
  private var pageData = Data()

  public init(index: Int, fileSize: Int64, deliver: Range<Int64>) throws {
    guard fileSize >= 0, fileSize <= Int64(Int.max) else { throw AssemblerError.invalidPage }
    let pageBytes = Int64(SparseAudioStore.pageBytes)
    let pageCount = fileSize > 0 ? (fileSize + pageBytes - 1) / pageBytes : 0
    guard index >= 0, Int64(index) < pageCount else { throw AssemblerError.invalidPage }
    self.index = index
    self.pageStart = Int64(index) * pageBytes
    self.pageLength = Int(min(pageBytes, fileSize - self.pageStart))
    let pageEnd = self.pageStart + Int64(self.pageLength)
    guard deliver.lowerBound >= self.pageStart, deliver.upperBound <= pageEnd,
      deliver.lowerBound <= deliver.upperBound
    else { throw AssemblerError.invalidDeliveryRange }
    self.deliver = deliver
  }

  public var received: Int { pageData.count }
  public var isComplete: Bool { pageData.count == pageLength }

  public mutating func append(
    _ chunk: Data
  ) throws -> (deliver: Data, completePage: Data?) {
    let start = pageStart + Int64(pageData.count)
    let end = start + Int64(chunk.count)
    guard end <= pageStart + Int64(pageLength) else { throw AssemblerError.overflow }
    pageData.append(chunk)
    var out = Data()
    let overlapStart = max(start, deliver.lowerBound)
    let overlapEnd = min(end, deliver.upperBound)
    if overlapStart < overlapEnd {
      let from = Int(overlapStart - start)
      let to = Int(overlapEnd - start)
      out = chunk.subdata(in: from..<to)
    }
    return (out, pageData.count == pageLength ? pageData : nil)
  }
}
