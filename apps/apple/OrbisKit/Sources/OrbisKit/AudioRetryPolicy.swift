import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// The audio cache loader's retry rules, kept without AVFoundation so Linux tests cover them.
public enum AudioRetryPolicy {
  public static let maximumEarlyEndRetries = 3
  public static let maximumBackoffSeconds: TimeInterval = 5

  /// A transport failure in our fetch path. Every URL loading system error is a connection
  /// fault except a malformed or unsupported URL and our own cancellation.
  public static func isRetryable(_ error: AudioRangeError) -> Bool {
    isRetryable(domain: error.domain, code: error.code)
  }

  public static func isRetryable(domain: String, code: Int) -> Bool {
    guard domain == NSURLErrorDomain else { return false }
    switch URLError.Code(rawValue: code) {
    case .cancelled, .badURL, .unsupportedURL:
      return false
    default:
      return true
    }
  }

  /// Whether a server status is worth retrying while the loader waits for the network to return.
  /// A 500 is an answer from the service, not a lost connection; it falls back to the direct URL
  /// like a 403 or 404 does.
  public static func shouldRetry(statusCode: Int) -> Bool {
    switch statusCode {
    case 408, 429, 502, 503, 504: true
    default: false
    }
  }

  /// Exponential backoff capped at five seconds, because a satisfied network path may not notify
  /// the loader when a weak signal returns.
  public static func backoffDelay(attempt: Int) -> TimeInterval {
    min(maximumBackoffSeconds, pow(2, Double(max(0, attempt))))
  }

  /// A body that ends without a transport error is retried three times, then treated as a bad
  /// response and sent to the direct URL.
  public static func shouldRetryEarlyEnd(after retries: Int) -> Bool {
    retries < maximumEarlyEndRetries
  }
}
