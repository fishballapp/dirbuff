import Darwin
import Foundation

/// Default locations and length validation for DirBuff's local CLI socket and instance lock.
public enum CLISocketPath {
  public static let environmentVariable = "DIRBUFF_SOCKET"

  /// `sockaddr_un.sun_path` holds 104 bytes including the trailing NUL on macOS.
  public static var maxPathUTF8Bytes: Int {
    MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
  }

  public static var defaultDirectoryURL: URL {
    URL.applicationSupportDirectory.appendingPathComponent("DirBuff", isDirectory: true)
  }

  public static var defaultSocketURL: URL {
    defaultDirectoryURL.appendingPathComponent("cli.sock")
  }

  public static var defaultLockURL: URL {
    defaultDirectoryURL.appendingPathComponent("app.lock")
  }

  /// Resolves the socket path from an explicit `--socket`, `DIRBUFF_SOCKET`, or default.
  public static func resolve(
    explicit: String? = nil, environment: [String: String] = ProcessInfo.processInfo.environment
  )
    throws -> String
  {
    let raw = explicit ?? environment[environmentVariable] ?? defaultSocketURL.path
    let expanded = CLIPath.expandLexical(raw)
    guard expanded.utf8.count <= maxPathUTF8Bytes else {
      throw CLIErrorPayload(
        code: .ipcUnavailable,
        message:
          "The DirBuff CLI socket path is too long (\(expanded.utf8.count) bytes; macOS allows at most \(maxPathUTF8Bytes)).",
        hint: "Set \(environmentVariable) or pass --socket with a shorter path.")
    }
    return expanded
  }
}

/// Lexical path expansion that never touches the filesystem (so a CLI process does not trigger
/// macOS TCC privacy prompts when normalizing paths for `DirBuff.app`).
public enum CLIPath {
  public static func expandLexical(
    _ raw: String,
    homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
    currentDirectory: String = FileManager.default.currentDirectoryPath
  ) -> String {
    let trimmed = raw
    guard !trimmed.isEmpty else { return trimmed }
    if trimmed == "~" { return normalizeLexical(homeDirectory) }
    if trimmed.hasPrefix("~/") {
      return normalizeLexical(joinPath(homeDirectory, String(trimmed.dropFirst(2))))
    }
    if trimmed.hasPrefix("/") {
      return normalizeLexical(trimmed)
    }
    return normalizeLexical(joinPath(currentDirectory, trimmed))
  }

  private static func joinPath(_ base: String, _ suffix: String) -> String {
    if base == "/" { return "/\(suffix)" }
    return base.hasSuffix("/") ? base + suffix : base + "/" + suffix
  }

  /// Collapses `.` and `..` segments lexically without resolving symlinks or touching disk.
  public static func normalizeLexical(_ path: String) -> String {
    var stack: [Substring] = []
    for part in path.split(separator: "/", omittingEmptySubsequences: true) {
      if part == "." { continue }
      if part == ".." {
        if !stack.isEmpty { stack.removeLast() }
      } else {
        stack.append(part)
      }
    }
    return "/" + stack.joined(separator: "/")
  }
}

/// Process-lifetime exclusive `flock` guarding single-instance ownership of DirBuff's store and
/// CLI socket. Uses `O_CLOEXEC` so child processes such as `restic` never inherit the lock.
public final class CLIInstanceLock: @unchecked Sendable {
  public enum Acquisition: Sendable {
    case acquired(CLIInstanceLock)
    case alreadyRunning
    case unavailable(Int32)
  }

  private let lock = NSLock()
  private var descriptor: Int32

  private init(descriptor: Int32) {
    self.descriptor = descriptor
  }

  deinit {
    release()
  }

