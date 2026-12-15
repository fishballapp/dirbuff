import Darwin
import Foundation

/// Implements commands that run locally inside the `dirbuff` binary without requiring `DirBuff.app`.
public enum OfflineCommands {
  public static func run(
    _ spec: CommandSpec,
    params: [String: JSONValue],
    socketPath: String,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) async throws -> JSONValue {
    switch spec.id {
    case "schema":
      return schemaManifest(filter: params["command"]?.arrayValue?.compactMap(\.stringValue) ?? [])
    case "guide":
      return guideDocument()
    case "cli status":
      return cliStatus(
        targetDir: params["dir"]?.stringValue, environment: environment)
    case "cli install":
      return try cliInstall(
        targetDir: params["dir"]?.stringValue, environment: environment)
    case "cli uninstall":
      return try cliUninstall(
        targetDir: params["dir"]?.stringValue, environment: environment)
    case "app start":
      return try await appStart(
        waitSeconds: params["waitSeconds"]?.doubleValue ?? 10,
        socketPath: socketPath,
        environment: environment)
    default:
      throw CLIErrorPayload(
        code: .internalError, message: "Unhandled offline command '\(spec.id)'.")
    }
  }

  // MARK: schema

  public static func schemaManifest(filter: [String]) -> JSONValue {
    let matched = CommandRegistry.matching(prefix: filter)
    let encodedCommands: [JSONValue] = matched.compactMap { try? JSONValue.from($0) }
    let exitCodes: [JSONValue] = CLIExitCode.allCases.map { code in
      .object([
        "code": .int(Int64(code.rawValue)),
        "description": .string(code.description),
      ])
    }
    let globalOptions: [JSONValue] = [
      .object([
        "flag": .string("--pretty"),
        "kind": .string("bool"),
        "description": .string("Pretty-print JSON output."),
      ]),
      .object([
        "flag": .string("--socket"),
        "kind": .string("string"),
        "description": .string(
          "Override the local Unix socket path (also via \(CLISocketPath.environmentVariable))."),
      ]),
      .object([
        "flag": .string("--input-file"),
        "kind": .string("string"),
        "description": .string(
          "Read structured JSON parameters from a file path or '-' for stdin (cannot mix with command flags or secrets)."
        ),
      ]),
      .object([
        "flag": .string("--confirm"),
        "kind": .string("string"),
        "description": .string(
          "Stateless confirmation token returned by a previous confirmation_required response."),
      ]),
      .object([
        "flag": .string("--wait"),
        "kind": .string("double"),
        "description": .string(
          "Seconds to wait on job-capable commands before returning {state: 'running', jobId} (default: 20, 0 for immediate)."
        ),
      ]),
      .object([
        "flag": .string("--request-id"),
        "kind": .string("string"),
        "description": .string(
          "Caller-supplied idempotency token for deduplicating job submissions within an app session."
        ),
      ]),
      .object([
        "flag": .string("--password-stdin"),
        "kind": .string("bool"),
        "description": .string(
          "Read backup password from stdin (strips one trailing newline; never pass secrets in argv or --input-file)."
        ),
      ]),
      .object([
        "flag": .string("--password-file"),
        "kind": .string("string"),
        "description": .string("Read backup password from a file (strips one trailing newline)."),
      ]),
      .object([
        "flag": .string("--key-stdin"),
        "kind": .string("bool"),
        "description": .string("Read Polar licence key from stdin (for 'licence activate')."),
      ]),
      .object([
        "flag": .string("--key-file"),
        "kind": .string("string"),
        "description": .string("Read Polar licence key from a file (for 'licence activate')."),
      ]),
    ]
    return .object([
      "protocolVersion": .int(Int64(CLIProtocol.version)),
      "filter": .array(filter.map(JSONValue.string)),
      "globalOptions": .array(globalOptions),
      "exitCodes": .array(exitCodes),
      "commands": .array(encodedCommands),
    ])
  }

  // MARK: guide

