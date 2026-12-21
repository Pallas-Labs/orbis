#if os(tvOS)
  import SwiftUI

  /// Stands in for the new page of one Person with today's.
  struct TVPersonDetail: View {
    @Bindable var model: AppModel
    let people: PeopleModel
    let personId: String

    var body: some View {
      TVPersonPage(model: model, people: people, personId: personId)
    }
  }
#endif
