import Foundation
import Testing

@testable import OrbisKit

@Suite(.serialized)
struct AudioPageAssemblerTests {
  private static let page = SparseAudioStore.pageBytes

  private static func source(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
  }

  @Test func deliversImmediatelyAndCompletesOnlyAtExactPageLength() throws {
    let page = Self.page
    let fileSize = Int64(page * 2 + 100)
    let source = Self.source(page * 2 + 100)
    let pageData = Data(source[0..<page])
    let deliver = Int64(1000)..<Int64(page - 1)
    var assembler = try AudioPageAssembler(index: 0, fileSize: fileSize, deliver: deliver)
    var delivered = Data()
    var completed: Data?
    var offset = 0
    let chunkSizes = [1, 17, 4096, 65536, page]
    var index = 0
    while offset < page {
      let size = min(chunkSizes[index % chunkSizes.count], page - offset)
      index += 1
      let chunk = Data(source[offset..<(offset + size)])
      let result = try assembler.append(chunk)
      delivered.append(result.deliver)
      if let page = result.completePage {
        #expect(completed == nil, "one completion per page")
        completed = page
      }
      offset += size
      if offset < page {
        #expect(completed == nil)
        #expect(
          result.deliver.isEmpty == false
            || !(Int64(offset) > deliver.lowerBound && Int64(offset - size) < deliver.upperBound))
      }
    }
    #expect(delivered == pageData[1000..<(page - 1)])
    #expect(completed == pageData)
    #expect(assembler.isComplete)
    do {
      _ = try assembler.append(Data([1]))
      Issue.record("overflow must throw")
    } catch let error as AudioPageAssembler.AssemblerError {
      #expect(error == .overflow)
    }
  }

  @Test func lastPageIsShorterAndInvalidArgumentsThrow() throws {
    let page = Self.page
    let fileSize = Int64(page * 2 + 100)
    let source = Self.source(page * 2 + 100)
    let last = Data(source[(page * 2)..<(page * 2 + 100)])
    var assembler = try AudioPageAssembler(
      index: 2, fileSize: fileSize, deliver: Int64(page * 2)..<fileSize)
    #expect(assembler.pageLength == 100)
    let result = try assembler.append(last)
    #expect(result.deliver == last)
    #expect(result.completePage == last)

    do {
      _ = try AudioPageAssembler(index: 3, fileSize: fileSize, deliver: 0..<0)
      Issue.record("index past page count must throw")
    } catch let error as AudioPageAssembler.AssemblerError {
      #expect(error == .invalidPage)
    }
    do {
      _ = try AudioPageAssembler(index: 0, fileSize: fileSize, deliver: -1..<0)
      Issue.record("delivery outside page must throw")
    } catch let error as AudioPageAssembler.AssemblerError {
      #expect(error == .invalidDeliveryRange)
    }
    do {
      var short = try AudioPageAssembler(
        index: 1, fileSize: fileSize, deliver: Int64(page)..<Int64(page + 1))
      _ = try short.append(Data(count: page + 1))
      Issue.record("overflow must throw")
    } catch let error as AudioPageAssembler.AssemblerError {
      #expect(error == .overflow)
    }
  }

  @Test func randomChunkingMatchesSourceAndRequestedSlice() throws {
    let page = Self.page
    let fileSize = Int64(page * 2 + 123)
    let source = Self.source(page * 2 + 123)
    for index in 0..<3 {
      let start = index * page
      let length = min(page, page * 2 + 123 - start)
      let pageSource = Data(source[start..<(start + length)])
      let lower = Int.random(in: start..<(start + length))
      let upper = Int.random(in: (lower + 1)...(start + length))
      var assembler = try AudioPageAssembler(
        index: index, fileSize: fileSize, deliver: Int64(lower)..<Int64(upper))
      var delivered = Data()
      var completed: Data?
      var offset = 0
      while offset < length {
        let size = min(Int.random(in: 1...50000), length - offset)
        let chunk = Data(pageSource[offset..<(offset + size)])
        let result = try assembler.append(chunk)
        delivered.append(result.deliver)
        if let done = result.completePage { completed = done }
        offset += size
      }
      #expect(delivered == Data(source[lower..<upper]))
      #expect(completed == pageSource)
    }
  }
}
