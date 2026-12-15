import DirBuffCLICore
import DirBuffCore
import DirBuffKit
import DirBuffUI
import Foundation

extension CLIService {
  // MARK: backup status

  func handleBackupStatus(_ request: CLIRequest) async throws -> JSONValue {
    let now = Date()
    let filterFolderID: Int64? = try request.params["folder"]?.stringValue.map {
      try requireFolderID(try resolveExistingFolder($0))
    }
    let attemptsLimit: Int
    if let rawLimit = request.params["attemptsLimit"]?.intValue {
      guard (1...200).contains(rawLimit) else {
        throw CLIErrorPayload(
          code: .validationError,
          message: "--attempts-limit must be between 1 and 200.")
      }
      attemptsLimit = Int(rawLimit)
    } else {
      attemptsLimit = 10
    }
    let runtime = await MainActor.run { host.runtimeSnapshot(now: now) }
    let owner = try? host.engine.store.backupOwner()
    let problems = (try? host.engine.store.accountProblems()) ?? [:]
    let uploadsPausedUntil = try? host.engine.store.uploadsPausedUntil(now: now)
    let lastCheck = try? host.backup.lastCheck()
    let pendingDeletions = (try? host.engine.store.pendingBackupDeletions()) ?? []

    let wearers = try host.backup.wearers()
    var folderSummaries: [JSONValue] = []
    for wear in wearers {
      if let filterFolderID, wear.folderID != filterFolderID { continue }
      guard let folder = try host.engine.store.folder(id: wear.folderID) else { continue }
      let status = try host.backup.read(wear)
      let attempts = try host.engine.store.backupAttempts(
        folderID: wear.folderID, limit: attemptsLimit)
      let isBackingUp = runtime.backingUpFolderIDs.contains(wear.folderID)
      let isResuming = runtime.resumingBackupFolderIDs.contains(wear.folderID)
      let progress = runtime.backupProgress.flatMap { $0.folderID == wear.folderID ? $0 : nil }

      let unread: [JSONValue] = status.skipped.map { file in
        .object([
          "path": .string(file.path),
          "reason": .string(file.reason),
        ])
      }
      let encodedAttempts: [JSONValue] = attempts.map(encodeBackupAttempt)
      var entry: [String: JSONValue] = [
        "folderId": .int(wear.folderID),
        "name": .string(URL(fileURLWithPath: folder.path).lastPathComponent),
        "path": .string(folder.path),
        "history": .string(backupHistoryCLIString(wear.settings.history)),
        "isPausedByLicence": .bool(wear.isPausedByLicence),
        "isBackingUp": .bool(isBackingUp),
        "isResuming": .bool(isResuming),
        "lastRunAt": .string(CLICoding.iso8601(status.lastRunAt)),
        "lastSuccessAt": status.lastSuccessAt.map { .string(CLICoding.iso8601($0)) } ?? .null,
        "lastError": status.lastError.map(JSONValue.string) ?? .null,
        "failingSince": status.failingSince.map { .string(CLICoding.iso8601($0)) } ?? .null,
        "failedRunsInARow": .int(Int64(status.failedRunsInARow)),
        "unreadFileCount": .int(Int64(status.skipped.count)),
        "unreadFiles": .array(unread),
        "userLeftOutCount": .int(Int64(status.leftOut.count)),
        "attempts": .array(encodedAttempts),
      ]
      if let progress {
        entry["progress"] = .object([
          "itemsDone": .int(Int64(progress.itemsDone)),
          "itemsTotal": .int(Int64(progress.itemsTotal)),
          "bytesDone": .int(progress.bytesDone),
          "bytesTotal": .int(progress.bytesTotal),
          "current": progress.current.map(JSONValue.string) ?? .null,
        ])
      }
      folderSummaries.append(.object(entry))
    }

    if let filterFolderID, folderSummaries.isEmpty {
      throw CLIErrorPayload(
        code: .buffNotWorn,
        message: "Folder \(filterFolderID) does not currently wear Backup.")
    }

    let awaitingConfirmation = await MainActor.run { host.isAwaitingAccountConfirmation() }
    return .object([
      "asOf": .string(CLICoding.iso8601(now)),
      "driveState": encodeDriveState(runtime.driveState),
      "isSignedIn": .bool(runtime.isSignedInToGoogle),
      "accountEmail": runtime.googleAccount.map(JSONValue.string) ?? .null,
      "owner": owner.map(encodeBackupOwner) ?? .null,
      "isAwaitingAccountConfirmation": .bool(awaitingConfirmation),
      "isPasswordProtected": .bool(runtime.isBackupPasswordProtected),
      "accountProblems": encodeAccountProblems(problems),
      "uploadsPausedUntil": uploadsPausedUntil.map { .string(CLICoding.iso8601($0)) } ?? .null,
      "lastCheck": lastCheck.map(encodeBackupCheck) ?? .null,
      "pendingDeletionCount": .int(Int64(pendingDeletions.count)),
      "resticJob": runtime.resticJob.map { .string(resticJobName($0)) } ?? .null,
      "backupHold": runtime.backupHold.map { .string(backupHoldName($0)) } ?? .null,
      "storageURL": .string(runtime.googleStorageURL),
      "folders": .array(folderSummaries),
    ])
  }

