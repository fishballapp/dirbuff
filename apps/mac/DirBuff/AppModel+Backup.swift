import DirBuffCore
import DirBuffKit
import DirBuffUI
import Foundation
import os

private let logger = Logger(subsystem: "app.fishball.dirbuff", category: "backup")

/// What Backup's driver (`AfterChangeDriver`) asks of the app: the folders to follow, a backup,
/// the upkeep and the checks. What the surfaces need is in `AppModel+BackupSurfaces`.
///
/// Signed out of Google, Backup waits: no folder is followed and no upkeep runs, so nothing is
/// owed or fails for it. Signing in has the driver reload.
extension AppModel: AfterChangeWork {
  /// Backup's module, against the Macs' backups in the Google Drive signed in to.
  static func makeBackup(engine: Engine, googleSignIn: GoogleSignIn) -> BackupBuff {
    BackupBuff(
      engine: engine,
      storage: DriveStorage(
        drive: DriveClient(tokens: googleSignIn), store: engine.store, macName: Machine.name),
      cacheDirectory: URL.cachesDirectory.appendingPathComponent("app.fishball.dirbuff/restic"))
  }

  var isAllowed: Bool { licence.mayClean }

  func isSignedIn() async -> Bool {
    do {
      return try await googleSignIn.isSignedIn()
    } catch {
      logger.error(
        "Couldn't read the Google account: \(error.localizedDescription, privacy: .public)")
      return false
    }
  }

  /// None until the user has confirmed the Google account (Start Backup): a wrong account in the
  /// browser mustn't get a `DirBuff Backup` folder or an upload before they can say no.
  func followedFolders() async -> [FollowedFolder] {
    guard await isSignedIn(), !isAwaitingAccountConfirmation() else { return [] }
    let engine = engine
    let backup = backup
    do {
      return try await Task.detached {
        try backup.wearers().filter { !$0.isPausedByLicence }.compactMap { wear in
          // An unplugged or missing folder isn't a failed backup; it is told as its own state.
          guard let located = try? engine.locate(folderID: wear.folderID) else { return nil }
          let status = try backup.read(located, wear)
          // The wear's run time starts when Backup goes on, so a folder never tried is told apart
          // by its status: it is owed at once, not an hour after it was added.
          let hasRun = status.lastSuccessAt != nil || status.failedRunsInARow > 0
          return FollowedFolder(
            folderID: wear.folderID, url: located.url, lastRunAt: hasRun ? status.lastRunAt : nil,
            excludedPaths: (try? backup.excludedWatchPaths(
              for: located.url, leftOut: status.leftOut))
              ?? [])
        }
      }.value
    } catch {
      logger.error(
        "Couldn't list Backup's folders: \(error.localizedDescription, privacy: .public)")
      return []
    }
  }

  /// Backs the folder up under a History run of its own, which is open while it runs. The status
  /// file says it is running at once, how far it has got about once a minute, and what it did the
  /// moment it ends. Cancelled (the folder's leave-outs changed, or the backup's key is about to),
  /// it ends as though it never began: no failure is recorded or told.
  func backUp(folderID: Int64, startedAt: Date) async -> BackupOutcome {
    let runID = openBackupRun(folderID: folderID, at: startedAt)
    backingUp.insert(folderID)
    await writeBackupStatus { try await $0.backupBegan(folderID: folderID) }
    // The progress line and the status file hear the same report. The stream keeps the reports in
    // order and drops all but the newest while the file's write is under way.
    let (reports, report) = AsyncStream.makeStream(
      of: RunProgress.self, bufferingPolicy: .bufferingNewest(1))
    let statusTask = Task { [backupStatus] in
      for await progress in reports {
        do {
          try await backupStatus.report(progress)
        } catch {
          logger.error(
            "Couldn't write the status file: \(error.localizedDescription, privacy: .public)")
        }
      }
    }
    let context = RunContext(runID: runID, scheduledAt: startedAt) { progress in
      report.yield(progress)
      // A report that lands after its folder finished is dropped.
      Task { @MainActor in
        if self.backingUp.contains(progress.folderID) { self.backupProgress = progress }
      }
    }
    // A change of the backup's key or an update's relaunch may have begun while the status was
    // written, too late to find this run to stop: it doesn't start.
    let outcome =
      isBackupPausedForPasswordChange || isBackupPausedForUpdate
      ? .cancelled : await runBackup(folderID: folderID, context: context)
    report.finish()
    await statusTask.value
    backingUp.remove(folderID)
    backupProgress = nil
    if let runID {
      do {
        try engine.store.endRun(id: runID)
      } catch {
        logger.error("Couldn't close the run: \(error.localizedDescription, privacy: .public)")
      }
    }
    // However it ended (saved, failed, cut short, held by the account), the file says so before
    // anything slower: the run's row is settled and closed by now.
    await writeBackupStatus { try await $0.backupEnded(folderID: folderID) }
    historyDidChange()
    await refresh()
    if outcome != .cancelled { await notifyBackupNeedsYou() }
    return outcome
  }

