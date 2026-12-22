#if os(tvOS)
  import SwiftUI

  /// Stands in for the new Up Next with today's.
  struct TVUpNext: View {
    @Bindable var model: AppModel

    var body: some View {
      TVQueue(model: model)
    }
  }
#endif
