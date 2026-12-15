import DirBuffCLICore
import DirBuffCore
import DirBuffKit
import DirBuffUI
import Foundation

extension CLIService {
  // MARK: folders

  func handleFoldersList() async throws -> JSONValue {
    let now = Date()
    let runtime = await MainActor.run { host.runtimeSnapshot(now: now) }
    let states = FolderState.all(
      runtime.reports, licence: runtime.licence, working: runtime.workingTemporaryFolderIDs,
      progress: runtime.temporaryProgress, backingUp: runtime.backingUpFolderIDs,
      backupProgress: runtime.backupProgress, resumingBackup: runtime.resumingBackupFolderIDs,
      now: now)
    let stateByID = Dictionary(uniqueKeysWithValues: states.map { ($0.id, $0) })
    let items = runtime.reports.compactMap { report -> JSONValue? in
      guard let id = report.folder.id else { return nil }
      return encodeFolderSummary(report: report, state: stateByID[id])
    }
    return .object(["folders": .array(items)])
  }

  func handleFoldersGet(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let folder = try resolveExistingFolder(ref)
    let folderID = try requireFolderID(folder)
    let now = Date()
    let runtime = await MainActor.run { host.runtimeSnapshot(now: now) }
    let report = runtime.reports.first { $0.folder.id == folderID }
    let states = FolderState.all(
      runtime.reports, licence: runtime.licence, working: runtime.workingTemporaryFolderIDs,
      progress: runtime.temporaryProgress, backingUp: runtime.backingUpFolderIDs,
      backupProgress: runtime.backupProgress, resumingBackup: runtime.resumingBackupFolderIDs,
      now: now)
    let state = states.first { $0.id == folderID }
    if let report {
      return encodeFolderSummary(report: report, state: state)
    }
    return try encodeFolderFromStore(folder)
  }

  func handleFoldersAdd(_ request: CLIRequest) async throws -> JSONValue {
    let path = request.params["path"]!.stringValue!
    let url = URL(fileURLWithPath: path)
    return try await runAuthorizedMutation {
      let resolved = try Engine.validatedFolderURL(url)
      let existed = try host.engine.store.folder(path: resolved.path) != nil
      let folder = try host.engine.add(resolved)
      await MainActor.run { host }.refresh()
      return .object([
        "alreadyAdded": .bool(existed),
        "folder": try encodeFolderFromStore(folder),
      ])
    }
  }

  func handleFoldersLocate(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let newPath = request.params["newPath"]!.stringValue!
    return try await runAuthorizedMutation {
      let existing = try resolveExistingFolder(ref)
      let folderID = try requireFolderID(existing)
      let previousPath = existing.path
      try host.engine.relocate(folderID: folderID, to: URL(fileURLWithPath: newPath))
      await MainActor.run { host }.refresh()
      guard let updated = try host.engine.store.folder(id: folderID) else {
        throw CLIErrorPayload(code: .folderNotFound, message: "Folder \(folderID) was not found.")
      }
      return .object([
        "previousPath": .string(previousPath),
        "folder": try encodeFolderFromStore(updated),
      ])
    }
  }

  func handleFoldersRemove(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    return try await runAuthorizedMutation {
      let folder = try resolveExistingFolder(ref)
      let folderID = try requireFolderID(folder)
      let wearsTemp = try host.temporary.wear(folderID: folderID) != nil
      let wearsBackup = try host.backup.wear(folderID: folderID) != nil
      let name = URL(fileURLWithPath: folder.path).lastPathComponent
      var consequences = [
        "DirBuff forgets \(name) (\(folder.path)), its settings and its History.",
        "Nothing in the folder on disk is touched.",
      ]
      if wearsBackup {
        consequences.append(
          "Backup stops for \(name); files already uploaded to Google Drive stay there.")
      }
      try CLIConfirmation.require(
        providedToken: request.confirmToken,
        command: "folders remove",
        facts: [
          "folderId": .int(folderID),
          "path": .string(folder.path),
          "wearsTemporary": .bool(wearsTemp),
          "wearsBackup": .bool(wearsBackup),
        ],
        consequences: consequences,
        nextBaseArgv: ["dirbuff", "folders", "remove", String(folderID)])

      try host.engine.remove(folder)
      await MainActor.run { host }.refreshAndWriteBackupStatus()
      return .object([
        "removed": .bool(true),
        "folderId": .int(folderID),
        "path": .string(folder.path),
      ])
    }
  }

