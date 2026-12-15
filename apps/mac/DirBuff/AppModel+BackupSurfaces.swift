import AppKit
import DirBuffCore
import DirBuffKit
import DirBuffUI
import Foundation
import os

private let logger = Logger(subsystem: "app.fishball.dirbuff", category: "backup")

/// What Backup's surfaces need from the app: putting it on and taking it off, its setting, its
/// card's latest backups, Show Details, and Settings › Backup (the account and the password).
extension AppModel {
  /// After the folders are read: whether DirBuff holds a Google sign-in, the account's address,
  /// whether the backup has a password, and each Backup folder's latest backups.
  func refreshBackupSurfaces() async {
    isSignedInToGoogle = (try? await googleSignIn.isSignedIn()) ?? false
    if !isSignedInToGoogle {
      googleAccountReadTask?.cancel()
      googleAccountReadTask = nil
      googleAccount = nil
    }
    let backup = backup
    let store = engine.store
    let ids = reports.filter { $0.backupWear != nil }.compactMap(\.folder.id)
    let read = await Task.detached {
      let attempts = Dictionary(
        uniqueKeysWithValues: ids.map { id in
          (id, (try? store.backupAttempts(folderID: id, limit: 5)) ?? [])
        })
      return (attempts, (try? backup.isPasswordProtected()) ?? false)
    }.value
    backupAttempts = read.0
    isBackupPasswordProtected = read.1
    // Read the Google email off the refresh critical path so startup readiness and CLI mutations
    // never block on Drive network retries when offline or on a slow connection.
    if isSignedInToGoogle, googleAccount == nil, googleAccountReadTask == nil {
      googleAccountReadTask = Task { [weak self] in
        guard let self else { return }
        await self.readGoogleAccount()
        self.googleAccountReadTask = nil
        if self.isSignedInToGoogle {
          AddBuffHost.shared.backupAccount =
            !self.isAwaitingAccountConfirmation()
            ? (try? self.engine.store.backupOwner()?.email) ?? self.googleAccount : nil
        }
      }
    }
    // A buff dropped on a tile gets its card; Backup only once there is an account to name.
    AddBuffHost.shared.backupAccount =
      isSignedInToGoogle && !isAwaitingAccountConfirmation()
      ? (try? engine.store.backupOwner()?.email) ?? googleAccount : nil
  }

  /// Asks Google which account DirBuff is signed in to (`about.get`, 5 units). Offline, the
  /// surfaces say "your Google Drive" until the next refresh asks again.
  func readGoogleAccount() async {
    do {
      let email = try await DriveClient(tokens: googleSignIn).about().email
      guard !Task.isCancelled, isSignedInToGoogle else { return }
      googleAccount = email
    } catch {
      logger.info(
        "Couldn't read the Google account: \(backupErrorLogSummary(error), privacy: .public)")
    }
  }

  // MARK: - On and off

  /// Puts Backup on the folder, or takes it off keeping its backup; returns whether that
  /// happened. Put on while signed out, it waits, and the sign-in sheet asks.
  @discardableResult
  func setBackup(_ folder: Folder, _ isOn: Bool) async -> Bool {
    guard let folderID = folder.id else { return false }
    let backup = backup
    let name = URL(fileURLWithPath: folder.path).lastPathComponent
    do {
      try await Task.detached {
        if isOn {
          try backup.putOn(folderID: folderID)
        } else {
          try backup.takeOff(folderID: folderID)
        }
      }.value
    } catch {
      show(error, doing: isOn ? "back up \(name)" : "take Backup off \(name)")
      await refresh()
      return false
    }
    await refresh()
    if isOn, !isSignedInToGoogle || isAwaitingAccountConfirmation() {
      // The sheet is the main window's; from Finder, the window opens at the folder first.
      showMain(nil)
      askToSignIn(.backUp(folderName: name, folderPath: folder.path))
    } else if isOn {
      // Signed in already: Backup's needs-you notifications are useful from now on.
      requestNotificationPermission()
    }
    return true
  }