  /// The backup itself, in a task of its own that a cancel stops without stopping the cleanup.
  private func runBackup(folderID: Int64, context: RunContext) async -> BackupOutcome {
    let engine = engine
    let backup = backup
    let work = Task.detached {
      guard let wear = try backup.wear(folderID: folderID), !wear.isPausedByLicence else {
        return
      }
      _ = try await backup.run(engine.locate(folderID: folderID), wear, context: context)
    }
    backupRunTask = (folderID, work)
    defer {
      if backupRunTask?.folderID == folderID { backupRunTask = nil }
    }
    do {
      try await work.value
      return .saved
    } catch is CancellationError where work.isCancelled {
      return .cancelled
    } catch BridgeFailure.uploadPaused(let until) {
      logger.info(
        "Backup of folder \(folderID) waits for Google's daily upload limit until \(until, privacy: .public)"
      )
      return .uploadsPaused
    } catch {
      logger.error(
        "Backup of folder \(folderID) failed: \(backupErrorLogSummary(error), privacy: .public)")
      return .failed
    }
  }

  /// Stops the folder's backup if it is running now, so the driver starts a fresh run with the
  /// updated leave-outs. Cancels only the run itself, never its cleanup.
  func cancelBackupIfRunning(folderID: Int64) {
    guard let active = backupRunTask, active.folderID == folderID else { return }
    active.task.cancel()
  }

  /// Stops whichever backup is running, as `cancelBackupIfRunning` does; whether one was, or is
  /// about to start.
  @discardableResult
  func cancelRunningBackup() -> Bool {
    if let active = backupRunTask {
      active.task.cancel()
      return true
    }
    return !backingUp.isEmpty || resticJob == .backup
  }

  private func openBackupRun(folderID: Int64, at date: Date) -> Int64? {
    do {
      return try engine.store.beginBackupRun(folderID: folderID, at: date)
    } catch {
      logger.error("Couldn't open a run: \(error.localizedDescription, privacy: .public)")
      return nil
    }
  }

  func uploadsPausedUntil(now: Date) -> Date? {
    do {
      return try engine.store.uploadsPausedUntil(now: now)
    } catch {
      logger.error(
        "Couldn't read the upload pause: \(error.localizedDescription, privacy: .public)")
      return nil
    }
  }

  /// The hourly check, change or not.
  func checkAccount() async {
    await checkBackupAccount()
    await backupAccountDidChange()
  }

  /// The day's upkeep, then the weekly check when it's due, even after a failed upkeep
  /// (`upkeepThenCheck`). A failed upkeep returns false, so it is tried again. A check that
  /// couldn't run is tried at the next upkeep; what one found is kept for the states to show.
  /// Stopped for an update, neither has run, so both run after the relaunch.
  func maintain() async -> Bool {
    guard await isSignedIn(), !isAccountHeld, !isBackupPausedForUpdate else { return false }
    return await upkeepThenCheck({ await upkeep() }, check: { await check(onlyIfDue: true) })
  }

  private func upkeep() async -> UpkeepOutcome {
    let backup = backup
    let upkeepTask = Task.detached { try await backup.maintain() }
    maintenanceTask = upkeepTask
    defer { maintenanceTask = nil }
    do {
      try await upkeepTask.value
      return .done
    } catch _ where upkeepTask.isCancelled {
      return .stopped
    } catch {
      logger.error("Backup's upkeep failed: \(String(describing: error), privacy: .public)")
      await backupAccountDidChange()
      // The failure found the account held (signed out, Drive full): the check would fail too.
      return isAccountHeld ? .stopped : .failed
    }
  }

  /// `dirbuff://check-now`: the weekly check, due or not.
  func checkNow() async {
    guard await isSignedIn(), !isAccountHeld else { return }
    _ = await check(onlyIfDue: false)
  }

  /// Stopped for an update, the check records nothing and returns false so `maintain()` stays due
  /// after the relaunch.
  private func check(onlyIfDue: Bool) async -> Bool {
    // Asked again here: the upkeep before it may have found the account signed out or held.
    guard await isSignedIn(), !isAccountHeld, !isBackupPausedForUpdate else { return false }
    let backup = backup
    let weeklyCheck = Task.detached {
      if try !onlyIfDue || backup.isCheckDue() { try await backup.check() }
    }
    checkTask = weeklyCheck
    defer { checkTask = nil }
    do {
      try await weeklyCheck.value
    } catch _ where weeklyCheck.isCancelled {
      return false
    } catch {
      logger.error("Backup's check failed: \(backupErrorLogSummary(error), privacy: .public)")
    }
    await refresh()
    await backupDidChange()
    return true
  }

  /// Stops the upkeep or the weekly check under way, for an update's relaunch.
  func cancelRunningMaintenanceOrCheck() {
    maintenanceTask?.cancel()
    checkTask?.cancel()
  }

