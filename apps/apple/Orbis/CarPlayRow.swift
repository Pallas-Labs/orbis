#if os(iOS)
  import CarPlay
  import OrbisKit
  import UIKit

  /// One row of a car list, as a value. A list whose rows are the same ones as before is changed
  /// row by row, so it keeps its place under a driver's finger; the template is filled again only
  /// when rows came, went or moved.
  struct CarPlayRow {
    enum Picture: Equatable {
      case cover(URL?)
      case symbol(String)
      case none
    }

    typealias Handler = (any CPSelectableListItem, @escaping () -> Void) -> Void

    /// What the row stands for, unique in its list.
    let id: String
    let text: String
    var detail: String?
    var picture: Picture = .none
    /// How far listening got, from 0 to 1. The car draws the bar.
    var progress = 0.0
    var isPlaying = false
    var isEnabled = true
    /// Whether a tap opens another list, which the car marks with a chevron.
    var opensList = false
    let handler: Handler

    /// A Set's row, wherever the car lists Sets.
    static func set(_ set: SavedSet, playingSetId: String?, handler: @escaping Handler) -> CarPlayRow {
      CarPlayRow(
        id: set.id, text: set.shownName.title, detail: set.shownName.byline,
        picture: .cover(set.artworkUrl.flatMap(URL.init(string:))),
        progress: SetPresentation.progress(of: set) ?? 0, isPlaying: set.id == playingSetId,
        handler: handler)
    }

    @MainActor
    func item(_ artwork: CarPlayArtwork) -> CPListItem {
      let item = CPListItem(text: text, detailText: detail, image: standIn)
      item.accessoryType = opensList ? .disclosureIndicator : .none
      show(on: item, artwork)
      return item
    }

    /// Writes to `item` only what differs, because the car draws a row again at each write.
    @MainActor
    func show(on item: CPListItem, _ artwork: CarPlayArtwork) {
      item.handler = handler
      if item.text != text { item.setText(text) }
      if item.detailText != detail { item.setDetailText(detail) }
      if item.playbackProgress != progress { item.playbackProgress = progress }
      if item.isPlaying != isPlaying { item.isPlaying = isPlaying }
      if item.isEnabled != isEnabled { item.isEnabled = isEnabled }
      let old = item.userInfo as? Shown
      if old?.id != id || old?.picture != picture {
        if old != nil { item.setImage(standIn) }
        item.userInfo = Shown(id: id, picture: picture)
      }
      // Asked for again at each change while it is missing.
      guard case .cover(let url) = picture, (item.userInfo as? Shown)?.isDrawn != true else { return }
      artwork.apply(url, size: CPListItem.maximumImageSize) { [weak item, picture] image in
        guard let item, let shown = item.userInfo as? Shown, shown.picture == picture else { return }
        shown.isDrawn = true
        item.setImage(image)
      }
    }

    @MainActor
    private var standIn: UIImage? {
      switch picture {
      case .cover: CarPlayArtwork.placeholder
      case .symbol(let name): UIImage(systemName: name)
      case .none: nil
      }
    }

    /// What an item shows now, kept on the item.
    private final class Shown {
      let id: String
      let picture: Picture
      var isDrawn = false

      init(id: String, picture: Picture) {
        self.id = id
        self.picture = picture
      }
    }

    @MainActor
    fileprivate static func id(of item: any CPListTemplateItem) -> String? {
      (item.userInfo as? Shown)?.id
    }
  }

  struct CarPlaySection<Row> {
    var header: String?
    var rows: [Row]
  }

  extension CarPlaySection<CarPlayRow> {
    /// The playing Set's Tracklist, with the Cue playing now marked.
    static func tracklist(
      of setId: String, _ cues: [Cue], current: Cue?, handler: (Cue) -> CarPlayRow.Handler
    ) -> Self {
      CarPlaySection(
        rows: cues.map { cue in
          let start = cue.startSeconds.map(SetPresentation.timestamp)
          return CarPlayRow(
            id: "\(setId)/\(cue.position)", text: cue.title,
            detail: [cue.artist, start].compactMap(\.self).joined(separator: " · "),
            isPlaying: cue == current,
            // A Cue with no start time has nowhere to seek to.
            isEnabled: cue.startSeconds != nil, handler: handler(cue))
        })
    }
  }

  extension [CarPlaySection<CarPlayRow>] {
    /// Shows these rows in `template`, in place when it lists the same ones already.
    @MainActor
    func show(in template: CPListTemplate, _ artwork: CarPlayArtwork) {
      let fitted = fitted()
      let isSameList = fitted.elementsEqual(template.sections) { new, old in
        new.header == old.header
          && new.rows.elementsEqual(old.items) { $0.id == CarPlayRow.id(of: $1) }
      }
      if isSameList {
        for (new, old) in zip(fitted, template.sections) {
          for (row, item) in zip(new.rows, old.items) {
            (item as? CPListItem).map { row.show(on: $0, artwork) }
          }
        }
      } else {
        template.updateSections(
          fitted.map { section in
            CPListSection(
              items: section.rows.map { $0.item(artwork) }, header: section.header,
              sectionIndexTitle: nil)
          })
      }
    }
  }

  extension Array {
    /// Keeps a list inside the car's limits: the first sections it allows, and the first rows
    /// across them. A car that limits lists while moving lowers both.
    @MainActor
    func fitted<Row>() -> [CarPlaySection<Row>] where Element == CarPlaySection<Row> {
      var budget = Int(CPListTemplate.maximumItemCount)
      return prefix(Int(CPListTemplate.maximumSectionCount)).compactMap { section in
        guard budget > 0 else { return nil }
        let rows = [Row](section.rows.prefix(budget))
        budget -= rows.count
        return CarPlaySection(header: section.header, rows: rows)
      }
    }
  }
#endif
