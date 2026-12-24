import Foundation
import Observation
import OrbisDesign
import OrbisKit

/// Keeps the device's search in step with the library for as long as the app runs, and empties it at
/// sign-out (PAL-4558).
@MainActor
final class Spotlight {
  private enum Holding: Sendable {
    /// The key is locked, or no list has arrived. The index stays as it is.
    case unknown
    case signedOut
    case library(SpotlightIndex.Library)
  }

  private unowned let model: AppModel
  private let index: SpotlightIndex
  /// The newest piece of work. Each one waits for the one before it, so no two touch the index at
  /// once and nothing is written after a sign-out emptied it.
  private var work: Task<Void, Never>?
  /// How often one sign-out tries to empty the index. After that, the next launch does it.
  static let clearTries = 3
  /// Whether emptying the index is the last thing asked for.
  private var isEmptied = false

  init(model: AppModel, index: SpotlightIndex) {
    self.model = model
    self.index = index
  }

  /// Starts for the app's own model. A unit test's host app must leave the search of the Mac it runs
  /// on alone.
  static func start(for model: AppModel) {
    let isTestHost =
      NSClassFromString("XCTestCase") != nil
      || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    guard !isTestHost, model.spotlight == nil else { return }
    let device = DeviceSearchIndex { [weak model] in await model?.spotlight?.rebuild() }
    let spotlight = Spotlight(
      model: model,
      index: SpotlightIndex(
        index: device, file: URL.cachesDirectory.appending(path: "Spotlight/ledger.json"),
        isKept: { url in await ArtworkStore.shared.missing(from: [url], limit: 1).isEmpty },
        cover: { url in
          await ArtworkStore.shared.kept(for: url).flatMap(DeviceSearchIndex.thumbnail)
        }))
    model.spotlight = spotlight
    Task(priority: .utility) { await spotlight.follow() }
  }

  /// Follows the sign-in, the library and the Playlists. Changes that come during an update become
  /// one update after it.
  func follow() async {
    let model = model
    for await _ in Observations({ @MainActor in Self.holding(model) }) {
      update()
      await settled()
    }
  }

  /// Asks for the index to hold what the model holds now. Read here and not taken from what woke the
  /// caller, because a sign-out may have come in between.
  func update() {
    switch Self.holding(model) {
    case .unknown: break
    case .signedOut: if !isEmptied { clear() }
    case .library(let library):
      isEmptied = false
      enqueue { [index] in await index.update(to: library) }
    }
  }

  /// Empties the index. Updates running or waiting stop, at most one batch later, and this comes
  /// after them.
  func clear() {
    isEmptied = true
    work?.cancel()
    #if canImport(UIKit)
      // The person may leave the app right after signing out.
      BackgroundTime.search.set(true)
    #endif
    enqueue { [index] in
      for _ in 0..<Self.clearTries {
        if await index.removeAll() { break }
      }
      #if canImport(UIKit)
        BackgroundTime.search.set(false)
      #endif
    }
  }

  /// The system lost something of the index and asks for it again.
  func rebuild() async {
    enqueue { [index] in await index.forget() }
    update()
    await settled()
  }

  /// Returns once all that was asked for so far is done.
  func settled() async { await work?.value }

  /// Cancelling the newest piece of work cancels all that it waits for.
  private func enqueue(_ job: @escaping @MainActor () async -> Void) {
    let before = work
    work = Task {
      await withTaskCancellationHandler {
        await before?.value
      } onCancel: {
        before?.cancel()
      }
      await job()
    }
  }

  private static func holding(_ model: AppModel) -> Holding {
    if model.isKeyUnreadable { return .unknown }
    guard let client = model.client else { return .signedOut }
    var library = SpotlightIndex.Library(owner: AppModel.owner(of: client))
    // One Playlist's Sets are not the Library.
    if case .loaded(let sets) = model.library, model.selectedPlaylistId == nil { library.sets = sets }
    if case .loaded(let playlists) = model.playlists { library.playlists = playlists }
    return library.sets == nil && library.playlists == nil ? .unknown : .library(library)
  }
}
