import Foundation
import Observation
import OrbisDesign
import OrbisKit
import SwiftUI

/// What People shows and the requests that change it.
@MainActor
@Observable
final class PeopleModel {
  private let app: AppModel
  var me: Loadable<Me> = .idle
  /// One line for a page on screen that the service has not confirmed, or nil.
  private(set) var notice: String?
  var people: [PersonFilters] = [] {
    didSet { seen = Set(people.filter(\.see).map(\.id)) }
  }
  /// The People this Person sees, kept with `people` so a Presence frame does not rebuild it.
  @ObservationIgnored private var seen: Set<String> = []
  /// What visible People are playing now, as the event stream last said.
  var listening: [Presence] = []
  @ObservationIgnored private var friends: [String: FriendModel] = [:]

  /// The model behind a person's page, made once and kept, so the page opens on what it last
  /// loaded instead of a spinner.
  func friend(_ personId: String) -> FriendModel {
    if let friend = friends[personId] { return friend }
    let friend = FriendModel(app: app, personId: personId)
    friends[personId] = friend
    return friend
  }
  /// How long to wait before the event stream reconnects. Doubles with each drop, and starts over
  /// once a stream delivers a frame.
  @ObservationIgnored private var reconnectDelay = PeopleModel.firstReconnectDelay
  private static let firstReconnectDelay = Duration.seconds(2)
  private static let longestReconnectDelay = Duration.seconds(60)
  var failure: OrbisFailure?
  var isSaving = false
  private var loadedToken: String?

  init(app: AppModel) {
    self.app = app
  }

  var isSocial: Bool {
    if case .loaded(let person) = me { person.social } else { false }
  }

  func presence(of personId: String) -> Presence? {
    listening.first { $0.personId == personId }
  }

  /// Reads `/me` each time, not once: Social is switched in Settings too, and a stale answer is
  /// what kept this screen on the invite after Social was on. A read that fails keeps what is shown,
  /// and one that ends after another Person signed in is dropped.
  func load() async {
    guard let client = app.client else { return }
    if loadedToken != client.token {
      loadedToken = client.token
      me = .idle
      notice = nil
      people = []
      listening = []
      friends = [:]
    }
    failure = nil
    if case .loaded = me {} else { me = .loading }
    do {
      let person = try await client.me()
      let list = try await person.social ? client.socialFilters() : nil
      guard app.client?.token == client.token else { return }
      if let list { show(list) }
      me = .loaded(person)
      notice = nil
    } catch OrbisError.cancelled {
      return
    } catch {
      guard app.client?.token == client.token else { return }
      if case .loaded = me {
        notice = OrbisError.notice(for: error)
      } else {
        me = .failed(.explaining(error, at: client.address))
      }
    }
  }

  func turnOn() async {
    guard !isSaving else { return }
    isSaving = true
    defer { isSaving = false }
    guard
      let person = await settingsRequest(
        app, { self.failure = $0 }, { try await $0.updateMe(MeUpdate(social: true)) })
    else { return }
    await loadPeople()
    me = .loaded(person)
  }

  func setFilters(for personId: String, _ update: SocialFiltersUpdate) async {
    guard !isSaving else { return }
    isSaving = true
    defer { isSaving = false }
    guard
      let saved = await settingsRequest(
        app, { self.failure = $0 }, { try await $0.setFilters(for: personId, update) }),
      let index = people.firstIndex(where: { $0.id == personId })
    else { return }
    people[index].see = saved.see
    people[index].appear = saved.appear
  }

