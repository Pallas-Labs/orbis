import CoreSpotlight
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Orbis's own index in the device's search. `@unchecked` because Core Spotlight's class is not
/// `Sendable` and asks for one caller at a time, which `Spotlight` sees to.
final class DeviceSearchIndex: NSObject, SearchIndex, CSSearchableIndexDelegate, @unchecked Sendable {
  /// Readable once the device was unlocked after a restart, as the kept library is.
  private let index = CSSearchableIndex(
    name: "library", protectionClass: .completeUntilFirstUserAuthentication)
  private let onReindex: @MainActor @Sendable ([String]?) async -> Void

  /// `onReindex` gets the ids the system lost, or nil when it lost everything.
  init(onReindex: @escaping @MainActor @Sendable ([String]?) async -> Void) {
    self.onReindex = onReindex
    super.init()
    index.indexDelegate = self
  }

  var isAvailable: Bool { CSSearchableIndex.isIndexingAvailable() }

  /// Not the `async` form, whose `Data` cannot say that there is none.
  func state() async throws -> Data? {
    try await withCheckedThrowingContinuation { done in
      index.fetchLastClientState { state, error in
        if let error { done.resume(throwing: error) } else { done.resume(returning: state) }
      }
    }
  }

  /// The system takes the items only when the batch ends, so nothing waits for them before that.
  func write(_ items: [SpotlightItem], removing ids: [String], state: Data) async throws {
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
      index.beginBatch()
      if !items.isEmpty {
        index.indexSearchableItems(items.map(Self.searchable), completionHandler: nil)
      }
      if !ids.isEmpty { index.deleteSearchableItems(withIdentifiers: ids, completionHandler: nil) }
      index.endBatch(withClientState: state) { error in
        if let error { done.resume(throwing: error) } else { done.resume() }
      }
    }
  }

  /// By domain: `deleteAllSearchableItems` would also delete what Siri learned of the app.
  func removeAll() async throws {
    try await index.deleteSearchableItems(
      withDomainIdentifiers: SpotlightItem.Kind.allCases.map(\.rawValue))
  }

  /// An item of its own rather than `indexAppEntities`, which cannot set when an item expires. The
  /// entity goes with it, so a tap runs its `OpenIntent`.
  static func searchable(_ item: SpotlightItem) -> CSSearchableItem {
    let attributes: CSSearchableItemAttributeSet
    switch item.entity {
    case .set(let set):
      attributes = CSSearchableItemAttributeSet(contentType: .audio)
      attributes.title = set.title
      attributes.artist = set.artist
      attributes.contentDescription = set.subtitle
      attributes.associateAppEntity(set, priority: 0)
    case .playlist(let playlist):
      attributes = CSSearchableItemAttributeSet(contentType: .playlist)
      attributes.title = playlist.name
      attributes.contentDescription = playlist.subtitle
      attributes.associateAppEntity(playlist, priority: 0)
    }
    attributes.thumbnailData = item.cover
    let searchable = CSSearchableItem(
      uniqueIdentifier: item.id, domainIdentifier: item.kind.rawValue, attributeSet: attributes)
    // The system drops an item after about a month otherwise.
    searchable.expirationDate = .distantFuture
    return searchable
  }

  /// A cover at the size a search result draws it, so a large library stays small in the index.
  static func thumbnail(_ cover: Data) -> Data? {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceThumbnailMaxPixelSize: 180,
    ]
    let small = NSMutableData()
    guard let source = CGImageSourceCreateWithData(cover as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      let file = CGImageDestinationCreateWithData(
        small, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(file, image, nil)
    return CGImageDestinationFinalize(file) ? small as Data : nil
  }

  // MARK: - When the system lost something

  func searchableIndex(
    _ searchableIndex: CSSearchableIndex,
    reindexAllSearchableItemsWithAcknowledgementHandler acknowledgementHandler: @escaping () -> Void
  ) {
    reindex(nil, then: acknowledgementHandler)
  }

  func searchableIndex(
    _ searchableIndex: CSSearchableIndex, reindexSearchableItemsWithIdentifiers identifiers: [String],
    acknowledgementHandler: @escaping () -> Void
  ) {
    reindex(identifiers, then: acknowledgementHandler)
  }

  private func reindex(_ ids: [String]?, then acknowledge: @escaping () -> Void) {
    // Called once, after the work, and by nothing else.
    nonisolated(unsafe) let acknowledge = acknowledge
    let onReindex = onReindex
    Task {
      await onReindex(ids)
      acknowledge()
    }
  }
}
