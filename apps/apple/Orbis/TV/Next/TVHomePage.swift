import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// Stands in for the new Home: today's Set shelves, drawn with the new tile.
  struct TVHomePage: View {
    @Bindable var model: AppModel
    let people: PeopleModel

    private var home: HomeSelection {
      var library: [SavedSet] = []
      var visible: [SavedSet] = []
      if case .loaded(let sets) = model.library { library = sets }
      if case .loaded(let sets) = model.visibleSets { visible = sets }
      return HomeSelection(library: library, visible: visible, heavyRotation: model.heavyRotation)
    }

    var body: some View {
      let home = home
      ScrollView {
        VStack(alignment: .leading, spacing: 40) {
          switch model.library {
          case .idle, .loading:
            TVPageState { TVLoading() }
          case .failed(let failure):
            TVPageState {
              UnavailableState(failure: failure, context: "loading the library") {
                Task { await model.loadLibrary() }
              }
            }
          case .loaded(let sets):
            if sets.isEmpty { TVPageState { TVEmptyLibrary() } }
          }
          if !home.continueListening.isEmpty {
            TVShelf(title: "Continue Listening") {
              ForEach(home.continueListening) { set in
                TVSetLockup(model: model, set: set, detail: SetPresentation.timeLeft(set))
                  .accessibilityIdentifier("home-continue-\(set.id)")
              }
            }
          }
          if !home.recentlyFiled.isEmpty {
            TVShelf(title: "Recently Filed") {
              ForEach(home.recentlyFiled) { set in
                TVSetLockup(model: model, set: set)
                  .accessibilityIdentifier("home-recent-\(set.id)")
              }
            }
          }
          if !home.heavyRotation.isEmpty {
            TVShelf(title: "Heavy Rotation") {
              ForEach(home.heavyRotation) { set in
                TVSetLockup(model: model, set: set)
                  .accessibilityIdentifier("home-rotation-\(set.id)")
              }
              TVLockup(title: "See All", nameplate: "Heavy Rotation") {
                model.openHeavyRotation(in: .home)
              }
              .accessibilityIdentifier("home-rotation-all")
            }
          }
        }
      }
      .scrollClipDisabled()
      .background { TintGlow() }
      .tvSetDetail(model, in: .home)
      .tvCollectionDetail(model, in: .home)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tv-home")
    }
  }
#endif
