#if os(tvOS)
  import SwiftUI

  /// Stands in for the new People with today's, under the button that opens Settings.
  struct TVPeoplePage: View {
    @Bindable var model: AppModel
    let people: PeopleModel
    @State private var isShowingAccount = false

    var body: some View {
      TVPeople(model: model, people: people)
        // An inset rather than a row above, so the page's background runs up behind it.
        .safeAreaInset(edge: .top, spacing: 0) {
          Button("Settings", systemImage: "gearshape") { isShowingAccount = true }
            .accessibilityIdentifier("people-settings")
            .frame(maxWidth: .infinity, alignment: .trailing)
            .focusSection()
        }
        .navigationDestination(isPresented: $isShowingAccount) { TVAccountPage(model: model) }
    }
  }
#endif