  /// Sparkle is relaunching DirBuff into an update, so no backup starts.
  var isBackupPausedForUpdate: Bool { scheduler?.afterChange.isPausedForUpdate ?? false }

  /// A programme outside DirBuff asked (`dirbuff://back-up-now`, `dirbuff://check-now`). Both do
  /// nothing while Backup is signed out or already running.
  func perform(_ command: BackupCommand) {
    guard let afterChange = scheduler?.afterChange else { return }
    switch command {
    case .backUpNow: afterChange.backUpNow()
    case .checkNow: afterChange.checkNow()
    }
  }

  // MARK: - What Backup shows and tells

  /// After a run, a check or the account's check: the status file says what happened, and a
  /// cause that needs the user is told once a day.
  func backupDidChange() async {
    await writeBackupStatus()
    await notifyBackupNeedsYou()
  }

  nonisolated static var backupStatusURL: URL {
    URL.applicationSupportDirectory.appendingPathComponent("DirBuff")
      .appendingPathComponent(BackupStatusFile.fileName)
  }

  /// Rewrites `backup-status.json` from the database and the running backup's progress,
  /// atomically.
  func writeBackupStatus() async {
    await writeBackupStatus { try await $0.write() }
  }

  /// A write of the file that `BackupStatusWriter` does for the change: a backup beginning or
  /// ending, or a plain rewrite.
  private func writeBackupStatus(
    _ write: (BackupStatusWriter) async throws -> Void
  ) async {
    do {
      try await write(backupStatus)
    } catch {
      logger.error(
        "Couldn't write the status file: \(error.localizedDescription, privacy: .public)")
    }
  }

  private func notifyBackupNeedsYou() async {
    do {
      try await BackupAlerts.deliver(
        folders(now: Date()), store: engine.store, notifier: SystemBackupNotifier(),
        now: Date())
    } catch {
      logger.error(
        "Couldn't tell what Backup needs: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// Where the Mac's Google Drive stands, as far as DirBuff knows: what the account checks and
  /// failed runs found (`AppModel+BackupAccount`), signed in, whether the last weekly check found
  /// something missing, and what holds an owed run.
  func refreshDriveState() async {
    guard reports.contains(where: { $0.backupWear != nil }) else {
      driveState = .ready
      return
    }
    if let state = accountDriveState() {
      driveState = state
      return
    }
    // Signed in but not yet confirmed (Start Backup) waits as not signed in does.
    guard await isSignedIn(), !isAwaitingAccountConfirmation() else {
      driveState = .notSignedIn
      return
    }
    let backup = backup
    let problem = (try? await Task.detached { try backup.lastCheck()?.problem }.value) ?? nil
    if problem != nil {
      driveState = .partMissing
    } else if let hold = backupHold {
      driveState = .waiting(DriveState.Wait(hold))
    } else {
      driveState = .ready
    }
  }

  // MARK: - Show Files

  /// The files the last backup of the folder couldn't read; nil when it read them all: Show
  /// Files.
  func unreadFiles(folderID: Int64) -> UnreadFilesState? {
    report(id: folderID).flatMap(UnreadFilesState.init)
  }

  // MARK: - What's Left Out

  /// What the folder's backups leave out: What's Left Out…. Nil once it no longer wears Backup.
  /// What's Left Out…, with `existingPaths` the paths `leftOutPathsToCheck` found on disk: the
  /// page itself never touches the disk.
  func leftOut(folderID: Int64, existingPaths: Set<String>) -> LeftOutPageState? {
    report(id: folderID).flatMap {
      LeftOutPageState($0, ownFolders: backup.ownFolderPaths, pathExists: existingPaths.contains)
    }
  }

  /// The paths What's Left Out… shows in Finder if they're on disk, to check off the main actor.
  func leftOutPathsToCheck(folderID: Int64) -> Set<String> {
    report(id: folderID).map {
      LeftOutPageState.pathsToCheck($0, ownFolders: backup.ownFolderPaths)
    } ?? []
  }

  /// **Leave Out**: the file's path joins the folder's leave-outs, so the row clears and the next
  /// backup doesn't try it.
  func leaveOut(_ file: UnreadFile, folderID: Int64) async {
    await leaveOut([file.leaveOut], folderID: folderID)
  }

  /// Sparkle's relaunch for an update: what restic runs is stopped (a backup resumes after the
  /// relaunch) or, for a change of the key, waited for, then `relaunch` is called; false if nothing
  /// runs.
  func prepareForUpdate(then relaunch: @escaping @MainActor () -> Void) -> Bool {
    scheduler?.afterChange.prepareForUpdate(then: relaunch) ?? false
  }

  /// Sparkle ended the update without relaunching: Backup's schedule goes on.
  func abortUpdateShutdown() {
    scheduler?.afterChange.abortUpdateShutdown()
  }
}