  // MARK: backup on / set / off

  func handleBackupOn(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let historyRaw = request.params["history"]?.stringValue
    let leaveOutPathsRaw =
      request.params["leaveOutPath"]?.arrayValue?.compactMap(\.stringValue) ?? []
    let leaveOutNamesRaw =
      request.params["leaveOutName"]?.arrayValue?.compactMap(\.stringValue) ?? []

    let history = try historyRaw.map(parseBackupHistory) ?? BackupSettings().history

    return try await runAuthorizedMutation {
      try await requireLicenceAllowsBuffs()
      let resolved = try resolveFolderOrDirectory(ref)
      // Resolve and validate every leave-out BEFORE writing anything or starting watchers so the
      // first backup can never begin uploading excluded files.
      let resolvedLeaveOuts = try resolveLeaveOutsToAdd(
        paths: leaveOutPathsRaw, names: leaveOutNamesRaw, in: resolved.url)

      let folder: Folder
      if let existing = resolved.existing {
        folder = existing
      } else {
        folder = try host.engine.add(resolved.url)
      }
      let folderID = try requireFolderID(folder)
      let existedWear = try host.backup.wear(folderID: folderID)

      // If Backup is already on and the caller passed a shorter history, apply the same confirm gate.
      if let existedWear, let historyRaw, history.keepsLess(than: existedWear.settings.history) {
        let name = resolved.url.lastPathComponent
        let alert = BackupAlert.shorterHistory(history, folderName: name)
        var nextArgv = ["dirbuff", "backup", "on", String(folderID), "--history", historyRaw]
        var normalizedPaths: [String] = []
        var normalizedNames: [String] = []
        for item in resolvedLeaveOuts {
          switch item {
          case .path(let p):
            normalizedPaths.append(p)
            nextArgv += ["--leave-out-path", p]
          case .name(let n):
            normalizedNames.append(n)
            nextArgv += ["--leave-out-name", n]
          }
        }
        try CLIConfirmation.require(
          providedToken: request.confirmToken,
          command: "backup on",
          facts: [
            "folderId": .int(folderID),
            "previousHistory": .string(backupHistoryCLIString(existedWear.settings.history)),
            "nextHistory": .string(historyRaw),
            "leaveOutPaths": .array(normalizedPaths.sorted().map(JSONValue.string)),
            "leaveOutNames": .array(normalizedNames.sorted().map(JSONValue.string)),
          ],
          consequences: [alert.title, alert.message],
          nextBaseArgv: nextArgv)
      }

      try host.backup.putOn(
        folderID: folderID,
        settings: BackupSettings(history: history),
        leftOut: resolvedLeaveOuts,
        updatingHistory: existedWear == nil || historyRaw != nil)

      if existedWear != nil, !resolvedLeaveOuts.isEmpty {
        await MainActor.run { host.cancelBackupIfRunning(folderID: folderID) }
      }
      await MainActor.run { host }.refreshAndWriteBackupStatus()

      let isSignedIn = await MainActor.run { host }.isSignedInToGoogle()
      let awaitingConfirm = await MainActor.run { host.isAwaitingAccountConfirmation() }
      let storedLeftOut = try host.backup.leftOut(folderID: folderID)
      let actualHistory = (try host.backup.wear(folderID: folderID))?.settings.history ?? history

      var result: [String: JSONValue] = [
        "folder": try encodeFolderFromStore(folder),
        "history": .string(backupHistoryCLIString(actualHistory)),
        "leftOut": .array(storedLeftOut.map(encodeLeaveOut)),
        "needsGoogleSignIn": .bool(!isSignedIn),
        "needsAccountConfirmation": .bool(isSignedIn && awaitingConfirm),
      ]
      if !isSignedIn {
        result["next"] = .array([
          .string("dirbuff"), .string("backup"), .string("account"), .string("sign-in"),
        ])
      } else if awaitingConfirm {
        result["next"] = .array([
          .string("dirbuff"), .string("backup"), .string("account"), .string("status"),
        ])
      }
      return .object(result)
    }
  }

