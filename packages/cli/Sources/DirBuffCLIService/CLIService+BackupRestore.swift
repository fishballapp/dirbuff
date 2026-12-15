import Darwin
import DirBuffCLICore
import DirBuffCore
import DirBuffKit
import DirBuffUI
import Foundation

extension CLIService {
  // MARK: Browse & local restore

  func handleBackupSnapshots(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let folder = try resolveExistingFolder(ref)
    let folderID = try requireFolderID(folder)
    guard try host.backup.wear(folderID: folderID) != nil else {
      throw CLIErrorPayload(
        code: .buffNotWorn, message: "Folder '\(folder.path)' does not currently wear Backup.")
    }
    let password = request.secrets?.password
    let spec = CommandRegistry.byID["backup snapshots"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: nil,
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        let kept = try await service.host.backup.keptBackups(
          folderID: folderID, password: password)
        return .object([
          "folderId": .int(folderID),
          "path": .string(folder.path),
          "isFolderOnThisMac": .bool(service.host.backup.isFolderOnThisMac(folderID: folderID)),
          "snapshots": .array(
            kept.map { snap in
              .object([
                "id": .string(snap.id),
                "savedAt": .string(CLICoding.iso8601(snap.savedAt)),
              ])
            }),
        ])
      }
    }
  }

  func handleBackupBrowse(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let snapshotRef = try Self.validateSnapshotRef(
      request.params["snapshot"]?.stringValue ?? "latest")
    let rawRelPath = request.params["path"]?.stringValue ?? ""
    let relPath = try normalizeSnapshotPath(rawRelPath, allowEmpty: true)

    let folder = try resolveExistingFolder(ref)
    let folderID = try requireFolderID(folder)
    guard try host.backup.wear(folderID: folderID) != nil else {
      throw CLIErrorPayload(
        code: .buffNotWorn, message: "Folder '\(folder.path)' does not currently wear Backup.")
    }
    let password = request.secrets?.password
    let spec = CommandRegistry.byID["backup browse"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: nil,
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        let kept = try await service.resolveKeptBackup(
          snapshotRef, folderID: folderID, password: password)
        let items = try await service.host.backup.items(
          in: relPath, of: kept, folderID: folderID, password: password)
        return .object([
          "folderId": .int(folderID),
          "snapshotId": .string(kept.id),
          "savedAt": .string(CLICoding.iso8601(kept.savedAt)),
          "path": .string(relPath),
          "items": .array(items.map(service.encodeBackupItem)),
        ])
      }
    }
  }

  func handleBackupFileHistory(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let rawRelPath = request.params["path"]!.stringValue!
    let relPath = try normalizeSnapshotPath(rawRelPath, allowEmpty: false)
    let folder = try resolveExistingFolder(ref)
    let folderID = try requireFolderID(folder)
    guard try host.backup.wear(folderID: folderID) != nil else {
      throw CLIErrorPayload(
        code: .buffNotWorn, message: "Folder '\(folder.path)' does not currently wear Backup.")
    }
    let history = try host.backup.history(of: relPath, folderID: folderID)
    let encodedVersions: [JSONValue] = history.versions.map { version in
      .object([
        "snapshotId": .string(version.snapshotID),
        "savedAt": .string(CLICoding.iso8601(version.savedAt)),
        "change": .string(version.change.rawValue),
        "size": version.size.map(JSONValue.int) ?? .null,
      ])
    }
    return .object([
      "folderId": .int(folderID),
      "path": .string(relPath),
      "trackedSince": history.trackedSince.map { .string(CLICoding.iso8601($0)) } ?? .null,
      "hasEarlierVersionNotKept": .bool(history.hasEarlierVersionNotKept),
      "earlierVersionIsUnknown": .bool(history.earlierVersionIsUnknown),
      "versions": .array(encodedVersions),
    ])
  }

  func handleBackupRestoreItem(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let rawRelPath = request.params["path"]!.stringValue!
    let relPath = try normalizeSnapshotPath(rawRelPath, allowEmpty: false)
    let snapshotRef = try Self.validateSnapshotRef(
      request.params["snapshot"]?.stringValue ?? "latest")
    let rawIntoDir = request.params["into"]?.stringValue.map(URL.init(fileURLWithPath:))
    let intoDir = try rawIntoDir.map(Engine.validatedFolderURL)

    let folder = try resolveExistingFolder(ref)
    let folderID = try requireFolderID(folder)
    guard try host.backup.wear(folderID: folderID) != nil else {
      throw CLIErrorPayload(
        code: .buffNotWorn, message: "Folder '\(folder.path)' does not currently wear Backup.")
    }
    if intoDir == nil && !host.backup.isFolderOnThisMac(folderID: folderID) {
      throw CLIErrorPayload(
        code: .validationError,
        message: "'\(folder.path)' is not currently on this Mac. Specify --into <dir>.")
    }
    let password = request.secrets?.password
    let spec = CommandRegistry.byID["backup restore-item"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self
    let dedupKey = "restore-item:\(folderID):\(snapshotRef):\(relPath):\(intoDir?.path ?? "")"

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: dedupKey,
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        let kept = try await service.resolveKeptBackup(
          snapshotRef, folderID: folderID, password: password)
        let item = try await service.resolveBackupItem(
          relPath: relPath, in: kept, folderID: folderID, password: password)
        let restoredURL = try await service.host.backup.restore(
          item, from: kept, folderID: folderID, into: intoDir, password: password,
          onProgress: { progress in
            Task {
              await context.update(
                waitingFor: .set(nil),
                progress: .set(
                  CLIJobProgress(
                    phase: "restoring",
                    itemsDone: Int(progress.filesRestored),
                    itemsTotal: Int(progress.totalFiles),
                    bytesDone: Int64(progress.bytesRestored),
                    bytesTotal: Int64(progress.totalBytes))))
            }
          })
        return .object([
          "folderId": .int(folderID),
          "snapshotId": .string(kept.id),
          "savedAt": .string(CLICoding.iso8601(kept.savedAt)),
          "itemPath": .string(item.path),
          "itemKind": .string(service.backupItemKindName(item.kind)),
          "restoredPath": .string(restoredURL.path),
        ])
      }
    }
  }

  func handleBackupDownloadItem(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let rawRelPath = request.params["path"]!.stringValue!
    let relPath = try normalizeSnapshotPath(rawRelPath, allowEmpty: true)
    let snapshotRef = try Self.validateSnapshotRef(
      request.params["snapshot"]?.stringValue ?? "latest")
    let rawDestinationURL = URL(fileURLWithPath: request.params["to"]!.stringValue!)
    let validatedParent = try Engine.validatedFolderURL(
      rawDestinationURL.deletingLastPathComponent())
    let destinationURL = validatedParent.appendingPathComponent(rawDestinationURL.lastPathComponent)
    guard !FileManager.default.fileExists(atPath: destinationURL.path) else {
      throw CLIErrorPayload(
        code: .conflict,
        message:
          "Destination '\(destinationURL.path)' already exists; DirBuff never overwrites files."
      )
    }

    let folder = try resolveExistingFolder(ref)
    let folderID = try requireFolderID(folder)
    guard try host.backup.wear(folderID: folderID) != nil else {
      throw CLIErrorPayload(
        code: .buffNotWorn, message: "Folder '\(folder.path)' does not currently wear Backup.")
    }
    let password = request.secrets?.password
    let spec = CommandRegistry.byID["backup download-item"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self
    let dedupKey = "download-item:\(folderID):\(snapshotRef):\(relPath):\(destinationURL.path)"

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: dedupKey,
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        let kept = try await service.resolveKeptBackup(
          snapshotRef, folderID: folderID, password: password)
        let item: BackupItem =
          if relPath.isEmpty {
            BackupItem(path: "", kind: .folder)
          } else {
            try await service.resolveBackupItem(
              relPath: relPath, in: kept, folderID: folderID, password: password)
          }
        let downloaded = try await service.host.backup.download(
          item, from: kept, folderID: folderID, to: destinationURL, password: password)
        return .object([
          "folderId": .int(folderID),
          "snapshotId": .string(kept.id),
          "savedAt": .string(CLICoding.iso8601(kept.savedAt)),
          "itemPath": .string(item.path),
          "downloadedPath": .string(downloaded.path),
        ])
      }
    }
  }

  func handleBackupRestoreFolder(_ request: CLIRequest) async throws -> JSONValue {
    let ref = request.params["folder"]!.stringValue!
    let snapshotRef = try Self.validateSnapshotRef(
      request.params["snapshot"]?.stringValue ?? "latest")
    let rawIntoDir = request.params["into"]?.stringValue.map(URL.init(fileURLWithPath:))
    let intoDir = try rawIntoDir.map(Engine.validatedFolderURL)

    let folder = try resolveExistingFolder(ref)
    let folderID = try requireFolderID(folder)
    guard try host.backup.wear(folderID: folderID) != nil else {
      throw CLIErrorPayload(
        code: .buffNotWorn, message: "Folder '\(folder.path)' does not currently wear Backup.")
    }
    if intoDir == nil && !host.backup.isFolderOnThisMac(folderID: folderID) {
      throw CLIErrorPayload(
        code: .validationError,
        message: "'\(folder.path)' is not currently on this Mac. Specify --into <dir>.")
    }
    let password = request.secrets?.password
    let spec = CommandRegistry.byID["backup restore-folder"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self
    let dedupKey = "restore-folder:\(folderID):\(snapshotRef):\(intoDir?.path ?? "")"

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: dedupKey,
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        let kept = try await service.resolveKeptBackup(
          snapshotRef, folderID: folderID, password: password)
        let restoredURL = try await service.host.backup.restoreFolder(
          folderID: folderID, backup: kept, into: intoDir, password: password,
          onProgress: { progress in
            Task {
              await context.update(
                waitingFor: .set(nil),
                progress: .set(
                  CLIJobProgress(
                    phase: "restoring_folder",
                    itemsDone: Int(progress.filesRestored),
                    itemsTotal: Int(progress.totalFiles),
                    bytesDone: Int64(progress.bytesRestored),
                    bytesTotal: Int64(progress.totalBytes))))
            }
          })
        return .object([
          "folderId": .int(folderID),
          "snapshotId": .string(kept.id),
          "savedAt": .string(CLICoding.iso8601(kept.savedAt)),
          "restoredPath": .string(restoredURL.path),
        ])
      }
    }
  }

  // MARK: Restore from Google Drive & Keep Backing Up Here

  func handleBackupDriveMacs(_ request: CLIRequest) async throws -> JSONValue {
    let spec = CommandRegistry.byID["backup drive macs"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: "drive-macs",
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        let macs = try await service.host.backup.backedUpMacs()
        return .object([
          "macs": .array(
            macs.map { mac in
              .object([
                "id": .string(mac.id),
                "name": .string(mac.name),
                "isThisMac": .bool(mac.isThisMac),
              ])
            })
        ])
      }
    }
  }

  func handleBackupDriveFolders(_ request: CLIRequest) async throws -> JSONValue {
    let macID = request.params["macId"]!.stringValue!
    let password = request.secrets?.password
    let spec = CommandRegistry.byID["backup drive folders"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: nil,
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        let macs = try await service.host.backup.backedUpMacs()
        guard let mac = macs.first(where: { $0.id == macID }) else {
          throw CLIErrorPayload(
            code: .notFound, message: "No backed-up Mac found with ID '\(macID)'.")
        }
        let folders = try await service.host.backup.backedUpFolders(of: mac, password: password)
        let macObj: JSONValue = .object([
          "id": .string(mac.id),
          "name": .string(mac.name),
          "isThisMac": .bool(mac.isThisMac),
        ])
        let encodedFolders: [JSONValue] = folders.map { folder in
          let encodedSnaps: [JSONValue] = folder.snapshots.reversed().map { snap in
            .object([
              "id": .string(snap.id),
              "savedAt": .string(CLICoding.iso8601(snap.time)),
              "size": snap.size.map(JSONValue.int) ?? .null,
            ])
          }
          return .object([
            "series": .string(folder.series),
            "name": .string(folder.name),
            "path": .string(folder.path),
            "snapshots": .array(encodedSnaps),
          ])
        }
        return .object([
          "mac": macObj,
          "folders": .array(encodedFolders),
        ])
      }
    }
  }

  func handleBackupDriveRestore(_ request: CLIRequest) async throws -> JSONValue {
    let macID = request.params["macId"]!.stringValue!
    let series = request.params["series"]!.stringValue!
    let snapshotRef = try Self.validateSnapshotRef(
      request.params["snapshot"]?.stringValue ?? "latest")
    let destinationURL = try Engine.validatedFolderURL(
      URL(fileURLWithPath: request.params["into"]!.stringValue!))
    let password = request.secrets?.password

    let spec = CommandRegistry.byID["backup drive restore"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self
    let dedupKey = "drive-restore:\(macID):\(series):\(snapshotRef):\(destinationURL.path)"

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: dedupKey,
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        let signedInAccount = try? await MainActor.run { service.host }.signedInGoogleAccount()
        let macs = try await service.host.backup.backedUpMacs()
        guard let mac = macs.first(where: { $0.id == macID }) else {
          throw CLIErrorPayload(
            code: .notFound, message: "No backed-up Mac found with ID '\(macID)'.")
        }
        let folders = try await service.host.backup.backedUpFolders(of: mac, password: password)
        guard let targetFolder = folders.first(where: { $0.series == series }) else {
          throw CLIErrorPayload(
            code: .notFound,
            message: "No backed-up folder series '\(series)' found in \(mac.name)'s backup.")
        }
        let snapshot = try Self.resolveSnapshot(
          snapshotRef,
          in: targetFolder.snapshots,
          id: \.id,
          latest: { targetFolder.snapshots.last },
          emptyMessage: "Series '\(series)' has no snapshots.",
          notFoundMessage: "Snapshot '\(snapshotRef)' was not found in series '\(series)'.",
          hint: "Run 'dirbuff backup drive folders --mac \(macID)' to list available snapshots.")
        let restoredURL = try await service.host.backup.restore(
          snapshot, of: targetFolder, from: mac, into: destinationURL, password: password,
          onProgress: { progress in
            Task {
              await context.update(
                waitingFor: .set(nil),
                progress: .set(
                  CLIJobProgress(
                    phase: "restoring_from_drive",
                    itemsDone: Int(progress.filesRestored),
                    itemsTotal: Int(progress.totalFiles),
                    bytesDone: Int64(progress.bytesRestored),
                    bytesTotal: Int64(progress.totalBytes))))
            }
          })
        let identity = try Self.directoryIdentity(atPath: restoredURL.path)
        let receipt = CLIRestoreReceipt(
          jobID: jobID,
          accountID: signedInAccount?.accountID,
          macID: mac.id,
          macName: mac.name,
          isThisMac: mac.isThisMac,
          series: targetFolder.series,
          snapshotID: snapshot.id,
          savedAt: snapshot.time,
          restoredPath: restoredURL.path,
          directoryDevice: identity.device,
          directoryInode: identity.inode,
          folderName: targetFolder.name,
          sourcePath: targetFolder.path)
        await context.setRestoreReceipt(receipt)
        return .object([
          "receiptJobId": .string(jobID),
          "macId": .string(mac.id),
          "macName": .string(mac.name),
          "series": .string(targetFolder.series),
          "snapshotId": .string(snapshot.id),
          "savedAt": .string(CLICoding.iso8601(snapshot.time)),
          "restoredPath": .string(restoredURL.path),
        ])
      }
    }
  }

  func handleBackupDriveAdopt(_ request: CLIRequest) async throws -> JSONValue {
    let receiptIDs = request.params["restoreJobIds"]?.arrayValue?.compactMap(\.stringValue) ?? []
    guard !receiptIDs.isEmpty else {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Pass at least one completed 'backup drive restore' job ID via --restore <jobId>.")
    }

    var receipts: [CLIRestoreReceipt] = []
    for id in receiptIDs {
      receipts.append(try await jobs.restoreReceipt(forJobID: id))
    }

    // All receipts must belong to a single Mac repository.
    let distinctMacs = Set(receipts.map(\.macID))
    guard distinctMacs.count == 1, let firstReceipt = receipts.first else {
      throw CLIErrorPayload(
        code: .validationError,
        message: "All --restore receipts must come from the same Mac's backup.")
    }

    // Reject duplicate receipts for the same series, naming both.
    let bySeries = Dictionary(grouping: receipts, by: \.series)
    if let duplicate = bySeries.first(where: { $0.value.count > 1 }) {
      let ids = duplicate.value.map(\.jobID).joined(separator: ", ")
      throw CLIErrorPayload(
        code: .conflict,
        message:
          "Two restore receipts (\(ids)) target the same series '\(duplicate.key)'. Pass only one receipt per series."
      )
    }

    // Verify every restored directory still exists as the SAME real directory (not a symlink or
    // replaced folder) via (st_dev, st_ino).
    for receipt in receipts {
      try Self.verifyRestoredDirectoryIdentity(receipt)
    }

    // Verify signed-in Google account matches EVERY receipt (not just the first).
    let signedInOwner = try await MainActor.run { host }.signedInGoogleAccount()
    for receipt in receipts {
      guard let expectedAccount = receipt.accountID,
        expectedAccount == signedInOwner.accountID
      else {
        throw CLIErrorPayload(
          code: .staleReceipt,
          message:
            "Restore receipt '\(receipt.jobID)' does not match the currently signed-in Google account.",
          hint:
            "Sign back into the account used for the restore, or run 'dirbuff backup drive restore' again."
        )
      }
    }

    // Gather stable state facts for confirmation wording.
    let existingBackupFolders: [String] = try host.backup.wearers().compactMap { wear in
      try host.engine.store.folder(id: wear.folderID)?.path
    }.sorted()
    let pendingDeletions = try host.engine.store.pendingBackupDeletions()
    let expectedPendingTags = pendingDeletions.sorted()

    var consequences: [String] = []
    if firstReceipt.isThisMac {
      consequences.append(
        "The restored folder(s) will be added to DirBuff and continue their existing series in this Mac's backup."
      )
    } else {
      consequences.append(
        "This Mac will take over \(firstReceipt.macName)'s backup repository so the restored folder(s) continue without re-uploading."
      )
      consequences.append(
        "Turn Backup off on \(firstReceipt.macName) so two Macs do not back up into the same repository."
      )
      consequences.append(
        "This Mac's previous backup repository stays in Google Drive but receives no further backups."
      )
      if !existingBackupFolders.isEmpty {
        consequences.append(
          "Existing Backup folders on this Mac will switch to \(firstReceipt.macName)'s repository and run a fresh backup into it: \(existingBackupFolders.joined(separator: ", "))."
        )
      }
      if !pendingDeletions.isEmpty {
        consequences.append(
          "\(pendingDeletions.count) pending 'also delete its backup' deletion request(s) queued against the old repository will be dropped; delete that old repository manually in Drive if you want it gone."
        )
      }
    }

    var nextArgv = ["dirbuff", "backup", "drive", "adopt"]
    for id in receiptIDs { nextArgv += ["--restore", id] }
    try CLIConfirmation.require(
      providedToken: request.confirmToken,
      command: "backup drive adopt",
      facts: [
        "macId": .string(firstReceipt.macID),
        "isThisMac": .bool(firstReceipt.isThisMac),
        "accountId": .string(signedInOwner.accountID),
        "receipts": .array(
          receipts.map {
            .string(
              "\($0.jobID):\($0.series):\($0.restoredPath):\($0.directoryDevice):\($0.directoryInode)"
            )
          }),
        "existingBackupFolders": .array(existingBackupFolders.map(JSONValue.string)),
        "pendingDeletionTags": .array(expectedPendingTags.map(JSONValue.string)),
      ],
      consequences: consequences,
      nextBaseArgv: nextArgv)

    let password = request.secrets?.password
    let spec = CommandRegistry.byID["backup drive adopt"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self
    let capturedReceipts = receipts
    let capturedOwner = signedInOwner

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: "drive-adopt:\(firstReceipt.macID)",
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        // Revalidate every fact BEFORE passing the point of no return.
        let currentOwner = try await MainActor.run { service.host }.signedInGoogleAccount()
        guard currentOwner.accountID == capturedOwner.accountID else {
          throw CLIErrorPayload(
            code: .staleReceipt,
            message: "The signed-in Google account changed before adoption started.")
        }
        let currentPendingTags = try service.host.engine.store.pendingBackupDeletions().sorted()
        guard currentPendingTags == expectedPendingTags else {
          throw CLIErrorPayload(
            code: .staleReceipt,
            message:
              "Pending backup deletions changed after confirmation. Re-run to review updated consequences."
          )
        }
        let macs = try await service.host.backup.backedUpMacs()
        guard let mac = macs.first(where: { $0.id == firstReceipt.macID }) else {
          throw CLIErrorPayload(
            code: .notFound,
            message: "Mac repository '\(firstReceipt.macID)' is no longer in Drive.")
        }
        guard mac.isThisMac == firstReceipt.isThisMac else {
          throw CLIErrorPayload(
            code: .staleReceipt,
            message:
              "This Mac's active repository changed after confirmation. Re-run to review updated consequences."
          )
        }
        var continuing: [URL: BackedUpFolder] = [:]
        for receipt in capturedReceipts {
          try Self.verifyRestoredDirectoryIdentity(receipt)
          let url = try Engine.validatedFolderURL(URL(fileURLWithPath: receipt.restoredPath))
          continuing[url] = BackedUpFolder(
            series: receipt.series, name: receipt.folderName, path: receipt.sourcePath,
            snapshots: [])
        }
        await context.markNonCancellable()
        try await service.host.backup.keepBackingUpHere(
          mac, password: password, continuing: continuing, as: currentOwner)
        await MainActor.run { service.host }.refreshAndWriteBackupStatus()
        return .object([
          "adopted": .bool(true),
          "macId": .string(mac.id),
          "macName": .string(mac.name),
          "continuedFolders": .array(
            capturedReceipts.map { r in
              .object([
                "series": .string(r.series),
                "path": .string(r.restoredPath),
              ])
            }),
        ])
      }
    }
  }

  // MARK: Google account

  func handleBackupAccountStatus() async throws -> JSONValue {
    let now = Date()
    let runtime = await MainActor.run { host.runtimeSnapshot(now: now) }
    let owner = try? host.engine.store.backupOwner()
    let problems = (try? host.engine.store.accountProblems()) ?? [:]
    let uploadsPausedUntil = try? host.engine.store.uploadsPausedUntil(now: now)
    let awaitingConfirm = await MainActor.run { host.isAwaitingAccountConfirmation() }
    return .object([
      "isSignedIn": .bool(runtime.isSignedInToGoogle),
      "accountEmail": runtime.googleAccount.map(JSONValue.string) ?? .null,
      "owner": owner.map(encodeBackupOwner) ?? .null,
      "isAwaitingConfirmation": .bool(awaitingConfirm),
      "driveState": encodeDriveState(runtime.driveState),
      "problems": encodeAccountProblems(problems),
      "uploadsPausedUntil": uploadsPausedUntil.map { .string(CLICoding.iso8601($0)) } ?? .null,
      "storageURL": .string(runtime.googleStorageURL),
    ])
  }

  func handleBackupAccountCheck() async throws -> JSONValue {
    try await MainActor.run { host }.checkBackupAccount()
    return try await handleBackupAccountStatus()
  }

  func handleBackupAccountSignIn(_ request: CLIRequest) async throws -> JSONValue {
    let purpose = request.params["purpose"]?.stringValue ?? "backup"
    let expectEmail = request.params["expectEmail"]?.stringValue?.trimmingCharacters(
      in: .whitespacesAndNewlines)
    if let expectEmail, expectEmail.isEmpty {
      throw CLIErrorPayload(
        code: .validationError,
        message: "--expect-email cannot be empty.")
    }
    if purpose == "restore" && expectEmail != nil {
      throw CLIErrorPayload(
        code: .validationError,
        message: "--expect-email only applies to '--purpose backup' sign-ins.")
    }

    let spec = CommandRegistry.byID["backup account sign-in"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let service = self

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: "google-sign-in",
      waitSeconds: waitSeconds,
      waitingFor: "browser_sign_in"
    ) { context in
      await context.update(
        waitingFor: .set("browser_sign_in"),
        progress: .set(
          CLIJobProgress(
            phase: "awaiting_browser_consent",
            detail: "Ask the user to finish signing in to Google in their browser.")))
      try await MainActor.run { service.host }.signInGoogle()
      let account = try await MainActor.run { service.host }.signedInGoogleAccount()
      let signedInEmail = account.email
      var confirmed = false
      var conflictOwner: String?

      if purpose == "backup" {
        if let expectEmail {
          guard !signedInEmail.isEmpty,
            signedInEmail.caseInsensitiveCompare(expectEmail) == .orderedSame
          else {
            throw CLIErrorPayload(
              code: .wrongAccount,
              message:
                "Signed in as '\(signedInEmail.isEmpty ? "unknown account" : signedInEmail)', which does not match --expect-email '\(expectEmail)'.",
              hint:
                "Do not confirm the wrong account. Ask the user to sign in with '\(expectEmail)', or run 'dirbuff backup account sign-out' first.",
              details: [
                "expectedEmail": .string(expectEmail),
                "signedInEmail": signedInEmail.isEmpty ? .null : .string(signedInEmail),
              ])
          }
          let runtime = await MainActor.run { service.host.runtimeSnapshot(now: Date()) }
          if case .otherAccount(let owner) = runtime.driveState {
            conflictOwner = owner
          } else {
            _ = try await MainActor.run { service.host }.confirmSignedInGoogleAccount(
              expectingEmail: expectEmail)
            confirmed = true
          }
        } else {
          let runtime = await MainActor.run { service.host.runtimeSnapshot(now: Date()) }
          if case .otherAccount(let owner) = runtime.driveState {
            conflictOwner = owner
          }
        }
      }

      var result: [String: JSONValue] = [
        "purpose": .string(purpose),
        "accountId": .string(account.accountID),
        "email": signedInEmail.isEmpty ? .null : .string(signedInEmail),
        "confirmed": .bool(confirmed),
        "otherAccountOwner": conflictOwner.map(JSONValue.string) ?? .null,
      ]
      if purpose == "backup" && !confirmed && conflictOwner == nil && !signedInEmail.isEmpty {
        result["next"] = .array([
          .string("dirbuff"), .string("backup"), .string("account"), .string("confirm"),
          .string("--email"), .string(signedInEmail),
        ])
      }
      return .object(result)
    }
  }

  func handleBackupAccountConfirm(_ request: CLIRequest) async throws -> JSONValue {
    let expectedEmail = request.params["email"]!.stringValue!.trimmingCharacters(
      in: .whitespacesAndNewlines)
    guard !expectedEmail.isEmpty else {
      throw CLIErrorPayload(code: .validationError, message: "--email cannot be empty.")
    }
    return try await runAuthorizedMutation {
      guard await host.isSignedInToGoogle() else {
        throw CLIErrorPayload(
          code: .accountRequired,
          message: "Not signed in to Google Drive.",
          hint: "Run 'dirbuff backup account sign-in' first.")
      }
      // Verify and commit from a single `about.get` response so a concurrent GUI sign-in cannot
      // swap accounts between check and save.
      let confirmed = try await MainActor.run { host }.confirmSignedInGoogleAccount(
        expectingEmail: expectedEmail)
      return .object([
        "confirmed": .bool(true),
        "owner": encodeBackupOwner(confirmed),
      ])
    }
  }

  func handleBackupAccountSignOut(_ request: CLIRequest) async throws -> JSONValue {
    return try await runAuthorizedMutation {
      guard await host.isSignedInToGoogle() else {
        return .object(["signedOut": .bool(true), "wasSignedIn": .bool(false)])
      }
      let runtime = await MainActor.run { host.runtimeSnapshot(now: Date()) }
      try CLIConfirmation.require(
        providedToken: request.confirmToken,
        command: "backup account sign-out",
        facts: [
          "email": .string(runtime.googleAccount ?? ""),
          "action": .string("signOut"),
        ],
        consequences: [
          "Sign out of Google Drive?",
          "Backups stop until you sign in again. The backup in your Drive stays where it is.",
        ],
        nextBaseArgv: ["dirbuff", "backup", "account", "sign-out"])

      let revoked = try await MainActor.run { host }.signOutOfGoogle()
      return .object([
        "signedOut": .bool(true),
        "tokenRevokedByGoogle": .bool(revoked),
      ])
    }
  }

  func handleBackupAccountPutBack() async throws -> JSONValue {
    return try await runAuthorizedMutation {
      try await MainActor.run { host }.putBackBackupFromDriveBin()
      return try await handleBackupAccountStatus()
    }
  }

  func handleBackupAccountStartAgain(_ request: CLIRequest) async throws -> JSONValue {
    let runtime = await MainActor.run { host.runtimeSnapshot(now: Date()) }
    guard runtime.driveState == .backupGone else {
      throw CLIErrorPayload(
        code: .invalidState,
        message: "'backup account start-again' is only allowed when the backup is gone from Drive.",
        details: ["driveState": encodeDriveState(runtime.driveState)])
    }
    let pendingDeletions = try host.engine.store.pendingBackupDeletions()
    let backupFolders = try host.backup.wearers().compactMap {
      try host.engine.store.folder(id: $0.folderID)?.path
    }.sorted()
    var consequences = [BackupAlert.startAgain.title, BackupAlert.startAgain.message]
    if !pendingDeletions.isEmpty {
      consequences.append(
        "\(pendingDeletions.count) pending 'also delete its backup' deletion request(s) will be cleared."
      )
    }
    try CLIConfirmation.require(
      providedToken: request.confirmToken,
      command: "backup account start-again",
      facts: [
        "driveState": .string("backup_gone"),
        "backupFolders": .array(backupFolders.map(JSONValue.string)),
        "pendingDeletionTags": .array(pendingDeletions.sorted().map(JSONValue.string)),
      ],
      consequences: consequences,
      nextBaseArgv: ["dirbuff", "backup", "account", "start-again"])

    let spec = CommandRegistry.byID["backup account start-again"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: "start-again",
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        let currentState = await MainActor.run {
          service.host.runtimeSnapshot(now: Date()).driveState
        }
        guard currentState == .backupGone else {
          throw CLIErrorPayload(
            code: .invalidState,
            message: "Drive state changed before 'start-again' began.")
        }
        await context.markNonCancellable()
        try await MainActor.run { service.host }.startAgainBackup(
          confirmingHistoryIsLost: true, as: nil)
        return try await service.handleBackupAccountStatus()
      }
    }
  }

  func handleBackupAccountStartNewBackup(_ request: CLIRequest) async throws -> JSONValue {
    let runtime = await MainActor.run { host.runtimeSnapshot(now: Date()) }
    guard case .otherAccount(let ownerEmail) = runtime.driveState else {
      throw CLIErrorPayload(
        code: .invalidState,
        message:
          "'backup account start-new-backup' is only allowed when signed in to a different Google account than the backup's owner.",
        details: ["driveState": encodeDriveState(runtime.driveState)])
    }
    let signedIn = try await MainActor.run { host }.signedInGoogleAccount()
    let signedInEmail = signedIn.email.isEmpty ? "this account" : signedIn.email
    let pendingDeletions = try host.engine.store.pendingBackupDeletions()
    let alert = BackupAlert.startNewBackup(owner: ownerEmail, signedIn: signedInEmail)
    var consequences = [alert.title, alert.message]
    if !pendingDeletions.isEmpty {
      consequences.append(
        "\(pendingDeletions.count) pending 'also delete its backup' deletion request(s) for the old repository will be dropped."
      )
    }

    try CLIConfirmation.require(
      providedToken: request.confirmToken,
      command: "backup account start-new-backup",
      facts: [
        "previousOwner": .string(ownerEmail),
        "newAccountId": .string(signedIn.accountID),
        "newAccountEmail": .string(signedInEmail),
        "pendingDeletionTags": .array(pendingDeletions.sorted().map(JSONValue.string)),
      ],
      consequences: consequences,
      nextBaseArgv: ["dirbuff", "backup", "account", "start-new-backup"])

    let spec = CommandRegistry.byID["backup account start-new-backup"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: "start-new-backup:\(signedIn.accountID)",
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        let currentSignedIn = try await MainActor.run { service.host }.signedInGoogleAccount()
        guard currentSignedIn.accountID == signedIn.accountID else {
          throw CLIErrorPayload(
            code: .wrongAccount,
            message: "The signed-in Google account changed before 'start-new-backup' began.")
        }
        await context.markNonCancellable()
        try await MainActor.run { service.host }.startAgainBackup(
          confirmingHistoryIsLost: true, as: currentSignedIn)
        return try await service.handleBackupAccountStatus()
      }
    }
  }

  // MARK: Backup password

  func handleBackupPasswordStatus() async throws -> JSONValue {
    let runtime = await MainActor.run { host.runtimeSnapshot(now: Date()) }
    return .object([
      "isProtected": .bool(try host.backup.isPasswordProtected()),
      "isChangeInProgress": .bool(runtime.isBackupPasswordChangeRunning),
      "isRemovalInProgress": .bool(runtime.isBackupPasswordRemovalRunning),
    ])
  }

  func handleBackupPasswordSet(_ request: CLIRequest) async throws -> JSONValue {
    guard let password = request.secrets?.password else {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Pass the new password via --password-stdin or --password-file <path>.")
    }
    guard password.count >= BackupBuff.minimumPasswordLength else {
      throw BackupBuff.Failure.passwordTooShort(minimum: BackupBuff.minimumPasswordLength)
    }
    guard password.trimmingCharacters(in: .whitespacesAndNewlines) == password else {
      throw BackupBuff.Failure.passwordHasSurroundingSpace
    }
    let runtime = await MainActor.run { host.runtimeSnapshot(now: Date()) }
    guard runtime.isSignedInToGoogle else {
      throw CLIErrorPayload(
        code: .accountRequired, message: "Sign in to Google Drive before setting a backup password."
      )
    }
    let isKnownRetry: Bool =
      if let requestID = request.requestID {
        await jobs.hasRequestID(requestID)
      } else {
        false
      }
    if !isKnownRetry {
      guard !runtime.isPausedForUpdate,
        !runtime.isBackupPasswordChangeRunning,
        !runtime.isBackupPasswordRemovalRunning
      else {
        throw CLIErrorPayload(
          code: .appBusy,
          message: "Another password change or app update is already in progress.")
      }
    }

    let spec = CommandRegistry.byID["backup password set"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let service = self

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: nil,
      exclusiveGroup: "backup_password_change",
      waitSeconds: waitSeconds
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        await MainActor.run {
          service.host.beginBackupPasswordChange(isRemoval: false)
          _ = service.host.cancelRunningBackup()
        }
        do {
          try await service.host.backup.setPassword(
            password,
            onWaiting: {
              Task {
                await context.update(
                  waitingFor: .set("restic_gate"),
                  progress: .set(CLIJobProgress(phase: "waiting_for_active_job")))
              }
            },
            onStarted: {
              await context.markNonCancellable()
              await context.update(
                waitingFor: .set(nil), progress: .set(CLIJobProgress(phase: "changing_key")))
            })
          await MainActor.run {
            service.host.endBackupPasswordChange(isRemoval: false)
          }
          await MainActor.run { service.host }.refresh()
          return .object([
            "isProtected": .bool(true)
          ])
        } catch {
          await MainActor.run {
            service.host.endBackupPasswordChange(isRemoval: false)
          }
          throw error
        }
      }
    }
  }

  func handleBackupPasswordRemove(_ request: CLIRequest) async throws -> JSONValue {
    let isKnownRetry: Bool =
      if let requestID = request.requestID {
        await jobs.hasRequestID(requestID)
      } else {
        false
      }
    if !isKnownRetry {
      let isProtected = try host.backup.isPasswordProtected()
      guard isProtected else {
        return .object(["isProtected": .bool(false), "wasProtected": .bool(false)])
      }
      let runtime = await MainActor.run { host.runtimeSnapshot(now: Date()) }
      guard runtime.isSignedInToGoogle else {
        throw CLIErrorPayload(
          code: .accountRequired,
          message: "Sign in to Google Drive before removing the backup password.")
      }
      guard !runtime.isPausedForUpdate,
        !runtime.isBackupPasswordChangeRunning,
        !runtime.isBackupPasswordRemovalRunning
      else {
        throw CLIErrorPayload(
          code: .appBusy,
          message: "Another password change or app update is already in progress.")
      }

      try CLIConfirmation.require(
        providedToken: request.confirmToken,
        command: "backup password remove",
        facts: ["isProtected": .bool(true), "action": .string("removePassword")],
        consequences: [
          "Remove the backup's password?",
          "The backup then opens with no password: anyone who can open your Google account can read it. Nothing uploads again.",
        ],
        nextBaseArgv: ["dirbuff", "backup", "password", "remove"])
    }

    let spec = CommandRegistry.byID["backup password remove"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let service = self

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: nil,
      exclusiveGroup: "backup_password_change",
      waitSeconds: waitSeconds
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        await MainActor.run {
          service.host.beginBackupPasswordChange(isRemoval: true)
          _ = service.host.cancelRunningBackup()
        }
        do {
          try await service.host.backup.removePassword(
            onWaiting: {
              Task {
                await context.update(
                  waitingFor: .set("restic_gate"),
                  progress: .set(CLIJobProgress(phase: "waiting_for_active_job")))
              }
            },
            onStarted: {
              await context.markNonCancellable()
              await context.update(
                waitingFor: .set(nil), progress: .set(CLIJobProgress(phase: "removing_key")))
            })
          await MainActor.run {
            service.host.endBackupPasswordChange(isRemoval: true)
          }
          await MainActor.run { service.host }.refresh()
          return .object([
            "isProtected": .bool(false)
          ])
        } catch {
          await MainActor.run {
            service.host.endBackupPasswordChange(isRemoval: true)
          }
          throw error
        }
      }
    }
  }

  func handleBackupPasswordCheck(_ request: CLIRequest) async throws -> JSONValue {
    guard let password = request.secrets?.password else {
      throw CLIErrorPayload(
        code: .invalidArguments,
        message: "Pass the password to verify via --password-stdin or --password-file <path>.")
    }
    let spec = CommandRegistry.byID["backup password check"]!
    let waitSeconds = jobWaitBudget(for: request, spec: spec)
    let waitingFor = await runningJobWaitLabel()
    let service = self

    return try await submitAuthorizedJob(
      request: request,
      dedupKey: nil,
      waitSeconds: waitSeconds,
      waitingFor: waitingFor
    ) { context in
      let jobID = context.jobID
      return try await service.withTrackedResticJob(
        cancel: { Task { _ = await service.jobs.cancel(jobID: jobID) } }
      ) {
        do {
          try await service.host.backup.checkPassword(password)
          return .object(["opensRepository": .bool(true)])
        } catch BackupBuff.Failure.passwordDoesNotOpen {
          return .object(["opensRepository": .bool(false)])
        }
      }
    }
  }

  // MARK: Internal browse/restore helpers

  /// Validates and normalizes a snapshot-relative path, rejecting empty (when disallowed), `.` and
  /// `..` segments so `BackupBuff.restore`'s `precondition(!item.path.isEmpty)` can never fire.
  /// Preserves whitespace verbatim so files with leading/trailing spaces remain addressable.
  func normalizeSnapshotPath(_ raw: String, allowEmpty: Bool) throws -> String {
    if raw.isEmpty || raw == "/" {
      guard allowEmpty else {
        throw CLIErrorPayload(
          code: .validationError,
          message:
            "Snapshot item path cannot be empty or '/'. Use 'backup restore-folder' for the whole folder."
        )
      }
      return ""
    }
    let parts = raw.split(separator: "/").map(String.init)
    if parts.isEmpty {
      guard allowEmpty else {
        throw CLIErrorPayload(
          code: .validationError, message: "Snapshot item path cannot be empty.")
      }
      return ""
    }
    guard !parts.contains(where: { $0 == "." || $0 == ".." }) else {
      throw CLIErrorPayload(
        code: .validationError,
        message: "Snapshot path '\(raw)' cannot contain '.' or '..' segments.")
    }
    return parts.joined(separator: "/")
  }

  /// Captures `(st_dev, st_ino)` for a real directory (refusing symlinks) so restore receipts stay
  /// bound to the exact folder written by `backup drive restore`.
  static func directoryIdentity(atPath path: String) throws -> (device: UInt64, inode: UInt64) {
    var st = stat()
    guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
      throw CLIErrorPayload(
        code: .staleReceipt,
        message: "Restored directory '\(path)' no longer exists as a plain directory.")
    }
    return (device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino))
  }

  static func verifyRestoredDirectoryIdentity(_ receipt: CLIRestoreReceipt) throws {
    let current = try directoryIdentity(atPath: receipt.restoredPath)
    guard current.device == receipt.directoryDevice, current.inode == receipt.directoryInode else {
      throw CLIErrorPayload(
        code: .staleReceipt,
        message:
          "Directory at '\(receipt.restoredPath)' is no longer the same folder created by restore job '\(receipt.jobID)'.",
        hint: "Re-run 'dirbuff backup drive restore' to obtain a fresh receipt.")
    }
  }

  static func validateSnapshotRef(_ raw: String) throws -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw CLIErrorPayload(
        code: .validationError,
        message: "Snapshot reference cannot be empty. Pass 'latest' or a snapshot ID.")
    }
    return trimmed
  }

  public static func resolveSnapshot<T>(
    _ ref: String,
    in snapshots: [T],
    id: (T) -> String,
    latest: () -> T?,
    emptyMessage: String,
    notFoundMessage: String,
    hint: String?
  ) throws -> T {
    let trimmed = try validateSnapshotRef(ref)
    guard !snapshots.isEmpty else {
      throw CLIErrorPayload(code: .notFound, message: emptyMessage, hint: hint)
    }
    if trimmed == "latest" {
      guard let newest = latest() else {
        throw CLIErrorPayload(code: .notFound, message: emptyMessage, hint: hint)
      }
      return newest
    }
    if let exact = snapshots.first(where: { id($0) == trimmed }) {
      return exact
    }
    let matches = snapshots.filter { id($0).hasPrefix(trimmed) }
    if matches.isEmpty {
      throw CLIErrorPayload(code: .notFound, message: notFoundMessage, hint: hint)
    }
    if matches.count > 1 {
      throw CLIErrorPayload(
        code: .conflict,
        message:
          "Snapshot prefix '\(trimmed)' is ambiguous and matches \(matches.count) snapshots. Pass a longer prefix or full snapshot ID.",
        hint: hint,
        details: [
          "matchingSnapshotIds": .array(matches.map { .string(id($0)) })
        ])
    }
    return matches[0]
  }

  private func resolveKeptBackup(_ ref: String, folderID: Int64, password: String?) async throws
    -> KeptBackup
  {
    let kept = try await host.backup.keptBackups(folderID: folderID, password: password)
    return try Self.resolveSnapshot(
      ref,
      in: kept,
      id: \.id,
      latest: { kept.first },
      emptyMessage: "No backups exist yet for folder \(folderID).",
      notFoundMessage: "Snapshot '\(ref)' was not found for folder \(folderID).",
      hint: "Run 'dirbuff backup snapshots \(folderID)' to list available snapshots.")
  }

  /// Resolves the exact `BackupItem` (including `kind` and `size`) by listing its parent directory
  /// in the snapshot rather than guessing file vs folder from the path string.
  private func resolveBackupItem(
    relPath: String, in kept: KeptBackup, folderID: Int64, password: String?
  ) async throws -> BackupItem {
    let parts = relPath.split(separator: "/")
    let parent = parts.dropLast().joined(separator: "/")
    let entries = try await host.backup.items(
      in: parent, of: kept, folderID: folderID, password: password)
    guard let match = entries.first(where: { $0.path == relPath }) else {
      throw BackupBuff.Failure.notInBackup(relPath)
    }
    return match
  }

  func encodeBackupItem(_ item: BackupItem) -> JSONValue {
    let sinceThen: JSONValue =
      switch item.sinceThen {
      case .deleted: .string("deleted")
      case .changed: .string("changed")
      case .unknown: .string("unknown")
      case nil: .null
      }
    return .object([
      "path": .string(item.path),
      "name": .string(item.name),
      "kind": .string(backupItemKindName(item.kind)),
      "size": item.size.map(JSONValue.int) ?? .null,
      "sinceThen": sinceThen,
    ])
  }

  func backupItemKindName(_ kind: BackupItem.Kind) -> String {
    switch kind {
    case .file: "file"
    case .folder: "folder"
    case .link: "link"
    }
  }
}
