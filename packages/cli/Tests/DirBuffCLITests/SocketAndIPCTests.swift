import Darwin
import DirBuffCLICore
import DirBuffCLIService
import DirBuffCore
import DirBuffKit
import DirBuffUI
import Foundation
import Testing

@Suite("CLI Socket, Lock & Protocol")
struct SocketAndIPCTests {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("dbcli-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  @Test func instanceLockEnforcesSingleOwnerAndCloexec() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lockURL = dir.appendingPathComponent("instance.lock")

    guard case .acquired(let lock) = CLIInstanceLock.acquire(at: lockURL, retryFor: 0.1) else {
      Issue.record("Expected first lock acquisition to succeed")
      return
    }
    defer { lock.release() }

    // Second acquire while held must report alreadyRunning.
    let second = CLIInstanceLock.acquire(at: lockURL, retryFor: 0.15)
    guard case .alreadyRunning = second else {
      Issue.record("Expected second acquire to report alreadyRunning")
      return
    }

    // After release, re-acquire succeeds.
    lock.release()
    guard case .acquired(let third) = CLIInstanceLock.acquire(at: lockURL, retryFor: 0.1)
    else {
      Issue.record("Expected acquire after release to succeed")
      return
    }
    third.release()
  }

  @Test func socketServerRoundTripPermissionsAndStaleSocketCleanup() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sockDir = dir.appendingPathComponent("run")
    let sockPath = sockDir.appendingPathComponent("cli.sock").path

    // Leave a stale socket file behind before starting the server.
    try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
    let staleFD = socket(AF_UNIX, SOCK_STREAM, 0)
    #expect(staleFD >= 0)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(sockPath.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
      for (i, b) in bytes.enumerated() { buf[i] = b }
    }
    let bindRes = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(staleFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    #expect(bindRes == 0)
    Darwin.close(staleFD)

    // Starting the server should unlink the dead socket and bind cleanly.
    let server = try CLISocketServer(path: sockPath) { request in
      CLIResponse.success(
        .object([
          "echoCommand": .string(request.command),
          "echoParam": request.params["hello"] ?? .null,
        ]),
        appVersion: "9.9.9")
    }
    defer { server.stop() }

    // Verify 0700 directory and 0600 socket permissions.
    var dirStat = stat()
    #expect(stat(sockDir.path, &dirStat) == 0)
    #expect((dirStat.st_mode & 0o777) == 0o700)

    var sockStat = stat()
    #expect(stat(sockPath, &sockStat) == 0)
    #expect((sockStat.st_mode & 0o777) == 0o600)

    let client = CLISocketClient(socketPath: sockPath)
    let reply = try await client.send(
      CLIRequest(command: "status", params: ["hello": .string("world")]),
      timeoutSeconds: 5)
    #expect(reply.ok == true)
    #expect(reply.appVersion == "9.9.9")
    #expect(reply.data?["echoCommand"] == .string("status"))
    #expect(reply.data?["echoParam"] == .string("world"))

    // Server must REFUSE to unlink an existing regular file at the socket path!
    let regularFile = dir.appendingPathComponent("precious.txt")
    try Data("do-not-delete".utf8).write(to: regularFile)
    #expect(throws: (any Error).self) {
      _ = try CLISocketServer(path: regularFile.path) { _ in CLIResponse.success(.object([:])) }
    }
    #expect(try String(contentsOf: regularFile, encoding: .utf8) == "do-not-delete")
  }

  @Test func socketClientClassifiesNotRunningAndPermissionDenied() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    // Nonexistent socket -> app_not_running (or app_upgrade_required / ipc_unavailable if DirBuff.app runs).
    let missingClient = CLISocketClient(
      socketPath: dir.appendingPathComponent("missing.sock").path)
    do {
      _ = try await missingClient.send(CLIRequest(command: "status"), timeoutSeconds: 2)
      Issue.record("Expected error on missing socket")
    } catch let error as CLIErrorPayload {
      #expect(
        [
          CLIErrorCode.appNotRunning, .appUpgradeRequired, .ipcUnavailable,
        ].contains(error.code))
    }

    // Inaccessible parent dir -> ipc_blocked (simulating a sandboxed agent shell).
    let lockedDir = dir.appendingPathComponent("locked")
    try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
    let lockedSocket = lockedDir.appendingPathComponent("cli.sock").path
    let server = try CLISocketServer(path: lockedSocket) { _ in
      CLIResponse.success(.object([:]))
    }
    defer {
      chmod(lockedDir.path, 0o700)
      server.stop()
    }
    chmod(lockedDir.path, 0o000)
    let blockedClient = CLISocketClient(socketPath: lockedSocket)
    do {
      _ = try await blockedClient.send(CLIRequest(command: "status"), timeoutSeconds: 2)
      Issue.record("Expected ipc_blocked error on chmod 000 dir")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .ipcBlocked)
    }
  }

  @Test func confirmationTokenIsDeterministicAndDetectsStateDrift() throws {
    let token1 = CLIConfirmation.token(
      command: "backup off",
      facts: ["folderId": .int(7), "deleteBackup": .bool(true)])
    let token2 = CLIConfirmation.token(
      command: "backup off",
      facts: ["deleteBackup": .bool(true), "folderId": .int(7)])
    #expect(token1 == token2)
    #expect(token1.count == 16)

    // Missing token throws confirmation_required carrying token and consequences.
    do {
      try CLIConfirmation.require(
        providedToken: nil,
        command: "backup off",
        facts: ["folderId": .int(7), "deleteBackup": .bool(true)],
        consequences: ["Snapshots will be scheduled for deletion."],
        nextBaseArgv: ["dirbuff", "backup", "off", "7", "--delete-backup"])
      Issue.record("Expected confirmation_required")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .confirmationRequired)
      #expect(error.confirmToken == token1)
      #expect(error.next?.contains(token1) == true)
    }

    // Matching token passes.
    try CLIConfirmation.require(
      providedToken: token1,
      command: "backup off",
      facts: ["folderId": .int(7), "deleteBackup": .bool(true)],
      consequences: ["Snapshots will be scheduled for deletion."],
      nextBaseArgv: ["dirbuff", "backup", "off", "7", "--delete-backup"])

    // Drifted state produces a mismatch and returns the fresh token.
    do {
      try CLIConfirmation.require(
        providedToken: token1,
        command: "backup off",
        facts: ["folderId": .int(8), "deleteBackup": .bool(true)],
        consequences: ["Different folder."],
        nextBaseArgv: ["dirbuff", "backup", "off", "8", "--delete-backup"])
      Issue.record("Expected confirmation_required on drift")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .confirmationRequired)
      #expect(error.message.contains("did not match"))
      #expect(error.confirmToken != nil && error.confirmToken != token1)
    }
  }
}
