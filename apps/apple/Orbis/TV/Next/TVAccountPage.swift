#if os(tvOS)
  import SwiftUI

  /// Stands in for the You page with today's Settings.
  struct TVAccountPage: View {
    let model: AppModel

    var body: some View {
      TVSettings(model: model)
    }
  }
#endif