  /// Follows the event stream while People is on screen, reconnecting after a drop, and waiting
  /// longer after each drop in a row so a service that is down is not asked every two seconds. Only
  /// the People this Person sees are kept, because See is decided here and the stream does not know
  /// it.
  func watchPresence() async {
    guard isSocial else {
      listening = []
      return
    }
    reconnectDelay = Self.firstReconnectDelay
    while !Task.isCancelled {
      guard let client = app.client else { return }
      do {
        try await client.watchPresence { [weak self] presence in
          guard let self else { return }
          self.reconnectDelay = Self.firstReconnectDelay
          self.listening = presence.filter { self.seen.contains($0.personId) }
        }
      } catch OrbisError.notSignedIn {
        return
      } catch OrbisError.server(let status, _)
        where (400..<500).contains(status) && status != 408 && status != 429
      {
        // A refusal says the same thing on every try.
        return
      } catch {
        if Task.isCancelled { return }
      }
      try? await Task.sleep(for: reconnectDelay)
      reconnectDelay = min(reconnectDelay * 2, Self.longestReconnectDelay)
    }
  }

  private func loadPeople() async {
    if let list = await settingsRequest(app, { self.failure = $0 }, { try await $0.socialFilters() }) {
      show(list)
    }
  }

  private func show(_ list: [PersonFilters]) {
    people = list
    listening = listening.filter { seen.contains($0.personId) }
  }
}

/// One friend's Library, Playlists and Listens, loaded together for their page.
@MainActor
@Observable
final class FriendModel {
  struct Content: Equatable {
    var sets: [SavedSet]
    var playlists: [FriendPlaylist]
    /// The newest Listen of each Set, so a Set played twice shows once.
    var recent: [Listen]
  }

  private let app: AppModel
  let personId: String
  var state: Loadable<Content> = .idle
  /// One line for a page on screen that the service has not confirmed, or nil.
  private(set) var notice: String?
  /// Sets saved from this page, so their button says so before the Library reloads.
  var savedIds: Set<String> = []
  /// Why the last save failed, until the person has read it.
  var saveFailure: OrbisFailure?

  init(app: AppModel, personId: String) {
    self.app = app
    self.personId = personId
  }

  func load() async {
    guard let client = app.client else { return }
    if case .loaded = state {} else { state = .loading }
    let sets: [SavedSet]
    let playlists: [FriendPlaylist]
    let listens: [Listen]
    do {
      async let friendSets = client.friendSets(personId)
      async let friendPlaylists = client.friendPlaylists(personId)
      async let friendListens = client.friendListens(personId)
      (sets, playlists, listens) = try await (friendSets, friendPlaylists, friendListens)
    } catch OrbisError.cancelled {
      return
    } catch {
      guard app.client?.token == client.token else { return }
      if case .loaded = state {
        notice = OrbisError.notice(for: error)
      } else {
        state = .failed(.explaining(error, at: client.address))
      }
      return
    }
    guard app.client?.token == client.token else { return }
    notice = nil
    var seen = Set<String>()
    let recent = listens.filter { seen.insert($0.set.id).inserted }.prefix(12)
    state = .loaded(Content(sets: sets, playlists: playlists, recent: Array(recent)))
  }

  /// Saves a friend's Set into the signed-in Person's own Library, by its link.
  func save(_ set: SavedSet) async {
    let saved = await settingsRequest(app, { self.saveFailure = $0 }, { try await $0.save(url: set.url) })
    if saved != nil {
      savedIds.insert(set.id)
      await app.refreshLibraryQuietly()
    }
  }
}

extension View {
  /// Says why someone else's Set was not saved. An alert, because Save is also in the menu of a Set
  /// far down the page.
  func saveAlert(_ failure: OrbisFailure?, dismiss: @escaping () -> Void) -> some View {
    modifier(SaveAlert(failure: failure, dismiss: dismiss))
  }
}

private struct SaveAlert: ViewModifier {
  let failure: OrbisFailure?
  let dismiss: () -> Void
  /// Two pages can share one model, one opened over the other, and only the one in front may ask.
  @State private var isOnScreen = false

  func body(content: Content) -> some View {
    content
      .onAppear { isOnScreen = true }
      .onDisappear { isOnScreen = false }
      .alert(
        "Orbis could not save this Set",
        isPresented: Binding(get: { isOnScreen && failure != nil }, set: { if !$0 { dismiss() } }),
        presenting: failure
      ) { _ in
        Button("OK") {}
      } message: { failure in
        Text(failure.message)
      }
  }
}
