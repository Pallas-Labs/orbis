import OrbisDesign
import OrbisKit
import SwiftUI

@main
struct OrbisApp: App {
  @State private var model = OrbisSession.model

  init() {
    AudioCache.prepare()
    #if !os(tvOS)
      OrbisShortcuts.register(OrbisSession.model)
      Spotlight.start(for: OrbisSession.model)
    #endif
  }

  var body: some Scene {
    #if os(macOS)
      WindowGroup {
        RootView(model: model)
      }
      .defaultSize(width: 1000, height: 700)
      .windowToolbarStyle(.unified)
      .commands { BulkImportCommand() }
      Window("Import Links", id: BulkImportWindow.id) {
        BulkImportWindow(model: model)
      }
      .defaultSize(width: 640, height: 680)
      Settings {
        SettingsScreen(model: model)
          .frame(width: 480, height: 620)
      }
    #elseif os(iOS)
      // An iPad or a mirrored iPhone window can shrink below the narrowest phone the layouts are
      // drawn for. The floor is the shortest side of the smallest iPhone, so a phone in either
      // orientation never meets it.
      WindowGroup {
        RootView(model: model)
          .frame(minWidth: 320, minHeight: 320)
          .orbisReduceMotion(Self.forcedReduceMotion)
          .modifier(JourneyAppearance())
      }
      .windowResizability(.contentMinSize)
      .backgroundTask(.appRefresh(BackgroundRefresh.taskID)) {
        await OrbisSession.model.backgroundRefresh.wake()
      }
    #else
      WindowGroup {
        RootView(model: model)
      }
    #endif
  }

  /// A Debug journey launched with `-orbisReduceMotion YES` sees every view in its Reduce Motion
  /// form: a test cannot turn on the simulator's own setting. `nil` leaves the system's.
  private static let forcedReduceMotion: Bool? = {
    #if DEBUG
      let arguments = ProcessInfo.processInfo.arguments
      if zip(arguments, arguments.dropFirst()).contains(where: { $0 == ("-orbisReduceMotion", "YES") }) {
        return true
      }
    #endif
    return nil
  }()
}

/// A Debug journey launched with `-orbisAppearance dark` sees the app in the dark: a leased
/// simulator ignores a test that turns its appearance. Otherwise it adds nothing, because even an
/// empty preference here would replace the one a screen such as sign-in states for itself.
private struct JourneyAppearance: ViewModifier {
  private static let isDark: Bool = {
    #if DEBUG
      let arguments = ProcessInfo.processInfo.arguments
      return zip(arguments, arguments.dropFirst()).contains { $0 == ("-orbisAppearance", "dark") }
    #else
      return false
    #endif
  }()

  @ViewBuilder func body(content: Content) -> some View {
    if Self.isDark { content.preferredColorScheme(.dark) } else { content }
  }
}

struct RootView: View {
  @Bindable var model: AppModel

  /// How long the splash holds and how long it takes to leave.
  private let timing = SplashTiming()

  /// Coming back to the app is when a device learns what the other one has been playing, and where
  /// it left the Set it was playing.
  @Environment(\.scenePhase) private var scenePhase
  /// The phase the last refresh task saw, so the one that runs as the window opens is told apart
  /// from a return to the app.
  @State private var observedPhase: ScenePhase?
  /// Set when the app leaves the screen, so a return is told apart from a passing interruption.
  @State private var wasInBackground = false
  /// Set while the greeting after a join fades, so the fade has a value to watch.
  @State private var isWelcomeLeaving = false
  /// The person chose to sign in rather than wait for a key this device cannot read, which is the
  /// way out when it never becomes readable. The stored key stays until a sign-in replaces it.
  @State private var isSigningInAgain = false

  #if os(iOS)
    /// The splash covers one launch and one load: a refresh, a Playlist, or a screen change is
    /// not an opening, so nothing puts it back. A launch that opens on the library this device
    /// kept has nothing to cover, so it draws none.
    @State private var splash: SplashPhase
  #endif

  init(model: AppModel) {
    self.model = model
    #if os(iOS)
      _splash = State(initialValue: model.library.isSettled ? .gone : .up)
    #endif
  }

