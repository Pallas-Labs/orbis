import OrbisKit
#if os(tvOS)
  import OrbisDesign
  import SwiftUI

  /// Search: the system's keyboard with suggestions under it, then the Sets found and the tracks
  /// found inside Tracklists.
  struct TVSearchPage: View {
    @Bindable var model: AppModel
    @Environment(TVStage.self) private var stage
    /// The last queries that led somewhere, newest first, one per line, as the iPhone keeps them.
    @AppStorage(AppModel.recentSearchesKey) private var recentSearches = ""

    private static let recentLimit = 6
    private static let suggestionLimit = 4
    private static let cueLimit = 8
    private static let matchLimit = 6

    var body: some View {
      ScrollView {
        VStack(alignment: .leading, spacing: TVSpace.section) { content }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.vertical, TVSpace.controls)
      }
      .scrollClipDisabled()
      .tvPage(nil)
      .tvNotice(model.searchNotice)
      .searchable(text: $model.searchQuery, prompt: "Title, creator, tag, or source link")
      .searchSuggestions { suggestions }
      .onSubmit(of: .search) { remember() }
      .searchesAsTyped(model)
      // Again once the Library arrives: Search opened before it would never find a track by name.
      .task(id: model.totalCount) { await model.loadTracklistsForSearch() }
      .tvSetDetail(model, in: .search)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tv-search")
    }

    // MARK: Suggestions

    private var recents: [String] { recentSearches.split(separator: "\n").map(String.init) }

    /// Before a letter is typed, the latest searches and the most common creators and tags. After
    /// one, those that hold it. The system shows each as the text it fills in, so a Tag a person typed
    /// has its #.
    @ViewBuilder private var suggestions: some View {
      let query = model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
      let recents = matching(recents, query)
      ForEach(recents, id: \.self) { recent in
        Text(recent).searchCompletion(recent)
      }
      ForEach(matching(creators, query).filter { !recents.contains($0) }, id: \.self) { creator in
        Text(creator).searchCompletion(creator)
      }
      let names = matching(automatic([.vibe, .sound, .scene]), query)
      ForEach(names, id: \.self) { name in
        Text(name).searchCompletion(name)
      }
      ForEach(tags(for: query).prefix(Self.suggestionLimit - names.count), id: \.self) { tag in
        Text("#\(tag)").searchCompletion("#\(tag)")
      }
    }

    private func matching(_ names: [String], _ query: String) -> [String] {
      Array(
        names.filter {
          query.isEmpty || ($0.localizedCaseInsensitiveContains(query) && $0 != query)
        }.prefix(Self.suggestionLimit))
    }

    /// The names of the Automatic Tags that say something, the most used first in each facet.
    private func automatic(_ facets: [AutoTagFacet]) -> [String] {
      guard TVTags.isAutomatic else { return [] }
      return facets.flatMap { facet in
        model.tagOptions.offered.filter { $0.choice.facet == facet && !$0.isCommon }.map(\.choice.name)
      }
    }

    /// The artists, or the creators while no Set has one, with the most Sets first.
    private var creators: [String] {
      let artists = automatic([.artist])
      guard artists.isEmpty else { return artists }
      guard case .loaded(let sets) = model.library else { return [] }
      let counts = sets.compactMap(\.creator).filter { !$0.isEmpty }
        .reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
      return counts.keys.sorted { (counts[$1]!, $0) < (counts[$0]!, $1) }
    }

    private func tags(for query: String) -> [String] {
      let named = query.isEmpty ? model.availableTags : SetPresentation.tagsMatching(query, in: model.availableTags)
      return Array(
        named.filter { "#\($0)" != query }
          .sorted { (model.tagCounts[$1, default: 0], $0) < (model.tagCounts[$0, default: 0], $1) }
          .prefix(Self.suggestionLimit))
    }

    /// Keeps the query once it has led to a Set, a track or the keyboard's own Search button.
    private func remember() {
      let query = model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
      // A Tag is always suggested as a Tag.
      guard !query.isEmpty, !SetPresentation.isTagQuery(query) else { return }
      let kept = recents.filter { $0.caseInsensitiveCompare(query) != .orderedSame }
      recentSearches = ([query] + kept).prefix(Self.recentLimit).joined(separator: "\n")
    }

    // MARK: The way to the Library

    /// A name the query holds that the Library can be filtered by.
    private struct Match: Identifiable {
      let id: String
      let name: String
      let show: () -> Void
    }

    private var matches: [Match] {
      guard case .loaded(let sets) = model.library, let query = model.searchResultsFor else { return [] }
      let words = query.drop { $0 == "#" }.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !words.isEmpty else { return [] }
      let options = TVTags.isAutomatic ? model.tagOptions.offered : []
      let automatic = options.filter { $0.choice.name.localizedStandardContains(words) }.compactMap { option in
        TVTags.automatic(option.id, in: sets).map { tag in
          Match(id: "auto-\(tag.id)", name: tag.name) { model.showAutoTags([tag]) }
        }
      }
      var names = Set(automatic.map { $0.name.lowercased() })
      let creators = sets.compactMap { set -> Match? in
        guard let creator = set.creator, creator.localizedStandardContains(words),
          names.insert(creator.lowercased()).inserted
        else { return nil }
        return Match(id: "creator-\(creator)", name: creator) { model.showCreator(of: set) }
      }
      let typed = SetPresentation.tagsMatching(words, in: model.availableTags).map { tag in
        Match(id: "tag-\(tag)", name: "#\(tag)") { model.showTag(tag) }
      }
      return Array((automatic + creators + typed).prefix(Self.matchLimit))
    }

    @ViewBuilder private var libraryMatches: some View {
      let matches = matches
      if !matches.isEmpty {
        VStack(alignment: .leading, spacing: TVSpace.item) {
          Text("Show in Library")
            .font(.headline.bold())
            .accessibilityAddTraits(.isHeader)
          ScrollView(.horizontal) {
            HStack(spacing: TVSpace.item) {
              ForEach(matches) { match in
                Button(match.name) {
                  remember()
                  match.show()
                }
                .accessibilityHint("Shows the Library filtered by it")
                .accessibilityIdentifier("search-library-\(match.id)")
              }
            }
            .buttonStyle(TVWordButtonStyle())
          }
          .scrollIndicators(.hidden)
        }
        .focusSection()
      }
    }

    // MARK: Results

    /// The Sets the service found, then those that carry a Tag the query names. The service finds the
    /// tags it gave a Set itself, but not the Tags a person typed.
    private func sets(_ found: [SavedSet]) -> [SavedSet] {
      guard case .loaded(let library) = model.library else { return found }
      let tags = Set(SetPresentation.tagsMatching(model.searchResultsFor ?? "", in: model.availableTags))
      let ids = Set(found.map(\.id))
      return found + library.filter { !ids.contains($0.id) && !tags.isDisjoint(with: $0.tags) }
    }

    @ViewBuilder private var content: some View {
      switch model.search {
      case .idle:
        Text(model.totalCount == 1 ? "Search your 1 Set." : "Search your \(model.totalCount) Sets.")
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity)
          .accessibilityIdentifier("search-untouched")
      case .loading:
        TVPageState { TVLoading() }
      case .failed(let failure):
        TVPageState {
          UnavailableState(failure: failure, context: "searching the library") {
            Task { await model.runSearch() }
          }
        }
        .accessibilityIdentifier("search-error")
      case .loaded(let found):
        results(sets(found), cues: model.cueMatches)
      }
    }

    @ViewBuilder private func results(_ sets: [SavedSet], cues: [CueMatch]) -> some View {
      if sets.isEmpty, cues.isEmpty {
        TVPageState {
          NoResultsState(recoverLabel: "Clear search") { model.clearSearch() }
        }
        .accessibilityIdentifier("search-no-results")
      }
      libraryMatches
      if !sets.isEmpty {
        TVGrid {
          ForEach(sets) { set in
            TVSetLockup(model: model, set: set) {
              remember()
              model.openSet(set.id)
            }
            .accessibilityIdentifier("search-result-\(set.id)")
          }
        }
      }
      if !cues.isEmpty {
        VStack(alignment: .leading, spacing: TVSpace.heading) {
          TVHeading("In Tracklists")
          ForEach(cues.prefix(Self.cueLimit)) { cueRow($0) }
        }
        .focusSection()
      }
    }

    /// A track found inside a Tracklist. Pressing it plays its Set from there.
    private func cueRow(_ match: CueMatch) -> some View {
      Button {
        remember()
        stage.asked.ask(match.set.id, from: .tile, on: stage.top)
        Task { await model.playCue(match.cue, in: match.set.id) }
      } label: {
        HStack(spacing: TVSpace.heading) {
          VStack(alignment: .leading, spacing: TVSpace.words) {
            Text(match.cue.title)
              .font(.body.weight(.semibold))
            Text("\(match.cue.artist) · in \(match.set.shownName.title)")
              .font(.callout)
              .foregroundStyle(.secondary)
          }
          .lineLimit(1)
          .frame(maxWidth: .infinity, alignment: .leading)
          if let start = match.cue.startSeconds {
            Text(SetPresentation.timestamp(start))
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
        }
        .padding(.horizontal, TVSpace.heading)
        .padding(.vertical, TVSpace.item)
      }
      .buttonStyle(.card)
      .disabled(match.cue.startSeconds == nil || !match.set.isPlayable)
      .accessibilityLabel("\(match.cue.title), \(match.cue.artist), in \(match.set.shownName.title)")
      .accessibilityValue(match.cue.startSeconds.map { "starts at \(SetPresentation.spoken($0))" } ?? "")
      .accessibilityHint("Plays the Set from this track")
      .accessibilityIdentifier("search-cue-\(match.id)")
    }
  }
#endif
