#if os(tvOS)
  import SwiftUI

  /// Stands in for the new Set page with today's.
  struct TVSetDetail: View {
    @Bindable var model: AppModel
    let setId: String

    var body: some View {
      TVSetPage(model: model, setId: setId)
    }
  }
#endif
