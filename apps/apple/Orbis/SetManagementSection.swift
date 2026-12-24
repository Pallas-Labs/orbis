import OrbisDesign
import OrbisKit
import SwiftUI

/// The section reads the Set from the model on every pass rather than holding a copy, so an
/// edit shows up the moment the service accepts it.
struct SetManagementSection: View {
  @Bindable var model: AppModel
  let set: SavedSet
  @Binding var isRenaming: Bool
  let style: Style

  /// `.page` shows the Tags and puts the menu in the toolbar; `.inline` is the
  /// menu alone, as one button, for Now Playing. `.pageV2`, the iPhone page, puts a Tags
  /// button beside the menu, shows the Tags only when the Set has some, and offers Find Tracklist
  /// in the menu while the Set has none.
  enum Style {
    case page
    case pageV2
    case inline
  }

  @Environment(\.openURL) private var openURL
  @State private var isEditingTags = false
  /// Whether the tags under the controls hold the Person's own too. They decide when the page
  /// opens, so this does as well.
  @State private var hasTagLine: Bool
  @State private var isConfirmingRemoval = false
  @State private var isAddingToPlaylist = false

  init(model: AppModel, set: SavedSet, isRenaming: Binding<Bool>, style: Style = .page) {
    self.model = model
    self.set = set
    _isRenaming = isRenaming
    self.style = style
    _hasTagLine = State(initialValue: SetTagLine.isShown(for: set))
  }

  var body: some View {
    content
      .onChange(of: set.id) { hasTagLine = SetTagLine.isShown(for: set) }
      .sheet(isPresented: $isRenaming) {
        RenameSheet(title: set.title) { title in
          Task { await model.rename(set.id, to: title) }
        }
      }
      .sheet(isPresented: $isAddingToPlaylist) {
        AddToPlaylistSheet(model: model, set: set)
      }
      .sheet(isPresented: $isEditingTags) {
        TagSheet(tags: set.tags, suggestions: model.availableTags) { tags in
          Task { await model.replaceTags(set.id, with: tags) }
        }
      }
      .confirmationDialog(
        "Remove this set?", isPresented: $isConfirmingRemoval, titleVisibility: .visible
      ) {
        Button("Remove from library", role: .destructive) {
          Task { await model.remove(set.id) }
        }
        Button("Keep it", role: .cancel) {}
      } message: {
        Text(removalMessage)
      }
  }

  @ViewBuilder private var content: some View {
    switch style {
    case .page:
      SetManagement(
        tags: set.tags,
        category: SetPresentation.category(for:),
        showTag: { model.showTag($0) },
        editTags: { isEditingTags = true }
      )
      .toolbar {
        ToolbarItem(placement: .primaryAction) { actions }
      }
    case .pageV2:
      // A stack, not a bare `if`, so the toolbar and the sheets stay on the page when the
      // Set has no Tags to show.
      VStack(spacing: 0) {
        // The tags under the controls hold these too, once Orbis has tagged the Set.
        if !set.tags.isEmpty, !hasTagLine {
          SetPageTags(
            SetManagement(
              tags: set.tags,
              category: SetPresentation.category(for:),
              showTag: { model.showTag($0) },
              editTags: { isEditingTags = true }
            ))
        }
      }
      .toolbar {
        if !hasTagLine {
          ToolbarItem(placement: .primaryAction) {
            Button("Tags", systemImage: "tag") { isEditingTags = true }
              .accessibilityIdentifier("detail-tags-button")
          }
        }
        ToolbarItem(placement: .primaryAction) { actions }
      }
    case .inline:
      actions
        .buttonStyle(.plain)
    }
  }