  /// Acquires an exclusive non-blocking flock at `url`, retrying briefly to cover Sparkle
  /// relaunch overlap while the outgoing instance finishes exiting.
  public static func acquire(
    at url: URL = CLISocketPath.defaultLockURL,
    retryFor: TimeInterval = 2.5,
    pollInterval: TimeInterval = 0.05
  ) -> Acquisition {
    let directory = url.deletingLastPathComponent()
    do {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    } catch {
      return .unavailable(errno)
    }
    let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return .unavailable(errno) }
    let deadline = Date().addingTimeInterval(max(0, retryFor))
    while true {
      if flock(fd, LOCK_EX | LOCK_NB) == 0 {
        return .acquired(CLIInstanceLock(descriptor: fd))
      }
      let err = errno
      if err != EWOULDBLOCK && err != EAGAIN {
        Darwin.close(fd)
        return .unavailable(err)
      }
      if Date() >= deadline {
        Darwin.close(fd)
        return .alreadyRunning
      }
      Thread.sleep(forTimeInterval: pollInterval)
    }
  }

  public func release() {
    let fd: Int32 = lock.withLock {
      let current = descriptor
      descriptor = -1
      return current
    }
    guard fd >= 0 else { return }
    _ = flock(fd, LOCK_UN)
    Darwin.close(fd)
  }
}

/// Low-level framing over a Unix domain socket: one newline-terminated UTF-8 JSON line per
/// direction, written with `MSG_NOSIGNAL` (never SIGPIPE) and bounded to `maxFrameBytes`.
enum CLISocketFraming {
  enum FramingError: Error, Sendable {
    case tooLarge
    case eof
    case posix(Int32)
  }

  static func writeLine(_ data: Data, to fd: Int32) throws {
    var payload = data
    payload.append(0x0A)
    try payload.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      var written = 0
      while written < payload.count {
        let sent = Darwin.send(fd, base + written, payload.count - written, MSG_NOSIGNAL)
        if sent > 0 {
          written += sent
          continue
        }
        if sent < 0 && errno == EINTR { continue }
        throw FramingError.posix(sent < 0 ? errno : EPIPE)
      }
    }
  }

  static func readLine(from fd: Int32, maxBytes: Int = CLIProtocol.maxFrameBytes) throws -> Data {
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = Darwin.recv(fd, &chunk, chunk.count, 0)
      if count > 0 {
        if let newlineIndex = chunk.prefix(count).firstIndex(of: 0x0A) {
          guard buffer.count + newlineIndex <= maxBytes else { throw FramingError.tooLarge }
          buffer.append(contentsOf: chunk.prefix(newlineIndex))
          return buffer
        }
        guard buffer.count + count <= maxBytes else { throw FramingError.tooLarge }
        buffer.append(contentsOf: chunk.prefix(count))
        continue
      }
      if count == 0 {
        if !buffer.isEmpty { return buffer }
        throw FramingError.eof
      }
      if errno == EINTR { continue }
      throw FramingError.posix(errno)
    }
  }

  static func setTimeouts(on fd: Int32, seconds: Double) {
    let finite = seconds.isFinite ? seconds : CLIProtocol.maxWaitSeconds
    let clamped = min(max(0.1, finite), CLIProtocol.maxWaitSeconds)
    let whole = Int(clamped)
    let micros = Int32((clamped - Double(whole)) * 1_000_000)
    var tv = timeval(tv_sec: whole, tv_usec: micros)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
  }

  static func makeUnixAddress(path: String) throws -> sockaddr_un {
    var address = sockaddr_un()
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    guard path.utf8.count < capacity else { throw POSIXError(.ENAMETOOLONG) }
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
      raw.copyBytes(from: path.utf8)
    }
    return address
  }
}

/// Off-MainActor Unix domain socket IPC server owned by `DirBuff.app`.
///
/// Enforces:
/// - `0700` parent directory (when created) and `0600` socket permissions
/// - `getpeereid` same-UID check on every accepted connection
/// - bounded request size (`CLIProtocol.maxFrameBytes`) and concurrent connections
/// - `MSG_NOSIGNAL` writes (no `SIGPIPE`)
/// - stale socket probe before `unlink()`
public final class CLISocketServer: @unchecked Sendable {
  public typealias RequestHandler = @Sendable (CLIRequest) async -> CLIResponse

