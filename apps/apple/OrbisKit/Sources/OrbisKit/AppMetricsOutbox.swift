import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Sends MetricKit reports to the service, and keeps those it could not send in one small file.
///
/// It tries when a report arrives, at launch and at sign-in, and holds no timer, so a service that
/// is away or refuses costs one request each time. At most `AppMetricsUpload.maxReports` wait; a
/// newer report replaces the oldest.
public actor AppMetricsOutbox {
  private enum Outcome {
    case delivered
    /// The service will never take this body.
    case refused
    /// The service predates the route.
    case unknownRoute
    case notAllowed
    case unsent
  }

  private let directory: URL
  private let file: URL
  private var client: OrbisClient?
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

  /// Follows who is signed in. A key let go takes its reports with it; a launch with no key, or
  /// with one the device cannot read yet, keeps them.
  public func use(_ client: OrbisClient?) {
    if let last = self.client, last.token != client?.token {
      try? FileManager.default.removeItem(at: directory)
    }
    if self.client?.token != client?.token { isStopped = false }
    self.client = client
    send()
  }

  public func add(_ reports: [AppMetricsReport]) {
    guard !reports.isEmpty else { return }
    keep(kept() + reports)
    send()
  }

  /// Returns once no request is out.
  func settled() async {
    while let sending { await sending.value }
  }

  private func send() {
    guard sending == nil, !isStopped, let client else { return }
    let upload = AppMetricsUpload(kept())
    guard !upload.reports.isEmpty, let body = try? upload.encoded() else { return }
    sending = Task {
      let outcome = await Self.post(body, with: client)
      finish(upload.reports, outcome, token: client.token)
    }
  }

  private func finish(_ sent: [AppMetricsReport], _ outcome: Outcome, token: String) {
    sending = nil
    // The person signed out, or another one signed in, while the request was out.
    guard token == client?.token else { return send() }
    switch outcome {
    case .delivered, .refused, .unknownRoute:
      let ids = Set(sent.map(\.id))
      keep(kept().filter { !ids.contains($0.id) })
      if outcome == .unknownRoute { isStopped = true }
      // A report that arrived while the request was out.
      send()
    case .notAllowed:
      isStopped = true
    case .unsent:
      break
    }
  }

  private static func post(_ body: Data, with client: OrbisClient) async -> Outcome {
    guard let status = try? await client.uploadAppMetrics(body) else { return .unsent }
    switch status {
    case 200: return .delivered
    case 401, 403: return .notAllowed
    case 404: return .unknownRoute
    case 408, 429, 502, 503, 504: return .unsent
    default: return .refused
    }
  }

  private func kept() -> [AppMetricsReport] {
    (try? Data(contentsOf: file)).flatMap { AppMetricsUpload($0) }?.reports ?? []
  }

  private func keep(_ reports: [AppMetricsReport]) {
    guard !reports.isEmpty, let data = try? AppMetricsUpload(reports).encoded() else {
      try? FileManager.default.removeItem(at: directory)
      return
    }
    // A write that fails, as on a full disk, loses the report and nothing else.
    try? data.writeOutsideBackups(to: file)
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
