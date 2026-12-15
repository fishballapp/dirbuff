import AppKit
import DirBuffCLICore
import DirBuffCLIService
import DirBuffCore
import DirBuffKit
import DirBuffUI
import FinderSync
import Foundation
import ServiceManagement
import UserNotifications

/// `@MainActor` adapter connecting `CLIService` to the live `AppModel`, `WindowCoordinator` and
/// `Updates`. Never displays modal `NSAlert`s during CLI operations.
@MainActor
final class AppCLIHost: CLIAppHost {
  nonisolated let appVersion: String
  nonisolated let engine: Engine
  nonisolated let temporary: TemporaryBuff
  nonisolated let backup: BackupBuff

  private let appModel: AppModel
  private let windows: WindowCoordinator
  private let updates: Updates

  init(appModel: AppModel, windows: WindowCoordinator, updates: Updates) {
    self.appModel = appModel
    self.windows = windows
    self.updates = updates
    self.engine = appModel.engine
    self.temporary = appModel.temporary
    self.backup = appModel.backup
    self.appVersion =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
  }

  var isCLIAccessEnabled: Bool {
    UserDefaults.standard.bool(forKey: AppModel.allowCommandLineAccessKey)
  }

  func openCLIAccessSettings() {
    windows.openSettings()
  }

  func waitUntilReady(timeoutSeconds: Double) async -> Bool {
    await appModel.waitUntilReady(timeoutSeconds: timeoutSeconds)
  }

  func runtimeSnapshot(now: Date) -> CLIAppRuntimeSnapshot {
    CLIAppRuntimeSnapshot(
      reports: appModel.reportsWithDrive,
      licenceRecord: appModel.licenceRecord,
      licence: appModel.licence(now: now),
      releaseDay: appModel.releaseDay,
      driveState: appModel.driveState,
      isSignedInToGoogle: appModel.isSignedInToGoogle,
      googleAccount: appModel.googleAccount,
      isBackupPasswordProtected: appModel.isBackupPasswordProtected,
      isBackupPasswordRemovalRunning:
        appModel.passwordRemovalProgress != nil || appModel.isCLIPasswordRemovalRunning,
      isBackupPasswordChangeRunning:
        appModel.passwordChangeTask != nil || appModel.isBackupPausedForPasswordChange,
      isPausedForUpdate: appModel.isBackupPausedForUpdate,
      workingTemporaryFolderIDs: appModel.working,
      temporaryProgress: appModel.runProgress,
      backingUpFolderIDs: appModel.backingUp,
      backupProgress: appModel.backupProgress,
      resumingBackupFolderIDs: appModel.resumingBackup,
      resticJob: appModel.resticJob,
      backupHold: appModel.backupHold,
      activeRestoreFolderName: appModel.restoreRun?.folderName,
      checkoutURL: appModel.polarSettings.checkout.absoluteString,
      portalURL: appModel.polarSettings.portal.absoluteString,
      googleStorageURL: AppModel.googleStorageURL?.absoluteString
        ?? "https://one.google.com/storage"
    )
  }

  func settingsSnapshot() -> CLISettingsSnapshot {
    appModel.refreshSystemStatus()
    let showInMenuBar =
      UserDefaults.standard.object(forKey: AppModel.showInMenuBarKey) as? Bool ?? true
    let build =
      Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String ?? "0"
    return CLISettingsSnapshot(
      openAtLogin: SMAppService.mainApp.status == .enabled,
      openAtLoginRequiresApproval: SMAppService.mainApp.status == .requiresApproval,
      showInMenuBar: showInMenuBar,
      allowCommandLineAccess: isCLIAccessEnabled,
      getsDevBuilds: UserDefaults.standard.bool(forKey: Updates.getsDevBuildsKey),
      version: appVersion,
      build: build,
      releaseDay: appModel.releaseDay.description,
      canCheckForUpdates: updates.canCheck
    )
  }