  public let path: String
  public let maxConcurrentConnections: Int
  private let socketFD: Int32
  private let boundInode: UInt64?
  private let source: DispatchSourceRead
  private let ioQueue = DispatchQueue(
    label: "app.fishball.dirbuff.cli-ipc", qos: .userInitiated, attributes: .concurrent)
  private let handler: RequestHandler
  private let lock = NSLock()
  private var openConnections: Set<Int32> = []
  private var isStopped = false

  public init(
    path: String,
    maxConcurrentConnections: Int = 32,
    handler: @escaping RequestHandler
  ) throws {
    self.path = path
    self.maxConcurrentConnections = max(1, maxConcurrentConnections)
    self.handler = handler

    let parentDir = URL(fileURLWithPath: path).deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: parentDir, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    var parentStat = stat()
    if stat(parentDir.path, &parentStat) == 0, parentStat.st_uid == geteuid() {
      _ = chmod(parentDir.path, 0o700)
    }

    var existingStat = stat()
    if lstat(path, &existingStat) == 0 {
      // Never unlink a regular file, symlink, directory, or entry owned by another user.
      guard (existingStat.st_mode & S_IFMT) == S_IFSOCK, existingStat.st_uid == geteuid() else {
        throw POSIXError(.EEXIST)
      }
      switch Self.probeSocket(at: path) {
      case .stale:
        _ = unlink(path)
      case .listening:
        throw POSIXError(.EADDRINUSE)
      case .error(let err):
        throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EADDRINUSE)
      }
    }

