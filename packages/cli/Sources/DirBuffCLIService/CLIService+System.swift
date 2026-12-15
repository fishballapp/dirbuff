import DirBuffCLICore
import DirBuffCore
import DirBuffKit
import DirBuffUI
import Foundation

extension CLIService {
  // MARK: access

  func handleAccessRequest(isEnabled: Bool) async throws -> JSONValue {
    if isEnabled {
      return .object([
        "isEnabled": .bool(true),
        "action": .string("already_enabled"),
      ])
    }
    await MainActor.run { host.openCLIAccessSettings() }
    return .object([
      "isEnabled": .bool(false),
      "action": .string("opened_settings"),
      "message": .string(
        "Opened DirBuff Settings. Ask the user to turn on 'Allow command-line access', then retry your command."
      ),
    ])
  }

  // MARK: status

  func handleStatus() async throws -> JSONValue {
    let now = Date()
    let runtime = await MainActor.run { host.runtimeSnapshot(now: now) }
    let settings = await MainActor.run { host.settingsSnapshot() }
    let setup = await MainActor.run { host }.setupSnapshot()
    let states = FolderState.all(
      runtime.reports, licence: runtime.licence, working: runtime.workingTemporaryFolderIDs,
      progress: runtime.temporaryProgress, backingUp: runtime.backingUpFolderIDs,
      backupProgress: runtime.backupProgress, resumingBackup: runtime.resumingBackupFolderIDs,
      now: now)
    let stateByID = Dictionary(uniqueKeysWithValues: states.map { ($0.id, $0) })
    let folderItems = runtime.reports.compactMap { report -> JSONValue? in
      guard let id = report.folder.id else { return nil }
      return encodeFolderSummary(report: report, state: stateByID[id])
    }
    let lastCheck = try? host.backup.lastCheck()
    let owner = try? host.engine.store.backupOwner()
    let problems = (try? host.engine.store.accountProblems()) ?? [:]
    let uploadsPausedUntil = try? host.engine.store.uploadsPausedUntil(now: now)
    let activeJobs = await jobs.list().filter { $0.state == .running }.map { $0.json() }
    let awaitingAccountConfirmation = await MainActor.run { host.isAwaitingAccountConfirmation() }

    let appObj: JSONValue = .object([
      "version": .string(settings.version),
      "build": .string(settings.build),
      "releaseDay": .string(settings.releaseDay),
      "protocolVersion": .int(Int64(CLIProtocol.version)),
      "allowCommandLineAccess": .bool(settings.allowCommandLineAccess),
      "isPausedForUpdate": .bool(runtime.isPausedForUpdate),
    ])
    let setupObj: JSONValue = .object([
      "isFinderExtensionEnabled": .bool(setup.isFinderExtensionEnabled),
      "openAtLoginStatus": .string(setup.openAtLoginStatus),
      "notificationsStatus": .string(setup.notificationsStatus),
    ])
    let backupObj: JSONValue = .object([
      "driveState": encodeDriveState(runtime.driveState),
      "isSignedIn": .bool(runtime.isSignedInToGoogle),
      "accountEmail": runtime.googleAccount.map(JSONValue.string) ?? .null,
      "owner": owner.map(encodeBackupOwner) ?? .null,
      "isAwaitingAccountConfirmation": .bool(awaitingAccountConfirmation),
      "isPasswordProtected": .bool(runtime.isBackupPasswordProtected),
      "accountProblems": encodeAccountProblems(problems),
      "uploadsPausedUntil": uploadsPausedUntil.map { .string(CLICoding.iso8601($0)) } ?? .null,
      "lastCheck": lastCheck.map(encodeBackupCheck) ?? .null,
      "resticJob": runtime.resticJob.map { .string(resticJobName($0)) } ?? .null,
      "backupHold": runtime.backupHold.map { .string(backupHoldName($0)) } ?? .null,
      "storageURL": .string(runtime.googleStorageURL),
    ])
    let scheduleObj: JSONValue = .object([
      "nextTemporaryCleanUpAt": .string(CLICoding.iso8601(nextCleanUp(after: now))),
      "workingTemporaryFolderIds": .array(
        runtime.workingTemporaryFolderIDs.sorted().map(JSONValue.int)),
      "backingUpFolderIds": .array(runtime.backingUpFolderIDs.sorted().map(JSONValue.int)),
      "resumingBackupFolderIds": .array(
        runtime.resumingBackupFolderIDs.sorted().map(JSONValue.int)),
    ])

    return .object([
      "asOf": .string(CLICoding.iso8601(now)),
      "app": appObj,
      "licence": encodeLicence(runtime: runtime),
      "setup": setupObj,
      "backup": backupObj,
      "schedule": scheduleObj,
      "activeJobs": .array(activeJobs),
      "folders": .array(folderItems),
    ])
  }