  public static func guideDocument() -> JSONValue {
    let executable =
      DirBuffProcessLocator.resolvedExecutablePath()
      ?? "/Applications/DirBuff.app/Contents/Helpers/dirbuff"
    let bundle = DirBuffProcessLocator.enclosingAppBundlePath(forExecutable: executable)
    return .object([
      "binaryPath": .string(executable),
      "bundlePath": bundle.map(JSONValue.string) ?? .null,
      "protocolVersion": .int(Int64(CLIProtocol.version)),
      "summary": .string(
        "Agent-first CLI controlling the running DirBuff.app over a local Unix domain socket. All stdout and stderr outputs are single JSON documents."
      ),
      "workflow": .array([
        .string(
          "1. Start with 'dirbuff status'. If exit code 5 (app_not_running), ask before running 'dirbuff app start' (starting DirBuff resumes scheduled clean-ups and backups)."
        ),
        .string(
          "2. If exit code 4 (cli_disabled), run 'dirbuff access request' to open DirBuff Settings and ask the user to switch on 'Allow command-line access'."
        ),
        .string(
          "3. Run 'dirbuff setup status' to inspect Finder extension, login item, notifications, usual folders and protected roots."
        ),
        .string(
          "4. Before enabling Temporary, preview safely with 'dirbuff temporary preview <path> --rule age --max-age-days 30'."
        ),
        .string(
          "5. Before enabling Backup, preview exclusions with 'dirbuff backup preview <path>' (reports skipped items and unreadable subtrees, not upload size), then enable atomically with 'dirbuff backup on <path> --leave-out-path ... --leave-out-name ...'."
        ),
        .string(
          "6. Consequential commands fail first with code 'confirmation_required', human-readable 'consequences', and a stateless 'confirmToken'. Show the consequences to the user, then re-run with '--confirm <token>'."
        ),
        .string(
          "7. Commands that touch restic or Google OAuth run as app-owned jobs. Wait or inspect with 'dirbuff job wait <jobId>', 'dirbuff job get <jobId>', or 'dirbuff job cancel <jobId>'."
        ),
        .string(
          "8. Passwords and licence keys are accepted ONLY via '--password-stdin'/'--password-file' or '--key-stdin'/'--key-file', never in argv or '--input-file'."
        ),
      ]),
      "discovery": .object([
        "schemaCommand": .array([.string("dirbuff"), .string("schema")]),
        "defaultSocketPath": .string(CLISocketPath.defaultSocketURL.path),
        "bundledBinaryPath": .string("/Applications/DirBuff.app/Contents/Helpers/dirbuff"),
      ]),
    ])
  }

  // MARK: cli status / install / uninstall

