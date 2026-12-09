import Foundation
import os

/// Where Drive requests get their bearer token. `GoogleSignIn` is the real one.
public protocol DriveAccessTokens: Sendable {
  /// A token that's good now. With `forceRefresh`, one Google has just refused is replaced even
  /// if its clock says it's still good. Throws `DriveProblem.signedOut` when there's no way to
  /// get one without the user.
  func accessToken(forceRefresh: Bool) async throws -> String
}

/// Sends one request to Google with a token, and decides what each kind of failure means: a
/// refused token is replaced once, rate limits, Google's own errors and transient transport drops
/// are waited out with a growing pause, and everything else is a `DriveProblem`.
struct DriveTransport: Sendable {
  struct Reply {
    var data: Data
    var status: Int
    var headers: HTTPURLResponse
  }

  /// How `send` handles a request that never got an HTTP reply (timeout, dropped connection,
  /// brief offline on wake).
  enum TransportRetry: Sendable {
    /// Let the caller handle it (a resumable chunk or multipart upload checks what Drive kept
    /// instead of resending blind).
    case none
    /// Retry transient connection errors; fail fast when macOS reports no internet.
    case transient
    /// Retry transient connection errors and brief offline gaps (such as Wi-Fi reconnecting after
    /// wake), still failing fast on permanent URLSession errors (TLS trust, bad URL).
    case includingOffline
  }

  /// Internal wrapper carrying the raw transport error when a caller handles transport retries
  /// itself (`transportRetry == .none`).
  struct TransportDrop: Error {
    var underlying: any Error
  }

  /// Internal wrapper marking a `DriveProblem.unreachable` that came from token acquisition, so
  /// outer upload retry loops don't multiply `GoogleSignIn`'s own retry ladder.
  struct TokenUnreachable: Error {}

  static let maxRetries = 8
  static let maxTransportRetries = 5
  static let longestPause = 64
  private static let logger = Logger(subsystem: "app.fishball.dirbuff", category: "drive")

  private static let transientErrorCodes: Set<URLError.Code> = [
    .timedOut, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
    .secureConnectionFailed, .badServerResponse, .cannotParseResponse, .zeroByteResource,
    .resourceUnavailable,
  ]

  private static let offlineErrorCodes: Set<URLError.Code> = [
    .notConnectedToInternet, .internationalRoamingOff, .dataNotAllowed,
  ]

  var session: URLSession
  var tokens: any DriveAccessTokens
  var pause: @Sendable (Duration) async throws -> Void

  /// Whether `error` is a transient network drop worth retrying on an online Mac.
  static func isTransientTransportError(_ error: any Error) -> Bool {
    guard let urlError = error as? URLError else { return false }
    return transientErrorCodes.contains(urlError.code)
  }

  /// Whether `error` is eligible for retry under `policy`.
  static func shouldRetry(_ error: any Error, policy: TransportRetry) -> Bool {
    guard let urlError = error as? URLError else { return false }
    switch policy {
    case .none: return false
    case .transient: return transientErrorCodes.contains(urlError.code)
    case .includingOffline:
      return transientErrorCodes.contains(urlError.code)
        || offlineErrorCodes.contains(urlError.code)
    }
  }

  /// 2ⁿ seconds for the nth retry, at most 64, and up to a second more so many clients
  /// that failed together don't come back together.
  static func backoff(retry: Int) -> Duration {
    .seconds(min(longestPause, 1 << retry)) + .milliseconds(Int.random(in: 0..<1000))
  }

  /// The reply to `request`, once it's a success or one of the `passing` statuses. A redirect is
  /// followed unless `followsRedirects` is false (a resumable upload's 308 means "go on", not
  /// "go elsewhere").
  func send(
    _ request: URLRequest, passing extra: Set<Int> = [], followsRedirects: Bool = true,
    transportRetry: TransportRetry = .transient
  ) async throws -> Reply {
    do {
      return try await sendForUpload(
        request, passing: extra, followsRedirects: followsRedirects,
        transportRetry: transportRetry,
        retriesTokenOffline: transportRetry == .includingOffline)
    } catch is TransportDrop, is TokenUnreachable {
      throw DriveProblem.unreachable
    }
  }

  /// Underlying send for upload helpers that inspect `TransportDrop` (to check whether Drive
  /// committed before resending) and `TokenUnreachable` (to avoid multiplying token retries).
  func sendForUpload(
    _ request: URLRequest, passing extra: Set<Int> = [], followsRedirects: Bool = true,
    transportRetry: TransportRetry, retriesTokenOffline: Bool
  ) async throws -> Reply {
    var request = request
    var retries = 0
    var transportRetries = 0
    var hasRefreshedToken = false
    var rejectedToken: String?
    while true {
      let token = try await acquireToken(
        rejectedToken: rejectedToken, retriesOffline: retriesTokenOffline)
      rejectedToken = nil
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      let reply: Reply
      do {
        reply = try await perform(request, followsRedirects: followsRedirects)
      } catch let transportError {
        try Task.checkCancellation()
        if transportRetry == .none {
          throw TransportDrop(underlying: transportError)
        }
        let nsError = transportError as NSError
        guard Self.shouldRetry(transportError, policy: transportRetry),
          transportRetries < Self.maxTransportRetries
        else {
          Self.logger.error(
            "Drive request failed: \(nsError.domain, privacy: .public) \(nsError.code) after \(transportRetries) transport retries"
          )
          throw DriveProblem.unreachable
        }
        transportRetries += 1
        Self.logger.info(
          "Drive transport drop (\(nsError.domain, privacy: .public) \(nsError.code)), retrying \(transportRetries)/\(Self.maxTransportRetries)"
        )
        try await pause(Self.backoff(retry: transportRetries - 1))
        continue
      }

      if (200..<300).contains(reply.status) || extra.contains(reply.status) { return reply }
      if reply.status == 401 {
        guard !hasRefreshedToken else { throw DriveProblem.signedOut }
        hasRefreshedToken = true
        rejectedToken = token
        continue
      }
      if let problem = DriveProblem.classify(status: reply.status, data: reply.data) {
        throw problem
      }
      guard retries < Self.maxRetries else {
        Self.logger.error("Drive request failed with HTTP \(reply.status) after \(retries) retries")
        throw reply.status >= 500 ? DriveProblem.unreachable : DriveProblem.rateLimited
      }
      try await pause(Self.backoff(retry: retries))
      retries += 1
    }
  }

  private func acquireToken(rejectedToken: String?, retriesOffline: Bool) async throws -> String {
    let forceRefresh = rejectedToken != nil
    do {
      if let signIn = tokens as? GoogleSignIn {
        return try await signIn.accessToken(
          forceRefresh: forceRefresh, rejectedToken: rejectedToken,
          transportRetry: retriesOffline ? .includingOffline : .transient)
      }
      return try await tokens.accessToken(forceRefresh: forceRefresh)
    } catch DriveProblem.unreachable {
      throw TokenUnreachable()
    }
  }

  private func perform(_ request: URLRequest, followsRedirects: Bool) async throws -> Reply {
    let (data, response) = try await session.data(
      for: request, delegate: followsRedirects ? nil : StopsAtRedirects())
    guard let http = response as? HTTPURLResponse else {
      throw URLError(.badServerResponse)
    }
    return Reply(data: data, status: http.statusCode, headers: http)
  }
}

private final class StopsAtRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}