  // MARK: temporary

  func handleTemporaryOn(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let hasExplicitOverrides =
      request.params["rule"] != nil
      || request.params["maxAgeDays"] != nil
      || request.params["sizeLimitGb"] != nil
      || request.params["disposal"] != nil

    return try await runAuthorizedMutation {
      try await requireLicenceAllowsBuffs()
      let resolvedFolder: (existing: Folder?, url: URL) = try resolveFolderOrDirectory(ref)
      if let refusal = host.temporary.refusal(for: resolvedFolder.url) {
        throw refusal
      }

      let currentWear: Wear<TemporarySettings>? = try resolvedFolder.existing.flatMap {
        try host.temporary.wear(folderID: try requireFolderID($0))
      }
      let baseSettings = currentWear?.settings ?? host.temporary.defaultSettings
      let nextSettings = try applyTemporaryParams(request.params, to: baseSettings)

      // Require confirmation whenever effective disposal is permanent deletion (including `automatic`)
      // and the folder wasn't already deleting permanently.
      let wasDeleting = currentWear?.settings.disposal == .delete
      if nextSettings.disposal == .delete && !wasDeleting {
        let name = resolvedFolder.url.lastPathComponent
        var nextArgv = ["dirbuff", "temporary", "on", resolvedFolder.url.path]
        nextArgv += temporaryFlagArgv(from: request.params)
        try CLIConfirmation.require(
          providedToken: request.confirmToken,
          command: "temporary on",
          facts: [
            "path": .string(resolvedFolder.url.path),
            "rule": .string(nextSettings.rule.rawValue),
            "maxAgeDays": .int(Int64(nextSettings.maxAgeDays)),
            "sizeLimit": .int(nextSettings.sizeLimit),
            "effectiveDisposal": .string(nextSettings.disposal.rawValue),
          ],
          consequences: [
            "Files cleared from \(name) will be deleted permanently (not moved to the \(SystemBin.name)) and cannot be put back.",
            nextSettings.rule == .automatic
              ? "The Automatic rule always deletes permanently when free disk space drops below 10%."
              : "Every scheduled hourly clean-up will permanently delete items matching this rule.",
          ],
          nextBaseArgv: nextArgv)
      }

      let folder: Folder
      if let existing = resolvedFolder.existing {
        folder = existing
      } else {
        folder = try host.engine.add(resolvedFolder.url)
      }
      let folderID = try requireFolderID(folder)
      try host.temporary.putOn(
        folderID: folderID, settings: nextSettings,
        replacingSettings: currentWear == nil || hasExplicitOverrides)
      await MainActor.run { host }.refresh()
      let wear = try host.temporary.wear(folderID: folderID)
      let status = try? host.temporary.preview(
        at: resolvedFolder.url, settings: wear?.settings ?? nextSettings,
        lastRunAt: wear?.lastRunAt)
      return .object([
        "folder": try encodeFolderFromStore(folder),
        "settings": encodeTemporarySettings(wear?.settings ?? nextSettings),
        "dueNowCount": status.map { .int(Int64($0.dueNow.count)) } ?? .null,
      ])
    }
  }

  func handleTemporarySet(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let hasAny =
      request.params["rule"] != nil
      || request.params["maxAgeDays"] != nil
      || request.params["sizeLimitGb"] != nil
      || request.params["disposal"] != nil
    guard hasAny else {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message:
          "Specify at least one Temporary setting (--rule, --max-age-days, --size-limit-gb, or --disposal)."
      )
    }