    var address = try CLISocketFraming.makeUnixAddress(path: path)
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    let isBound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
      }
    }
    guard isBound, chmod(path, 0o600) == 0, Darwin.listen(fd, 32) == 0 else {
      let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      Darwin.close(fd)
      // Only unlink if bind() actually created this socket.
      if isBound { _ = unlink(path) }
      throw err
    }

    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

    var st = stat()
    boundInode = lstat(path, &st) == 0 ? st.st_ino : nil
    socketFD = fd

    let acceptQueue = DispatchQueue(label: "app.fishball.dirbuff.cli-accept", qos: .userInitiated)
    source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
    source.setEventHandler { [weak self] in self?.acceptWaiting() }
    let socketPath = path
    let expectedInode = boundInode
    source.setCancelHandler {
      Darwin.close(fd)
      var current = stat()
      if let expectedInode, lstat(socketPath, &current) == 0, current.st_ino == expectedInode {
        _ = unlink(socketPath)
      } else if expectedInode == nil {
        _ = unlink(socketPath)
      }
    }
    source.resume()
  }

  deinit {
    stop()
  }

  public func stop() {
    let toShutdown: [Int32] = lock.withLock {
      guard !isStopped else { return [] }
      isStopped = true
      return Array(openConnections)
    }
    for conn in toShutdown {
      _ = shutdown(conn, SHUT_RDWR)
    }
    source.cancel()
  }

  private enum SocketProbeResult {
    case listening
    case stale
    case error(Int32)
  }

  private static func probeSocket(at path: String) -> SocketProbeResult {
    guard var address = try? CLISocketFraming.makeUnixAddress(path: path) else {
      return .error(ENAMETOOLONG)
    }
    let probe = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard probe >= 0 else { return .error(errno) }
    defer { Darwin.close(probe) }
    CLISocketFraming.setTimeouts(on: probe, seconds: 0.5)
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    if result == 0 { return .listening }
    let err = errno
    if err == ECONNREFUSED || err == ENOENT { return .stale }
    if err == EAGAIN || err == EINPROGRESS { return .listening }
    return .error(err)
  }

  private func acceptWaiting() {
    while true {
      let connection = Darwin.accept(socketFD, nil, nil)
      guard connection >= 0 else { return }
      _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
      _ = fcntl(connection, F_SETFL, fcntl(connection, F_GETFL) & ~O_NONBLOCK)

      var peerUID: uid_t = 0
      var peerGID: gid_t = 0
      guard getpeereid(connection, &peerUID, &peerGID) == 0, peerUID == geteuid() else {
        Darwin.close(connection)
        continue
      }

      enum Admission { case admitted, busy, stopped }
      let admission: Admission = lock.withLock {
        guard !isStopped else { return .stopped }
        guard openConnections.count < maxConcurrentConnections else { return .busy }
        openConnections.insert(connection)
        return .admitted
      }
      switch admission {
      case .stopped:
        Darwin.close(connection)
        continue
      case .busy:
        ioQueue.async {
          defer { Darwin.close(connection) }
          CLISocketFraming.setTimeouts(on: connection, seconds: 2)
          let busy = CLIResponse.failure(
            CLIErrorPayload(
              code: .appBusy,
              message: "DirBuff is handling too many CLI requests right now.",
              hint: "Retry in a moment."))
          if let data = try? CLICoding.encoder().encode(busy) {
            try? CLISocketFraming.writeLine(data, to: connection)
          }
        }
        continue
      case .admitted:
        ioQueue.async { [self] in
          handleConnection(connection)
        }
      }
    }
  }

  private func handleConnection(_ connection: Int32) {
    // Bound initial request read so an idle client can't pin a slot forever.
    CLISocketFraming.setTimeouts(on: connection, seconds: 10)
    let requestResult: Result<CLIRequest, CLIErrorPayload>
    do {
      let line = try CLISocketFraming.readLine(from: connection)
      let decoded = try CLICoding.decoder().decode(CLIRequest.self, from: line)
      requestResult = .success(decoded)
    } catch CLISocketFraming.FramingError.tooLarge {
      requestResult = .failure(
        CLIErrorPayload(
          code: .invalidArguments,
          message: "CLI request exceeded the maximum size (\(CLIProtocol.maxFrameBytes) bytes)."))
    } catch CLISocketFraming.FramingError.eof {
      closeConnection(connection)
      return
    } catch {
      requestResult = .failure(
        CLIErrorPayload(
          code: .invalidArguments,
          message: "Malformed CLI request: \(error.localizedDescription)"))
    }

    switch requestResult {
    case .failure(let errorPayload):
      sendAndClose(CLIResponse.failure(errorPayload), connection: connection)
    case .success(let request):
      Task { [self] in
        let response: CLIResponse
        if request.protocolVersion != CLIProtocol.version {
          response = CLIResponse.failure(
            CLIErrorPayload(
              code: .protocolMismatch,
              message:
                "CLI protocol version \(request.protocolVersion) does not match DirBuff.app protocol version \(CLIProtocol.version).",
              hint: "Quit and reopen DirBuff.app, or use the CLI bundled inside the running app."))
        } else {
          response = await handler(request)
        }
        ioQueue.async { [self] in
          sendAndClose(response, connection: connection)
        }
      }
    }
  }

  private func sendAndClose(_ response: CLIResponse, connection: Int32) {
    defer { closeConnection(connection) }
    CLISocketFraming.setTimeouts(on: connection, seconds: 10)
    guard let data = try? CLICoding.encoder().encode(response) else { return }
    if data.count + 1 > CLIProtocol.maxResponseFrameBytes {
      let oversized = CLIResponse.failure(
        CLIErrorPayload(
          code: .operationFailed,
          message:
            "CLI response exceeded the maximum size (\(CLIProtocol.maxResponseFrameBytes) bytes).",
          hint: "Narrow the query (for example with --limit or a more specific folder/path)."),
        appVersion: response.appVersion)
      if let fallback = try? CLICoding.encoder().encode(oversized) {
        try? CLISocketFraming.writeLine(fallback, to: connection)
      }
      return
    }
    try? CLISocketFraming.writeLine(data, to: connection)
  }

  private func closeConnection(_ connection: Int32) {
    _ = lock.withLock { openConnections.remove(connection) }
    Darwin.close(connection)
  }
}

/// Transport abstraction so CLI runner tests can talk to either a real Unix socket or an
/// in-memory mock transport.
public protocol CLITransport: Sendable {
  func send(_ request: CLIRequest, timeoutSeconds: Double) async throws -> CLIResponse
}