  /// Take Off for Backup, after asking: new changes stop going to Drive, and the backup stays
  /// there unless the box to delete it is ticked.
  func confirmTakeBackupOff(folderID: Int64) async {
    guard let folder = folder(id: folderID) else { return }
    let name = URL(fileURLWithPath: folder.path).lastPathComponent
    let alert = BackupAlert.takeOff(folderName: name).makeAlert()
    // From Finder, DirBuff isn't the active app, and its alert would open behind Finder.
    NSApp.activate(ignoringOtherApps: true)
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    let isDeletingBackup = alert.suppressionButton?.state == .on
    let backup = backup
    do {
      try await Task.detached {
        try backup.takeOff(folderID: folderID, isDeletingBackup: isDeletingBackup)
      }.value
    } catch {
      show(error, doing: "take Backup off \(name)")
    }
    await refresh()
  }

  /// The card's history pop-up; a shorter history is confirmed on the card first.
  func save(_ settings: BackupSettings, folderID: Int64) async {
    let backup = backup
    do {
      try await Task.detached { try backup.save(settings, folderID: folderID) }.value
    } catch {
      show(error, doing: "save the folder's settings")
    }
    await refresh()
  }

  // MARK: - Show Details

  /// What the weekly check found missing, or the last failed backup's whole error.
  func showBackupDetails(folderID: Int64) {
    showFolderPage(folderID)
    let backup = backup
    Task {
      let check = try? await Task.detached { try backup.lastCheck() }.value
      let report = report(id: folderID)
      let name =
        report.map { URL(fileURLWithPath: $0.folder.path).lastPathComponent } ?? "This folder"
      if let problem = check?.problem {
        alert(
          "Part of the backup is missing",
          "The weekly check found this:\n\n\(problem)\n\nSome versions may not restore. Backups carry on, and the next check looks again."
        )
      } else if let error = report?.backupStatus?.lastError {
        alert(
          "Why backups of \(name) are failing",
          "The last backup stopped with this:\n\n\(error)\n\nDirBuff tries again every hour, and Back Up Now tries at once."
        )
      } else {
        alert(
          "Nothing to show",
          "The last backup of \(name) finished, and the last check found the backup whole.")
      }
    }
  }

  /// **Start Again…**, after asking: the backup in Drive is gone, and a new one starts without its
  /// history.
  func confirmStartAgain() async {
    let alert = BackupAlert.startAgain.makeAlert()
    NSApp.activate(ignoringOtherApps: true)
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    await startAgain(confirmingHistoryIsLost: true)
  }

  /// After **Make Room…**: back in DirBuff while Drive is full, the account is checked again,
  /// so the folders carry on without waiting for the hourly check. At most once a minute.
  func checkForRoomIfFull(now: Date = Date()) {
    guard driveState == .full else { return }
    if let last = lastRoomCheckAt, now.timeIntervalSince(last) < 60 { return }
    lastRoomCheckAt = now
    Task {
      await checkBackupAccount()
      await backupAccountDidChange()
    }
  }

  // MARK: - Leave Out and Bring Back

  /// Leave Out › Choose Files or Folders…: what the user picks inside the folder joins its
  /// leave-outs. Picking only what is already left out changes nothing.
  func chooseFilesToLeaveOut(folderID: Int64, window: NSWindow?) async {
    let engine = engine
    // An unplugged or missing folder has nothing to choose from; its card says why.
    let located = await Task.detached { try? engine.locate(folderID: folderID).url }.value
    guard let url = located else { return }
    let chosen: [LeaveOut]
    do {
      guard
        let picked = try await NSOpenPanel.chooseItemsToLeaveOut(
          in: url, folderName: url.lastPathComponent, window: window)
      else { return }
      chosen = picked
    } catch {
      show(error, doing: "leave them out of the backup")
      return
    }
    let alreadyLeftOut = Set(report(id: folderID)?.backupStatus?.leftOut ?? [])
    let added = chosen.filter { !alreadyLeftOut.contains($0) }
    guard !added.isEmpty else { return }
    await leaveOut(added, folderID: folderID)
  }

  /// The items join the folder's leave-outs: its watcher stops hearing them once the refresh
  /// finishes, and a backup of it under way stops and starts again without them.
  func leaveOut(_ items: [LeaveOut], folderID: Int64) async {
    let backup = backup
    do {
      try await Task.detached { try backup.leaveOut(items, folderID: folderID) }.value
    } catch {
      show(
        error,
        doing: items.count == 1 ? "leave it out of the backup" : "leave them out of the backup")
      await refresh()
      return
    }
    await leftOutDidChange(folderID: folderID)
  }