  func setupSnapshot() async -> CLISetupSnapshot {
    appModel.refreshSystemStatus()
    let loginStatus: String =
      switch SMAppService.mainApp.status {
      case .enabled: "enabled"
      case .requiresApproval: "requires_approval"
      case .notRegistered: "not_registered"
      case .notFound: "not_found"
      @unknown default: "unknown"
      }
    let settings = await UNUserNotificationCenter.current().notificationSettings()
    let notificationsStatus = Self.notificationStatusString(settings.authorizationStatus)
    return CLISetupSnapshot(
      isFinderExtensionEnabled: FIFinderSyncController.isExtensionEnabled,
      openAtLoginStatus: loginStatus,
      notificationsStatus: notificationsStatus,
      usualFolders: WelcomeState.usualFolders(),
      protectedRoots: System.protectedFolderPaths()
    )
  }

  func refresh() async {
    await appModel.refresh()
  }

  func refreshAndWriteBackupStatus() async {
    await appModel.refresh()
    await appModel.writeBackupStatus()
  }

  func notifyHistoryDidChange() {
    appModel.historyDidChange()
  }

  // MARK: - Backup driver & restic coordination

  func triggerBackUpNow() -> CLIBackupTriggerDisposition {
    appModel.scheduler?.afterChange.backUpNow()
      ?? .blocked(reason: "Backup scheduler is not running.")
  }

  func cancelBackupIfRunning(folderID: Int64) {
    appModel.cancelBackupIfRunning(folderID: folderID)
  }

  func markBackupChanged(folderID: Int64) {
    appModel.scheduler?.afterChange.markChanged(folderID)
  }

  func beginBackupPasswordChange(isRemoval: Bool) {
    appModel.isBackupPausedForPasswordChange = true
    if isRemoval { appModel.isCLIPasswordRemovalRunning = true }
    appModel.scheduler?.afterChange.pause()
  }

  func endBackupPasswordChange(isRemoval: Bool) {
    appModel.isBackupPausedForPasswordChange = false
    if isRemoval { appModel.isCLIPasswordRemovalRunning = false }
    appModel.scheduler?.afterChange.resume()
  }

  @discardableResult
  func cancelRunningBackup() -> Bool {
    appModel.cancelRunningBackup()
  }

  func beginExternalResticJob(cancel: @escaping @Sendable () -> Void) -> UUID? {
    guard let afterChange = appModel.scheduler?.afterChange else { return UUID() }
    return afterChange.beginExternalResticJob(cancel: cancel)
  }

  func endExternalResticJob(_ id: UUID) {
    appModel.scheduler?.afterChange.endExternalResticJob(id)
  }

  // MARK: - Google account & Drive

  func isSignedInToGoogle() async -> Bool {
    await appModel.isSignedIn()
  }

  func isAwaitingAccountConfirmation() -> Bool {
    appModel.isAwaitingAccountConfirmation()
  }

  func checkBackupAccount() async throws {
    try await appModel.driveAccount.check()
    await appModel.backupAccountDidChange()
  }

  func signInGoogle() async throws {
    try await appModel.googleSignIn.signIn()
    appModel.googleAccount = nil
    await appModel.googleDidSignIn()
  }

  func signedInGoogleAccount() async throws -> BackupOwner {
    let account = try await appModel.driveAccount.signedInAccount()
    appModel.googleAccount = account.email
    return account
  }

  func confirmSignedInGoogleAccount(expectingEmail: String?) async throws -> BackupOwner {
    let account = try await appModel.driveAccount.confirmSignedInAccount(
      expectingEmail: expectingEmail)
    appModel.googleAccount = account.email
    await appModel.backupAccountDidChange()
    return account
  }

  func signOutOfGoogle() async throws -> Bool {
    let revoked = try await appModel.googleSignIn.signOut()
    appModel.googleAccount = nil
    await appModel.googleDidSignOut()
    return revoked
  }

  func putBackBackupFromDriveBin() async throws {
    try await appModel.driveAccount.putBack()
    await appModel.backupAccountDidChange()
  }

  func startAgainBackup(confirmingHistoryIsLost: Bool, as owner: BackupOwner?) async throws {
    let backup = appModel.backup
    try await Task.detached {
      try await backup.startAgain(confirmingHistoryIsLost: confirmingHistoryIsLost, as: owner)
    }.value
    await appModel.backupAccountDidChange()
  }