  // MARK: setup

  func handleSetupStatus() async throws -> JSONValue {
    let now = Date()
    let setup = await MainActor.run { host }.setupSnapshot()
    let runtime = await MainActor.run { host.runtimeSnapshot(now: now) }
    var addedByPath: [String: Int64] = [:]
    var addedAvailableByPath: Set<String> = []
    for report in runtime.reports {
      guard let id = report.folder.id else { continue }
      let isAvailable: Bool
      if case .success = report.location { isAvailable = true } else { isAvailable = false }
      if addedByPath[report.folder.path] == nil
        || (isAvailable && !addedAvailableByPath.contains(report.folder.path))
      {
        addedByPath[report.folder.path] = id
        if isAvailable { addedAvailableByPath.insert(report.folder.path) }
      }
    }

    let usual: [JSONValue] = setup.usualFolders.map { folder in
      let exists = FileManager.default.fileExists(atPath: folder.path)
      let canonical = (try? canonicalPath(of: URL(fileURLWithPath: folder.path))) ?? folder.path
      let folderID = addedByPath[canonical] ?? addedByPath[folder.path]
      return .object([
        "name": .string(folder.name),
        "path": .string(folder.path),
        "existsOnDisk": .bool(exists),
        "isAdded": .bool(folderID != nil),
        "folderId": folderID.map(JSONValue.int) ?? .null,
      ])
    }

    let urlsObj: JSONValue = .object([
      "checkout": .string(runtime.checkoutURL),
      "portal": .string(runtime.portalURL),
      "googleStorage": .string(runtime.googleStorageURL),
    ])

    return .object([
      "isFinderExtensionEnabled": .bool(setup.isFinderExtensionEnabled),
      "openAtLoginStatus": .string(setup.openAtLoginStatus),
      "notificationsStatus": .string(setup.notificationsStatus),
      "licence": encodeLicence(runtime: runtime),
      "usualFolders": .array(usual),
      "protectedRoots": .array(setup.protectedRoots.map(JSONValue.string)),
      "urls": urlsObj,
    ])
  }

  func handleRequestNotifications() async throws -> JSONValue {
    let status = try await MainActor.run { host }.requestNotificationPermission()
    var obj: [String: JSONValue] = ["status": .string(status)]
    if status == "denied" {
      obj["hint"] = .string(
        "macOS only asks once. Open Notification settings with 'dirbuff setup open notifications'."
      )
      obj["next"] = .array([
        .string("dirbuff"), .string("setup"), .string("open"), .string("notifications"),
      ])
    }
    return .object(obj)
  }

  func handleSetupOpen(_ request: CLIRequest) async throws -> JSONValue {
    let pane = request.params["pane"]!.stringValue!
    await MainActor.run { host.openSetupPane(pane) }
    return .object([
      "opened": .string(pane)
    ])
  }

  // MARK: settings & updates

  func handleSettingsGet() async -> JSONValue {
    let s = await MainActor.run { host.settingsSnapshot() }
    return encodeSettings(s)
  }

