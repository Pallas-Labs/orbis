import Foundation
import OrbisDesign
import OrbisKit

/// Everything the design system's row needs, derived from one Set. A value rather than a view
/// so the mapping is testable without rendering anything.
struct SetRowModel {
  let title: String
  let source: String
  let artwork: URL?
  let creator: String?
  let length: String?
  let tags: [SetRow.Tag]
  let added: Date
  let state: SetRow.State?
  /// How far listening got, from 0 to 1, or nothing when the length is unknown.
  let progress: Double?
}

/// What Home shows: the Set it leads with and the Sets on its rails. One definition for every
/// surface that draws Home, the phone's page and the car's tab, so they cannot pick differently.
struct HomeSelection: Equatable {
  /// A rail shows what is new, not the whole library.
  static let recentLimit = 8

  /// Every Set left part-way, the most recently heard first. The first of them leads Home.
  let continueListening: [SavedSet]
  /// The newest Sets the Library's filter admits.
  let recentlyFiled: [SavedSet]
  /// The Sets played most in the last 30 days, as the service ranked them, as many as a rail
  /// shows; the collection holds the rest. The service leaves it empty until three Sets
  /// qualify, and an empty shelf is not drawn.
  let heavyRotation: [SavedSet]

  init(library: [SavedSet], visible: [SavedSet], heavyRotation: [SavedSet] = []) {
    continueListening = SetPresentation.continueListening(library)
    recentlyFiled = Array(visible.prefix(Self.recentLimit))
    self.heavyRotation = Array(heavyRotation.prefix(Self.recentLimit))
  }

  /// The one most recently left part-way, or else the newest filed.
  var lead: SavedSet? { continueListening.first ?? recentlyFiled.first }
  /// Whether the lead is a Set to go back to rather than a new one.
  var isResume: Bool { !continueListening.isEmpty }
  /// The rail under the lead: the rest of what was left part-way.
  var continueRail: [SavedSet] { Array(continueListening.dropFirst()) }
}

extension SavedSet {
  /// The two lines that name this Set on screen. Read these, never `title` and `creator`, wherever
  /// a Set is named; those two stay for the source's own words and for who uploaded it.
  var shownName: SetName { name(clean: Flags.client.getBooleanValue(.automaticTags)) }
}

enum SetPresentation {
  /// The design package defaults its types to the main actor, so the mapper that builds them
  /// is main actor too.
  @MainActor
  static func row(_ set: SavedSet) -> SetRowModel {
    let name = set.shownName
    return SetRowModel(
      title: name.title,
      source: set.source.label,
      artwork: set.artworkUrl.flatMap(URL.init(string:)),
      creator: name.byline,
      length: set.durationSeconds.map(length),
      tags: set.tags.map { SetRow.Tag($0, category(for: $0)) },
      added: date(from: set.createdAt),
      state: state(of: set),
      progress: progress(of: set)
    )
  }

  /// The first Sets as a stack of sleeves draws them, each as its own row shows it.
  @MainActor
  static func covers(_ sets: some Sequence<SavedSet>) -> [Cover] {
    sets.prefix(3).map { set in
      let row = Self.row(set)
      return Cover(url: row.artwork, seed: row.title)
    }
  }

  /// The image a Set's own page draws across the width of the window: the largest the provider
  /// offered, or the listing's when a service predates the second image.
  static func pageArtwork(_ set: SavedSet) -> URL? {
    (set.artworkLargeUrl ?? set.artworkUrl).flatMap(URL.init(string:))
  }

  /// The fraction of the Set that has been heard, for the bar along its artwork. Nothing when
  /// the length is unknown, because a bar with no end would claim a place it cannot know.
  static func progress(of set: SavedSet) -> Double? {
    guard let seconds = set.durationSeconds, seconds > 0 else { return nil }
    return min(Double(set.playbackPositionSeconds) / Double(seconds), 1)
  }

  static func sourceSymbol(_ source: SetSource) -> String {
    switch source {
    case .youtube: "play.rectangle.fill"
    case .soundcloud: "cloud.fill"
    case .appleMusic: "music.note"
    case .unknown: "safari"
    }
  }

  /// What the Download control shows. The live state the watch polls leads: the Set's own state
  /// only moves when the library is read again, so alone it stayed "queued" for the whole Download.
  /// A Download the person asked for whose request has not landed counts as queued. A live answer
  /// of "nothing kept" never undoes a Download the Set or the request still holds: the service can
  /// answer it before its node takes the job, and the library read that follows settles it.
  static func downloadPhase(
    _ downloadState: String, live: AudioState?, requested: Bool = false
  ) -> DownloadCapsule.Phase {
    let own = requested && !SavedSet.isInFlight(downloadState) ? "queued" : downloadState
    let shown = phase(live?.state ?? own, live: live)
    if case .available = shown, SavedSet.isInFlight(own) {
      return phase(own, live: nil)
    }
    return shown
  }

