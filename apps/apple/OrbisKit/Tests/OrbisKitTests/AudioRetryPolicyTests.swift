import Foundation
import Testing

@testable import OrbisKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

@Suite struct AudioRetryPolicyTests {
  @Test func retriesConnectionErrorsButNotBadURLsOrCancellation() {
    let retryable: [URLError.Code] = [
      .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
      .notConnectedToInternet, .internationalRoamingOff, .dataNotAllowed, .callIsActive,
      .resourceUnavailable, .secureConnectionFailed, .cannotLoadFromNetwork, .badServerResponse,
      .cannotParseResponse,
    ]
    for code in retryable {
      let error = AudioRangeError(domain: NSURLErrorDomain, code: code.rawValue, message: "")
      #expect(AudioRetryPolicy.isRetryable(error), "\(code)")
    }
    for code in [URLError.Code.cancelled, .badURL, .unsupportedURL] {
      let error = AudioRangeError(domain: NSURLErrorDomain, code: code.rawValue, message: "")
      #expect(!AudioRetryPolicy.isRetryable(error), "\(code)")
    }
    #expect(!AudioRetryPolicy.isRetryable(domain: "AudioRangeFetcher", code: 1))
    #expect(
      AudioRetryPolicy.isRetryable(
        AudioRangeError(domain: NSURLErrorDomain, code: -99999, message: "")))
  }

  @Test func retriesOnlyTransientStatuses() {
    for code in [408, 429, 502, 503, 504] {
      #expect(AudioRetryPolicy.shouldRetry(statusCode: code), "\(code)")
    }
    for code in [200, 206, 301, 400, 401, 403, 404, 416, 500, 501, 505] {
      #expect(!AudioRetryPolicy.shouldRetry(statusCode: code), "\(code)")
    }
  }

  @Test func backoffStartsAtOneSecondAndCapsAtFive() {
    #expect(
      [0, 1, 2, 3, 4, 9].map(AudioRetryPolicy.backoffDelay(attempt:)) == [1, 2, 4, 5, 5, 5])
  }

  @Test func earlyEndGetsThreeRetriesThenDirectFallback() {
    #expect(AudioRetryPolicy.shouldRetryEarlyEnd(after: 0))
    #expect(AudioRetryPolicy.shouldRetryEarlyEnd(after: 1))
    #expect(AudioRetryPolicy.shouldRetryEarlyEnd(after: 2))
    #expect(!AudioRetryPolicy.shouldRetryEarlyEnd(after: 3))
  }
}