  /// Leave Out › Leave Out by Name…: opens the sheet.
  func askToLeaveOutByName(folderID: Int64) {
    guard let report = report(id: folderID) else { return }
    leaveOutNameSheet = LeaveOutNameSheetState(
      folderID: folderID, folderName: URL(fileURLWithPath: report.folder.path).lastPathComponent,
      folderPath: report.folder.path, existingLeftOut: report.backupStatus?.leftOut ?? [])
  }

  /// The sheet's Leave Out: it closes once the name is saved, and says why when it can't be.
  func saveLeaveOutByName(_ name: String) async {
    guard let sheet = leaveOutNameSheet, !sheet.isSaving else { return }
    leaveOutNameSheet?.isSaving = true
    leaveOutNameSheet?.failure = nil
    let backup = backup
    do {
      try await Task.detached { try backup.leaveOut([.name(name)], folderID: sheet.folderID) }
        .value
    } catch {
      leaveOutNameSheet?.isSaving = false
      leaveOutNameSheet?.failure = Self.explain(error)
      return
    }
    leaveOutNameSheet = nil
    await leftOutDidChange(folderID: sheet.folderID)
  }

  func dismissLeaveOutByName() {
    leaveOutNameSheet = nil
  }

  /// After the folder's leave-outs grew: any backup of it under way stops at once so nothing
  /// newly excluded keeps uploading, and the refresh hands its watcher the new paths.
  private func leftOutDidChange(folderID: Int64) async {
    cancelBackupIfRunning(folderID: folderID)
    await refresh()
    await writeBackupStatus()
  }

  /// **Bring Back**: what the user left out goes into the folder's next backups again, within the
  /// hour, as a change would.
  func bringBack(_ item: LeaveOut, folderID: Int64) async {
    let backup = backup
    do {
      try await Task.detached { try backup.bringBack(item, folderID: folderID) }.value
    } catch {
      show(error, doing: "bring it back into the backup")
      await refresh()
      return
    }
    // The refresh hands the watcher its narrower filter before the folder counts as changed.
    await refresh()
    scheduler?.afterChange.markChanged(folderID)
    await writeBackupStatus()
  }

  // MARK: - Settings › Backup

  /// Sign Out…, after asking: backups stop until a sign-in, and the backup in Drive stays.
  func signOutOfGoogle() async {
    let alert = NSAlert()
    alert.messageText = "Sign out of Google Drive?"
    alert.informativeText =
      "Backups stop until you sign in again. The backup in your Drive stays where it is."
    alert.addButton(withTitle: "Sign Out")
    alert.addButton(withTitle: "Cancel")
    NSApp.activate(ignoringOtherApps: true)
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    do {
      try await googleSignIn.signOut()
    } catch {
      show(error, doing: "sign out of Google Drive")
    }
    googleAccount = nil
    await googleDidSignOut()
  }

  /// Protect with a Password… and Change Password…, telling the sheet where it has got to.
  /// Settings reads the backup afresh however it ends: a change that failed after the Keychain
  /// took the new password is pending, and the backup is protected by it.
  func setBackupPassword(
    _ password: String, onProgress: @escaping @MainActor (BackupPasswordProgress) -> Void
  ) async -> PasswordChangeResult {
    let backup = backup
    return await runBackupKeyChange(onProgress: onProgress) { onWaiting, onStarted in
      try await backup.setPassword(password, onWaiting: onWaiting, onStarted: onStarted)
    }
  }

  /// Whether the Keychain holds `password` as the backup's: a change cut short after it did is
  /// finished by the next command.
  func keychainHoldsBackupPassword(_ password: String) -> Bool {
    (try? backup.keychain.key()) == password
  }

  /// Drops the change of the backup's key, if it is still waiting its turn.
  func cancelBackupPasswordChange() {
    passwordChangeTask?.cancel()
  }

