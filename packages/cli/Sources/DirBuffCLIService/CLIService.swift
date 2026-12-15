import CryptoKit
import DirBuffCLICore
import DirBuffCore
import DirBuffKit
import DirBuffUI
import Foundation
import os

/// Serializes mutating CLI commands so concurrent calls cannot interleave `refresh()` out of order.
actor CLIMutationGate {
  private var isBusy = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func acquire() async {
    if isBusy {
      await withCheckedContinuation { continuation in
        waiters.append(continuation)
      }
    }
    isBusy = true
  }

  func release() {
    if waiters.isEmpty {
      isBusy = false
    } else {
      let next = waiters.removeFirst()
      next.resume()
    }
  }
}

/// Complete, validated CLI command service decoupled from AppKit via `CLIAppHost`.
///
/// Both `DirBuff.app` (over `CLISocketServer`) and `DirBuffCLITests` execute every command through
/// this service so every validation, confirmation token, job lifecycle and state transition is
/// tested directly.
public final class CLIService: Sendable {
  public let host: any CLIAppHost
  public let jobs: CLIJobManager
  let mutationGate = CLIMutationGate()
  private let mainActorPingTimeoutSeconds: Double
  private let readinessTimeoutSeconds: Double

  public init(
    host: any CLIAppHost,
    jobs: CLIJobManager = CLIJobManager(),
    mainActorPingTimeoutSeconds: Double = 2.0,
    readinessTimeoutSeconds: Double = 10.0
  ) {
    self.host = host
    self.jobs = jobs
    self.mainActorPingTimeoutSeconds = mainActorPingTimeoutSeconds
    self.readinessTimeoutSeconds = readinessTimeoutSeconds
  }

  /// Cancels all cancellable CLI jobs (invoked when CLI access is toggled off in Settings or
  /// Sparkle prepares to relaunch).
  public func cancelAllJobs() async {
    await jobs.cancelAllCancellable()
  }

  /// Handles one decoded `CLIRequest` from the socket server or tests.
  public func handle(_ request: CLIRequest) async -> CLIResponse {
    // 1. Verify the MainActor is responsive before awaiting anything on it (a modal NSAlert in
    //    the GUI stops other MainActor jobs until dismissed).
    guard await pingMainActor(timeoutSeconds: mainActorPingTimeoutSeconds) else {
      return CLIResponse.failure(
        CLIErrorPayload(
          code: .appBusy,
          message: "DirBuff.app did not respond in time.",
          hint:
            "DirBuff may be showing a modal dialog or busy on the main thread. Check DirBuff.app and retry."
        ))
    }

    let appVersion = await MainActor.run { host.appVersion }

    do {
      guard let spec = CommandRegistry.byID[request.command] else {
        throw CLIErrorPayload(
          code: .unknownCommand,
          message: "Unknown command '\(request.command)'.",
          hint: "Run 'dirbuff schema' to list supported commands.")
      }

      // 2. Enforce "Allow command-line access" BEFORE validating or reading any parameters.
      let isEnabled = await MainActor.run { host.isCLIAccessEnabled }
      if spec.mode == .accessGate {
        let data = try await handleAccessRequest(isEnabled: isEnabled)
        return CLIResponse.success(data, appVersion: appVersion)
      }
      guard isEnabled else {
        throw CLIErrorPayload(
          code: .cliDisabled,
          message: "Command-line access is turned off in DirBuff Settings.",
          hint:
            "Run 'dirbuff access request' to open DirBuff Settings and ask the user to enable 'Allow command-line access'.",
          next: ["dirbuff", "access", "request"])
      }

      // 3. Re-validate params against CommandRegistry (defends against direct IPC clients).
      let validatedParams = try CLIParser.validateAndNormalize(
        params: request.params, spec: spec)

      // 4. Wait until initial folder refresh has completed so early calls never read empty state.
      let isReady = await MainActor.run { host }.waitUntilReady(
        timeoutSeconds: readinessTimeoutSeconds)
      guard isReady else {
        throw CLIErrorPayload(
          code: .starting,
          message: "DirBuff.app is still finishing startup.",
          hint: "Retry in a moment.")
      }

      // 5. Re-check CLI access after startup wait in case the user toggled it off while waiting.
      try await requireCLIAccessEnabled()

      var validatedRequest = request
      validatedRequest.params = validatedParams

      let data = try await dispatch(spec: spec, request: validatedRequest)
      return CLIResponse.success(data, appVersion: appVersion)
    } catch let error as CLIErrorPayload {
      return CLIResponse.failure(error, appVersion: appVersion)
    } catch {
      if Self.isDriveProblemError(error) {
        await MainActor.run { host }.noteDriveProblem(error)
      }
      return CLIResponse.failure(mapError(error), appVersion: appVersion)
    }
  }