  private static func defaultInstallDirectory() -> String {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".local/bin").path
  }

  private static func isDirectoryOnPATH(_ directory: String, environment: [String: String]) -> Bool
  {
    let normalizedTarget = CLIPath.normalizeLexical(directory)
    let entries = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
    return entries.contains { entry in
      CLIPath.normalizeLexical(CLIPath.expandLexical(entry)) == normalizedTarget
    }
  }

  private static func isUnsafeBundleLocation(_ executablePath: String) -> String? {
    if executablePath.contains("/AppTranslocation/") {
      return
        "DirBuff.app is running from a temporary App Translocation path. Move DirBuff.app into /Applications first."
    }
    if executablePath.hasPrefix("/Volumes/") {
      return
        "DirBuff.app appears to be on a mounted disk image under /Volumes. Copy DirBuff.app to /Applications first."
    }
    return nil
  }

  public static func cliStatus(targetDir: String?, environment: [String: String]) -> JSONValue {
    let executable = DirBuffProcessLocator.resolvedExecutablePath() ?? ""
    let bundle = DirBuffProcessLocator.enclosingAppBundlePath(forExecutable: executable)
    let installDir = targetDir ?? defaultInstallDirectory()
    let linkPath = URL(fileURLWithPath: installDir).appendingPathComponent("dirbuff").path
    let linkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: linkPath)
    let isInstalled = linkTarget == executable
    let onPath = isDirectoryOnPATH(installDir, environment: environment)
    return .object([
      "binaryPath": .string(executable),
      "bundlePath": bundle.map(JSONValue.string) ?? .null,
      "protocolVersion": .int(Int64(CLIProtocol.version)),
      "symlinkPath": .string(linkPath),
      "symlinkTarget": linkTarget.map(JSONValue.string) ?? .null,
      "isInstalled": .bool(isInstalled),
      "onPath": .bool(onPath),
      "invocationPath": .string(isInstalled && onPath ? "dirbuff" : executable),
    ])
  }

  public static func cliInstall(
    targetDir: String?,
    environment: [String: String],
    executablePath: String? = nil
  ) throws -> JSONValue {
    guard let executable = executablePath ?? DirBuffProcessLocator.resolvedExecutablePath() else {
      throw CLIErrorPayload(
        code: .operationFailed, message: "Could not resolve the current dirbuff binary path.")
    }
    if let unsafeReason = isUnsafeBundleLocation(executable) {
      throw CLIErrorPayload(code: .validationError, message: unsafeReason)
    }
    let installDir = targetDir ?? defaultInstallDirectory()
    let linkPath = URL(fileURLWithPath: installDir).appendingPathComponent("dirbuff").path
    let fm = FileManager.default
    try fm.createDirectory(atPath: installDir, withIntermediateDirectories: true)

    var st = stat()
    if lstat(linkPath, &st) == 0 {
      let isSymlink = (st.st_mode & S_IFMT) == S_IFLNK
      if !isSymlink {
        throw CLIErrorPayload(
          code: .conflict,
          message: "Refusing to overwrite non-symlink file at \(linkPath).",
          hint: "Choose a different --dir or remove the existing file manually.")
      }
      let existingTarget = try fm.destinationOfSymbolicLink(atPath: linkPath)
      if existingTarget == executable {
        let onPath = isDirectoryOnPATH(installDir, environment: environment)
        return .object([
          "status": .string("already_installed"),
          "symlinkPath": .string(linkPath),
          "targetPath": .string(executable),
          "onPath": .bool(onPath),
          "invocationPath": .string(onPath ? "dirbuff" : executable),
        ])
      }
      guard Self.isDirBuffSymlinkTarget(existingTarget, currentExecutable: executable) else {
        throw CLIErrorPayload(
          code: .conflict,
          message:
            "Refusing to replace unrelated symlink at \(linkPath) pointing to \(existingTarget)."
        )
      }
      try fm.removeItem(atPath: linkPath)
    }

    try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: executable)
    let onPath = isDirectoryOnPATH(installDir, environment: environment)
    var payload: [String: JSONValue] = [
      "status": .string("installed"),
      "symlinkPath": .string(linkPath),
      "targetPath": .string(executable),
      "onPath": .bool(onPath),
      "invocationPath": .string(onPath ? "dirbuff" : executable),
    ]
    if !onPath {
      payload["pathHint"] = .string(
        "\(installDir) is not currently on PATH. Invoke '\(linkPath)' or '\(executable)', or add \(installDir) to PATH."
      )
    }
    return .object(payload)
  }

  public static func cliUninstall(targetDir: String?, environment: [String: String]) throws
    -> JSONValue
  {
    let installDir = targetDir ?? defaultInstallDirectory()
    let linkPath = URL(fileURLWithPath: installDir).appendingPathComponent("dirbuff").path
    var st = stat()
    guard lstat(linkPath, &st) == 0 else {
      return .object([
        "status": .string("not_installed"),
        "symlinkPath": .string(linkPath),
      ])
    }
    guard (st.st_mode & S_IFMT) == S_IFLNK else {
      throw CLIErrorPayload(
        code: .conflict,
        message: "Refusing to remove non-symlink file at \(linkPath).")
    }
    let existingTarget = try FileManager.default.destinationOfSymbolicLink(atPath: linkPath)
    let currentExecutable = DirBuffProcessLocator.resolvedExecutablePath()
    guard Self.isDirBuffSymlinkTarget(existingTarget, currentExecutable: currentExecutable) else {
      throw CLIErrorPayload(
        code: .conflict,
        message:
          "Refusing to remove unrelated symlink at \(linkPath) pointing to \(existingTarget)."
      )
    }
    try FileManager.default.removeItem(atPath: linkPath)
    return .object([
      "status": .string("uninstalled"),
      "symlinkPath": .string(linkPath),
      "removedTarget": .string(existingTarget),
    ])
  }

  private static func isDirBuffSymlinkTarget(_ target: String, currentExecutable: String?) -> Bool {
    if let currentExecutable, target == currentExecutable { return true }
    return target.contains(".app/Contents/Helpers/dirbuff")
      && target.hasSuffix("/Contents/Helpers/dirbuff")
  }

  // MARK: app start

  private static func hasGUILoginSession(environment: [String: String]) -> Bool {
    if environment["SSH_CONNECTION"] != nil || environment["SSH_TTY"] != nil {
      // Over SSH, `launchctl print gui/<uid>` still works if the user also has an active Aqua
      // session; redirect unused streams to /dev/null so large output never blocks on a full pipe.
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
      process.arguments = ["print", "gui/\(getuid())"]
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      do {
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
      } catch {
        return false
      }
    }
    return true
  }

  public static func appStart(
    waitSeconds: Double,
    socketPath: String,
    environment: [String: String]
  ) async throws -> JSONValue {
    let clampedWait = max(0, min(waitSeconds, 60))
    let client = CLISocketClient(socketPath: socketPath)

    // Never call `open` when DirBuff is already running (avoids `applicationShouldHandleReopen`).
    if let running = DirBuffProcessLocator.findRunningApp() {
      return await probeRunningApp(
        running: running, client: client, waitSeconds: min(clampedWait, 5), alreadyRunning: true)
    }

    guard hasGUILoginSession(environment: environment) else {
      throw CLIErrorPayload(
        code: .noGUISession,
        message: "No macOS GUI login session is available to start DirBuff.app.",
        hint: "Sign in on the Mac's desktop session before starting DirBuff.app.")
    }

    guard let bundlePath = DirBuffProcessLocator.locateAppBundle() else {
      throw CLIErrorPayload(
        code: .notFound,
        message: "Could not locate DirBuff.app on this Mac.",
        hint:
          "Install DirBuff.app in /Applications or invoke the dirbuff binary inside DirBuff.app/Contents/Helpers/dirbuff."
      )
    }

    let launch = Process()
    launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    launch.arguments = ["-g", "-j", "-a", bundlePath, "--args", "--background"]
    let stderrPipe = Pipe()
    launch.standardError = stderrPipe
    launch.standardOutput = FileHandle.nullDevice
    let stderrData: Data
    do {
      try launch.run()
      // Drain stderr before waiting for exit so a verbose diagnostic cannot deadlock on a full pipe.
      stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
      launch.waitUntilExit()
    } catch {
      throw CLIErrorPayload(
        code: .operationFailed,
        message: "Failed to launch DirBuff.app: \(error.localizedDescription)")
    }
    guard launch.terminationStatus == 0 else {
      let stderrText = String(decoding: stderrData, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      throw CLIErrorPayload(
        code: .operationFailed,
        message: "Launching DirBuff.app failed (exit \(launch.terminationStatus)): \(stderrText)")
    }

    let deadline = Date().addingTimeInterval(clampedWait)
    while true {
      if let state = await probeOnce(client: client) {
        return .object([
          "status": .string(state.status),
          "alreadyRunning": .bool(false),
          "bundlePath": .string(bundlePath),
          "cliAccessEnabled": .bool(state.cliAccessEnabled),
          "schedulesResumed": .bool(true),
          "note": .string(
            "DirBuff is running in the background; hourly Temporary clean-ups and due Backups are active."
          ),
        ])
      }
      if Date() >= deadline {
        return .object([
          "status": .string("starting"),
          "alreadyRunning": .bool(false),
          "bundlePath": .string(bundlePath),
          "schedulesResumed": .bool(true),
          "note": .string(
            "DirBuff.app was launched but the CLI socket did not become ready within \(Int(clampedWait))s. It may still be initializing or showing a startup alert."
          ),
        ])
      }
      try? await Task.sleep(for: .milliseconds(100))
    }
  }

  private static func probeRunningApp(
    running: RunningDirBuffInfo, client: CLISocketClient, waitSeconds: Double, alreadyRunning: Bool
  ) async -> JSONValue {
    let deadline = Date().addingTimeInterval(waitSeconds)
    while true {
      if let state = await probeOnce(client: client) {
        return .object([
          "status": .string(state.status),
          "alreadyRunning": .bool(alreadyRunning),
          "bundlePath": .string(running.bundlePath),
          "cliAccessEnabled": .bool(state.cliAccessEnabled),
          "schedulesResumed": .bool(false),
        ])
      }
      if Date() >= deadline {
        let status =
          running.cliProtocolVersion == nil
          ? "incompatible_version"
          : (running.cliProtocolVersion != CLIProtocol.version
            ? "incompatible_version" : "ipc_unavailable")
        return .object([
          "status": .string(status),
          "alreadyRunning": .bool(alreadyRunning),
          "bundlePath": .string(running.bundlePath),
          "cliAccessEnabled": .bool(false),
          "schedulesResumed": .bool(false),
        ])
      }
      try? await Task.sleep(for: .milliseconds(100))
    }
  }

  private static func probeOnce(client: CLISocketClient) async -> (
    status: String, cliAccessEnabled: Bool
  )? {
    do {
      let response = try await client.send(CLIRequest(command: "status"), timeoutSeconds: 2)
      if response.ok {
        return ("ready", true)
      }
      if response.error?.code == .cliDisabled {
        return ("cli_disabled", false)
      }
      if response.error?.code == .starting {
        return nil
      }
      return ("ready", true)
    } catch {
      return nil
    }
  }
}
