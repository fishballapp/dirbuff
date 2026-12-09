import Foundation

/// The two ways a file reaches Drive. A small one goes in a single multipart request over the
/// small-upload lane pool. A large one goes through a resumable session in chunks over the bulk
/// pack pool; a chunk that gets no answer, or Google's own error, is not guessed at: the session
/// is asked how much it has.
extension DriveClient {
  /// How many times in a row a session may fail to answer before the upload is given up.
  static let maxSilentFailures = 5
  /// How many times a session that expired may be replaced by a fresh one.
  static let maxSessions = 3

  // MARK: Multipart

  /// Sends a small file in one multipart request. If a reply is lost (transport drop or 5xx),
  /// Drive may still have stored the file; before resending, asks the folder whether a copy with
  /// the same name and matching checksum already landed, so a lost reply never creates a second
  /// copy (which for a restic lock would survive cleanup until the next listing).
  func uploadInOneRequest(_ data: Data, _ metadata: FileMetadata, over transport: DriveTransport)
    async throws -> DriveItem
  {
    let boundary = "dirbuff-\(UUID().uuidString)"
    var body = Data()
    body.append(Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
    body.append(try JSONEncoder().encode(metadata))
    body.append(Data("\r\n--\(boundary)\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
    body.append(data)
    body.append(Data("\r\n--\(boundary)--".utf8))

    var request = try Self.uploadRequest(.post, query: ["uploadType": "multipart"])
    request.httpBody = body
    request.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

    var needsLookup = false
    var transportRetries = 0
    var googleRetries = 0
    while true {
      if needsLookup, let folder = metadata.parents?.first {
        let lookup = try Self.request(
          .get, "files",
          query: [
            "q":
              "'\(Self.escaped(folder.rawValue))' in parents and name = '\(Self.escaped(metadata.name))' and trashed = false",
            "pageSize": "10",
            "fields": "files(\(DriveItem.fields))",
          ])
        let lookupReply: DriveTransport.Reply
        do {
          lookupReply = try await transport.sendForUpload(
            lookup, passing: Self.serverErrors, transportRetry: .none, retriesTokenOffline: true)
        } catch let drop as DriveTransport.TransportDrop {
          guard DriveTransport.shouldRetry(drop.underlying, policy: .includingOffline),
            transportRetries < DriveTransport.maxTransportRetries
          else { throw DriveProblem.unreachable }
          try await transport.pause(DriveTransport.backoff(retry: transportRetries))
          transportRetries += 1
          continue
        }
        if Self.serverErrors.contains(lookupReply.status) {
          guard googleRetries < DriveTransport.maxRetries else { throw DriveProblem.unreachable }
          try await transport.pause(DriveTransport.backoff(retry: googleRetries))
          googleRetries += 1
          continue
        }
        let page = try Self.decode(DrivePage.self, from: lookupReply)
        if let stored = page.items.first(where: {
          !$0.isFolder && Self.checksumMatches($0, holds: data)
        }) {
          return stored
        }
        needsLookup = false
      }

      let reply: DriveTransport.Reply
      do {
        reply = try await transport.sendForUpload(
          request, passing: Self.serverErrors, transportRetry: .none, retriesTokenOffline: true)
      } catch let drop as DriveTransport.TransportDrop {
        guard DriveTransport.shouldRetry(drop.underlying, policy: .includingOffline),
          transportRetries < DriveTransport.maxTransportRetries
        else { throw DriveProblem.unreachable }
        try await transport.pause(DriveTransport.backoff(retry: transportRetries))
        transportRetries += 1
        needsLookup = true
        continue
      }
      if Self.serverErrors.contains(reply.status) {
        guard googleRetries < DriveTransport.maxRetries else { throw DriveProblem.unreachable }
        try await transport.pause(DriveTransport.backoff(retry: googleRetries))
        googleRetries += 1
        needsLookup = true
        continue
      }
      return try Self.decode(DriveItem.self, from: reply)
    }
  }

  private static let serverErrors = Set(500...599)

  // MARK: Resumable

  func uploadInChunks(_ data: Data, _ metadata: FileMetadata, over transport: DriveTransport)
    async throws -> DriveItem
  {
    for _ in 0..<Self.maxSessions {
      let session = try await startSession(for: data.count, metadata, over: transport)
      if let stored = try await transfer(data, to: session, over: transport) { return stored }
    }
    throw DriveProblem.unreachable
  }

  private func startSession(
    for size: Int, _ metadata: FileMetadata, over transport: DriveTransport
  ) async throws -> URL {
    var request = try Self.uploadRequest(.post, query: ["uploadType": "resumable"])
    request.httpBody = try JSONEncoder().encode(metadata)
    request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
    request.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
    request.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
    let reply = try await transport.sendForUpload(
      request, transportRetry: .includingOffline, retriesTokenOffline: true)
    guard let location = reply.headers.value(forHTTPHeaderField: "Location").flatMap(URL.init)
    else {
      throw DriveProblem.rejected(
        status: reply.status, reason: nil, message: "Google gave no upload session")
    }
    return location
  }

  /// Sends `data` through the session. Returns the stored file, or nil when the session has
  /// expired, or reports more than was sent, and the upload has to start again.
  ///
  /// Two kinds of failure are waited out, each asking the session what it kept before sending
  /// on: Google's own errors (a 5xx) get the patience `DriveTransport` gives any request, 8
  /// retries over about 3 minutes, enough for the minute-long blips of a backup that runs for
  /// hours; no answer at all, or a session that won't finish, gets `maxSilentFailures` tries over
  /// about 30 seconds, each request having already waited out its own timeout.
  private func transfer(_ data: Data, to session: URL, over transport: DriveTransport)
    async throws -> DriveItem?
  {
    var offset = 0
    var isAsking = false
    var silentFailures = 0
    var googleErrors = 0
    /// Waits, then asks; throws once the session has failed silently too often.
    func failedSilently() async throws {
      silentFailures += 1
      guard silentFailures <= Self.maxSilentFailures else { throw DriveProblem.unreachable }
      try await transport.pause(DriveTransport.backoff(retry: silentFailures - 1))
      isAsking = true
    }

    while true {
      let reply: DriveTransport.Reply
      do {
        reply =
          isAsking
          ? try await ask(session, size: data.count, over: transport)
          : try await sendChunk(of: data, from: offset, to: session, over: transport)
      } catch let drop as DriveTransport.TransportDrop {
        guard DriveTransport.shouldRetry(drop.underlying, policy: .includingOffline) else {
          throw DriveProblem.unreachable
        }
        try await failedSilently()
        continue
      }
      switch reply.status {
      case 200, 201:
        return try Self.decode(DriveItem.self, from: reply)
      case 404:
        return nil
      case 500...599:
        // Google may have kept part of the chunk: ask, rather than send it again blind.
        guard googleErrors < DriveTransport.maxRetries else { throw DriveProblem.unreachable }
        try await transport.pause(DriveTransport.backoff(retry: googleErrors))
        googleErrors += 1
        isAsking = true
      default:
        let received = Self.bytesReceived(reply.headers)
        // More than was sent: the session isn't this upload's to trust.
        guard received <= data.count else { return nil }
        // A session that takes a whole chunk and still reports no more than before is not
        // going anywhere.
        guard received > offset || isAsking else {
          try await failedSilently()
          continue
        }
        if received > offset {
          silentFailures = 0
          googleErrors = 0
        }
        offset = received
        isAsking = false
        // Every byte kept but no file yet: ask again rather than send an empty chunk.
        if received == data.count { try await failedSilently() }
      }
    }
  }

  private func sendChunk(
    of data: Data, from offset: Int, to session: URL, over transport: DriveTransport
  ) async throws -> DriveTransport.Reply {
    let end = min(offset + uploads.chunkSize, data.count)
    var request = URLRequest(url: session)
    request.httpMethod = "PUT"
    request.httpBody = data[offset..<end]
    request.setValue(
      "bytes \(offset)-\(end - 1)/\(data.count)", forHTTPHeaderField: "Content-Range")
    return try await transport.sendForUpload(
      request, passing: Self.chunkAnswers, followsRedirects: false, transportRetry: .none,
      retriesTokenOffline: true)
  }

  /// What a chunk gets back that `transfer` decides on itself: "send more", "expired", and
  /// Google's own errors, after which the session is asked what it kept rather than the chunk
  /// sent again whole.
  private static let chunkAnswers = Set([308, 404]).union(500...599)

  /// "Where did you get to?": an empty request whose range is unknown.
  private func ask(_ session: URL, size: Int, over transport: DriveTransport) async throws
    -> DriveTransport.Reply
  {
    var request = URLRequest(url: session)
    request.httpMethod = "PUT"
    request.setValue("bytes */\(size)", forHTTPHeaderField: "Content-Range")
    return try await transport.sendForUpload(
      request, passing: [308, 404], followsRedirects: false, transportRetry: .none,
      retriesTokenOffline: true)
  }

  /// A 308's `Range: bytes=0-42` means the first 43 bytes are safe; no header means none are.
  private static func bytesReceived(_ response: HTTPURLResponse) -> Int {
    guard let last = response.value(forHTTPHeaderField: "Range")?.split(separator: "-").last,
      let lastByte = Int(last)
    else { return 0 }
    return lastByte + 1
  }

  static func uploadRequest(_ method: Method, query: [String: String]) throws -> URLRequest {
    var components = URLComponents(url: uploadAPI, resolvingAgainstBaseURL: false)
    components?.queryItems = query.merging(["fields": DriveItem.fields]) { $1 }
      .sorted { $0.key < $1.key }.map(URLQueryItem.init)
    guard let url = components?.url else {
      throw DriveProblem.rejected(status: 0, reason: nil, message: "Upload URL isn't a URL")
    }
    var request = URLRequest(url: url)
    request.httpMethod = method.rawValue
    return request
  }
}