  private var actions: some View {
    Menu {
      if model.isOutsideLibrary(set.id) {
        Button("Save to Library", systemImage: "plus") { Task { await model.save(set) } }
          .accessibilityIdentifier("detail-save")
      } else {
        Button(set.tags.isEmpty ? "Add Tags" : "Edit Tags", systemImage: "tag") {
          isEditingTags = true
        }
        .accessibilityIdentifier("detail-edit-tags")
        Button("Rename", systemImage: "pencil") { isRenaming = true }
          .accessibilityIdentifier("detail-rename-action")
        Button("Add to Playlist", systemImage: "text.badge.plus") { isAddingToPlaylist = true }
          .accessibilityIdentifier("detail-playlist")
      }
      if offersFindTracklist {
        // Versos chooses where the Tracklist comes from (ADR 0017); this asks it to look again.
        Button("Find Tracklist", systemImage: "music.note.list") {
          Task { await model.retryTracklist(set.id) }
        }
        .accessibilityIdentifier("detail-find-tracklist")
      }
      Button("Open in \(set.source.label)", systemImage: SetPresentation.sourceSymbol(set.source)) {
        open()
      }
      .accessibilityIdentifier("detail-open")
      Menu {
        // The Orbis Link first: it opens the Set in Orbis for a friend who has it (ADR 0023).
        ShareLink(item: OrbisLink.url(forSet: set.id), subject: Text(set.title)) {
          Label("Orbis Link", systemImage: "link")
        }
        .accessibilityIdentifier("share-orbis-link")
        if let link = SetPresentation.sourceURL(set) {
          ShareLink(item: link, subject: Text(set.title)) {
            Label("\(set.source.label) Link", systemImage: SetPresentation.sourceSymbol(set.source))
          }
          .accessibilityIdentifier("share-source-link")
        }
      } label: {
        Label("Share", systemImage: "square.and.arrow.up")
      }
      .accessibilityIdentifier("detail-share")
      if !model.isOutsideLibrary(set.id) {
        Divider()
        Button("Remove from Library", systemImage: "trash", role: .destructive) {
          isConfirmingRemoval = true
        }
        .accessibilityIdentifier("detail-remove")
      }
    } label: {
      if style == .inline {
        // A quiet fill, as Now Playing's other controls wear: glass on glass reads as a
        // second layer floating over the player.
        Label("More", systemImage: "ellipsis")
          .labelStyle(.iconOnly)
          .font(.title3.weight(.semibold))
          // The circle does not grow, so its dots stop where the player's other buttons do.
          .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
          .frame(width: 44, height: 44)
          .background(.white.opacity(0.12), in: .circle)
          .contentShape(.circle)
      } else {
        Label("More", systemImage: "ellipsis")
      }
    }
    .accessibilityIdentifier("detail-actions")
  }

  /// The iPhone page shows nothing for a Set with no Tracklist, so its menu is where a
  /// person asks for one.
  private var offersFindTracklist: Bool {
    style == .pageV2 && (model.tracklists[set.id]?.state ?? set.tracklistState) == .none
  }

  private var removalMessage: String {
    let notice = SetManagement.removalNotice(retainedAudio: retainedAudio)
    return [notice.scope, notice.retained].compactMap { $0 }.joined(separator: " ")
  }

  private var retainedAudio: Bool {
    // Qualified, because a body that opens with `set` reads as a setter.
    self.set.downloadState == "ready"
  }

  private func open() {
    guard let url = SetPresentation.sourceURL(set) else { return }
    openURL(url)
  }
}

private struct RenameSheet: View {
  let save: (String) -> Void
  @State private var draft: String
  @Environment(\.dismiss) private var dismiss
  @FocusState private var focused: Bool

  init(title: String, save: @escaping (String) -> Void) {
    self.save = save
    _draft = State(initialValue: title)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Title", text: $draft, axis: .vertical)
            .focused($focused)
            .onSubmit(commit)
            .accessibilityIdentifier("rename-title")
        } footer: {
          Text("The service keeps 200 characters.")
        }
      }
      .formStyle(.grouped)
      .navigationTitle("Rename")
      .toolbarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", systemImage: "xmark", role: .close) { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", systemImage: "checkmark", role: .confirm, action: commit)
            .tint(Color.orbis.tint)
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("rename-save")
        }
      }
      .onAppear { focused = true }
    }
    .presentationDetents([.medium])
  }

  private func commit() {
    let title = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else { return }
    save(title)
    dismiss()
  }
}

