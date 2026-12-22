#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// Stands in for the new Search with today's.
  struct TVSearchPage: View {
    @Bindable var model: AppModel

    var body: some View {
      TVSearch(model: model)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { TintGlow() }
    }
  }
#endif