/// Unix domain socket IPC client used by the `dirbuff` executable.
public struct CLISocketClient: CLITransport {
  public let socketPath: String
  public let appInspector: @Sendable () -> RunningDirBuffInfo?

  public init(
    socketPath: String,
    appInspector: @escaping @Sendable () -> RunningDirBuffInfo? = DirBuffProcessLocator
      .findRunningApp
  ) {
    self.socketPath = socketPath
    self.appInspector = appInspector
  }

  public func send(_ request: CLIRequest, timeoutSeconds: Double) async throws -> CLIResponse {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let response = try sendBlocking(request, timeoutSeconds: timeoutSeconds)
          continuation.resume(returning: response)
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  private func sendBlocking(_ request: CLIRequest, timeoutSeconds: Double) throws -> CLIResponse {
    var address = try CLISocketFraming.makeUnixAddress(path: socketPath)
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw CLIErrorPayload(
        code: .ipcUnavailable, message: "Could not open local socket (errno \(errno)).")
    }
    defer { Darwin.close(fd) }
    CLISocketFraming.setTimeouts(on: fd, seconds: timeoutSeconds)

    let connectResult = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    if connectResult != 0 {
      throw classifyConnectFailure(errno)
    }

    let requestData = try CLICoding.encoder().encode(request)
    do {
      try CLISocketFraming.writeLine(requestData, to: fd)
      let responseLine = try CLISocketFraming.readLine(
        from: fd, maxBytes: CLIProtocol.maxResponseFrameBytes)
      return try CLICoding.decoder().decode(CLIResponse.self, from: responseLine)
    } catch CLISocketFraming.FramingError.posix(let err) where err == EAGAIN || err == EWOULDBLOCK {
      throw CLIErrorPayload(
        code: .timeout,
        message: "Timed out waiting for DirBuff.app to reply after \(Int(timeoutSeconds)) seconds.",
        hint: "If this started a background job, run 'dirbuff job list' or 'dirbuff status'.")
    } catch CLISocketFraming.FramingError.eof {
      throw CLIErrorPayload(
        code: .ipcUnavailable,
        message: "DirBuff.app closed the connection before replying.",
        hint: "Check 'dirbuff status' or verify DirBuff.app is still running.")
    } catch let error as CLIErrorPayload {
      throw error
    } catch {
      throw CLIErrorPayload(
        code: .ipcUnavailable,
        message: "Failed to communicate with DirBuff.app: \(error.localizedDescription)")
    }
  }

  private func classifyConnectFailure(_ err: Int32) -> CLIErrorPayload {
    if err == EPERM || err == EACCES {
      return CLIErrorPayload(
        code: .ipcBlocked,
        message: "Connection to DirBuff's local socket at \(socketPath) was denied by macOS.",
        hint:
          "An agent sandbox may be blocking Unix domain sockets. Run dirbuff outside the sandbox.")
    }
    if let running = appInspector() {
      if let protocolVersion = running.cliProtocolVersion {
        if protocolVersion != CLIProtocol.version {
          return CLIErrorPayload(
            code: .appUpgradeRequired,
            message:
              "Running DirBuff.app (\(running.version ?? "unknown")) speaks CLI protocol \(protocolVersion), expected \(CLIProtocol.version).",
            hint:
              "Quit and reopen the updated DirBuff.app, or use the CLI bundled inside \(running.bundlePath)."
          )
        }
        return CLIErrorPayload(
          code: .ipcUnavailable,
          message:
            "DirBuff.app is running at \(running.bundlePath), but its CLI socket at \(socketPath) is unavailable.",
          hint:
            "DirBuff may still be starting or showing a startup alert. Wait a moment or check DirBuff.app."
        )
      }
      return CLIErrorPayload(
        code: .appUpgradeRequired,
        message:
          "The running DirBuff.app (\(running.version ?? "older build")) does not support the CLI.",
        hint: "Update and reopen DirBuff.app, then try again.")
    }
    return CLIErrorPayload(
      code: .appNotRunning,
      message: "DirBuff.app is not running.",
      hint:
        "Start DirBuff explicitly with 'dirbuff app start' (note: starting DirBuff resumes scheduled clean-ups and due backups).",
      next: ["dirbuff", "app", "start"])
  }
}

