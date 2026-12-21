#if os(tvOS)
  import SwiftUI

  /// Stands in for the new People with today's, under the button that opens Settings.
  struct TVPeoplePage: View {
    @Bindable var model: AppModel
    let people: PeopleModel
    @State private var isShowingAccount = false

    var body: some View {
      VStack(spacing: 0) {
        Button("Settings", systemImage: "gearshape") { isShowingAccount = true }
          .accessibilityIdentifier("people-settings")
          .frame(maxWidth: .infinity, alignment: .trailing)
          .focusSection()
        TVPeople(model: model, people: people)
      }
      .navigationDestination(isPresented: $isShowingAccount) { TVAccountPage(model: model) }
    }
  }
#endif