  func noteDriveProblem(_ error: any Error) async {
    await appModel.noteDriveProblem(error)
  }

  // MARK: - Licence

  func activateLicence(key: String) async throws {
    try await appModel.activateWithoutPrompt(key: key)
  }

  func checkLicenceNow() async throws {
    try await appModel.checkLicenceWithoutPrompt()
  }

  func deactivateLicence() async throws {
    try await appModel.deactivateWithoutPrompt()
  }

  // MARK: - Settings, permissions & UI handoffs

  func setOpenAtLogin(_ isOn: Bool) throws {
    if isOn {
      try SMAppService.mainApp.register()
    } else {
      try SMAppService.mainApp.unregister()
    }
    appModel.refreshSystemStatus()
  }

  func setShowInMenuBar(_ isOn: Bool) {
    UserDefaults.standard.set(isOn, forKey: AppModel.showInMenuBarKey)
  }

  func setGetsDevBuilds(_ isOn: Bool) {
    UserDefaults.standard.set(isOn, forKey: Updates.getsDevBuildsKey)
    if isOn {
      updates.checkInBackground()
    }
  }

  func checkForUpdates(background: Bool) {
    if background {
      updates.checkInBackground()
    } else {
      updates.check()
    }
  }

  func requestNotificationPermission() async throws -> String {
    let center = UNUserNotificationCenter.current()
    let current = await center.notificationSettings()
    if current.authorizationStatus == .notDetermined {
      _ = try await center.requestAuthorization(options: [.alert])
    }
    let updated = await center.notificationSettings()
    appModel.refreshSystemStatus()
    return Self.notificationStatusString(updated.authorizationStatus)
  }

  func openSetupPane(_ pane: String) {
    switch pane {
    case "finder-extensions":
      appModel.openFinderExtensionsSettings()
    case "login-items":
      appModel.openLoginItemsSettings()
    case "notifications":
      if let url = URL(
        string:
          "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "")"
      ) {
        NSWorkspace.shared.open(url)
      }
    case "files-and-folders":
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")
      {
        NSWorkspace.shared.open(url)
      }
    case "checkout":
      appModel.openCheckout()
    case "portal":
      appModel.openCustomerPortal()
    case "google-storage":
      appModel.makeRoom()
    default:
      break
    }
  }

  func openAppSurface(_ surface: String, folderID: Int64?, runID: Int64?) {
    switch surface {
    case "main":
      windows.openMain()
    case "settings":
      windows.openSettings()
    case "welcome":
      windows.openWelcome()
    case "key-entry":
      windows.openKeyEntry()
    case "folder":
      if let folderID { windows.openMain(at: MainNavigation(.folder(folderID))) }
    case "files":
      if let folderID { windows.openMain(at: MainNavigation(opening: .files(folderID))) }
    case "backup":
      if let folderID { windows.openMain(at: MainNavigation(opening: .backup(folderID))) }
    case "left-out":
      if let folderID { windows.openMain(at: MainNavigation(opening: .leftOut(folderID))) }
    case "unread":
      if let folderID { windows.openMain(at: MainNavigation(opening: .unreadFiles(folderID))) }
    case "history":
      if let folderID {
        windows.openMain(at: MainNavigation(opening: .folderHistory(folderID)))
      } else {
        windows.openMain(at: MainNavigation(.history))
      }
    case "run":
      if let runID { windows.openMain(at: MainNavigation(opening: .run(runID))) }
    case "reveal-folder":
      if let folderID, let folder = try? appModel.engine.store.folder(id: folderID) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.path)])
      }
    case "restore-from-drive":
      windows.openMain()
      appModel.askToRestoreFromDrive()
    default:
      break
    }
  }

  func quitApp() {
    NSApp.terminate(nil)
  }

  private static func notificationStatusString(_ status: UNAuthorizationStatus) -> String {
    switch status {
    case .authorized: "authorized"
    case .denied: "denied"
    case .notDetermined: "not_determined"
    case .provisional: "provisional"
    case .ephemeral: "ephemeral"
    @unknown default: "unknown"
    }
  }
}