  /// Remove Password…, after asking. Settings shows where it has got to, with Cancel until the key
  /// itself starts changing.
  func removeBackupPassword() async {
    guard !isConfirmingPasswordRemoval, passwordChangeTask == nil else { return }
    let isConfirmed: Bool = {
      isConfirmingPasswordRemoval = true
      defer { isConfirmingPasswordRemoval = false }
      let alert = NSAlert()
      alert.messageText = "Remove the backup's password?"
      alert.informativeText =
        "The backup then opens with no password: anyone who can open your Google account can read it. Nothing uploads again."
      alert.addButton(withTitle: "Remove Password")
      alert.addButton(withTitle: "Cancel")
      NSApp.activate(ignoringOtherApps: true)
      return alert.runModal() == .alertFirstButtonReturn
    }()
    guard isConfirmed, passwordChangeTask == nil else { return }
    defer { passwordRemovalProgress = nil }
    let backup = backup
    let result = await runBackupKeyChange(
      onProgress: { self.passwordRemovalProgress = $0 },
      operation: { onWaiting, onStarted in
        try await backup.removePassword(onWaiting: onWaiting, onStarted: onStarted)
      })
    guard case .failed(let words) = result else { return }
    // Cut short after the Keychain let go of it, the next command finishes the removal.
    if (try? backup.keychain.key()) == nil {
      self.alert(
        "The password is removed",
        "Google Drive couldn't finish the change just now, so the next backup finishes it. The backup already opens with no password."
      )
    } else {
      self.alert("Couldn't remove the password", words)
    }
  }

  /// Settings' Cancel beside Remove Password…'s progress.
  func cancelBackupPasswordRemoval() {
    guard passwordRemovalProgress?.canCancel == true else { return }
    passwordRemovalProgress = .cancelling
    cancelBackupPasswordChange()
  }

  /// Changes the backup's key at once rather than after hours of backup: stops a running backup
  /// and keeps the driver from starting another, runs `operation` once the repository is free,
  /// then lets the driver go, so the stopped backup starts again with the new key. Until the key
  /// itself starts changing (`onStarted` awaited on the main actor), `cancelBackupPasswordChange()`
  /// drops it and changes nothing.
  private func runBackupKeyChange(
    onProgress: @escaping @MainActor (BackupPasswordProgress) -> Void,
    operation:
      @escaping @Sendable (
        _ onWaiting: @escaping @Sendable () -> Void,
        _ onStarted: @escaping @Sendable () async -> Void
      ) async throws -> Void
  ) async -> PasswordChangeResult {
    guard passwordChangeTask == nil, !isBackupPausedForPasswordChange, !isBackupPausedForUpdate
    else { return .cancelled }
    isBackupPausedForPasswordChange = true
    scheduler?.afterChange.pause()
    defer {
      passwordChangeTask = nil
      isBackupPausedForPasswordChange = false
      scheduler?.afterChange.resume()
    }
    let isStoppingBackup = cancelRunningBackup()
    let waiting: BackupPasswordProgress = {
      if isStoppingBackup { return .stoppingBackup }
      if let job = resticJob { return .waitingFor(.init(job)) }
      if restoreRun != nil { return .waitingFor(.restore) }
      return .waitingFor(.other)
    }()
    let isWaiting = isStoppingBackup || resticJob != nil || restoreRun != nil
    onProgress(isWaiting ? waiting : .changingKey)
    // `onStarted` awaits the main actor so Cancel closes before Drive or Keychain is touched;
    // `onWaiting` still hops, so `tracking` ignores any late hop after `hasStarted`, cancel or end.
    let tracking = KeyChangeTracking()
    let task = Task.detached {
      try await operation(
        {
          Task { @MainActor in
            guard tracking.isListening, !tracking.hasStarted else { return }
            onProgress(waiting)
          }
        },
        {
          await MainActor.run {
            guard tracking.isListening else { return }
            tracking.hasStarted = true
            onProgress(.changingKey)
          }
        })
    }
    tracking.task = task
    passwordChangeTask = task
    defer { tracking.isOver = true }
    do {
      try await task.value
      isBackupPasswordProtected = (try? backup.isPasswordProtected()) ?? isBackupPasswordProtected
      Task { await self.refresh() }
      return .saved
    } catch is CancellationError where task.isCancelled {
      return .cancelled
    } catch {
      logger.error(
        "Couldn't change the backup's key: \(backupErrorLogSummary(error), privacy: .public)")
      isBackupPasswordProtected = (try? backup.isPasswordProtected()) ?? isBackupPasswordProtected
      Task { await self.refresh() }
      return .failed(Self.explain(error))
    }
  }
}

/// How a change of the backup's key ended.
enum PasswordChangeResult: Equatable {
  case saved
  case cancelled
  /// Why, in words.
  case failed(String)
}

/// Whether a key change's progress callbacks still count, and whether it has begun.
@MainActor
private final class KeyChangeTracking {
  var task: Task<Void, any Error>?
  var hasStarted = false
  var isOver = false

  var isListening: Bool { !isOver && task?.isCancelled == false }
}
