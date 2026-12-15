import DirBuffCLICore
import DirBuffCore
import DirBuffKit
import DirBuffUI
import Foundation

/// Outcome of requesting an immediate backup or integrity check from `AfterChangeDriver`.
public enum CLIBackupTriggerDisposition: Sendable, Equatable {
  case started(folderCount: Int)
  case queued(reason: String)
  case alreadyRunning(job: String)
  case held(reason: String)
  case blocked(reason: String)

  public var statusString: String {
    switch self {
    case .started: "started"
    case .queued: "queued"
    case .alreadyRunning: "already_running"
    case .held: "held"
    case .blocked: "blocked"
    }
  }

  public var detail: String? {
    switch self {
    case .started(let count): "Queued \(count) Backup \(count == 1 ? "folder" : "folders")."
    case .queued(let reason): reason
    case .alreadyRunning(let job): "A \(job) is already running."
    case .held(let reason): reason
    case .blocked(let reason): reason
    }
  }
}

/// Snapshot of app-level settings and version metadata.
public struct CLISettingsSnapshot: Sendable, Equatable {
  public var openAtLogin: Bool
  public var openAtLoginRequiresApproval: Bool
  public var showInMenuBar: Bool
  public var allowCommandLineAccess: Bool
  public var getsDevBuilds: Bool
  public var version: String
  public var build: String
  public var releaseDay: String
  public var canCheckForUpdates: Bool

  public init(
    openAtLogin: Bool,
    openAtLoginRequiresApproval: Bool,
    showInMenuBar: Bool,
    allowCommandLineAccess: Bool,
    getsDevBuilds: Bool,
    version: String,
    build: String,
    releaseDay: String,
    canCheckForUpdates: Bool
  ) {
    self.openAtLogin = openAtLogin
    self.openAtLoginRequiresApproval = openAtLoginRequiresApproval
    self.showInMenuBar = showInMenuBar
    self.allowCommandLineAccess = allowCommandLineAccess
    self.getsDevBuilds = getsDevBuilds
    self.version = version
    self.build = build
    self.releaseDay = releaseDay
    self.canCheckForUpdates = canCheckForUpdates
  }
}

/// Snapshot of macOS permissions & Welcome setup items.
public struct CLISetupSnapshot: Sendable, Equatable {
  public var isFinderExtensionEnabled: Bool
  public var openAtLoginStatus: String
  public var notificationsStatus: String
  public var usualFolders: [WelcomeFolder]
  public var protectedRoots: [String]

  public init(
    isFinderExtensionEnabled: Bool,
    openAtLoginStatus: String,
    notificationsStatus: String,
    usualFolders: [WelcomeFolder],
    protectedRoots: [String]
  ) {
    self.isFinderExtensionEnabled = isFinderExtensionEnabled
    self.openAtLoginStatus = openAtLoginStatus
    self.notificationsStatus = notificationsStatus
    self.usualFolders = usualFolders
    self.protectedRoots = protectedRoots
  }
}

/// Snapshot of live runtime activity owned by `AppModel`.
public struct CLIAppRuntimeSnapshot: Sendable {
  public var reports: [FolderReport]
  public var licenceRecord: LicenceRecord
  public var licence: Licence
  public var releaseDay: ReleaseDay
  public var driveState: DriveState
  public var isSignedInToGoogle: Bool
  public var googleAccount: String?
  public var isBackupPasswordProtected: Bool
  public var isBackupPasswordRemovalRunning: Bool
  public var isBackupPasswordChangeRunning: Bool
  public var isPausedForUpdate: Bool
  public var workingTemporaryFolderIDs: Set<Int64>
  public var temporaryProgress: RunProgress?
  public var backingUpFolderIDs: Set<Int64>
  public var backupProgress: RunProgress?
  public var resumingBackupFolderIDs: Set<Int64>
  public var resticJob: BackupBusy?
  public var backupHold: BackupHold?
  public var activeRestoreFolderName: String?
  public var checkoutURL: String
  public var portalURL: String
  public var googleStorageURL: String

