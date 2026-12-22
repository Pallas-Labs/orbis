import OrbisDesign
import OrbisKit
import SwiftUI

#if os(iOS)
  import UIKit
#elseif os(macOS)
  import AppKit
#endif

struct FilingSheet: View {
  @Bindable var model: AppModel
  @Binding var focusLink: Bool
  let close: () -> Void

  @State private var detent: PresentationDetent = .medium
  #if os(macOS)
    @Environment(\.openWindow) private var openWindow
  #endif

  var body: some View {
    NavigationStack {
      Form {
        if let reveal = model.reveal {
          revealSections(reveal)
        } else if case .imported(let imported) = model.playlistImport {
          PlaylistImportSummary(imported: imported)
        } else {
          linkSections
        }
      }
      .formStyle(.grouped)
      .scrollContentBackground(.hidden)
      .background {
        if let reveal = model.reveal {
          ArtworkBackdrop(url: SetPresentation.pageArtwork(reveal.set))
        } else {
          Color.orbis.paper.ignoresSafeArea()
        }
      }
      .navigationTitle(title)
      .toolbarTitleDisplayMode(.inline)
      .toolbar { toolbar }
    }
    .presentationDetents([.medium, .large], selection: $detent)
    .sensoryFeedback(.success, trigger: model.reveal?.set.id) { _, new in new != nil }
    .playlistImportPresentation(model)
    .onChange(
      of: model.reveal != nil || model.playlistImport.importedPlaylistId != nil
        || model.appleMusicSearch != .idle,
      initial: true
    ) { _, hasResult in
      if hasResult { detent = .large }
    }
  }

  private var title: String {
    if model.reveal != nil { return "Name Set" }
    return model.playlistImport.importedPlaylistId == nil ? "Add Set" : "Playlist Imported"
  }

  private var linkKind: PlaylistLink.Kind { PlaylistLink.kind(of: model.linkToFile) }

  @ToolbarContentBuilder
  private var toolbar: some ToolbarContent {
    if model.playlistImport.importedPlaylistId != nil {
      PlaylistImportSummaryToolbar(model: model, close: close)
    } else if model.reveal == nil {
      ToolbarItem(placement: .cancellationAction) {
        Button("Close", systemImage: "xmark", role: .close, action: close)
      }
    } else {
      ToolbarItem(placement: .cancellationAction) {
        Button("Not Now", systemImage: "xmark", role: .close) { model.closeReveal() }
          .accessibilityIdentifier("reveal-dismiss")
      }
      ToolbarItem(placement: .confirmationAction) {
        Button("Done", systemImage: "checkmark", role: .confirm) {
          Task { await model.saveReveal() }
        }
        .tint(Color.orbis.tint)
        .disabled(model.isSavingReveal)
        .keyboardShortcut(.defaultAction)
        .accessibilityIdentifier("reveal-done")
      }
    }
  }

  // MARK: The link

  @ViewBuilder private var linkSections: some View {
    Section {
      LinkField(
        link: $model.linkToFile,
        state: model.playlistImport.fieldState
          ?? SetPresentation.linkState(isFiling: model.isFiling, failure: model.fileFailure),
        action: linkKind == .playlist ? "Import" : "File it",
        focusRequest: $focusLink
      ) {
        Task { await model.fileLink() }
      }
      .disabled(model.playlistImport.isImporting)
      .listRowBackground(Color.clear)
      .listRowInsets(EdgeInsets())
    } footer: {
      VStack(alignment: .leading, spacing: 10) {
        Text(
          "A YouTube, SoundCloud, or Apple Music link. Orbis reads the title, artist and artwork from it. A YouTube playlist link imports every Set in it."
        )
        PasteButton(payloadType: String.self) { pasted in
          guard let text = pasted.first else { return }
          Task { await model.pasteAndFile(text) }
        }
        .labelStyle(.titleAndIcon)
        .buttonBorderShape(.capsule)
        .disabled(model.playlistImport.isImporting)
        .accessibilityIdentifier("paste-and-file")
        #if os(macOS)
          Button("Import Many Links…", systemImage: "list.bullet.rectangle") {
            openWindow(id: BulkImportWindow.id)
            close()
          }
          .foregroundStyle(Color.orbis.tint)
          .buttonStyle(.plain)
          .accessibilityIdentifier("open-bulk-import")
        #endif
        if let notice = model.pasteNotice {
          Text(notice)
            .accessibilityIdentifier("paste-notice")
        }
      }
    }
    if linkKind == .setInPlaylist, !model.playlistImport.isImporting {
      Section {
        Button("Import the Whole Playlist", systemImage: "music.note.list") {
          Task { await model.importPlaylist(link: model.linkToFile) }
        }
        .foregroundStyle(Color.orbis.tint)
        .disabled(model.isFiling)
        .accessibilityIdentifier("import-whole-playlist")
      } footer: {
        Text("This link plays a Set from a playlist. File it to keep the one Set.")
      }
    }
    PlaylistImportStatus(model: model)
    if model.isFiling {
      Section {
        WorkingRow(title: "Reading the link…")
      }
    }
    if let confirmation = model.fileConfirmation {
      Section {
        HStack(spacing: 8) {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(Color.orbis.tint)
            .accessibilityHidden(true)
          Text(confirmation)
            .accessibilityIdentifier("file-confirmation")
        }
      }
    }
    if !model.playlistImport.isImporting {
      AppleMusicSearchSection(model: model)
    }
  }