  private static func phase(_ state: String, live: AudioState?) -> DownloadCapsule.Phase {
    switch state {
    case "queued":
      return .queued
    case "downloading":
      guard let live, let total = live.bytesTotal, total > 0 else { return .downloading(nil) }
      return .downloading(Double(live.bytesReceived) / Double(total))
    case "failed", "canceled":
      return .failed
    case "ready":
      return live == nil ? .available : .downloading(1)
    default:
      return .available
    }
  }

  static func tagCounts(_ sets: [SavedSet]) -> [String: Int] {
    sets.reduce(into: [:]) { counts, set in
      for tag in Set(set.tags) { counts[tag, default: 0] += 1 }
    }
  }

  /// Every Tag the Sets carry, the ones this device used last first, then the rest by the
  /// newest Set carrying each, so a Tag in use now is near the front wherever Tags are offered.
  static func orderedTags(_ sets: [SavedSet], recent: [String]) -> [String] {
    var newest: [String: String] = [:]
    for set in sets {
      for tag in set.tags where set.createdAt > newest[tag, default: ""] {
        newest[tag] = set.createdAt
      }
    }
    let leading = recent.filter { newest[$0] != nil }
    let led = Set(leading)
    let rest = newest.keys.filter { !led.contains($0) }.sorted { a, b in
      let left = newest[a, default: ""]
      let right = newest[b, default: ""]
      return left == right ? a < b : left > right
    }
    return leading + rest
  }

  /// A search that starts with `#` asks for Tags only.
  static func isTagQuery(_ query: String) -> Bool {
    query.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#")
  }