  func handleBackupSet(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let historyRaw = request.params["history"]!.stringValue!
    let nextHistory = try parseBackupHistory(historyRaw)

    return try await runAuthorizedMutation {
      let folder = try resolveExistingFolder(ref)
      let folderID = try requireFolderID(folder)
      guard let wear = try host.backup.wear(folderID: folderID) else {
        throw CLIErrorPayload(
          code: .buffNotWorn,
          message: "Folder '\(folder.path)' does not currently wear Backup.",
          hint: "Enable Backup first with 'dirbuff backup on \(folderID)'.")
      }
      let previousHistory = wear.settings.history
      if nextHistory.keepsLess(than: previousHistory) {
        let name = URL(fileURLWithPath: folder.path).lastPathComponent
        let alert = BackupAlert.shorterHistory(nextHistory, folderName: name)
        try CLIConfirmation.require(
          providedToken: request.confirmToken,
          command: "backup set",
          facts: [
            "folderId": .int(folderID),
            "previousHistory": .string(backupHistoryCLIString(previousHistory)),
            "nextHistory": .string(historyRaw),
          ],
          consequences: [alert.title, alert.message],
          nextBaseArgv: ["dirbuff", "backup", "set", String(folderID), "--history", historyRaw])
      }
      try host.backup.save(BackupSettings(history: nextHistory), folderID: folderID)
      await MainActor.run { host }.refresh()
      return .object([
        "folderId": .int(folderID),
        "path": .string(folder.path),
        "previousHistory": .string(backupHistoryCLIString(previousHistory)),
        "history": .string(historyRaw),
      ])
    }
  }

  func handleBackupOff(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let isDeletingBackup = request.params["deleteBackup"]?.boolValue ?? false

    return try await runAuthorizedMutation {
      let folder = try resolveExistingFolder(ref)
      let folderID = try requireFolderID(folder)
      guard let wear = try host.backup.wear(folderID: folderID) else {
        throw CLIErrorPayload(
          code: .buffNotWorn,
          message: "Folder '\(folder.path)' does not currently wear Backup.")
      }
      let name = URL(fileURLWithPath: folder.path).lastPathComponent
      let alert = BackupAlert.takeOff(folderName: name)
      var consequences = [alert.title, alert.message]
      if isDeletingBackup {
        consequences.append(
          "This folder's backup snapshots in Google Drive will be scheduled for permanent deletion at the next daily upkeep and cannot be brought back."
        )
      }
      var nextArgv = ["dirbuff", "backup", "off", String(folderID)]
      if isDeletingBackup { nextArgv += ["--delete-backup"] }

      try CLIConfirmation.require(
        providedToken: request.confirmToken,
        command: "backup off",
        facts: [
          "folderId": .int(folderID),
          "path": .string(folder.path),
          "history": .string(backupHistoryCLIString(wear.settings.history)),
          "wearStartedAt": .string(CLICoding.iso8601(wear.lastRunAt)),
          "deleteBackup": .bool(isDeletingBackup),
        ],
        consequences: consequences,
        nextBaseArgv: nextArgv)

      await MainActor.run { host.cancelBackupIfRunning(folderID: folderID) }
      try host.backup.takeOff(folderID: folderID, isDeletingBackup: isDeletingBackup)
      await MainActor.run { host }.refreshAndWriteBackupStatus()
      return .object([
        "folderId": .int(folderID),
        "path": .string(folder.path),
        "removed": .bool(true),
        "remoteBackupDeletion": .string(isDeletingBackup ? "scheduled_at_next_upkeep" : "kept"),
      ])
    }
  }

