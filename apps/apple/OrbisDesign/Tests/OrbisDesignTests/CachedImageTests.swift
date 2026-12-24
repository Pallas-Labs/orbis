#if os(macOS)
  import AppKit
  import Foundation
  import SwiftUI
  import Testing

  @testable import OrbisDesign

  /// What a picture on the screen does when the shared cache drops it, and when its first load
  /// fails. Both left the placeholder up for good (PAL-4333).
  @MainActor @Suite(.serialized) struct CachedImageTests {
    /// Set before the first draw, so no other process empties the covers of this run.
    private static let folder: URL = {
      let own = URL.temporaryDirectory.appending(
        path: "cached-image-\(UUID())", directoryHint: .isDirectory)
      ArtworkStore.folder = own
      return own
    }()

    init() { _ = Self.folder }

    private final class Shown {
      private(set) var isImage = false
      func show(image: Bool) { isImage = image }
    }

    /// Hosts one `CachedImage` in a window, so its `.task` runs as it does in the app.
    private final class Host {
      let shown = Shown()
      private let window: NSWindow
      private let view: NSHostingView<AnyView>
      private let url: URL

      init(_ url: URL) {
        self.url = url
        _ = NSApplication.shared
        view = NSHostingView(rootView: AnyView(EmptyView()))
        window = NSWindow(
          contentRect: CGRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless],
          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        draw(width: 60)
      }

      /// Draws the same picture at another width, which asks its body again.
      func draw(width: CGFloat) {
        let shown = shown
        view.rootView = AnyView(
          CachedImage(url: url) { image in
            let _ = shown.show(image: true)
            image.resizable().frame(width: width, height: 60)
          } placeholder: {
            let _ = shown.show(image: false)
            Color.gray.frame(width: width, height: 60)
          })
        view.layoutSubtreeIfNeeded()
      }

      func close() { window.close() }
    }

    private func eventually(_ seconds: Double, _ condition: () -> Bool) async throws -> Bool {
      let deadline = ContinuousClock.now + .seconds(seconds)
      while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
      }
      return condition()
    }

    private func picture() throws -> Data {
      let bitmap = try #require(
        NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
          hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
          bitsPerPixel: 0))
      return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    private var file: URL {
      FileManager.default.temporaryDirectory.appending(path: "cached-image-\(UUID()).png")
    }

    @Test func `a picture on the screen outlives the cache that dropped it`() async throws {
      let url = file
      try picture().write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      let host = Host(url)
      defer { host.close() }
      #expect(try await eventually(5) { host.shown.isImage })

      ArtworkImages.shared.empty()
      host.draw(width: 80)
      #expect(host.shown.isImage, "the picture turned back into its placeholder")
    }

    /// The next launch with no network: nothing in memory, and nobody answers for the address.
    @Test func `a cover drawn before is drawn with no network and an empty memory`() async throws {
      let url = file
      try picture().write(to: url)
      let host = Host(url)
      #expect(try await eventually(5) { host.shown.isImage })
      host.close()
      try FileManager.default.removeItem(at: url)
      ArtworkImages.shared.empty()

      let next = Host(url)
      defer { next.close() }
      #expect(next.shown.isImage == false, "the picture was still in memory")
      #expect(try await eventually(5) { next.shown.isImage }, "the cover was not kept")
      #expect(
        FileManager.default.fileExists(atPath: Self.folder.path),
        "the cover was kept in the folder that every process shares")
      await ArtworkStore.shared.removeAll()
    }

    @Test func `a picture that failed to load is asked for again`() async throws {
      let url = file
      let host = Host(url)
      defer { host.close() }
      #expect(try await eventually(1) { host.shown.isImage } == false)

      try picture().write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      #expect(try await eventually(10) { host.shown.isImage }, "the picture stayed missing")
    }
  }
#endif