  var body: some View {
    ZStack {
      content
      if let welcome = model.welcome {
        WelcomeView(title: welcome)
          .opacity(isWelcomeLeaving ? 0 : 1)
          .animation(timing.fadeAnimation, value: isWelcomeLeaving)
          .task { await fadeWelcome() }
      }
      #if os(iOS)
        if splash != .gone {
          SplashView()
            // Faded by a value the animation watches rather than inserted and removed with a
            // transition. A transition on a removal did not play here — the splash cut to the
            // Library with the fade left unused — and an opacity the animation is told about
            // does, on a dismissal that arrives from a task either way.
            .opacity(splash == .up ? 1 : 0)
            .animation(timing.fadeAnimation, value: splash)
        }
      #endif
    }
    // The first load starts here rather than on the Library screen, because a screen the
    // window builds and discards while laying itself out takes its task down with it, and a
    // cancelled task cancels the request it is waiting on.
    .task { await model.readFirstScreens() }
    // Keyed to the phase, so leaving the app cancels a refresh still in flight instead of letting
    // it pile up under the next one.
    .task(id: scenePhase) {
      // The task also runs for the phase the window opens in, which is not a return to the app:
      // the first load above covers that.
      let previous = observedPhase
      observedPhase = scenePhase
      guard previous != nil, scenePhase == .active, model.isConfigured else { return }
      // Read quietly: a spinner over a list the person was already reading would be a flicker for
      // a refresh they did not ask for.
      await model.readFirstScreens()
    }
    // Not part of the task above, which leaving the app cancels: a load that starts here finishes.
    .onChange(of: scenePhase, initial: true) { previous, phase in
      if phase == .background, previous != phase {
        wasInBackground = true
        #if os(iOS)
          Task { await model.backgroundRefresh.scheduleNext() }
        #endif
      }
      if phase == .active {
        model.openedByPerson(returning: wasInBackground)
        wasInBackground = false
        Task { await model.readKeyAgain() }
        Task { await model.signedOutKeys.revoke() }
      }
    }
    .onChange(of: model.isConfigured) { _, isSignedIn in
      if !isSignedIn { Task { await model.signedOutKeys.revoke() } }
    }
    // A TV's QR code opens `/pair#<code>` here (ADR 0022), an Orbis Link opens `/s/<id>`
    // (ADR 0023), and a Join Link opens `/join#<passcode>`, each as a universal link or as
    // `orbis://`.
    .onOpenURL { url in Task { await model.open(url) } }
    .alert(model.linkNotice ?? "", isPresented: isShowingLinkNotice) {
      Button("OK") {}
    }
    #if !os(tvOS)
      // A window already open takes the link. Otherwise SwiftUI opens a new window for each one.
      .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
      .approvalSheet(model) { $0.origin == .link && !model.isShowingSettings }
      .queueConfirmation(model)
    #endif
    #if os(iOS)
      .task { await uncoverWhenFirstLoadSettles() }
      .sheet(isPresented: $model.isShowingSettings) {
        SettingsScreen(model: model) { model.isShowingSettings = false }
      }
    #endif
  }

  private var isShowingLinkNotice: Binding<Bool> {
    Binding(
      get: { model.linkNotice != nil },
      set: { if !$0 { model.linkNotice = nil } })
  }

  /// Holds the greeting long enough to read, then fades it the way the splash fades.
  /// A cancelled wait ends the greeting at once rather than leaving it over the library.
  private func fadeWelcome() async {
    try? await Task.sleep(for: timing.welcomeHold)
    isWelcomeLeaving = true
    try? await Task.sleep(for: timing.fade)
    model.welcome = nil
    isWelcomeLeaving = false
  }

  @ViewBuilder
  private var content: some View {
    if model.isConfigured {
      #if os(macOS)
        SidebarShell(model: model)
      #elseif os(tvOS)
        if Flags.client.getBooleanValue(.tvRedesign) { TVRoot(model: model) } else { TVShell(model: model) }
      #else
        TabShell(model: model)
      #endif
    } else if model.isKeyUnreadable, !isSigningInAgain {
      ContentUnavailableView {
        // Named here and not on the whole view, whose identifier would replace the buttons' own.
        Label("Orbis Can't Open Your Library Yet", systemImage: "lock")
          .accessibilityIdentifier("key-not-readable")
      } description: {
        #if os(tvOS)
          Text("You are still signed in. Try again, or restart your Apple TV.")
        #else
          Text("You are still signed in. Unlock this device, then try again.")
        #endif
      } actions: {
        Button("Try Again") { Task { await model.readKeyAgain() } }
          .buttonStyle(.orbisPrimary)
          .controlSize(.large)
          .accessibilityIdentifier("key-not-readable-try-again")
        Button("Sign In Again") { isSigningInAgain = true }
          .buttonStyle(.orbisSecondary)
          .controlSize(.large)
          .accessibilityIdentifier("key-not-readable-sign-in")
      }
    } else {
      #if os(tvOS)
        TVSignIn(model: model)
      #else
        SignInView(model: model)
      #endif
    }
  }

  #if os(iOS)
    /// The splash's life: up, on its way out, or done with for this launch. The last case keeps
    /// the screen-sized image out of the tree once it stops being drawn.
    private enum SplashPhase: Equatable {
      case up
      case leaving
      case gone
    }