  // MARK: Naming

  @ViewBuilder private func revealSections(_ reveal: AppModel.Reveal) -> some View {
    Section {
      HStack(spacing: 12) {
        Artwork(url: SetPresentation.row(reveal.set).artwork, seed: reveal.set.title, size: .lead)
          .clipShape(.rect(cornerRadius: Radius.button))
        VStack(alignment: .leading, spacing: 4) {
          Text(reveal.set.shownName.title)
            .font(.orbis.rowTitle)
            .lineLimit(3)
          Text(
            SetDetail.stampLine(
              source: reveal.set.source.label, subtitle: SetPresentation.subtitle(reveal.set))
          )
          .font(.orbis.detail)
          .foregroundStyle(.secondary)
        }
      }
      .accessibilityElement(children: .combine)
    } footer: {
      Text("Added to your Library. Change the title or Tags, or close to keep them as they are.")
    }

    Section {
      TextField(
        "Title",
        text: Binding(
          get: { model.reveal?.title ?? "" },
          set: { model.reveal?.title = $0 }
        )
      )
      .accessibilityIdentifier("reveal-title")
    } header: {
      Text("Title")
    } footer: {
      if reveal.set.metadataState == "failed", model.revealFailure == nil {
        HStack(spacing: 6) {
          Text("Orbis could not name this set.")
          Button("Try Again") { Task { await model.retryMetadata() } }
            .foregroundStyle(Color.orbis.tint)
            .disabled(model.isSavingReveal)
            .accessibilityIdentifier("reveal-retry")
        }
      }
    }

    TagListEditor(
      tags: Binding(
        get: { model.reveal?.tags ?? [] },
        set: { model.reveal?.tags = $0 }
      ),
      suggestions: model.availableTags,
      title: "Tags",
      category: SetPresentation.category(for:)
    )

    if let failure = model.revealFailure {
      Section {
        Text(failure.message)
          .accessibilityIdentifier("reveal-error")
        CopyFailureButton(report: FailureReport(failure: failure, context: "naming a filed set"))
      }
    }
  }
}

/// The rippling waveform Orbis shows while the service reads a link or a playlist.
struct WorkingRow: View {
  let title: String
  var detail: String?

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "waveform")
        .font(.title3.weight(.semibold))
        .foregroundStyle(Color.orbis.tint)
        .orbisWorking(true)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .foregroundStyle(.secondary)
        if let detail {
          Text(detail)
            .font(.orbis.detail)
            .foregroundStyle(.tertiary)
        }
      }
    }
    .accessibilityElement(children: .combine)
  }
}

enum ClipboardLink {
  nonisolated static func fileable(_ text: String) -> Bool {
    guard let url = LinkField.address(of: text) else { return false }
    return SetSource.named(by: url) != nil
  }

  static func isFiled(_ text: String, in sets: [SavedSet]) -> Bool {
    let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return sets.contains { $0.url == wanted }
  }

  /// The clipboard's change count when it may hold a link worth offering, or nil. Only the kind
  /// of thing on the clipboard is asked about, never its contents, so no paste prompt is raised;
  /// the system Paste button reads it when the person chooses to.
  @MainActor
  static func offerableChange() async -> Int? {
    #if os(iOS)
      let board = UIPasteboard.general
      guard board.hasURLs || board.hasStrings else { return nil }
      let patterns = try? await board.detectedPatterns(for: [\.probableWebURL])
      return board.hasURLs || patterns?.contains(\.probableWebURL) == true ? board.changeCount : nil
    #else
      // A Mac browser puts a URL on the clipboard alongside the text when an address is copied.
      let board = NSPasteboard.general
      return board.availableType(from: [.URL]) == nil ? nil : board.changeCount
    #endif
  }

  #if os(iOS)
    @MainActor
    static func read() async -> String? {
      let board = UIPasteboard.general
      guard board.hasURLs || board.hasStrings else { return nil }
      let patterns = try? await board.detectedPatterns(for: [\.probableWebURL])
      guard board.hasURLs || patterns?.contains(\.probableWebURL) == true else { return nil }
      guard let text = board.url?.absoluteString ?? board.string, fileable(text) else {
        return nil
      }
      return text
    }
  #endif
}
