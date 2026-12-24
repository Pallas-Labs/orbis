import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Sends MetricKit reports to the service, and keeps those it could not send.
///
/// The reports wait in memory, and one small file backs them up for the next launch, so a disk that
/// fails costs at most that. It tries when a report arrives, at launch and at sign-in, and holds no
/// timer, so a service that is away or refuses costs one request each time. At most
/// `AppMetricsUpload.maxReports` wait; a newer report replaces the oldest.
public actor AppMetricsOutbox {
  private enum Outcome {
    case delivered
    /// The service will never take this body.
    case refused
    /// The service said no to the key, or predates the route.
    case notAllowed
    case unsent
  }

  /// Whose the reports are. `owner` is a digest, never the key itself.
  private struct Person {
    let client: OrbisClient
    let owner: String
  }

  private enum Holder {
    /// Nobody has said yet: the app has just opened, or its key cannot be read.
    case unknown
    case nobody
    case person(Person)
  }

  private struct Stored: Codable {
    let version: Int
    let owner: String
    let reports: [AppMetricsReport]
  }

  private let directory: URL
  private let file: URL
  private var holder = Holder.unknown
  private(set) var waiting: [AppMetricsReport] = []
  private var sending: Task<Void, Never>?
  /// Whether this service said no to this key, or to the route: nothing more is sent until the
  /// next launch or sign-in.
  private var isStopped = false

  public init(directory: URL) {
    self.directory = directory
    file = directory.appending(path: "reports.json")
  }

  public static var deviceDirectory: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appending(path: "AppMetrics", directoryHint: .isDirectory)
  }

  /// This device holds the key of `owner`. Anyone else's reports are deleted. `isNewSignIn` says
  /// the key came from a sign-in and not from this device, so reports that arrived before anyone
  /// was known may be another person's.
  public func signedIn(_ client: OrbisClient, owner: String, isNewSignIn: Bool) {
    if person?.owner == owner { return }
    let unclaimed =
      if case .unknown = holder, !isNewSignIn { waiting } else { [AppMetricsReport]() }
    holder = .person(Person(client: client, owner: owner))
    isStopped = false
    waiting = Self.newest(stored(for: owner) + unclaimed)
    backUp()
    send()
  }

  /// This device holds no key, so it keeps no reports, whatever removed the key.
  public func signedOut() {
    holder = .nobody
    waiting = []
    backUp()
  }

  /// A report that arrives signed out is dropped: it covers the past day, so it can describe the
  /// person who left.
  public func add(_ reports: [AppMetricsReport]) {
    if case .nobody = holder { return }
    guard !reports.isEmpty else { return }
    waiting = Self.newest(waiting + reports)
    guard person != nil else { return }
    backUp()
    send()
  }

  /// Returns once no request is out.
  func settled() async {
    while let sending { await sending.value }
  }

  private var person: Person? {
    if case .person(let person) = holder { person } else { nil }
  }

  private static func newest(_ reports: [AppMetricsReport]) -> [AppMetricsReport] {
    reports.suffix(AppMetricsUpload.maxReports)
  }

  // MARK: Sending

  private func send() {
    guard sending == nil else { return }
    sending = Task { await sendWaiting() }
  }

  /// Sends until nothing waits, which takes in a report that arrived during a request, or until the
  /// service did not take one.
  private func sendWaiting() async {
    defer { sending = nil }
    while !isStopped, let person, !waiting.isEmpty {
      let batch = waiting
      let outcome = await Self.post(batch, with: person.client)
      // The person signed out, or another one signed in, while the request was out.
      guard isCurrent(person) else { continue }
      if outcome == .refused, batch.count > 1 {
        guard await sendEach(of: batch, as: person) else { return }
      } else {
        guard settle(batch, outcome) else { return }
      }
    }
  }

  /// One bad report makes the service refuse them all, so each goes alone, once. False when the
  /// service did not take one for now.
  private func sendEach(of batch: [AppMetricsReport], as person: Person) async -> Bool {
    for report in batch {
      let outcome = await Self.post([report], with: person.client)
      guard isCurrent(person) else { return true }
      guard settle([report], outcome) else { return false }
    }
    return true
  }

  private func isCurrent(_ person: Person) -> Bool { self.person?.owner == person.owner }

  /// Whether the service is done with the reports, so more can go.
  private func settle(_ sent: [AppMetricsReport], _ outcome: Outcome) -> Bool {
    switch outcome {
    case .delivered, .refused:
      let ids = Set(sent.map(\.id))
      waiting.removeAll { ids.contains($0.id) }
      backUp()
      return true
    case .notAllowed:
      isStopped = true
      return false
    case .unsent:
      return false
    }
  }

  private static func post(_ reports: [AppMetricsReport], with client: OrbisClient) async -> Outcome {
    guard let body = try? AppMetricsUpload(reports).encoded(),
      let status = try? await client.uploadAppMetrics(body)
    else { return .unsent }
    switch status {
    case 200: return .delivered
    case 400, 413: return .refused
    case 401, 403, 404: return .notAllowed
    default: return .unsent
    }
  }

  // MARK: The file

  private func stored(for owner: String) -> [AppMetricsReport] {
    guard let data = try? Data(contentsOf: file),
      let stored = try? JSONDecoder().decode(Stored.self, from: data),
      stored.version == AppMetricsUpload.version, stored.owner == owner
    else { return [] }
    return stored.reports
  }

  /// Makes the file hold what waits. A write or a delete that fails leaves an older file, which
  /// only its owner's next launch can send.
  private func backUp() {
    guard let person, !waiting.isEmpty else {
      try? FileManager.default.removeItem(at: directory)
      return
    }
    let stored = Stored(version: AppMetricsUpload.version, owner: person.owner, reports: waiting)
    try? JSONEncoder().encode(stored).writeOutsideBackups(to: file)
  }
}

extension OrbisClient {
  /// The status the service answered with. Throws when no service answered.
  func uploadAppMetrics(_ body: Data) async throws -> Int {
    struct Receipt: Decodable { let accepted: Int }
    var request = URLRequest(url: address.appending(path: "diagnostics/metrics"))
    request.httpMethod = "POST"
    request.httpBody = body
    request.timeoutInterval = 10
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (answer, response) = try await session.data(for: request)
    guard let status = (response as? HTTPURLResponse)?.statusCode else { throw OrbisError.notOrbis }
    // A captive portal answers 200 with a page of its own.
    if status == 200 { _ = try JSONDecoder().decode(Receipt.self, from: answer) }
    return status
  }
}