  /// Re-checks the Settings toggle so revocation takes effect immediately across queued waits.
  func requireCLIAccessEnabled() async throws {
    let enabled = await MainActor.run { host.isCLIAccessEnabled }
    guard enabled else {
      throw CLIErrorPayload(
        code: .cliDisabled,
        message: "Command-line access is turned off in DirBuff Settings.",
        hint:
          "Run 'dirbuff access request' to open DirBuff Settings and ask the user to enable 'Allow command-line access'.",
        next: ["dirbuff", "access", "request"])
    }
  }

  /// Enters `mutationGate` and re-verifies CLI access before running any mutating state transition.
  func runAuthorizedMutation<T: Sendable>(_ body: () async throws -> T) async throws -> T {
    await mutationGate.acquire()
    do {
      try await requireCLIAccessEnabled()
      let result = try await body()
      await mutationGate.release()
      return result
    } catch {
      await mutationGate.release()
      throw error
    }
  }

  /// Per-process random salt used to fingerprint secret-bearing requests for `--request-id`
  /// idempotency without ever storing or logging plaintext secrets.
  private static let secretFingerprintSalt: Data = {
    var rng = SystemRandomNumberGenerator()
    var bytes = [UInt8](repeating: 0, count: 32)
    for idx in bytes.indices {
      bytes[idx] = UInt8.random(in: 0...UInt8.max, using: &rng)
    }
    return Data(bytes)
  }()