    return try await runAuthorizedMutation {
      let folder = try resolveExistingFolder(ref)
      let folderID = try requireFolderID(folder)
      guard let wear = try host.temporary.wear(folderID: folderID) else {
        throw CLIErrorPayload(
          code: .buffNotWorn,
          message: "Folder '\(folder.path)' does not currently wear Temporary.",
          hint: "Enable Temporary first with 'dirbuff temporary on \(folderID)'.")
      }
      let previousSettings = wear.settings
      let nextSettings = try applyTemporaryParams(request.params, to: previousSettings)

      if nextSettings.disposal == .delete && previousSettings.disposal != .delete {
        let name = URL(fileURLWithPath: folder.path).lastPathComponent
        var nextArgv = ["dirbuff", "temporary", "set", String(folderID)]
        nextArgv += temporaryFlagArgv(from: request.params)
        try CLIConfirmation.require(
          providedToken: request.confirmToken,
          command: "temporary set",
          facts: [
            "folderId": .int(folderID),
            "previousEffectiveDisposal": .string(previousSettings.disposal.rawValue),
            "nextRule": .string(nextSettings.rule.rawValue),
            "nextMaxAgeDays": .int(Int64(nextSettings.maxAgeDays)),
            "nextSizeLimit": .int(nextSettings.sizeLimit),
            "nextEffectiveDisposal": .string(nextSettings.disposal.rawValue),
          ],
          consequences: [
            "Delete files from \(name) permanently?",
            "They won't be moved to the \(SystemBin.name), so they can't be put back.",
          ],
          nextBaseArgv: nextArgv)
      }

      try host.temporary.save(nextSettings, folderID: folderID)
      await MainActor.run { host }.refresh()
      let located = try? host.engine.locate(folderID: folderID)
      let updatedWear = try host.temporary.wear(folderID: folderID)
      let preview = located.flatMap { loc in
        updatedWear.flatMap { try? host.temporary.read(loc, $0) }
      }
      return .object([
        "folderId": .int(folderID),
        "path": .string(folder.path),
        "previousSettings": encodeTemporarySettings(previousSettings),
        "settings": encodeTemporarySettings(nextSettings),
        "dueNowCount": preview.map { .int(Int64($0.dueNow.count)) } ?? .null,
        "dueNowBytes": preview.map { .int($0.dueNow.reduce(0) { $0 + $1.item.size }) } ?? .null,
      ])
    }
  }

  func handleTemporaryOff(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    return try await runAuthorizedMutation {
      let folder = try resolveExistingFolder(ref)
      let folderID = try requireFolderID(folder)
      guard let wear = try host.temporary.wear(folderID: folderID) else {
        throw CLIErrorPayload(
          code: .buffNotWorn,
          message: "Folder '\(folder.path)' does not currently wear Temporary.")
      }
      let name = URL(fileURLWithPath: folder.path).lastPathComponent
      try CLIConfirmation.require(
        providedToken: request.confirmToken,
        command: "temporary off",
        facts: [
          "folderId": .int(folderID),
          "path": .string(folder.path),
          "rule": .string(wear.settings.rule.rawValue),
        ],
        consequences: [
          "Take Temporary off \(name)?",
          "Its Temporary settings will be forgotten; adding Temporary again starts from defaults.",
        ],
        nextBaseArgv: ["dirbuff", "temporary", "off", String(folderID)])

      try host.temporary.takeOff(folderID: folderID)
      await MainActor.run { host }.refresh()
      return .object([
        "folderId": .int(folderID),
        "path": .string(folder.path),
        "removed": .bool(true),
      ])
    }
  }

  func handleTemporaryPreview(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let now = Date()
    let nextHour = nextCleanUp(after: now)

    let targetURL: URL
    let existingFolder: Folder?
    let existingWear: Wear<TemporarySettings>?
    if let existing = try? resolveExistingFolder(ref) {
      existingFolder = existing
      let folderID = try requireFolderID(existing)
      existingWear = try host.temporary.wear(folderID: folderID)
      targetURL = try host.engine.locate(folderID: folderID).url
    } else {
      existingFolder = nil
      existingWear = nil
      targetURL = try Engine.validatedFolderURL(URL(fileURLWithPath: ref))
    }

    let baseSettings = existingWear?.settings ?? host.temporary.defaultSettings
    let effectiveSettings = try applyTemporaryParams(request.params, to: baseSettings)
    // Forecast at the next scheduled clean-up hour so the agent sees exactly what goes next.
    let status = try host.temporary.preview(
      at: targetURL, settings: effectiveSettings,
      lastRunAt: existingWear?.lastRunAt ?? now, now: nextHour)
    let capacity = try? System.capacity(of: targetURL)

    let dueItems: [JSONValue] = status.dueNow.map { removal in
      .object([
        "name": .string(removal.item.url.lastPathComponent),
        "path": .string(removal.item.url.path),
        "size": .int(removal.item.size),
        "rule": .string(removal.rule.rawValue),
        "freshness": removal.item.freshness.map { .string(CLICoding.iso8601($0)) } ?? .null,
      ])
    }
    let upcomingItems: [JSONValue] = status.upcoming.prefix(200).map { item in
      .object([
        "name": .string(item.item.url.lastPathComponent),
        "path": .string(item.item.url.path),
        "size": .int(item.item.size),
        "clearsAt": .string(CLICoding.iso8601(item.date)),
      ])
    }
    let dueNowBytes: Int64 = status.dueNow.reduce(0) { $0 + $1.item.size }
    let obj: [String: JSONValue] = [
      "folderId": existingFolder?.id.map(JSONValue.int) ?? .null,
      "path": .string(status.url.path),
      "isProtectedRoot": .bool(status.isProtectedRoot),
      "isWearingTemporary": .bool(existingWear != nil),
      "nextCleanUpAt": .string(CLICoding.iso8601(nextHour)),
      "settings": encodeTemporarySettings(effectiveSettings),
      "totalItemCount": .int(Int64(status.items.count)),
      "totalBytes": .int(status.size),
      "volumeAvailableBytes": capacity.map { .int($0.available) } ?? .null,
      "volumeTotalBytes": capacity.map { .int($0.total) } ?? .null,
      "dueNowCount": .int(Int64(status.dueNow.count)),
      "dueNowBytes": .int(dueNowBytes),
      "dueNow": .array(dueItems),
      "upcomingCount": .int(Int64(status.upcoming.count)),
      "upcoming": .array(upcomingItems),
    ]
    return .object(obj)
  }

  // MARK: Helpers & Encoders

  func resolveFolderOrDirectory(_ ref: String) throws -> (existing: Folder?, url: URL) {
    if let existing = try? resolveExistingFolder(ref) {
      let folderID = try requireFolderID(existing)
      let located = try host.engine.locate(folderID: folderID)
      return (existing, located.url)
    }
    let url = try Engine.validatedFolderURL(URL(fileURLWithPath: ref))
    let existing = try host.engine.store.folder(path: url.path)
    return (existing, url)
  }

  func applyTemporaryParams(_ params: [String: JSONValue], to base: TemporarySettings) throws
    -> TemporarySettings
  {
    var settings = base
    if let ruleRaw = params["rule"]?.stringValue {
      settings.rule = try parseRule(ruleRaw)
    }
    if let ageDays = params["maxAgeDays"]?.intValue {
      guard TemporarySettings.ageDaysRange.contains(Int(ageDays)) else {
        throw CLIErrorPayload(
          code: .validationError,
          message:
            "max-age-days must be between \(TemporarySettings.ageDaysRange.lowerBound) and \(TemporarySettings.ageDaysRange.upperBound) (got \(ageDays))."
        )
      }
      settings.maxAgeDays = Int(ageDays)
    }
    if let sizeGB = params["sizeLimitGb"]?.intValue {
      guard TemporarySettings.sizeLimitGigabytesRange.contains(Int(sizeGB)) else {
        throw CLIErrorPayload(
          code: .validationError,
          message:
            "size-limit-gb must be between \(TemporarySettings.sizeLimitGigabytesRange.lowerBound) and \(TemporarySettings.sizeLimitGigabytesRange.upperBound) (got \(sizeGB))."
        )
      }
      settings.sizeLimit = sizeGB * TemporarySettings.bytesPerGigabyte
    }
    if let disposalRaw = params["disposal"]?.stringValue {
      guard let disposal = Disposal(rawValue: disposalRaw) else {
        throw CLIErrorPayload(
          code: .validationError,
          message: "Invalid disposal '\(disposalRaw)'. Expected 'bin' or 'delete'.")
      }
      if settings.rule == .automatic && disposal == .bin {
        throw CLIErrorPayload(
          code: .validationError,
          message:
            "The Automatic rule always deletes permanently and cannot be paired with '--disposal bin'."
        )
      }
      settings.chosenDisposal = disposal
    }
    return settings
  }

  private func parseRule(_ raw: String) throws -> Rule {
    switch raw {
    case "age": return .age
    case "size": return .size
    case "automatic": return .automatic
    case "empty-on-restart": return .emptyOnRestart
    default:
      throw CLIErrorPayload(
        code: .validationError,
        message: "Invalid rule '\(raw)'. Expected: age, size, automatic, empty-on-restart.")
    }
  }

  private func ruleCLIString(_ rule: Rule) -> String {
    switch rule {
    case .age: "age"
    case .size: "size"
    case .automatic: "automatic"
    case .emptyOnRestart: "empty-on-restart"
    }
  }

  private func temporaryFlagArgv(from params: [String: JSONValue]) -> [String] {
    var argv: [String] = []
    if let rule = params["rule"]?.stringValue { argv += ["--rule", rule] }
    if let days = params["maxAgeDays"]?.intValue { argv += ["--max-age-days", String(days)] }
    if let gb = params["sizeLimitGb"]?.intValue { argv += ["--size-limit-gb", String(gb)] }
    if let disp = params["disposal"]?.stringValue { argv += ["--disposal", disp] }
    return argv
  }

  func encodeTemporarySettings(_ settings: TemporarySettings) -> JSONValue {
    .object([
      "rule": .string(ruleCLIString(settings.rule)),
      "maxAgeDays": .int(Int64(settings.maxAgeDays)),
      "sizeLimitBytes": .int(settings.sizeLimit),
      "sizeLimitGb": .int(settings.sizeLimit / TemporarySettings.bytesPerGigabyte),
      "chosenDisposal": .string(settings.chosenDisposal.rawValue),
      "effectiveDisposal": .string(settings.disposal.rawValue),
    ])
  }

  func encodeFolderFromStore(_ folder: Folder) throws -> JSONValue {
    let id = try requireFolderID(folder)
    let tempWear = try host.temporary.wear(folderID: id)
    let backupWear = try host.backup.wear(folderID: id)
    var buffs: [JSONValue] = []
    if let tempWear {
      buffs.append(
        .object([
          "buff": .string("temporary"),
          "isPausedByLicence": .bool(tempWear.isPausedByLicence),
          "lastRunAt": .string(CLICoding.iso8601(tempWear.lastRunAt)),
          "settings": encodeTemporarySettings(tempWear.settings),
        ]))
    }
    if let backupWear {
      buffs.append(
        .object([
          "buff": .string("backup"),
          "isPausedByLicence": .bool(backupWear.isPausedByLicence),
          "lastRunAt": .string(CLICoding.iso8601(backupWear.lastRunAt)),
          "settings": .object([
            "history": .string(backupHistoryCLIString(backupWear.settings.history))
          ]),
        ]))
    }
    return .object([
      "id": .int(id),
      "name": .string(URL(fileURLWithPath: folder.path).lastPathComponent),
      "path": .string(folder.path),
      "createdAt": .string(CLICoding.iso8601(folder.createdAt)),
      "accessLostAt": folder.accessLostAt.map { .string(CLICoding.iso8601($0)) } ?? .null,
      "missingSince": folder.missingSince.map { .string(CLICoding.iso8601($0)) } ?? .null,
      "isProtectedForTemporary": .bool(System.isProtected(URL(fileURLWithPath: folder.path))),
      "buffs": .array(buffs),
    ])
  }

  func encodeFolderSummary(report: FolderReport, state: FolderState?) -> JSONValue {
    let folder = report.folder
    let id = folder.id ?? -1
    let locationStatus: String =
      switch report.problem {
      case nil: "available"
      case .missing: "missing"
      case .unreachable: "unreachable"
      case .noAccess: "no_access"
      }
    var buffEntries: [JSONValue] = []
    if let tempWear = report.temporaryWear {
      let row = state?.buffs.first { $0.buff == .temporary }
      buffEntries.append(
        encodeBuffEntry(
          buff: "temporary", isPausedByLicence: tempWear.isPausedByLicence,
          lastRunAt: tempWear.lastRunAt, settings: encodeTemporarySettings(tempWear.settings),
          row: row))
    }
    if let backupWear = report.backupWear {
      let row = state?.buffs.first { $0.buff == .backup }
      buffEntries.append(
        encodeBuffEntry(
          buff: "backup", isPausedByLicence: backupWear.isPausedByLicence,
          lastRunAt: backupWear.lastRunAt,
          settings: .object([
            "history": .string(backupHistoryCLIString(backupWear.settings.history))
          ]),
          row: row))
    }
    return .object([
      "id": .int(id),
      "name": .string(URL(fileURLWithPath: folder.path).lastPathComponent),
      "path": .string(folder.path),
      "locationStatus": .string(locationStatus),
      "createdAt": .string(CLICoding.iso8601(folder.createdAt)),
      "accessLostAt": folder.accessLostAt.map { .string(CLICoding.iso8601($0)) } ?? .null,
      "missingSince": folder.missingSince.map { .string(CLICoding.iso8601($0)) } ?? .null,
      "isProtectedForTemporary": .bool(System.isProtected(URL(fileURLWithPath: folder.path))),
      "buffs": .array(buffEntries),
    ])
  }

  private func encodeBuffEntry(
    buff: String, isPausedByLicence: Bool, lastRunAt: Date, settings: JSONValue, row: BuffRow?
  ) -> JSONValue {
    var obj: [String: JSONValue] = [
      "buff": .string(buff),
      "isPausedByLicence": .bool(isPausedByLicence),
      "lastRunAt": .string(CLICoding.iso8601(lastRunAt)),
      "settings": settings,
    ]
    if let row {
      let stateLabel: String
      var fix: String?
      switch row.state {
      case .atRest: stateLabel = "at_rest"
      case .working: stateLabel = "working"
      case .paused(.licence): stateLabel = "paused_licence"
      case .paused(.driveUnplugged): stateLabel = "paused_drive_unplugged"
      case .paused(.waiting): stateLabel = "waiting"
      case .needsYou(let neededFix):
        stateLabel = "needs_you"
        fix = fixName(neededFix)
      }
      obj["state"] = .string(stateLabel)
      obj["statusText"] = .string(row.status)
      obj["settingText"] = .string(row.setting)
      if let fix { obj["fix"] = .string(fix) }
      if let progress = row.progress { obj["progress"] = .double(progress) }
      if row.isResuming { obj["isResuming"] = .bool(true) }
    }
    return .object(obj)
  }

  func backupHistoryCLIString(_ history: BackupHistory) -> String {
    switch history {
    case .forever: "forever"
    case .oneYear: "one-year"
    case .thirtyDays: "thirty-days"
    }
  }

  func parseBackupHistory(_ raw: String) throws -> BackupHistory {
    switch raw {
    case "forever": return .forever
    case "one-year": return .oneYear
    case "thirty-days": return .thirtyDays
    default:
      throw CLIErrorPayload(
        code: .validationError,
        message: "Invalid history '\(raw)'. Expected: forever, one-year, thirty-days.")
    }
  }
}
