#if os(tvOS)
  import SwiftUI

  /// Stands in for the new Collection page with today's.
  struct TVCollectionDetail: View {
    @Bindable var model: AppModel
    let kind: CollectionKind
    /// The destination whose stack shows the page, which the Sets opened from it are pushed on.
    let place: Destination

    var body: some View {
      TVCollectionPage(model: model, kind: kind, place: place)
    }
  }
#endif
