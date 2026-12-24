import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// People: an invite while Social is off, then who is listening now and everyone in the Group.
  /// You, which holds Settings, is there in every state.
  struct TVPeoplePage: View {
    private enum Route: Hashable {
      case you
      case person(String)
      case set(String)
    }

    @Bindable var model: AppModel
    let people: PeopleModel
    @State private var route: Route?

    var body: some View {
      ScrollView {
        VStack(alignment: .leading, spacing: TVSpace.controls) {
          Button("You", systemImage: "person.crop.circle") { route = .you }
            .buttonBorderShape(.capsule)
            .accessibilityIdentifier("people-you")
            .frame(maxWidth: .infinity, alignment: .trailing)
            .focusSection()
          content
        }
        .padding(.vertical, TVSpace.controls)
        .tvNotice(people.notice)
      }
      .scrollClipDisabled()
      .tvPage(nil)
      .navigationDestination(item: $route) { route in
        switch route {
        case .you: TVAccountPage(model: model)
        case .person(let id): TVPersonDetail(model: model, people: people, personId: id).id(id)
        // Not `model.openSet`: a friend's page, which this one pushes, has the rule for that.
        case .set(let id): TVSetDetail(model: model, setId: id).id(id)
        }
      }
      .onChange(of: model.peopleRootRequests) { route = nil }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tv-people")
    }

    @ViewBuilder private var content: some View {
      switch people.me {
      case .idle, .loading:
        TVPageState { TVLoading() }
          .accessibilityIdentifier("people-loading")
      case .failed(let failure):
        TVPageState {
          UnavailableState(failure: failure, context: "loading People") {
            Task { await people.load() }
          }
        }
        .accessibilityIdentifier("people-error")
      case .loaded(let me) where !me.social:
        invite
      case .loaded:
        VStack(alignment: .leading, spacing: TVSpace.section) { group }
        failure
      }
    }

    private var invite: some View {
      TVPageState {
        ContentUnavailableView {
          Label("See what friends are playing", systemImage: "person.2")
        } description: {
          Text("Share with your Group to see each other’s Sets, Playlists and listening.")
        } actions: {
          Button("Share with Group") { Task { await people.turnOn() } }
            .disabled(people.isSaving)
            .accessibilityIdentifier("social-turn-on")
          failure
        }
      }
      .focusSection()
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("social-invite")
    }

    @ViewBuilder private var group: some View {
      if people.people.isEmpty {
        TVPageState {
          ContentUnavailableView {
            Label("Nobody else is sharing yet", systemImage: "person.badge.plus")
          } description: {
            Text("When someone in your Group shares, they show up here with what they are playing.")
          }
        }
        .accessibilityIdentifier("people-empty")
      } else {
        if !people.listening.isEmpty {
          TVShelf(title: "Listening Now") {
            ForEach(people.listening, id: \.personId) { presence in
              TVListeningLockup(model: model, presence: presence) {
                model.setFailure = nil
                route = .set(presence.set.id)
              } action: {
                route = .person(presence.personId)
              }
              .accessibilityIdentifier("listening-\(presence.username)")
            }
          }
        }
        TVShelf(title: "Your Group") {
          ForEach(people.people) { person in
            TVPersonLockup(name: person.username, isListening: people.presence(of: person.id) != nil) {
              route = .person(person.id)
            }
            .accessibilityIdentifier("person-\(person.username)")
          }
        }
      }
    }

    @ViewBuilder private var failure: some View {
      if let failure = people.failure {
        Text(failure.message)
          .foregroundStyle(OrbisColor.destructive)
          .accessibilityIdentifier("people-failure")
      }
    }
  }

  /// A Person as a circle with their name under it, one button, like `TVLockup`.
  private struct TVPersonLockup: View {
    private static let diameter: CGFloat = 220

    let name: String
    let isListening: Bool
    let action: () -> Void

    var body: some View {
      Button(action: action) {
        PersonAvatar(name, diameter: Self.diameter)
          .hoverEffect(.highlight)
        VStack(spacing: TVSpace.words) {
          Text(name)
            .font(.body.weight(.medium))
          Text(isListening ? "Listening now" : "")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .lineLimit(1, reservesSpace: true)
        .frame(width: Self.diameter)
      }
      .buttonStyle(.borderless)
      .buttonBorderShape(.circle)
      .padding(.trailing, TVSpace.column)
    }
  }
#endif