    /// Holds the splash until the first load has an answer, or until the hold's ceiling passes.
    ///
    /// The wait is a bounded loop rather than a signal from the model. The load is watched for
    /// a change to `library`, and the ceiling has to interrupt that watch anyway, so one loop
    /// keeps both exits in one place and leaves `AppModel` with nothing to know about a splash.
    private func uncoverWhenFirstLoadSettles() async {
      guard splash == .up else { return }
      let start = ContinuousClock.now
      while true {
        // With no service paired there is no first load to wait for: the floor alone decides,
        // and the connection screen is ready the moment the splash lifts.
        if timing.shouldDismiss(
          after: start.duration(to: .now),
          firstLoadSettled: !model.isConfigured || model.library.isSettled
        ) {
          break
        }
        do {
          // Faster than a handoff anyone can see, slow enough that watching a network answer
          // costs nothing.
          try await Task.sleep(for: .milliseconds(50))
        } catch {
          // The window went away mid-wait, so there is nothing left to reveal.
          return
        }
      }
      splash = .leaving
      // A cross-fade is its own Reduce Motion form: nothing travels, so the accessibility
      // setting has nothing to remove. The sleep is a floor and not a guess, so the image is
      // released after it has finished drawing rather than while it still is.
      try? await Task.sleep(for: timing.fade)
      splash = .gone
    }
  #endif
}

struct NowPlayingBar: View {
  @Bindable var model: AppModel
  var surface: MiniPlayer.Surface = .accessory
  let open: () -> Void

  private var failure: String? {
    guard case .failed(let message) = model.audioPlayer.shownState else { return nil }
    return message
  }

  var body: some View {
    let player = model.audioPlayer
    MiniPlayer(
      title: player.currentTitle,
      subtitle: player.currentCue.map { Cue.line([$0.title, $0.artist]) },
      artwork: model.playingSet?.artworkUrl
        .flatMap(URL.init(string:)),
      isPlaying: player.shownState.wantsSound,
      isLoading: player.shownState == .loading,
      failure: failure,
      progress: player.duration.map { $0 > 0 ? player.elapsed / $0 : 0 },
      surface: surface,
      toggle: { model.togglePlayback() },
      next: player.nextCue == nil ? nil : { player.skipToNextCue() },
      open: open
    )
  }
}

/// A hero's artwork beside its words where the window is wide, a Mac or an iPad at regular width,
/// and above them where it is narrow, the way the design draws each.
struct HeroLayout {
  let isBeside: Bool

  init(_ sizeClass: UserInterfaceSizeClass?) {
    #if os(macOS)
      isBeside = true
    #else
      isBeside = sizeClass == .regular
    #endif
  }

  func stack(spacing: CGFloat) -> AnyLayout {
    isBeside
      ? AnyLayout(HStackLayout(alignment: .center, spacing: 36))
      : AnyLayout(VStackLayout(spacing: spacing))
  }

  var alignment: HorizontalAlignment { isBeside ? .leading : .center }
  var frameAlignment: Alignment { isBeside ? .leading : .center }
  var textAlignment: TextAlignment { isBeside ? .leading : .center }
}

/// The page's name over its content on a Mac, where the sidebar shell leaves the window toolbar
/// untitled and keeps it for actions. An iPhone or iPad names the page in its navigation bar.
struct MacPageTitle: View {
  let title: String

  init(_ title: String) {
    self.title = title
  }

  /// The title for a page slot such as a list's hero: present on a Mac, absent elsewhere.
  static func slot(_ title: String) -> AnyView? {
    #if os(macOS)
      AnyView(MacPageTitle(title))
    #else
      nil
    #endif
  }

  var body: some View {
    Text(title)
      .font(.orbis.largeTitle)
      .accessibilityAddTraits(.isHeader)
      .frame(maxWidth: .infinity, alignment: .leading)
  }
}

extension View {
  func macPageSearch(text: Binding<String>, prompt: String) -> some View {
    #if os(macOS)
      searchable(text: text, placement: .toolbar, prompt: Text(prompt))
    #else
      self
    #endif
  }

  func macSearchToolbarBackground(isSearching: Bool) -> some View {
    #if os(macOS)
      toolbarBackgroundVisibility(isSearching ? .visible : .hidden, for: .windowToolbar)
    #else
      self
    #endif
  }

  /// A Mac sidebar already names the destination; keep the window toolbar for actions.
  func sidebarPageTitle(_ title: String) -> some View {
    #if os(macOS)
      navigationTitle("")
    #else
      navigationTitle(title)
    #endif
  }

  /// Says under the page's title, in a word or two, that what is on screen may be old. A TV has no
  /// subtitle.
  func staleNotice(_ notice: String?) -> some View {
    #if os(tvOS)
      self
    #else
      navigationSubtitle(notice ?? "")
    #endif
  }

  /// `toolbarTitleDisplayMode(.large)` where the platform has a large title, and nothing on a Mac.
  @ViewBuilder func largeTitleOnIOS() -> some View {
    #if os(iOS)
      toolbarTitleDisplayMode(.large)
    #else
      self
    #endif
  }

  /// Searches as the query is typed. This device's matches show on each key press; the service is
  /// asked once typing pauses for 300 ms. A new keystroke cancels the wait, so only the query the
  /// person stopped on is sent.
  func searchesAsTyped(_ model: AppModel) -> some View {
    task(id: model.searchQuery) {
      let query = model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !query.isEmpty else {
        model.clearSearch()
        return
      }
      model.searchDevice()
      try? await Task.sleep(for: .milliseconds(300))
      // A submit or a tapped suggestion may already have run this query.
      guard !Task.isCancelled, !model.hasAskedSearch else { return }
      await model.runSearch()
    }
  }
}