  func requestFingerprint(for request: CLIRequest) -> String {
    var hasher = SHA256()
    hasher.update(data: Data(request.command.utf8))
    hasher.update(data: Data([0]))
    let paramsData =
      (try? CLICoding.encoder(pretty: false).encode(JSONValue.object(request.params)))
      ?? Data()
    hasher.update(data: paramsData)
    if let secrets = request.secrets {
      hasher.update(data: Data([1]))
      hasher.update(data: Self.secretFingerprintSalt)
      if let password = secrets.password {
        hasher.update(data: Data("p:".utf8))
        hasher.update(data: Data(password.utf8))
      }
      if let licenceKey = secrets.licenceKey {
        hasher.update(data: Data([2]))
        hasher.update(data: Data("k:".utf8))
        hasher.update(data: Data(licenceKey.utf8))
      }
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  static func isDriveProblemError(_ error: any Error) -> Bool {
    if error is DriveProblem { return true }
    if case BridgeFailure.drive = error { return true }
    return false
  }

  /// Re-verifies CLI access before admitting a job into `CLIJobManager`, automatically fingerprints
  /// all normalized request parameters and secrets, and preserves typed error mapping + Drive
  /// account problem recording when background work fails.
  func submitAuthorizedJob(
    request: CLIRequest,
    dedupKey: String? = nil,
    exclusiveGroup: String? = nil,
    waitSeconds: Double,
    waitingFor: String? = nil,
    cancelHook: (@Sendable () -> Void)? = nil,
    work: @escaping @Sendable (CLIJobManager.Context) async throws -> JSONValue
  ) async throws -> JSONValue {
    try await requireCLIAccessEnabled()
    let fingerprint = requestFingerprint(for: request)
    let service = self
    return try await jobs.submit(
      command: request.command,
      dedupKey: dedupKey,
      exclusiveGroup: exclusiveGroup,
      fingerprint: fingerprint,
      requestID: request.requestID,
      waitSeconds: waitSeconds,
      waitingFor: waitingFor,
      cancelHook: cancelHook
    ) { context in
      do {
        return try await work(context)
      } catch is CancellationError {
        throw CancellationError()
      } catch let cliError as CLIErrorPayload {
        throw cliError
      } catch {
        if Self.isDriveProblemError(error) {
          await MainActor.run { service.host }.noteDriveProblem(error)
        }
        throw service.mapError(error)
      }
    }
  }

  /// Checks whether the MainActor can run a tiny block within `timeoutSeconds`.
  /// Uses a one-shot lock/continuation race (NOT `withTaskGroup`) so if MainActor is stuck in a
  /// modal NSAlert loop, the timer resolves immediately without waiting for the MainActor task.
  private func pingMainActor(timeoutSeconds: Double) async -> Bool {
    let clamped = max(0.05, timeoutSeconds)
    return await withCheckedContinuation { continuation in
      let pending = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(
        initialState: continuation)
      let resolve: @Sendable (Bool) -> Void = { value in
        let taken = pending.withLock { slot -> CheckedContinuation<Bool, Never>? in
          defer { slot = nil }
          return slot
        }
        taken?.resume(returning: value)
      }
      Task.detached(priority: .userInitiated) {
        await MainActor.run { resolve(true) }
      }
      Task.detached(priority: .userInitiated) {
        try? await Task.sleep(for: .seconds(clamped))
        resolve(false)
      }
    }
  }

  private func dispatch(spec: CommandSpec, request: CLIRequest) async throws -> JSONValue {
    switch spec.id {
    // System, settings, setup, updates, app, jobs, licence, history
    case "status": return try await handleStatus()
    case "setup status": return try await handleSetupStatus()
    case "setup request-notifications": return try await handleRequestNotifications()
    case "setup open": return try await handleSetupOpen(request)
    case "settings get": return await handleSettingsGet()
    case "settings set": return try await handleSettingsSet(request)
    case "updates check": return await handleUpdatesCheck(request)
    case "app open": return try await handleAppOpen(request)
    case "app quit": return try await handleAppQuit(request)
    case "job list": return await handleJobList()
    case "job get": return try await handleJobGet(request)
    case "job wait": return try await handleJobWait(request)
    case "job cancel": return try await handleJobCancel(request)
    case "licence status": return try await handleLicenceStatus()
    case "licence activate": return try await handleLicenceActivate(request)
    case "licence check": return try await handleLicenceCheck()
    case "licence deactivate": return try await handleLicenceDeactivate(request)
    case "history list": return try await handleHistoryList(request)
    case "history show": return try await handleHistoryShow(request)
    case "history put-back": return try await handleHistoryPutBack(request)
    case "history clear": return try await handleHistoryClear(request)

    // Folders & Temporary
    case "folders list": return try await handleFoldersList()
    case "folders get": return try await handleFoldersGet(request)
    case "folders add": return try await handleFoldersAdd(request)
    case "folders locate": return try await handleFoldersLocate(request)
    case "folders remove": return try await handleFoldersRemove(request)
    case "temporary on": return try await handleTemporaryOn(request)
    case "temporary set": return try await handleTemporarySet(request)
    case "temporary off": return try await handleTemporaryOff(request)
    case "temporary preview": return try await handleTemporaryPreview(request)

    // Backup configuration, triggers, exclusions
    case "backup status": return try await handleBackupStatus(request)
    case "backup on": return try await handleBackupOn(request)
    case "backup set": return try await handleBackupSet(request)
    case "backup off": return try await handleBackupOff(request)
    case "backup now": return await handleBackupNow()
    case "backup check": return try await handleBackupCheck(request)
    case "backup preview": return try await handleBackupPreview(request)
    case "backup left-out list": return try await handleBackupLeftOutList(request)
    case "backup left-out add": return try await handleBackupLeftOutAdd(request)
    case "backup left-out remove": return try await handleBackupLeftOutRemove(request)

    // Backup browse, restore, Drive, account, password
    case "backup snapshots": return try await handleBackupSnapshots(request)
    case "backup browse": return try await handleBackupBrowse(request)
    case "backup file-history": return try await handleBackupFileHistory(request)
    case "backup restore-item": return try await handleBackupRestoreItem(request)
    case "backup download-item": return try await handleBackupDownloadItem(request)
    case "backup restore-folder": return try await handleBackupRestoreFolder(request)
    case "backup drive macs": return try await handleBackupDriveMacs(request)
    case "backup drive folders": return try await handleBackupDriveFolders(request)
    case "backup drive restore": return try await handleBackupDriveRestore(request)
    case "backup drive adopt": return try await handleBackupDriveAdopt(request)
    case "backup account status": return try await handleBackupAccountStatus()
    case "backup account check": return try await handleBackupAccountCheck()
    case "backup account sign-in": return try await handleBackupAccountSignIn(request)
    case "backup account confirm": return try await handleBackupAccountConfirm(request)
    case "backup account sign-out": return try await handleBackupAccountSignOut(request)
    case "backup account put-back": return try await handleBackupAccountPutBack()
    case "backup account start-again": return try await handleBackupAccountStartAgain(request)
    case "backup account start-new-backup":
      return try await handleBackupAccountStartNewBackup(request)
    case "backup password status": return try await handleBackupPasswordStatus()
    case "backup password set": return try await handleBackupPasswordSet(request)
    case "backup password remove": return try await handleBackupPasswordRemove(request)
    case "backup password check": return try await handleBackupPasswordCheck(request)

    default:
      throw CLIErrorPayload(
        code: .unknownCommand, message: "Command '\(spec.id)' is not handled by CLIService.")
    }
  }

  // MARK: Shared helpers

  func mapError(_ error: any Error) -> CLIErrorPayload {
    if let cliError = error as? CLIErrorPayload { return cliError }
    switch error {
    case let refusal as Refusal:
      switch refusal {
      case .protectedFolder:
        return CLIErrorPayload(
          code: .protectedFolder,
          message:
            "DirBuff doesn't clear your home folder, Library, system folders or the top of a disk. Choose a folder inside one, such as Downloads."
        )
      }
    case let failure as Engine.Failure:
      switch failure {
      case .folderNotFound(let id):
        return CLIErrorPayload(code: .folderNotFound, message: "Folder \(id) was not found.")
      case .protectedFolder:
        return CLIErrorPayload(
          code: .protectedFolder,
          message:
            "DirBuff doesn't clear your home folder, Library, system folders or the top of a disk.")
      case .folderMissing:
        return CLIErrorPayload(
          code: .notFound,
          message: "DirBuff can't find that folder. It may have been deleted or moved.")
      case .folderAlreadyAdded:
        return CLIErrorPayload(
          code: .conflict, message: "That folder is already in DirBuff.")
      case .folderInBin:
        return CLIErrorPayload(
          code: .folderInBin,
          message: "That folder is in the \(SystemBin.name). Take it out first.")
      case .notADirectory:
        return CLIErrorPayload(
          code: .notADirectory,
          message: "The path must be an existing plain folder (not a file or bundle package).")
      }
    case let failure as LeaveOutPath.Failure:
      switch failure {
      case .doesNotExist(let path):
        return CLIErrorPayload(
          code: .notFound,
          message: "'\(path)' does not exist on disk.",
          hint:
            "Leave-out paths must exist inside the folder so DirBuff records exact on-disk casing."
        )
      case .isFolderItself(let folderName):
        return CLIErrorPayload(
          code: .validationError,
          message:
            "You can't leave out \(folderName) itself. Choose files or folders inside it, or take Backup off \(folderName)."
        )
      case .outsideFolder(let itemName, let folderName):
        return CLIErrorPayload(
          code: .validationError,
          message:
            "\(itemName) isn't inside \(folderName). Choose files or folders inside \(folderName).")
      case .validation(let validationError):
        return mapError(BackupBuff.Failure(validationError))
      }
    case let failure as TemporaryBuff.Failure:
      switch failure {
      case .journalEntryNotFound(let id):
        return CLIErrorPayload(
          code: .notFound, message: "History entry \(id) was not found.")
      case .deletedPermanently:
        return CLIErrorPayload(
          code: .invalidState, message: "Items deleted permanently can't be put back.")
      case .alreadyUndone:
        return CLIErrorPayload(
          code: .conflict, message: "That item was already put back.")
      case .changedSincePlanned(let path):
        return CLIErrorPayload(
          code: .conflict,
          message: "\(URL(fileURLWithPath: path).lastPathComponent) changed since planned.")
      case .goneFromBin(let path):
        return CLIErrorPayload(
          code: .notFound,
          message: "Item is no longer in the \(SystemBin.name) (\(path)).")
      case .originalPathTaken(let path):
        return CLIErrorPayload(
          code: .conflict,
          message:
            "Something already exists at \(path), so the binned item was left in the \(SystemBin.name)."
        )
      }
    case let failure as BackupBuff.Failure:
      let words = backupErrorWords(failure) ?? String(describing: failure)
      switch failure {
      case .passwordNeeded:
        return CLIErrorPayload(
          code: .passwordRequired, message: words,
          hint: "Pass the backup password using --password-stdin or --password-file <path>.")
      case .passwordDoesNotOpen:
        return CLIErrorPayload(code: .passwordInvalid, message: words)
      case .passwordTooShort, .passwordHasSurroundingSpace, .emptyLeaveOut,
        .leaveOutHasSurroundingSpace, .leaveOutHasNewline, .nameWithSlash,
        .reservedLeaveOutName, .invalidLeaveOutPath, .outsideFolder, .notConfirmed:
        return CLIErrorPayload(code: .validationError, message: words)
      case .notInBackup:
        return CLIErrorPayload(code: .notFound, message: words)
      case .seriesShared:
        return CLIErrorPayload(code: .conflict, message: words)
      case .backupIsEmpty, .cannotStartAgain:
        return CLIErrorPayload(code: .invalidState, message: words)
      case .notEnoughRoom, .cannotWrite:
        return CLIErrorPayload(code: .operationFailed, message: words)
      case .accountProblem(let problem):
        return CLIErrorPayload(
          code: problem == .otherAccount ? .wrongAccount : .accountRequired, message: words,
          details: ["accountProblem": .string(problem.rawValue)])
      }
    case let failure as DriveAccount.Failure:
      switch failure {
      case .backupInAnotherAccount:
        return CLIErrorPayload(
          code: .wrongAccount,
          message: "This Mac's backup lives in another Google account's Drive.",
          hint:
            "Sign in to that account, or use 'dirbuff backup account start-new-backup' to start a new backup in this account."
        )
      case .unexpectedAccount(let actual):
        return CLIErrorPayload(
          code: .wrongAccount,
          message:
            "Signed-in Google account is '\(actual.isEmpty ? "unknown" : actual)', which does not match --email.",
          hint: "Review the signed-in account with the user before confirming.")
      }
    case let failure as GoogleSignIn.Failure:
      return CLIErrorPayload(
        code: .accountRequired, message: backupErrorWords(failure) ?? String(describing: failure))
    case let failure as PolarLicensing.Failure:
      return CLIErrorPayload(
        code: failure == .unreachable ? .operationFailed : .licenceRequired,
        message: failure.message)
    case let problem as DriveProblem:
      let code: CLIErrorCode = problem == .signedOut ? .accountRequired : .driveError
      return CLIErrorPayload(
        code: code, message: backupErrorWords(problem) ?? String(describing: problem))
    case let bridge as BridgeFailure:
      let code: CLIErrorCode =
        switch bridge {
        case .drive(.signedOut): .accountRequired
        default: .driveError
        }
      return CLIErrorPayload(
        code: code, message: backupErrorWords(bridge) ?? String(describing: bridge))
    case let restic as ResticFailure:
      return CLIErrorPayload(
        code: .resticError, message: backupErrorWords(restic) ?? String(describing: restic))
    case let posix as POSIXError where posix.code == .EACCES || posix.code == .EPERM:
      return CLIErrorPayload(
        code: .permissionRequired,
        message: "DirBuff does not have permission to read that folder.",
        hint: "Open Files & Folders settings with 'dirbuff setup open files-and-folders'.")
    case let posix as POSIXError where posix.code == .EEXIST:
      return CLIErrorPayload(
        code: .conflict,
        message: "Destination already exists; DirBuff never overwrites existing files.")
    default:
      if let words = backupErrorWords(error) {
        return CLIErrorPayload(code: .operationFailed, message: words)
      }
      return CLIErrorPayload(code: .operationFailed, message: error.localizedDescription)
    }
  }

  /// Resolves a folder reference (numeric ID or path) against the store FIRST so missing or
  /// unplugged folders remain addressable, then falls back to canonical path resolution.
  func resolveExistingFolder(_ ref: String) throws -> Folder {
    guard !ref.isEmpty else {
      throw CLIErrorPayload(
        code: .validationError,
        message: "Folder reference cannot be empty.",
        hint: "Pass a folder ID or path. Run 'dirbuff folders list' to see added folders.")
    }
    let folders = try host.engine.store.folders()
    if !ref.isEmpty, ref.allSatisfy(\.isNumber), let id = Int64(ref),
      let byID = folders.first(where: { $0.id == id })
    {
      return byID
    }
    let normalized = CLIPath.normalizeLexical(ref)
    if let exact = folders.first(where: { $0.path == normalized || $0.path == ref }) {
      return exact
    }
    if let resolved = try? Engine.validatedFolderURL(URL(fileURLWithPath: normalized)).path,
      let byCanonical = folders.first(where: { $0.path == resolved })
    {
      return byCanonical
    }
    throw CLIErrorPayload(
      code: .folderNotFound,
      message: "No DirBuff folder matches '\(ref)'.",
      hint: "Run 'dirbuff folders list' to see added folders and their IDs.")
  }

  /// Checks the licence allows adding/running buffs before mutating.
  func requireLicenceAllowsBuffs() async throws {
    let snapshot = await MainActor.run { host.runtimeSnapshot(now: Date()) }
    guard snapshot.licence.mayClean else {
      throw CLIErrorPayload(
        code: .licenceRequired,
        message: snapshot.licence.refusal
          ?? "Your DirBuff trial or licence does not allow enabling buffs right now.",
        hint: "Run 'dirbuff licence status' or 'dirbuff licence activate --key-stdin'.",
        details: [
          "checkoutURL": .string(snapshot.checkoutURL),
          "portalURL": .string(snapshot.portalURL),
        ])
    }
  }

  func jobWaitBudget(for request: CLIRequest, spec: CommandSpec) -> Double {
    if let explicit = request.waitSeconds { return max(0, explicit) }
    if spec.returnsJobImmediately { return 0 }
    return CLIProtocol.defaultWaitSeconds
  }

  func runningJobWaitLabel() async -> String? {
    await MainActor.run {
      let snap = host.runtimeSnapshot(now: Date())
      if let restic = snap.resticJob {
        switch restic {
        case .backup: return "backup"
        case .check: return "check"
        case .upkeep: return "upkeep"
        }
      }
      if snap.isBackupPasswordChangeRunning || snap.isBackupPasswordRemovalRunning {
        return "password_change"
      }
      if snap.activeRestoreFolderName != nil { return "restore" }
      return nil
    }
  }

  /// Wraps a restic-touching work closure so `AfterChangeDriver` tracks it for Sparkle's
  /// Install and Relaunch shutdown coordination.
  func withTrackedResticJob<T: Sendable>(
    cancel: @escaping @Sendable () -> Void,
    _ body: () async throws -> T
  ) async throws -> T {
    guard let token = await MainActor.run(body: { host.beginExternalResticJob(cancel: cancel) })
    else {
      throw CLIErrorPayload(
        code: .appBusy,
        message: "DirBuff is preparing to relaunch for an update.",
        hint: "Wait for the update to finish and retry.")
    }
    do {
      let result = try await body()
      await MainActor.run { host.endExternalResticJob(token) }
      return result
    } catch {
      await MainActor.run { host.endExternalResticJob(token) }
      throw error
    }
  }
}
