import SwiftUI

#if canImport(UIKit)
  import UIKit
  typealias PlatformImage = UIImage
#else
  import AppKit
  typealias PlatformImage = NSImage
#endif

/// Artwork the app has drawn, held decoded in memory over `ArtworkStore`. A page that zooms out of a
/// card draws the card's picture on its first frame, rather than a placeholder that the picture
/// replaces mid-zoom.
final class ArtworkImages {
  static let shared = ArtworkImages()
  /// Safe from any thread, so `decode` fills it off the main thread.
  nonisolated(unsafe) private let cache = NSCache<NSURL, PlatformImage>()
  /// One download per image, shared by every view that asks while it runs. Not cancelled when one
  /// of them goes away, because another may still be waiting on it.
  private var loads: [URL: Task<Image?, any Error>] = [:]
  /// Twelve pixels each, so they are never dropped.
  private var lights: [CoverLight: [URL: Image]] = [:]

  private let store: ArtworkStore

  /// Bounded by decoded bytes as well as count, because a full-size picture decodes to several
  /// megabytes.
  init(store: ArtworkStore = .shared) {
    self.store = store
    cache.countLimit = 300
    cache.totalCostLimit = 64 * 1024 * 1024
  }

  /// The image in memory, or the light it lends a surface.
  func image(_ url: URL, as light: CoverLight? = nil) -> Image? {
    guard let light else { return cache.object(forKey: url as NSURL).map { Image($0) } }
    if let known = lights[light]?[url] { return known }
    guard let picture = cache.object(forKey: url as NSURL), let cover = Self.cgImage(picture),
      let drawn = light.image(of: cover)
    else { return nil }
    let image = Image(decorative: drawn, scale: 1)
    lights[light, default: [:]][url] = image
    return image
  }

  private static func cgImage(_ image: PlatformImage) -> CGImage? {
    #if canImport(UIKit)
      image.cgImage
    #else
      image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    #endif
  }

  /// Drops every image, as memory pressure does.
  func empty() { cache.removeAllObjects() }

  /// Reads and decodes off the main thread, so the first frame that draws the image does not
  /// pay for decoding it. Answers nil for a file that is no image, and throws when the network
  /// failed, which another try may cross.
  func load(_ url: URL) async throws -> Image? {
    if let image = image(url) { return image }
    let load =
      loads[url]
      ?? Task {
        defer { loads[url] = nil }
        return try await decode(url)
      }
    loads[url] = load
    return try await load.value
  }

  /// The decoded size in bytes, at four bytes a pixel.
  nonisolated private static func cost(_ image: PlatformImage) -> Int {
    #if canImport(UIKit)
      Int(image.size.width * image.scale) * Int(image.size.height * image.scale) * 4
    #else
      image.representations.first.map { $0.pixelsWide * $0.pixelsHigh * 4 } ?? 0
    #endif
  }

  /// Puts the decoded cover in memory without a turn on the main thread, and answers it.
  @concurrent
  nonisolated private func decode(_ url: URL) async throws -> Image? {
    if let image = cache.object(forKey: url as NSURL) { return Image(image) }
    let decoded = try await store.picture(for: url) { data -> sending PlatformImage? in
      guard let image = PlatformImage(data: data) else { return nil }
      #if canImport(UIKit)
        return await image.byPreparingForDisplay() ?? image
      #else
        return image
      #endif
    }
    guard let decoded else { return nil }
    cache.setObject(decoded, forKey: url as NSURL, cost: Self.cost(decoded))
    return Image(decoded)
  }
}

/// Loads artwork into memory before it is shown, so a page opened next draws it on its first
/// frame.
public enum ArtworkPrefetch {
  public static func load(_ urls: [URL]) async {
    for url in urls {
      _ = try? await ArtworkImages.shared.load(url)
    }
  }
}

extension Image {
  nonisolated fileprivate init(_ image: PlatformImage) {
    #if canImport(UIKit)
      self.init(uiImage: image)
    #else
      self.init(nsImage: image)
    #endif
  }
}

/// A cover, kept on the device or from the network, that draws at once when it was drawn before. Until `url` arrives
/// it shows `standIn` if that is in memory, such as the small artwork a card showed before its
/// page asked for the large one, and otherwise `placeholder`.
public struct CachedImage<Content: View, Placeholder: View>: View {
  let url: URL
  var standIn: URL?
  /// Draws this light of the image instead of the image.
  let light: CoverLight?
  @ViewBuilder let content: (Image) -> Content
  @ViewBuilder let placeholder: () -> Placeholder
  /// The image on the screen, held here because the cache drops images when memory runs short,
  /// and a view that asked the cache alone would turn back into its placeholder for good.
  @State private var drawn: (url: URL, image: Image)?

  public init(
    url: URL, standIn: URL? = nil, light: CoverLight? = nil, @ViewBuilder content: @escaping (Image) -> Content,
    @ViewBuilder placeholder: @escaping () -> Placeholder
  ) {
    self.url = url
    self.standIn = standIn
    self.light = light
    self.content = content
    self.placeholder = placeholder
  }

  public var body: some View {
    let images = ArtworkImages.shared
    let kept = { (url: URL) in images.image(url, as: light) }
    let held = drawn?.url == url ? drawn?.image : nil
    Group {
      if let image = held ?? kept(url) ?? standIn.flatMap(kept) {
        content(image)
      } else {
        placeholder()
      }
    }
    .task(id: url) {
      // A picture the network lost is asked for again while the view is on screen: after 2 s,
      // then at twice the wait each time, up to a minute.
      var wait = 2
      while !Task.isCancelled {
        do {
          let loaded = try await images.load(url)
          drawn = (light == nil ? loaded : images.image(url, as: light)).map { (url, $0) }
          return
        } catch {
          try? await Task.sleep(for: .seconds(wait))
          wait = min(wait * 2, 60)
        }
      }
    }
  }
}