  /// The Tags whose names hold the query, ignoring case and a leading `#`. A bare `#` asks for
  /// every Tag.
  static func tagsMatching(_ query: String, in tags: [String]) -> [String] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
      .drop { $0 == "#" }
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !needle.isEmpty else { return isTagQuery(query) ? tags : [] }
    return tags.filter { $0.localizedCaseInsensitiveContains(needle) }
  }

  /// Whether a Set answers the words typed over a list: either of its names, whoever made it, or a
  /// Tag.
  static func matches(_ words: String, _ set: SavedSet) -> Bool {
    let name = set.shownName
    return ([name.title, set.title] + [name.byline, set.creator].compactMap(\.self) + set.tags)
      .contains { $0.localizedStandardContains(words) }
  }

  static func continueListening(_ sets: [SavedSet], limit: Int = 6) -> [SavedSet] {
    let started = sets.filter { set in
      guard set.playbackPositionSeconds > 0 else { return false }
      guard let progress = progress(of: set) else { return true }
      return progress < 1
    }
    let ordered = started.sorted { ($0.lastListenedAt ?? "") > ($1.lastListenedAt ?? "") }
    return Array(ordered.prefix(limit))
  }

  /// The design shows the link without a scheme or `www.`, because it is there to be
  /// recognised, not followed.
  static func displayURL(_ raw: String) -> String {
    var text = raw
    for prefix in ["https://", "http://"] where text.hasPrefix(prefix) {
      text.removeFirst(prefix.count)
    }
    if text.hasPrefix("www.") {
      text.removeFirst(4)
    }
    return text
  }

  /// A Tag's colour is its identity. The rule lives in the design system, so a Tag looks the
  /// same in every app and in every preview. Main actor because the design package defaults its
  /// types to the main actor, like the other mappers here.
  @MainActor
  static func category(for tag: String) -> OrbisColor.Category {
    OrbisColor.Category.forTag(tag)
  }

  /// The link field speaks in three outcomes: a check in flight, a link the library already
  /// holds, and anything else the service refused.
  @MainActor
  static func linkState(isFiling: Bool, failure: OrbisError?) -> LinkFieldState {
    if isFiling { return .checking }
    guard let failure else { return .idle }
    return failure == .duplicate
      ? .duplicate(message: failure.message)
      : .invalid(message: failure.message)
  }

  @MainActor
  static func state(of set: SavedSet) -> SetRow.State? {
    // Kept audio is a fact the row draws as a symbol; the words are for a Download in flight.
    let kept = set.downloadState == "ready"
    let state = SetRow.State(
      remaining: timeLeft(set),
      download: kept ? nil : downloadLabel(set.downloadState),
      kept: kept
    )
    return state.isEmpty ? nil : state
  }

  /// What the row's artwork control does for a Set: nothing for a Set the app cannot play, and
  /// for the Set in the player, the change the control makes to it.
  @MainActor
  static func playback(
    of set: SavedSet, currentSetId: String?, isPlaying: Bool
  ) -> SetRow.Playback? {
    guard set.isPlayable else { return nil }
    guard set.id == currentSetId else { return .ready }
    return isPlaying ? .playing : .paused
  }

  static func downloadLabel(_ downloadState: String) -> String? {
    switch downloadState {
    case "queued": "Download queued"
    case "downloading": "Downloading"
    case "ready": "Audio ready"
    case "failed": "Download failed"
    case "canceled": "Download canceled"
    default: nil
    }
  }

  /// The two timestamp shapes the service sends. A formatter is expensive to build, and one
  /// is built for every visible row on every render, so the pair is built once and reused.
  @MainActor
  private enum DateParsing {
    private static let fractional: ISO8601DateFormatter = {
      let formatter = ISO8601DateFormatter()
      formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      return formatter
    }()

    private static let whole: ISO8601DateFormatter = {
      let formatter = ISO8601DateFormatter()
      formatter.formatOptions = [.withInternetDateTime]
      return formatter
    }()

    static func date(from timestamp: String) -> Date {
      fractional.date(from: timestamp) ?? whole.date(from: timestamp) ?? .distantPast
    }
  }

  @MainActor
  static func date(from timestamp: String) -> Date {
    DateParsing.date(from: timestamp)
  }

  /// The day a Set was filed, as a listing heads its group: "Thu 11 Sep".
  @MainActor
  static func day(_ timestamp: String) -> String {
    day(date(from: timestamp))
  }

  static func day(_ date: Date) -> String {
    date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
  }

  /// A plain date a person can read: "11 Sep 2026".
  @MainActor
  static func plainDate(_ timestamp: String) -> String {
    date(from: timestamp).formatted(
      .dateTime.day().month(.abbreviated).year()
        .locale(Locale(identifier: "en_GB"))
    )
  }

  /// "2026", for the line under a Set page's creator.
  @MainActor
  static func year(_ timestamp: String) -> String {
    date(from: timestamp).formatted(.dateTime.year().locale(Locale(identifier: "en_GB")))
  }

  /// How far through the Set playback stopped, from 0 to 1, or nothing when the length is unknown.
  static func progress(_ set: SavedSet) -> Double? {
    guard let duration = set.durationSeconds, duration > 0 else { return nil }
    return min(max(Double(set.playbackPositionSeconds) / Double(duration), 0), 1)
  }

  /// The source's own title, for the foot of a Set's page, or nil when the page is headed by it.
  static func sourceTitle(of set: SavedSet) -> String? {
    set.shownName.title == set.title ? nil : set.title
  }

  /// An Automatic Tag as one Set's page says it: a tempo by its own number, not its band.
  static func tagLabel(_ tag: AutoTag, on set: SavedSet) -> String {
    guard tag.facet == .tempo, let bpm = set.bpm else { return tag.name }
    return "\(Int(bpm.rounded())) BPM"
  }

  /// The line under a Set's title: who made it and how long it runs. Only the parts the
  /// service filled in, so a Set no provider could name shows nothing here.
  @MainActor
  static func subtitle(_ set: SavedSet) -> String? {
    var parts: [String] = []
    if let byline = set.shownName.byline, !byline.isEmpty {
      parts.append(byline)
    }
    if let seconds = set.durationSeconds, seconds > 0 {
      parts.append(length(seconds))
    }
    guard !parts.isEmpty else { return nil }
    return parts.joined(separator: " · ")
  }

  static func length(_ seconds: Int) -> String {
    let hours = seconds / 3600
    let minutes = (seconds % 3600) / 60
    // Under a minute, the seconds: "0m" reads as nothing left.
    if hours == 0, minutes == 0 { return "\(seconds)s" }
    return hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
  }

  /// A position said aloud: "1 hour, 5 minutes, 25 seconds", for a screen reader that would
  /// otherwise read the digits of a timestamp.
  static func spoken(_ seconds: TimeInterval) -> String {
    Duration.seconds(max(Int(seconds), 0))
      .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
  }

  /// A seek position said the way a player says it: m:ss, or h:mm:ss past the hour.
  /// Truncates rather than rounds, so the thumb never claims a second it has not reached.
  static func timestamp(_ seconds: TimeInterval) -> String {
    let total = max(Int(seconds), 0)
    return Duration.seconds(total).formatted(
      .time(pattern: total >= 3600 ? .hourMinuteSecond : .minuteSecond))
  }

  /// "26:14 · 1:15:25", or the elapsed time alone until the length is known.
  static func miniPlayerTime(elapsed: TimeInterval, duration: TimeInterval?) -> String {
    guard let duration, duration.isFinite, duration > 0 else { return timestamp(elapsed) }
    return "\(timestamp(elapsed)) · \(timestamp(duration))"
  }

  /// The address Open hands to the system. A value rather than a call, so the intent can be
  /// checked without a browser and without leaving the app.
  static func sourceURL(_ set: SavedSet) -> URL? {
    LinkField.address(of: set.url)
  }

  static func timeLeft(_ set: SavedSet) -> String? {
    guard set.playbackPositionSeconds > 0 else { return nil }
    guard let duration = set.durationSeconds, duration > set.playbackPositionSeconds else {
      return playbackPosition(set)
    }
    return "\(length(duration - set.playbackPositionSeconds)) left"
  }

  /// Where playback left off, said the way a person says it, or nothing when it never started.
  static func playbackPosition(_ set: SavedSet) -> String? {
    guard set.playbackPositionSeconds > 0 else { return nil }
    return "\(length(set.playbackPositionSeconds)) in"
  }
}