  func handleSettingsSet(_ request: CLIRequest) async throws -> JSONValue {
    let openAtLogin = request.params["openAtLogin"]?.boolValue
    let showInMenuBar = request.params["showInMenuBar"]?.boolValue
    let getDevBuilds = request.params["getDevBuilds"]?.boolValue
    guard openAtLogin != nil || showInMenuBar != nil || getDevBuilds != nil else {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message:
          "Specify at least one setting to change (--open-at-login, --show-in-menu-bar, or --get-dev-builds)."
      )
    }
    return try await runAuthorizedMutation {
      let previous = await MainActor.run { host.settingsSnapshot() }
      try await MainActor.run {
        if let openAtLogin { try host.setOpenAtLogin(openAtLogin) }
        if let showInMenuBar { host.setShowInMenuBar(showInMenuBar) }
        if let getDevBuilds { host.setGetsDevBuilds(getDevBuilds) }
      }
      let current = await MainActor.run { host.settingsSnapshot() }
      return .object([
        "previous": encodeSettings(previous),
        "current": encodeSettings(current),
      ])
    }
  }

  func handleUpdatesCheck(_ request: CLIRequest) async -> JSONValue {
    let isBackground = request.params["background"]?.boolValue ?? false
    let settings = await MainActor.run { host.settingsSnapshot() }
    await MainActor.run { host.checkForUpdates(background: isBackground) }
    return .object([
      "status": .string("started"),
      "mode": .string(isBackground ? "background" : "interactive"),
      "version": .string(settings.version),
      "canCheckForUpdates": .bool(settings.canCheckForUpdates),
    ])
  }

  // MARK: app open / quit

  func handleAppOpen(_ request: CLIRequest) async throws -> JSONValue {
    let surface = request.params["surface"]!.stringValue!
    let folderRef = request.params["folder"]?.stringValue
    let runID = request.params["runId"]?.intValue

    let folderRequiredSurfaces: Set<String> = [
      "folder", "files", "backup", "left-out", "unread", "reveal-folder",
    ]
    var resolvedFolderID: Int64?
    if let folderRef {
      resolvedFolderID = try resolveExistingFolder(folderRef).id
    } else if folderRequiredSurfaces.contains(surface) {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Surface '\(surface)' requires --folder <id|path>.")
    }
    if surface == "run" && runID == nil {
      throw CLIErrorPayload(
        code: .invalidArguments, message: "Surface 'run' requires --run <run-id>.")
    }
    await MainActor.run {
      host.openAppSurface(surface, folderID: resolvedFolderID, runID: runID)
    }
    return .object([
      "opened": .string(surface),
      "folderId": resolvedFolderID.map(JSONValue.int) ?? .null,
      "runId": runID.map(JSONValue.int) ?? .null,
    ])
  }

  func handleAppQuit(_ request: CLIRequest) async throws -> JSONValue {
    try CLIConfirmation.require(
      providedToken: request.confirmToken,
      command: "app quit",
      facts: ["action": .string("quit")],
      consequences: [
        "DirBuff.app will quit.",
        "Hourly Temporary clean-ups and automatic Backups stop until DirBuff is opened again.",
      ],
      nextBaseArgv: ["dirbuff", "app", "quit"])
    // Schedule quit slightly after replying so the CLI receives the JSON response cleanly.
    Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(100))
      host.quitApp()
    }
    return .object(["status": .string("quitting")])
  }

  // MARK: jobs

  func handleJobList() async -> JSONValue {
    let list = await jobs.list()
    return .object([
      "jobs": .array(list.map { $0.summaryJSON() })
    ])
  }

  func handleJobGet(_ request: CLIRequest) async throws -> JSONValue {
    let id = request.params["jobId"]!.stringValue!
    let record = try await jobs.get(jobID: id)
    return record.json()
  }

  func handleJobWait(_ request: CLIRequest) async throws -> JSONValue {
    let id = request.params["jobId"]!.stringValue!
    let timeout = request.params["timeoutSeconds"]?.doubleValue ?? CLIProtocol.defaultJobWaitSeconds
    let record = try await jobs.wait(jobID: id, timeoutSeconds: timeout)
    return record.json()
  }

  func handleJobCancel(_ request: CLIRequest) async throws -> JSONValue {
    let id = request.params["jobId"]!.stringValue!
    let (outcome, record) = await jobs.cancel(jobID: id)
    switch outcome {
    case .notFound:
      throw CLIErrorPayload(code: .jobNotFound, message: "Job '\(id)' was not found.")
    case .tooLate:
      throw CLIErrorPayload(
        code: .tooLate,
        message: "Job '\(id)' has already passed the point where it can be safely cancelled.",
        details: ["state": .string(record?.state.rawValue ?? "running")])
    case .alreadyFinished:
      return .object([
        "jobId": .string(id),
        "outcome": .string("already_finished"),
        "state": .string(record?.state.rawValue ?? "unknown"),
      ])
    case .cancelled:
      return .object([
        "jobId": .string(id),
        "outcome": .string("cancelled"),
        "state": .string("cancelling"),
      ])
    }
  }

  // MARK: licence

  func handleLicenceStatus() async throws -> JSONValue {
    let now = Date()
    let runtime = await MainActor.run { host.runtimeSnapshot(now: now) }
    return encodeLicence(runtime: runtime)
  }

  func handleLicenceActivate(_ request: CLIRequest) async throws -> JSONValue {
    guard let key = request.secrets?.licenceKey?.trimmingCharacters(in: .whitespacesAndNewlines),
      !key.isEmpty
    else {
      throw CLIErrorPayload(
        code: .validationError,
        message: "Licence key cannot be empty. Pass it via --key-stdin or --key-file <path>.")
    }
    let pausedAction = request.params["pausedFolders"]?.stringValue ?? "keep"

    return try await runAuthorizedMutation {
      try await MainActor.run { host }.activateLicence(key: key)
      await MainActor.run { host }.refresh()

      let pausedFolders = try host.temporary.wearers().filter(\.isPausedByLicence)
      var resumedIDs: [Int64] = []
      var forgottenIDs: [Int64] = []
      var failedFolders: [JSONValue] = []
      var remainingPaused: [JSONValue] = []

      for wear in pausedFolders {
        let folderPath = (try? host.engine.store.folder(id: wear.folderID))?.path
        switch pausedAction {
        case "resume":
          do {
            try host.temporary.putOn(folderID: wear.folderID)
            resumedIDs.append(wear.folderID)
          } catch {
            failedFolders.append(
              .object([
                "id": .int(wear.folderID),
                "path": folderPath.map(JSONValue.string) ?? .null,
                "error": .string(mapError(error).message),
              ]))
          }
        case "forget":
          do {
            try host.temporary.takeOff(folderID: wear.folderID)
            forgottenIDs.append(wear.folderID)
          } catch {
            failedFolders.append(
              .object([
                "id": .int(wear.folderID),
                "path": folderPath.map(JSONValue.string) ?? .null,
                "error": .string(mapError(error).message),
              ]))
          }
        default:
          if let folderPath {
            remainingPaused.append(
              .object([
                "id": .int(wear.folderID),
                "path": .string(folderPath),
              ]))
          }
        }
      }
      if !resumedIDs.isEmpty || !forgottenIDs.isEmpty {
        await MainActor.run { host }.refresh()
      }
      let runtime = await MainActor.run { host.runtimeSnapshot(now: Date()) }
      return .object([
        "activated": .bool(true),
        "licence": encodeLicence(runtime: runtime),
        "pausedFoldersAction": .string(pausedAction),
        "resumedFolderIds": .array(resumedIDs.map(JSONValue.int)),
        "forgottenFolderIds": .array(forgottenIDs.map(JSONValue.int)),
        "failedFolders": .array(failedFolders),
        "remainingPausedFolders": .array(remainingPaused),
      ])
    }
  }

  func handleLicenceCheck() async throws -> JSONValue {
    return try await runAuthorizedMutation {
      try await MainActor.run { host }.checkLicenceNow()
      let runtime = await MainActor.run { host.runtimeSnapshot(now: Date()) }
      return encodeLicence(runtime: runtime)
    }
  }

  func handleLicenceDeactivate(_ request: CLIRequest) async throws -> JSONValue {
    return try await runAuthorizedMutation {
      let now = Date()
      let runtime = await MainActor.run { host.runtimeSnapshot(now: now) }
      guard let key = runtime.licenceRecord.key,
        let activationID = runtime.licenceRecord.activationID
      else {
        throw CLIErrorPayload(
          code: .invalidState, message: "No licence key is currently active on this Mac.")
      }
      let unlicensed = LicenceRecord(trialStartedAt: runtime.licenceRecord.trialStartedAt)
      let afterLicence = Licence(unlicensed, now: now, release: runtime.releaseDay)
      let consequence: String =
        if case .trial = afterLicence {
          "DirBuff will return to its trial until you enter a key again."
        } else {
          "Every buff will pause and your folders will become plain until you enter a key again."
        }
      try CLIConfirmation.require(
        providedToken: request.confirmToken,
        command: "licence deactivate",
        facts: [
          "activationId": .string(activationID),
          "maskedKey": .string(maskLicenceKey(key)),
        ],
        consequences: [
          "Deactivates this Mac's Polar licence activation.",
          consequence,
        ],
        nextBaseArgv: ["dirbuff", "licence", "deactivate"])

      try await MainActor.run { host }.deactivateLicence()
      let updated = await MainActor.run { host.runtimeSnapshot(now: Date()) }
      return encodeLicence(runtime: updated)
    }
  }

  // MARK: history

  func handleHistoryList(_ request: CLIRequest) async throws -> JSONValue {
    let limit = min(max(Int(request.params["limit"]?.intValue ?? 50), 1), 500)
    let filterFolderID: Int64? = try request.params["folder"]?.stringValue.map {
      try requireFolderID(try resolveExistingFolder($0))
    }
    let folders = try host.engine.store.folders()
    let pathByID = Dictionary(
      uniqueKeysWithValues: folders.compactMap { f in f.id.map { ($0, f.path) } })
    var runs = try host.engine.store.runs()
    if let filterFolderID {
      runs = runs.filter { $0.shares[filterFolderID] != nil }
    }
    let sliced = runs.prefix(limit)
    let encoded: [JSONValue] = sliced.map { run in
      let shares: [JSONValue] = run.shares.sorted { $0.key < $1.key }.map { folderID, share in
        .object([
          "folderId": .int(folderID),
          "folderPath": pathByID[folderID].map(JSONValue.string) ?? .null,
          "itemCount": .int(Int64(share.itemCount)),
          "bytes": .int(share.size),
        ])
      }
      return .object([
        "runId": .int(run.id),
        "startedAt": .string(CLICoding.iso8601(run.startedAt)),
        "itemCount": .int(Int64(run.itemCount)),
        "bytes": .int(run.size),
        "shares": .array(shares),
      ])
    }
    return .object([
      "totalCount": .int(Int64(runs.count)),
      "runs": .array(encoded),
    ])
  }

  func handleHistoryShow(_ request: CLIRequest) async throws -> JSONValue {
    let runID = request.params["runId"]!.intValue!
    guard let run = try host.engine.store.run(id: runID) else {
      throw CLIErrorPayload(
        code: .notFound, message: "History run \(runID) was not found.")
    }
    let entries = try host.engine.store.journal(runID: runID)
    let folders = try host.engine.store.folders()
    let pathByID = Dictionary(
      uniqueKeysWithValues: folders.compactMap { f in f.id.map { ($0, f.path) } })
    let encodedEntries: [JSONValue] = entries.compactMap { entry in
      guard let entryID = entry.id else { return nil }
      let isInBin =
        entry.undoneAt == nil
        && entry.binnedPath.map { FileManager.default.fileExists(atPath: $0) } == true
      return .object([
        "entryId": .int(entryID),
        "folderId": .int(entry.folderID),
        "folderPath": pathByID[entry.folderID].map(JSONValue.string) ?? .null,
        "name": .string(entry.name),
        "size": .int(entry.size),
        "disposal": .string(entry.disposal.rawValue),
        "reasons": .array(entry.reasons.map(\.rawValue).sorted().map(JSONValue.string)),
        "performedAt": .string(CLICoding.iso8601(entry.performedAt)),
        "undoneAt": entry.undoneAt.map { .string(CLICoding.iso8601($0)) } ?? .null,
        "binnedPath": entry.binnedPath.map(JSONValue.string) ?? .null,
        "isStillInBin": .bool(isInBin),
      ])
    }
    return .object([
      "runId": .int(run.id),
      "startedAt": .string(CLICoding.iso8601(run.startedAt)),
      "itemCount": .int(Int64(run.itemCount)),
      "bytes": .int(run.size),
      "entries": .array(encodedEntries),
    ])
  }

  func handleHistoryPutBack(_ request: CLIRequest) async throws -> JSONValue {
    let explicitEntryIDs = request.params["entryIds"]?.arrayValue?.compactMap(\.intValue) ?? []
    let runID = request.params["runId"]?.intValue
    let folderRef = request.params["folder"]?.stringValue

    guard !explicitEntryIDs.isEmpty || runID != nil else {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Specify --entry <id> (repeatable) or --run <run-id>.")
    }
    guard explicitEntryIDs.isEmpty || runID == nil else {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Pass either --entry or --run, not both.")
    }
    if folderRef != nil && runID == nil {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "--folder may only be used with --run.")
    }

    let targetIDs: [Int64]
    if let runID {
      guard try host.engine.store.run(id: runID) != nil else {
        throw CLIErrorPayload(code: .notFound, message: "History run \(runID) was not found.")
      }
      let filterFolderID: Int64? = try folderRef.map {
        try requireFolderID(try resolveExistingFolder($0))
      }
      let entries = try host.engine.store.journal(runID: runID).filter { entry in
        if let filterFolderID, entry.folderID != filterFolderID { return false }
        return entry.undoneAt == nil && entry.binnedPath != nil
      }
      targetIDs = entries.compactMap(\.id)
    } else {
      targetIDs = explicitEntryIDs
    }

    return try await runAuthorizedMutation {
      var results: [JSONValue] = []
      var succeeded = 0
      var failed = 0
      for id in targetIDs {
        let entryName = (try? host.engine.store.journalEntry(id: id)?.name) ?? ""
        do {
          try host.temporary.undo(journalEntryID: id)
          succeeded += 1
          results.append(
            .object([
              "entryId": .int(id),
              "name": .string(entryName),
              "ok": .bool(true),
            ]))
        } catch {
          failed += 1
          let mapped = mapError(error)
          results.append(
            .object([
              "entryId": .int(id),
              "name": .string(entryName),
              "ok": .bool(false),
              "errorCode": .string(mapped.code.rawValue),
              "errorMessage": .string(mapped.message),
            ]))
        }
      }
      await MainActor.run {
        host.notifyHistoryDidChange()
      }
      await MainActor.run { host }.refresh()
      return .object([
        "attempted": .int(Int64(targetIDs.count)),
        "succeeded": .int(Int64(succeeded)),
        "failed": .int(Int64(failed)),
        "results": .array(results),
      ])
    }
  }

  func handleHistoryClear(_ request: CLIRequest) async throws -> JSONValue {
    return try await runAuthorizedMutation {
      let runCount = try host.engine.store.runs().count
      try CLIConfirmation.require(
        providedToken: request.confirmToken,
        command: "history clear",
        facts: ["action": .string("clearHistory")],
        consequences: [
          "All finished runs (\(runCount) currently recorded) will be removed from History.",
          "Items in the \(SystemBin.name) stay there and can still be put back using Finder.",
        ],
        nextBaseArgv: ["dirbuff", "history", "clear"])

      try host.engine.store.clearHistory()
      await MainActor.run { host.notifyHistoryDidChange() }
      return .object([
        "cleared": .bool(true)
      ])
    }
  }

  // MARK: Encoders

  func requireFolderID(_ folder: Folder) throws -> Int64 {
    guard let id = folder.id else {
      throw CLIErrorPayload(code: .internalError, message: "Folder record has no ID.")
    }
    return id
  }

  func maskLicenceKey(_ key: String?) -> String {
    guard let key, !key.isEmpty else { return "" }
    return "****-\(key.suffix(6))"
  }

  func encodeSettings(_ s: CLISettingsSnapshot) -> JSONValue {
    .object([
      "openAtLogin": .bool(s.openAtLogin),
      "openAtLoginRequiresApproval": .bool(s.openAtLoginRequiresApproval),
      "showInMenuBar": .bool(s.showInMenuBar),
      "allowCommandLineAccess": .bool(s.allowCommandLineAccess),
      "getsDevBuilds": .bool(s.getsDevBuilds),
      "version": .string(s.version),
      "build": .string(s.build),
      "releaseDay": .string(s.releaseDay),
      "canCheckForUpdates": .bool(s.canCheckForUpdates),
    ])
  }

  func encodeLicence(runtime: CLIAppRuntimeSnapshot) -> JSONValue {
    let state: String
    var daysLeft: Int?
    var paidThrough: Date?
    switch runtime.licence {
    case .trial(let days):
      state = "trial"
      daysLeft = days
    case .trialEnded: state = "trial_ended"
    case .licensed: state = "licensed"
    case .paused: state = "paused"
    case .kept(let date):
      state = "kept"
      paidThrough = date
    case .ended(let date):
      state = "ended"
      paidThrough = date
    }
    let pausedCount = runtime.reports.count { $0.temporaryWear?.isPausedByLicence == true }
    var obj: [String: JSONValue] = [
      "state": .string(state),
      "mayClean": .bool(runtime.licence.mayClean),
      "hasKey": .bool(runtime.licenceRecord.key != nil),
      "maskedKey": runtime.licenceRecord.key.map { .string(maskLicenceKey($0)) } ?? .null,
      "lastCheckedAt": runtime.licenceRecord.lastCheckedAt.map { .string(CLICoding.iso8601($0)) }
        ?? .null,
      "releaseDay": .string(runtime.releaseDay.description),
      "pausedTemporaryFolderCount": .int(Int64(pausedCount)),
      "checkoutURL": .string(runtime.checkoutURL),
      "portalURL": .string(runtime.portalURL),
    ]
    if let daysLeft { obj["daysLeft"] = .int(Int64(daysLeft)) }
    if let paidThrough { obj["paidThrough"] = .string(CLICoding.iso8601(paidThrough)) }
    return .object(obj)
  }

  func encodeDriveState(_ state: DriveState) -> JSONValue {
    switch state {
    case .ready: return .object(["state": .string("ready")])
    case .notSignedIn: return .object(["state": .string("not_signed_in")])
    case .signedOut: return .object(["state": .string("signed_out")])
    case .otherAccount(let owner):
      return .object(["state": .string("other_account"), "ownerEmail": .string(owner)])
    case .full: return .object(["state": .string("full")])
    case .backupGone: return .object(["state": .string("backup_gone")])
    case .backupInBin: return .object(["state": .string("backup_in_bin")])
    case .partMissing: return .object(["state": .string("part_missing")])
    case .waiting(let wait):
      switch wait {
      case .internet:
        return .object(["state": .string("waiting"), "reason": .string("offline")])
      case .wifi:
        return .object(["state": .string("waiting"), "reason": .string("expensive_network")])
      case .power:
        return .object(["state": .string("waiting"), "reason": .string("low_battery")])
      case .lowPowerMode:
        return .object(["state": .string("waiting"), "reason": .string("low_power_mode")])
      case .googleLimit(let resumesAt):
        return .object([
          "state": .string("waiting"),
          "reason": .string("google_limit"),
          "resumesAt": .string(CLICoding.iso8601(resumesAt)),
        ])
      }
    }
  }

  func encodeBackupOwner(_ owner: BackupOwner) -> JSONValue {
    .object([
      "accountId": .string(owner.accountID),
      "email": owner.email.isEmpty ? .null : .string(owner.email),
    ])
  }

  func encodeAccountProblems(_ problems: [DriveAccountProblem: Date]) -> JSONValue {
    let ordered: [JSONValue] = DriveAccountProblem.allCases.compactMap { problem in
      guard let since = problems[problem] else { return nil }
      return .object([
        "problem": .string(problem.rawValue),
        "since": .string(CLICoding.iso8601(since)),
      ])
    }
    return .array(ordered)
  }

  func encodeBackupCheck(_ check: BackupCheck) -> JSONValue {
    .object([
      "checkedAt": .string(CLICoding.iso8601(check.checkedAt)),
      "isWhole": .bool(check.isWhole),
      "problem": check.problem.map(JSONValue.string) ?? .null,
    ])
  }

  func resticJobName(_ job: BackupBusy) -> String {
    switch job {
    case .backup: "backup"
    case .check: "check"
    case .upkeep: "upkeep"
    }
  }

  func backupHoldName(_ hold: BackupHold) -> String {
    switch hold {
    case .offline: "offline"
    case .expensiveNetwork: "expensive_network"
    case .lowPowerMode: "low_power_mode"
    case .lowBattery: "low_battery"
    case .googleLimit: "google_limit"
    }
  }

  func fixName(_ fix: Fix) -> String {
    switch fix {
    case .giveAccess: "give_access"
    case .locate: "locate"
    case .signInAgain: "sign_in_again"
    case .chooseAccount: "choose_account"
    case .makeRoom: "make_room"
    case .showFiles: "show_files"
    case .backUpNow: "back_up_now"
    case .putBackFromDriveBin: "put_back_from_drive_bin"
    case .startAgain: "start_again"
    case .showDetails: "show_details"
    }
  }
}