struct TagSheet: View {
  let suggestions: [String]
  let save: ([String]) -> Void
  @State private var draft: [String]
  @Environment(\.dismiss) private var dismiss

  init(tags: [String], suggestions: [String], save: @escaping ([String]) -> Void) {
    self.suggestions = suggestions
    self.save = save
    _draft = State(initialValue: tags)
  }

  var body: some View {
    NavigationStack {
      Form {
        TagListEditor(tags: $draft, suggestions: suggestions, category: SetPresentation.category(for:))
      }
      .formStyle(.grouped)
      .navigationTitle("Tags")
      .toolbarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", systemImage: "xmark", role: .close) { dismiss() }
            .accessibilityIdentifier("tags-cancel")
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Done", systemImage: "checkmark", role: .confirm) {
            save(draft)
            dismiss()
          }
          .tint(Color.orbis.tint)
          .keyboardShortcut(.return, modifiers: .command)
          .accessibilityIdentifier("tags-done")
        }
      }
    }
    .presentationDetents([.medium, .large])
  }
}

/// One Tag at a time, put on or taken off every selected Set. A Tag shows whether all, some, or
/// none of the Sets carry it, and a tap makes it all, unless all already carry it.
struct BulkTagSheet: View {
  @Bindable var model: AppModel
  let ids: [String]
  @State private var draft = ""
  @Environment(\.dismiss) private var dismiss

  private enum Coverage {
    case all, some, none
  }

  private func coverage(of tag: String) -> Coverage {
    let carrying = ids.count { model.savedSet($0)?.tags.contains(tag) == true }
    return carrying == ids.count ? .all : carrying == 0 ? .none : .some
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("New Tag", text: $draft)
            .onSubmit(create)
            .autocorrectionDisabled()
            #if os(iOS)
              .textInputAutocapitalization(.never)
            #endif
            .accessibilityIdentifier("bulk-tag-field")
        }
        if !model.availableTags.isEmpty {
          Section("Tags") {
            GlassEffectContainer(spacing: 8) {
              ChipFlow(spacing: 8) {
                ForEach(model.availableTags, id: \.self) { tag in
                  chip(tag, coverage: coverage(of: tag))
                }
              }
            }
            .padding(.vertical, 4)
            // One write at a time: each reads the Tags the last one left.
            .disabled(model.isWorkingOnSet)
          }
        }
      }
      .formStyle(.grouped)
      .navigationTitle(ids.count == 1 ? "Tag 1 Set" : "Tag \(ids.count) Sets")
      .toolbarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() }
            .tint(Color.orbis.tint)
            .accessibilityIdentifier("bulk-tag-done")
        }
      }
      .setChangeStatus(model)
    }
    .presentationDetents([.medium, .large])
  }

  private func chip(_ tag: String, coverage: Coverage) -> some View {
    Button {
      Task { await model.setTag(tag, on: ids, to: coverage != .all) }
    } label: {
      GlassTagChip(
        tag, category: SetPresentation.category(for: tag), selected: coverage == .all,
        accessory: coverage == .all ? "checkmark" : coverage == .some ? "minus" : "plus")
    }
    .buttonStyle(.plain)
    .accessibilityValue(
      coverage == .all ? "On every set" : coverage == .some ? "On some sets" : "On no sets"
    )
    .accessibilityIdentifier("bulk-tag-\(tag)")
  }

  private func create() {
    let tag = draft
    draft = ""
    Task { await model.setTag(tag, on: ids, to: true) }
  }
}

/// What the last change from the management rows left behind, pinned to the bottom of the
/// screen: the refusal, readable where the action was taken, or a wait that lasts, so the five
/// writes a Set takes never leave the screen looking idle, which reads as a tap that did nothing.
/// It also says what Play Next and Add to Queue did. A failed play that the mini player tells of
/// gets no card, so it is said once, where the retry is.
struct SetChangeStatus: ViewModifier {
  let model: AppModel