  public init(
    reports: [FolderReport],
    licenceRecord: LicenceRecord,
    licence: Licence,
    releaseDay: ReleaseDay,
    driveState: DriveState,
    isSignedInToGoogle: Bool,
    googleAccount: String?,
    isBackupPasswordProtected: Bool,
    isBackupPasswordRemovalRunning: Bool,
    isBackupPasswordChangeRunning: Bool,
    isPausedForUpdate: Bool,
    workingTemporaryFolderIDs: Set<Int64>,
    temporaryProgress: RunProgress?,
    backingUpFolderIDs: Set<Int64>,
    backupProgress: RunProgress?,
    resumingBackupFolderIDs: Set<Int64>,
    resticJob: BackupBusy?,
    backupHold: BackupHold?,
    activeRestoreFolderName: String?,
    checkoutURL: String,
    portalURL: String,
    googleStorageURL: String
  ) {
    self.reports = reports
    self.licenceRecord = licenceRecord
    self.licence = licence
    self.releaseDay = releaseDay
    self.driveState = driveState
    self.isSignedInToGoogle = isSignedInToGoogle
    self.googleAccount = googleAccount
    self.isBackupPasswordProtected = isBackupPasswordProtected
    self.isBackupPasswordRemovalRunning = isBackupPasswordRemovalRunning
    self.isBackupPasswordChangeRunning = isBackupPasswordChangeRunning
    self.isPausedForUpdate = isPausedForUpdate
    self.workingTemporaryFolderIDs = workingTemporaryFolderIDs
    self.temporaryProgress = temporaryProgress
    self.backingUpFolderIDs = backingUpFolderIDs
    self.backupProgress = backupProgress
    self.resumingBackupFolderIDs = resumingBackupFolderIDs
    self.resticJob = resticJob
    self.backupHold = backupHold
    self.activeRestoreFolderName = activeRestoreFolderName
    self.checkoutURL = checkoutURL
    self.portalURL = portalURL
    self.googleStorageURL = googleStorageURL
  }
}

/// Thin `@MainActor` adapter implemented by `DirBuff.app` (and by a fake host in package tests)
/// so every CLI command handler is unit- and integration-testable without launching AppKit.
@MainActor
public protocol CLIAppHost: AnyObject, Sendable {
  nonisolated var appVersion: String { get }
  nonisolated var engine: Engine { get }
  nonisolated var temporary: TemporaryBuff { get }
  nonisolated var backup: BackupBuff { get }

  var isCLIAccessEnabled: Bool { get }
  func openCLIAccessSettings()

  /// Waits until the app's initial folder refresh has completed. Returns false on timeout.
  func waitUntilReady(timeoutSeconds: Double) async -> Bool

  func runtimeSnapshot(now: Date) -> CLIAppRuntimeSnapshot
  func settingsSnapshot() -> CLISettingsSnapshot
  func setupSnapshot() async -> CLISetupSnapshot

  func refresh() async
  func refreshAndWriteBackupStatus() async
  func notifyHistoryDidChange()

  // Backup driver & active restic coordination
  func triggerBackUpNow() -> CLIBackupTriggerDisposition
  func cancelBackupIfRunning(folderID: Int64)
  func markBackupChanged(folderID: Int64)
  func beginBackupPasswordChange(isRemoval: Bool)
  func endBackupPasswordChange(isRemoval: Bool)
  @discardableResult func cancelRunningBackup() -> Bool
  func beginExternalResticJob(cancel: @escaping @Sendable () -> Void) -> UUID?
  func endExternalResticJob(_ id: UUID)

  // Google account & Drive operations (no modal alerts!)
  func isSignedInToGoogle() async -> Bool
  func isAwaitingAccountConfirmation() -> Bool
  func checkBackupAccount() async throws
  func signInGoogle() async throws
  func signedInGoogleAccount() async throws -> BackupOwner
  func confirmSignedInGoogleAccount(expectingEmail: String?) async throws -> BackupOwner
  func signOutOfGoogle() async throws -> Bool
  func putBackBackupFromDriveBin() async throws
  func startAgainBackup(confirmingHistoryIsLost: Bool, as owner: BackupOwner?) async throws
  func noteDriveProblem(_ error: any Error) async

  // Licence operations (no modal alerts!)
  func activateLicence(key: String) async throws
  func checkLicenceNow() async throws
  func deactivateLicence() async throws

  // Settings, permissions & UI handoffs
  func setOpenAtLogin(_ isOn: Bool) throws
  func setShowInMenuBar(_ isOn: Bool)
  func setGetsDevBuilds(_ isOn: Bool)
  func checkForUpdates(background: Bool)
  func requestNotificationPermission() async throws -> String
  func openSetupPane(_ pane: String)
  func openAppSurface(_ surface: String, folderID: Int64?, runID: Int64?)
  func quitApp()
}