/// Metadata about a running `DirBuff.app` discovered without AppKit or WindowServer access.
public struct RunningDirBuffInfo: Sendable, Equatable {
  public var pid: pid_t
  public var bundlePath: String
  public var version: String?
  public var cliProtocolVersion: Int?

  public init(pid: pid_t, bundlePath: String, version: String?, cliProtocolVersion: Int?) {
    self.pid = pid
    self.bundlePath = bundlePath
    self.version = version
    self.cliProtocolVersion = cliProtocolVersion
  }
}

/// Discovers running `DirBuff.app` instances and the enclosing app bundle using `libproc` and
/// `_NSGetExecutablePath` (no AppKit dependency, safe over SSH).
public enum DirBuffProcessLocator {
  public static let bundleIdentifier = "app.fishball.dirbuff"

  /// Resolves the actual binary path via `_NSGetExecutablePath` + `realpath`.
  public static func resolvedExecutablePath() -> String? {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    guard size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
    let raw = decodeNullTerminatedUTF8(buffer)
    guard let resolved = realpath(raw, nil) else { return raw }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  /// Walks up from `.../DirBuff.app/Contents/Helpers/dirbuff` to `.../DirBuff.app`.
  public static func enclosingAppBundlePath(
    forExecutable executablePath: String? = resolvedExecutablePath()
  )
    -> String?
  {
    guard let executablePath else { return nil }
    let url = URL(fileURLWithPath: executablePath)
    let helpers = url.deletingLastPathComponent()
    let contents = helpers.deletingLastPathComponent()
    let bundle = contents.deletingLastPathComponent()
    guard helpers.lastPathComponent == "Helpers",
      contents.lastPathComponent == "Contents",
      bundle.pathExtension == "app"
    else { return nil }
    return bundle.path
  }

  /// Inspects processes running for this user to find a live `DirBuff.app` bundle without
  /// touching WindowServer or triggering `applicationShouldHandleReopen`.
  public static func findRunningApp() -> RunningDirBuffInfo? {
    let byteCount = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
    guard byteCount > 0 else { return nil }
    let count = Int(byteCount) / MemoryLayout<pid_t>.size
    var pids = [pid_t](repeating: 0, count: count)
    let filled = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, byteCount)
    guard filled > 0 else { return nil }
    let actualCount = Int(filled) / MemoryLayout<pid_t>.size
    var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    for pid in pids.prefix(actualCount) where pid > 0 {
      let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
      guard length > 0 else { continue }
      let path = decodeNullTerminatedUTF8(pathBuffer)
      guard path.hasSuffix("/Contents/MacOS/DirBuff") else { continue }
      let bundleURL = URL(fileURLWithPath: path)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
      let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
      guard let plist = NSDictionary(contentsOf: plistURL),
        (plist["CFBundleIdentifier"] as? String) == bundleIdentifier
      else { continue }
      let version = plist["CFBundleShortVersionString"] as? String
      let protocolVersion = plist["DirBuffCLIProtocolVersion"] as? Int
      return RunningDirBuffInfo(
        pid: pid, bundlePath: bundleURL.path, version: version,
        cliProtocolVersion: protocolVersion)
    }
    return nil
  }

  private static func decodeNullTerminatedUTF8(_ buffer: [CChar]) -> String {
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
  }

  /// Finds the best `DirBuff.app` to launch for `dirbuff app start`.
  public static func locateAppBundle() -> String? {
    if let enclosing = enclosingAppBundlePath(),
      FileManager.default.fileExists(atPath: enclosing)
    {
      return enclosing
    }
    let candidates = [
      "/Applications/DirBuff.app",
      FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Applications/DirBuff.app").path,
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0) }
  }
}