  // MARK: backup now / check / preview

  func handleBackupNow() async -> JSONValue {
    let disposition = await MainActor.run { host.triggerBackUpNow() }
    return .object([
      "disposition": .string(disposition.statusString),
      "detail": disposition.detail.map(JSONValue.string) ?? .null,
    ])
  }

  func handleBackupCheck(_ request: CLIRequest) async throws -> JSONValue {
    let runtime = await MainActor.run { host.runtimeSnapshot(now: Date()) }
    guard runtime.licence.mayClean else {
      throw CLIErrorPayload(
        code: .licenceRequired,
        message: runtime.licence.refusal ?? "DirBuff's licence does not allow Backup checks.")
    }
    guard runtime.isSignedInToGoogle else {
      throw CLIErrorPayload(
        code: .accountRequired, message: "Sign in to Google Drive before running a backup check.")
    }
    if runtime.isPausedForUpdate {
      throw CLIErrorPayload(
        code: .appBusy, message: "DirBuff is preparing to relaunch for an update.")
    }
    switch runtime.driveState {
    case .signedOut, .otherAccount, .notSignedIn, .full, .backupGone, .backupInBin:
      throw CLIErrorPayload(
        code: .accountRequired,
        message: "The Google Drive account currently needs attention before running a check.",
        details: ["driveState": encodeDriveState(runtime.driveState)])
    case .ready, .partMissing, .waiting:
      break
    }

    let spec = CommandRegistry.byID["backup check"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: "backup-check",
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        await context.update(
          waitingFor: .set(nil), progress: .set(CLIJobProgress(phase: "checking_repository")))
        guard let result = try await service.host.backup.check() else {
          return .object([
            "hasRepository": .bool(false),
            "message": .string("No backup repository exists yet on this Mac."),
          ])
        }
        await MainActor.run { service.host }.refreshAndWriteBackupStatus()
        return .object([
          "hasRepository": .bool(true),
          "check": service.encodeBackupCheck(result),
        ])
      }
    }
  }

  func handleBackupPreview(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let extraPaths = request.params["leaveOutPath"]?.arrayValue?.compactMap(\.stringValue) ?? []
    let extraNames = request.params["leaveOutName"]?.arrayValue?.compactMap(\.stringValue) ?? []

    let resolved = try resolveFolderOrDirectory(ref)
    let existingLeftOut: [LeaveOut] =
      try resolved.existing.flatMap { folder in
        let id = try requireFolderID(folder)
        return (try? host.backup.leftOut(folderID: id)) ?? []
      } ?? []
    let proposedLeftOut = try resolveLeaveOutsToAdd(
      paths: extraPaths, names: extraNames, in: resolved.url)
    let combined = Array(Set(existingLeftOut + proposedLeftOut))

    let spec = CommandRegistry.byID["backup preview"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let service = self
    let folderURL = resolved.url
    let folderID = resolved.existing?.id

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: nil,
      waitSeconds: waitSeconds
    ) { context in
      await context.update(progress: .set(CLIJobProgress(phase: "scanning_exclusions")))
      let preview = try await service.host.backup.previewExclusions(
        at: folderURL, leftOut: combined)
      let homeDefaults: [JSONValue] = preview.homeDefaults.map { item in
        .object([
          "kind": .string(item.kind.rawValue),
          "relativePath": .string(item.relativePath),
        ])
      }
      let ruleOnlyDefaults: JSONValue = .object([
        "buildFolderNames": .array(BackupDefaults.buildFolderNames.map(JSONValue.string)),
        "systemAndVolumeNames": .array(
          ([".DS_Store"] + BackupDefaults.volumeMetadataNames).map(JSONValue.string)),
      ])
      return .object([
        "folderId": folderID.map(JSONValue.int) ?? .null,
        "folderPath": .string(preview.folderPath),
        "walkedAt": .string(CLICoding.iso8601(preview.walkedAt)),
        "note": .string(
          "This scan reports what DirBuff's exclusion rules skip and any unreadable directories; it does not calculate total upload size."
        ),
        "isPartial": .bool(preview.unreadableDirectoryCount > 0),
        "unreadableDirectoryCount": .int(Int64(preview.unreadableDirectoryCount)),
        "unreadableDirectorySamples": .array(
          preview.unreadableDirectorySamples.map(JSONValue.string)),
        "userLeftOut": .array(preview.userLeftOut.map(service.encodeLeaveOut)),
        "homeDefaults": .array(homeDefaults),
        "ownFolders": .array(preview.ownFolders.map(JSONValue.string)),
        "walk": service.encodeBackupWalk(preview.walk),
        "ruleOnlyDefaults": ruleOnlyDefaults,
      ])
    }
  }

  // MARK: backup left-out

  func handleBackupLeftOutList(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let folder = try resolveExistingFolder(ref)
    let folderID = try requireFolderID(folder)
    guard let wear = try host.backup.wear(folderID: folderID) else {
      throw CLIErrorPayload(
        code: .buffNotWorn,
        message: "Folder '\(folder.path)' does not currently wear Backup.")
    }
    let status = try host.backup.read(wear)
    let runtime = await MainActor.run { host.runtimeSnapshot(now: Date()) }
    let report = runtime.reports.first { $0.folder.id == folderID }
    let page = report.flatMap {
      LeftOutPageState($0, ownFolders: host.backup.ownFolderPaths)
    }

    let homeDefaults: [JSONValue] = BackupDefaults.homeExclusions(
      inside: folder.path, home: NSHomeDirectory()
    ).map { kind, fullPath in
      .object([
        "kind": .string(kind.rawValue),
        "relativePath": .string(
          String(
            fullPath.dropFirst(BackupDefaults.trimmedPath(folder.path).count).drop { $0 == "/" })
        ),
        "existsOnDisk": .bool(LeftOutPageState.pathExists(fullPath)),
      ])
    }

    return .object([
      "folderId": .int(folderID),
      "path": .string(folder.path),
      "isFolderAvailable": .bool(page?.isFolderAvailable ?? true),
      "unavailableNote": page?.unavailableNote.map(JSONValue.string) ?? .null,
      "userLeftOut": .array(status.leftOut.map(encodeLeaveOut)),
      "homeDefaults": .array(homeDefaults),
      "latestWalk": status.walk.map(encodeBackupWalk) ?? .null,
      "ruleOnlyDefaults": .object([
        "buildFolderNames": .array(BackupDefaults.buildFolderNames.map(JSONValue.string)),
        "systemAndVolumeNames": .array(
          ([".DS_Store"] + BackupDefaults.volumeMetadataNames).map(JSONValue.string)),
      ]),
    ])
  }

  func handleBackupLeftOutAdd(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let rawPaths = request.params["paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
    let rawNames = request.params["names"]?.arrayValue?.compactMap(\.stringValue) ?? []
    guard !rawPaths.isEmpty || !rawNames.isEmpty else {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Specify at least one --path or --name to leave out.")
    }

    return try await runAuthorizedMutation {
      let folder = try resolveExistingFolder(ref)
      let folderID = try requireFolderID(folder)
      guard try host.backup.wear(folderID: folderID) != nil else {
        throw CLIErrorPayload(
          code: .buffNotWorn,
          message: "Folder '\(folder.path)' does not currently wear Backup.")
      }
      // Paths must exist inside the located folder on disk so exact APFS casing is recorded.
      let folderURL: URL
      if !rawPaths.isEmpty {
        folderURL = try host.engine.locate(folderID: folderID).url
      } else {
        folderURL = URL(fileURLWithPath: folder.path)
      }
      let resolved = try resolveLeaveOutsToAdd(paths: rawPaths, names: rawNames, in: folderURL)
      let existing = Set(try host.backup.leftOut(folderID: folderID))
      let added = resolved.filter { !existing.contains($0) }
      if !added.isEmpty {
        try host.backup.leaveOut(added, folderID: folderID)
        await MainActor.run { host.cancelBackupIfRunning(folderID: folderID) }
        await MainActor.run { host }.refreshAndWriteBackupStatus()
      }
      let current = try host.backup.leftOut(folderID: folderID)
      return .object([
        "folderId": .int(folderID),
        "path": .string(folder.path),
        "added": .array(added.map(encodeLeaveOut)),
        "alreadyPresentCount": .int(Int64(resolved.count - added.count)),
        "leftOut": .array(current.map(encodeLeaveOut)),
      ])
    }
  }

  func handleBackupLeftOutRemove(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let rawPaths = request.params["paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
    let rawNames = request.params["names"]?.arrayValue?.compactMap(\.stringValue) ?? []
    guard !rawPaths.isEmpty || !rawNames.isEmpty else {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Specify at least one --path or --name to bring back.")
    }

    return try await runAuthorizedMutation {
      let folder = try resolveExistingFolder(ref)
      let folderID = try requireFolderID(folder)
      guard try host.backup.wear(folderID: folderID) != nil else {
        throw CLIErrorPayload(
          code: .buffNotWorn,
          message: "Folder '\(folder.path)' does not currently wear Backup.")
      }
      // Match stored entries directly — works even when the file is deleted or the drive is
      // unplugged. Also accepts full paths inside `folder.path` (symmetric with `left-out add`).
      let stored = Set(try host.backup.leftOut(folderID: folderID))
      var folderPrefixes = [CLIPath.normalizeLexical(folder.path)]
      if let canonicalFolder = try? Engine.validatedFolderURL(
        URL(fileURLWithPath: folder.path)
      ).path, !folderPrefixes.contains(canonicalFolder) {
        folderPrefixes.append(canonicalFolder)
      }
      var seen = Set<LeaveOut>()
      var requested: [LeaveOut] = []
      var missing: [String] = []
      for rawPath in rawPaths {
        if let matched = matchStoredLeaveOutPath(
          rawPath, stored: stored, folderPrefixes: folderPrefixes)
        {
          if seen.insert(matched).inserted { requested.append(matched) }
        } else {
          missing.append("path:\(rawPath)")
        }
      }
      for rawName in rawNames {
        let item = LeaveOut.name(rawName)
        if stored.contains(item) {
          if seen.insert(item).inserted { requested.append(item) }
        } else {
          missing.append("name:\(rawName)")
        }
      }
      guard missing.isEmpty else {
        throw CLIErrorPayload(
          code: .notFound,
          message: "Leave-out entry not found: \(missing.joined(separator: ", ")).",
          hint: "Run 'dirbuff backup left-out list \(folderID)' to inspect exact stored values.")
      }
      for item in requested {
        _ = try host.backup.bringBack(item, folderID: folderID)
      }
      await MainActor.run { host }.refresh()
      await MainActor.run { host.markBackupChanged(folderID: folderID) }
      await MainActor.run { host }.refreshAndWriteBackupStatus()
      let current = try host.backup.leftOut(folderID: folderID)
      return .object([
        "folderId": .int(folderID),
        "path": .string(folder.path),
        "removed": .array(requested.map(encodeLeaveOut)),
        "leftOut": .array(current.map(encodeLeaveOut)),
      ])
    }
  }

  // MARK: Helpers & Encoders

  private func matchStoredLeaveOutPath(
    _ rawPath: String, stored: Set<LeaveOut>, folderPrefixes: [String]
  ) -> LeaveOut? {
    let verbatim = LeaveOut.path(rawPath.split(separator: "/").joined(separator: "/"))
    if stored.contains(verbatim) { return verbatim }
    guard rawPath.hasPrefix("/") else { return nil }

    let normalizedAbs = CLIPath.normalizeLexical(rawPath)
    var candidates = [normalizedAbs]
    // Resolve only existing ancestor directories via `Engine.validatedFolderURL` (using `realpath`,
    // matching `Engine.add`'s `/private/var` canonicalization), while preserving the final
    // component's exact spelling and working even if the item or parent directories were deleted.
    var cursor = URL(fileURLWithPath: normalizedAbs)
    var tail: [String] = []
    while cursor.path != "/" {
      let component = cursor.lastPathComponent
      let parent = cursor.deletingLastPathComponent()
      tail.append(component)
      cursor = parent
      if let resolvedAncestor = try? Engine.validatedFolderURL(cursor) {
        let rebuilt = tail.reversed().reduce(resolvedAncestor) {
          $0.appendingPathComponent($1)
        }.path
        if rebuilt != normalizedAbs { candidates.append(rebuilt) }
        break
      }
    }

    for candidate in candidates {
      for base in folderPrefixes {
        let prefix = base == "/" ? "/" : (base.hasSuffix("/") ? base : base + "/")
        guard candidate.hasPrefix(prefix) else { continue }
        let rel = String(candidate.dropFirst(prefix.count))
          .split(separator: "/").joined(separator: "/")
        if !rel.isEmpty {
          let item = LeaveOut.path(rel)
          if stored.contains(item) { return item }
        }
      }
    }
    return nil
  }

  func resolveLeaveOutsToAdd(paths: [String], names: [String], in folderURL: URL) throws
    -> [LeaveOut]
  {
    var seen = Set<LeaveOut>()
    var result: [LeaveOut] = []
    for rawPath in paths {
      let itemURL: URL =
        if rawPath.hasPrefix("/") {
          URL(fileURLWithPath: rawPath)
        } else {
          folderURL.appendingPathComponent(rawPath)
        }
      let resolved = try LeaveOutPath.resolve(itemURL, inside: folderURL)
      if seen.insert(resolved).inserted { result.append(resolved) }
    }
    for rawName in names {
      let validated: LeaveOut
      do {
        validated = try LeaveOut.name(rawName).validated()
      } catch {
        throw BackupBuff.Failure(error)
      }
      if seen.insert(validated).inserted { result.append(validated) }
    }
    return result
  }

  func encodeLeaveOut(_ item: LeaveOut) -> JSONValue {
    switch item {
    case .path(let path): .object(["kind": .string("path"), "value": .string(path)])
    case .name(let name): .object(["kind": .string("name"), "value": .string(name)])
    }
  }

  func encodeBackupWalk(_ walk: BackupWalk) -> JSONValue {
    func found(_ f: BackupWalk.Found) -> JSONValue {
      .object([
        "totalCount": .int(Int64(f.totalCount)),
        "samples": .array(f.paths.map(JSONValue.string)),
        "isTruncated": .bool(f.totalCount > f.paths.count),
      ])
    }
    return .object([
      "walkedAt": .string(CLICoding.iso8601(walk.walkedAt)),
      "onlyInICloud": found(walk.onlyInICloud),
      "timeMachine": found(walk.timeMachine),
      "caches": found(walk.caches),
      "buildFolders": found(walk.buildFolders),
    ])
  }

  func encodeBackupAttempt(_ attempt: BackupAttempt) -> JSONValue {
    .object([
      "startedAt": .string(CLICoding.iso8601(attempt.startedAt)),
      "endedAt": attempt.endedAt.map { .string(CLICoding.iso8601($0)) } ?? .null,
      "outcome": .string(attempt.outcome.rawValue),
      "snapshotId": attempt.snapshotID.map(JSONValue.string) ?? .null,
      "filesNew": .int(Int64(attempt.filesNew)),
      "filesChanged": .int(Int64(attempt.filesChanged)),
      "bytesAdded": .int(attempt.bytesAdded),
      "skippedCount": .int(Int64(attempt.skippedCount)),
      "error": attempt.error.map(JSONValue.string) ?? .null,
    ])
  }
}