  func body(content: Content) -> some View {
    content.overlay(alignment: .bottom) {
      status
        .orbisAnimation(.queueConfirmed, value: model.queueNotice)
    }
  }

  private var status: some View {
    // A stack, not a bare `if`, so the confirmation has a place to arrive in and leave from.
    ZStack(alignment: .bottom) {
      if let failure = model.setFailure, !model.miniPlayerTellsFailure {
        VStack(alignment: .leading, spacing: 6) {
          HStack(alignment: .top) {
            Text(failure.message)
              .font(.orbis.detail)
              .foregroundStyle(.secondary)
              .accessibilityIdentifier("detail-error")
            Spacer(minLength: 0)
            Button("Close", systemImage: "xmark") { model.setFailure = nil }
              .labelStyle(.iconOnly)
              .buttonStyle(.orbisIcon)
              .foregroundStyle(.secondary)
              .accessibilityIdentifier("detail-error-close")
          }
          HStack(spacing: 12) {
            if let retry = model.retryFailedPlay {
              Button("Try Again") { Task { await retry() } }
                .buttonStyle(.plain)
                .font(.orbis.caption)
                .foregroundStyle(Color.orbis.tint)
                .padding(.horizontal, 4)
                .contentShape(.rect)
                .orbisRowHeight()
                .accessibilityIdentifier("detail-error-retry")
            }
            CopyFailureButton(
              report: FailureReport(
                failure: failure,
                context: model.retryFailedPlay == nil ? "changing a set" : "playing a set"))
          }
        }
        .padding()
        .orbisRaised(radius: Radius.row)
        .padding()
      } else if let notice = model.queueNotice {
        Label(notice, systemImage: "checkmark")
          .font(.subheadline.weight(.semibold))
          .padding(.horizontal, 18)
          .padding(.vertical, 12)
          .orbisGlass(radius: 100)
          .padding()
          .allowsHitTesting(false)
          .transition(.opacity.combined(with: .scale(0.96, anchor: .bottom)))
          .accessibilityElement(children: .combine)
          .accessibilityIdentifier("detail-queue-notice")
      } else if model.isWorkingOnSet {
        SavingNotice()
      }
    }
  }
}

/// Says a change is being saved once it has taken a second. Most take less, and a box that flashes
/// by reads as a fault.
private struct SavingNotice: View {
  @State private var isShown = false

  var body: some View {
    HStack(spacing: 8) {
      ProgressView()
      Text("Saving")
        .font(.orbis.detail)
        .foregroundStyle(.secondary)
    }
    .padding()
    .orbisRaised(radius: Radius.row)
    .padding()
    .opacity(isShown ? 1 : 0)
    .accessibilityHidden(!isShown)
    .accessibilityIdentifier("detail-saving")
    .task {
      try? await Task.sleep(for: .seconds(1))
      isShown = !Task.isCancelled
    }
  }
}

/// Confirms Play Next and Add to Queue in the hand and to VoiceOver, and ends the confirmation
/// after about two seconds. The app has one, because a stack keeps every page under the one on
/// screen, and each of them draws `SetChangeStatus`.
struct QueueConfirmation: ViewModifier {
  let model: AppModel

  func body(content: Content) -> some View {
    content
      .sensoryFeedback(.success, trigger: model.queueNotice) { _, notice in notice != nil }
      .task(id: model.queueNotice) {
        guard let notice = model.queueNotice else { return }
        // The menu the action came from moves the focus as it closes, which cuts off a plain
        // announcement.
        var words = AttributedString(notice)
        words.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(words).post()
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled else { return }
        model.queueNotice = nil
      }
  }
}

extension View {
  func setChangeStatus(_ model: AppModel) -> some View {
    modifier(SetChangeStatus(model: model))
  }

  func queueConfirmation(_ model: AppModel) -> some View {
    modifier(QueueConfirmation(model: model))
  }
}
