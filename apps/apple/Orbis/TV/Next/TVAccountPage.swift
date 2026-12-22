#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// You: who is signed in and what their Library holds, beside a Sign-in Code for another device
  /// and Sign Out. The account is edited on a phone or Mac, where typing is easy.
  struct TVAccountPage: View {
    let model: AppModel
    @State private var settings: SettingsModel
    @State private var isConfirmingSignOut = false

    init(model: AppModel) {
      self.model = model
      _settings = State(initialValue: SettingsModel(app: model))
    }

    var body: some View {
      HStack(alignment: .top, spacing: TVSpace.halves) {
        account
          .containerRelativeFrame(.horizontal, count: 3, spacing: TVSpace.halves, alignment: .leading)
        actions
          .frame(maxWidth: .infinity, alignment: .leading)
          .focusSection()
      }
      .padding(.vertical, TVSpace.controls)
      .frame(maxHeight: .infinity, alignment: .top)
      .tvPage(nil)
      .confirmationDialog(
        "Sign out of Orbis?", isPresented: $isConfirmingSignOut, titleVisibility: .visible
      ) {
        Button("Sign Out", role: .destructive) { model.signOut() }
          .accessibilityIdentifier("settings-sign-out-confirm")
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("To sign in again, approve the code this TV shows from Orbis on your iPhone.")
      }
      .task(id: model.client?.token) { await settings.load() }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tv-settings")
    }

    private var account: some View {
      VStack(alignment: .leading, spacing: TVSpace.controls) {
        if case .loaded(let me) = settings.me {
          PersonAvatar(me.username, diameter: 220)
          Text(me.username)
            .font(.orbis.largeTitle)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("settings-username")
        }
        if case .loaded(let sets) = model.library {
          let kept = sets.filter { $0.downloadState == "ready" }.count
          Text("\(tvSetCount(sets.count)), \(kept) downloaded")
            .font(.title3)
        }
        VStack(alignment: .leading, spacing: TVSpace.item) {
          Text("Change your username, Social and Auto Download from Orbis on your iPhone or Mac.")
          Text("Orbis \(FailureReport.appVersion)")
            .accessibilityIdentifier("settings-version")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }
    }

    private var actions: some View {
      VStack(alignment: .leading, spacing: TVSpace.controls) {
        if case .failed(let failure) = settings.me {
          FailureRows(failure: failure, context: "loading settings", identifier: "settings-load-error")
          Button("Try Again") { Task { await settings.load() } }
        }
        if let code = settings.code {
          VStack(alignment: .leading, spacing: TVSpace.item) {
            Text("On the new device, choose I Have a Sign-in Code and type this.")
            SignInCodeView(code: code, identifier: "settings-sign-in-code")
              .fixedSize()
          }
        }
        FailureRows(
          failure: settings.codeFailure, context: "making a Sign-in Code", identifier: "settings-code-error")
        // One button that changes, so the remote stays on it once the code is there.
        Button(settings.code == nil ? "Sign In Another Device" : "New Code") {
          Task { await settings.makeCode() }
        }
        .accessibilityIdentifier("settings-sign-in-another")
        Button("Sign Out", role: .destructive) { isConfirmingSignOut = true }
          .accessibilityIdentifier("settings-sign-out")
      }
      .buttonBorderShape(.capsule)
    }
  }
#endif
