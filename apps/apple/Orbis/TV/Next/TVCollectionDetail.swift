import OrbisKit
#if os(tvOS)
  import SwiftUI

  /// A Collection's page, its Sets in rank order. Heavy Rotation has a menu for how far back it
  /// counts; a saved Collection's filter is edited on a phone, iPad or Mac.
  struct TVCollectionDetail: View {
    @Bindable var model: AppModel
    let kind: CollectionKind
    /// The destination whose stack shows the page, which the Sets opened from it are pushed on.
    let place: Destination

    private var isRotation: Bool { kind == .heavyRotation }

    var body: some View {
      TVSetsPage(
        model: model, title: kind.title(in: model), detail: kind.summary(in: model), notice: model.libraryNotice,
        sets: model.members(of: kind), identifier: "rotation",
        emptyTitle: isRotation ? "Not enough listening yet" : "Nothing fits yet",
        emptyMessage: isRotation
          ? "Play three Sets for a few minutes each, and the ones you hear most show up here."
          : "Sets you hear that fit this filter show up here.",
        reload: { await model.loadMembers(of: kind) },
        play: { await model.play(kind, shuffled: $0) },
        controls: {
          if isRotation {
            TVChoiceMenu(
              name: "Range", options: ListeningRange.allCases, selection: $model.rotationRange, title: \.title
            )
            .accessibilityIdentifier("rotation-range")
          }
        }
      )
      .task(id: isRotation ? "\(model.rotationRange)" : "\(kind)") { await model.loadMembers(of: kind) }
      .tvSetDetail(model, in: place)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tv-rotation-page")
    }
  }
#endif
