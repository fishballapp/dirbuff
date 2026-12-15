import DirBuffCLICore
import DirBuffCLIService
import DirBuffCore
import DirBuffUI
import Foundation
import Testing
import os

@testable import DirBuffKit

/// In-memory Keychain for CLI tests so host Keychain is never touched.
private struct TestBackupKeychain: BackupKeychain {
  private let stored = OSAllocatedUnfairLock<[BackupKeychainSlot: String]>(initialState: [:])

  func key(_ slot: BackupKeychainSlot) throws -> String? {
    stored.withLock { $0[slot] }
  }

  func save(_ key: String, in slot: BackupKeychainSlot) throws {
    stored.withLock { $0[slot] = key }
  }

  func delete(_ slot: BackupKeychainSlot) throws {
    stored.withLock { $0[slot] = nil }
  }
}

/// Local multi-Mac `BackupStorage` backed by real restic repository directories on disk,
/// enabling full end-to-end testing of `backup drive macs/folders/restore/adopt` without Google.
private final class MultiMacLocalStorage: BackupStorage, @unchecked Sendable {
  let store: Store
  let defaultMacFolder: URL
  let extraMacs: [(id: String, name: String, folder: URL)]

  init(
    store: Store, defaultMacFolder: URL, extraMacs: [(id: String, name: String, folder: URL)] = []
  ) {
    self.store = store
    self.defaultMacFolder = defaultMacFolder
    self.extraMacs = extraMacs
  }

  func thisMac() async throws -> any BackupRepository {
    if let saved = try store.backupDriveFolders().repository?.rawValue,
      let match = extraMacs.first(where: { $0.id == saved })
    {
      return LocalRepository(folder: match.folder)
    }
    return LocalRepository(folder: defaultMacFolder)
  }

  func macs() async throws -> [BackedUpMac] {
    let activeID = (try? store.backupDriveFolders().repository?.rawValue) ?? defaultMacFolder.path
    var result: [BackedUpMac] = []
    if FileManager.default.fileExists(
      atPath: defaultMacFolder.appendingPathComponent("config").path)
    {
      result.append(
        BackedUpMac(
          id: defaultMacFolder.path, name: "This Mac", isThisMac: activeID == defaultMacFolder.path)
      )
    }
    for extra in extraMacs {
      if FileManager.default.fileExists(atPath: extra.folder.appendingPathComponent("config").path)
      {
        result.append(
          BackedUpMac(id: extra.id, name: extra.name, isThisMac: activeID == extra.id))
      }
    }
    return result
  }

  func repository(of mac: BackedUpMac) async throws -> any BackupRepository {
    if mac.id == defaultMacFolder.path { return LocalRepository(folder: defaultMacFolder) }
    if let match = extraMacs.first(where: { $0.id == mac.id }) {
      return LocalRepository(folder: match.folder)
    }
    throw LocalRepository.Failure.otherMac
  }

  func makeNewRepository() async throws -> (id: String, repository: any BackupRepository) {
    let newDir = defaultMacFolder.deletingLastPathComponent()
      .appendingPathComponent("repo-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
    return (id: newDir.path, repository: LocalRepository(folder: newDir))
  }
}

/// Controllable `@MainActor` test double for `CLIAppHost` backed by real `Store`, `Engine`,
/// `TemporaryBuff` and `BackupBuff`.
@MainActor
private final class FakeCLIAppHost: CLIAppHost {
  nonisolated let appVersion = "0.3.2-test"
  nonisolated let engine: Engine
  nonisolated let temporary: TemporaryBuff
  nonisolated let backup: BackupBuff

  var isCLIAccessEnabled = true
  var isReady = true
  var openCLIAccessSettingsCount = 0
  var openedSetupPanes: [String] = []
  var openedSurfaces: [(String, Int64?, Int64?)] = []
  var quitCalled = false
  var refreshCount = 0
  var onRefresh: (@MainActor () -> Void)?
  var backupStatusWrites = 0
  var historyChangeCount = 0
  var cancelledFolderIDs: [Int64] = []
  var markedChangedFolderIDs: [Int64] = []
  var externalResticJobCount = 0
  var backUpNowDisposition: CLIBackupTriggerDisposition = .started(folderCount: 1)

  var openAtLogin = false
  var showInMenuBar = true
  var getsDevBuilds = false
  var updatesCheckModes: [Bool] = []
  var notificationsStatus = "not_determined"

  var licenceRecord: LicenceRecord
  var releaseDay = ReleaseDay("2026-12-01")!
  var signedIn = true
  var awaitingConfirmation = false
  var googleOwner = BackupOwner(accountID: "acct-1", email: "user@example.com")
  var driveState: DriveState = .ready
  var backupHold: BackupHold?
  var resticJob: BackupBusy?
  var isBackupPasswordChangeRunning = false
  var isBackupPasswordRemovalRunning = false
  var notedDriveProblemsCount = 0

  private var reports: [FolderReport] = []

  init(
    engine: Engine, temporary: TemporaryBuff, backup: BackupBuff,
    licenceRecord: LicenceRecord? = nil
  )
    throws
  {
    self.engine = engine
    self.temporary = temporary
    self.backup = backup
    self.licenceRecord = try licenceRecord ?? engine.store.licence()
  }

  func openCLIAccessSettings() { openCLIAccessSettingsCount += 1 }

  func waitUntilReady(timeoutSeconds: Double) async -> Bool { isReady }

  func runtimeSnapshot(now: Date) -> CLIAppRuntimeSnapshot {
    CLIAppRuntimeSnapshot(
      reports: reports,
      licenceRecord: licenceRecord,
      licence: Licence(licenceRecord, now: now, release: releaseDay),
      releaseDay: releaseDay,
      driveState: driveState,
      isSignedInToGoogle: signedIn,
      googleAccount: signedIn ? googleOwner.email : nil,
      isBackupPasswordProtected: (try? backup.isPasswordProtected()) ?? false,
      isBackupPasswordRemovalRunning: isBackupPasswordRemovalRunning,
      isBackupPasswordChangeRunning: isBackupPasswordChangeRunning,
      isPausedForUpdate: false,
      workingTemporaryFolderIDs: [],
      temporaryProgress: nil,
      backingUpFolderIDs: [],
      backupProgress: nil,
      resumingBackupFolderIDs: [],
      resticJob: resticJob,
      backupHold: backupHold,
      activeRestoreFolderName: nil,
      checkoutURL: "https://example.test/checkout",
      portalURL: "https://example.test/portal",
      googleStorageURL: "https://one.google.com/storage"
    )
  }

  func settingsSnapshot() -> CLISettingsSnapshot {
    CLISettingsSnapshot(
      openAtLogin: openAtLogin,
      openAtLoginRequiresApproval: false,
      showInMenuBar: showInMenuBar,
      allowCommandLineAccess: isCLIAccessEnabled,
      getsDevBuilds: getsDevBuilds,
      version: appVersion,
      build: "9999",
      releaseDay: releaseDay.description,
      canCheckForUpdates: true
    )
  }

  func setupSnapshot() async -> CLISetupSnapshot {
    CLISetupSnapshot(
      isFinderExtensionEnabled: true,
      openAtLoginStatus: openAtLogin ? "enabled" : "not_registered",
      notificationsStatus: notificationsStatus,
      usualFolders: [],
      protectedRoots: System.protectedFolderPaths()
    )
  }

  func refresh() async {
    refreshCount += 1
    onRefresh?()
    let folders = (try? engine.store.folders()) ?? []
    var built: [FolderReport] = []
    for folder in folders {
      guard let id = folder.id else { continue }
      let location: Result<URL, FolderProblem>
      do {
        location = .success(try engine.locate(folderID: id).url)
      } catch let problem as FolderProblem {
        location = .failure(problem)
      } catch {
        location = .failure(.missing)
      }
      var buffs: [BuffReading] = []
      if let wear = try? temporary.wear(folderID: id) {
        let status: Result<TemporaryStatus, FolderProblem>? =
          (try? temporary.read(engine.locate(folderID: id), wear)).map { .success($0) }
        buffs.append(.temporary(wear, status))
      }
      if let wear = try? backup.wear(folderID: id) {
        let status: Result<BackupStatus, FolderProblem>? =
          (try? backup.read(engine.locate(folderID: id), wear)).map { .success($0) }
        buffs.append(.backup(wear, status))
      }
      var report = FolderReport(folder: folder, location: location, buffs: buffs)
      report.drive = driveState
      built.append(report)
    }
    self.reports = built
  }

  func refreshAndWriteBackupStatus() async {
    await refresh()
    backupStatusWrites += 1
  }

  func notifyHistoryDidChange() { historyChangeCount += 1 }
  func triggerBackUpNow() -> CLIBackupTriggerDisposition { backUpNowDisposition }
  func cancelBackupIfRunning(folderID: Int64) { cancelledFolderIDs.append(folderID) }
  func markBackupChanged(folderID: Int64) { markedChangedFolderIDs.append(folderID) }
  func beginBackupPasswordChange(isRemoval: Bool) {
    isBackupPasswordChangeRunning = true
    if isRemoval { isBackupPasswordRemovalRunning = true }
  }

  func endBackupPasswordChange(isRemoval: Bool) {
    isBackupPasswordChangeRunning = false
    if isRemoval { isBackupPasswordRemovalRunning = false }
  }
  @discardableResult func cancelRunningBackup() -> Bool { false }

  func beginExternalResticJob(cancel: @escaping @Sendable () -> Void) -> UUID? {
    externalResticJobCount += 1
    return UUID()
  }

  func endExternalResticJob(_ id: UUID) {
    externalResticJobCount = max(0, externalResticJobCount - 1)
  }

  func isSignedInToGoogle() async -> Bool { signedIn }
  func isAwaitingAccountConfirmation() -> Bool { awaitingConfirmation }
  func checkBackupAccount() async throws {}
  func signInGoogle() async throws {
    signedIn = true
    awaitingConfirmation = true
  }
  func signedInGoogleAccount() async throws -> BackupOwner { googleOwner }

  func confirmSignedInGoogleAccount(expectingEmail: String?) async throws -> BackupOwner {
    if let expectingEmail {
      guard !googleOwner.email.isEmpty,
        googleOwner.email.caseInsensitiveCompare(expectingEmail) == .orderedSame
      else {
        throw DriveAccount.Failure.unexpectedAccount(actual: googleOwner.email)
      }
    }
    awaitingConfirmation = false
    try engine.store.confirmBackupOwner(googleOwner)
    return googleOwner
  }

  func signOutOfGoogle() async throws -> Bool {
    signedIn = false
    awaitingConfirmation = false
    return true
  }

  func putBackBackupFromDriveBin() async throws { driveState = .ready }

  func startAgainBackup(confirmingHistoryIsLost: Bool, as owner: BackupOwner?) async throws {
    try await backup.startAgain(confirmingHistoryIsLost: confirmingHistoryIsLost, as: owner)
    driveState = .ready
  }

  func noteDriveProblem(_ error: any Error) async {
    notedDriveProblemsCount += 1
  }

  func activateLicence(key: String) async throws {
    licenceRecord = LicenceRecord(
      trialStartedAt: licenceRecord.trialStartedAt, key: key, activationID: "act-1",
      lastCheckedAt: Date())
    try engine.store.save(licenceRecord)
  }

  func checkLicenceNow() async throws {
    licenceRecord.lastCheckedAt = Date()
    try engine.store.save(licenceRecord)
  }

  func deactivateLicence() async throws {
    licenceRecord = LicenceRecord(trialStartedAt: licenceRecord.trialStartedAt)
    try engine.store.save(licenceRecord)
  }

  func setOpenAtLogin(_ isOn: Bool) throws { openAtLogin = isOn }
  func setShowInMenuBar(_ isOn: Bool) { showInMenuBar = isOn }
  func setGetsDevBuilds(_ isOn: Bool) { getsDevBuilds = isOn }
  func checkForUpdates(background: Bool) { updatesCheckModes.append(background) }

  func requestNotificationPermission() async throws -> String {
    if notificationsStatus == "not_determined" { notificationsStatus = "authorized" }
    return notificationsStatus
  }

  func openSetupPane(_ pane: String) { openedSetupPanes.append(pane) }
  func openAppSurface(_ surface: String, folderID: Int64?, runID: Int64?) {
    openedSurfaces.append((surface, folderID, runID))
  }
  func quitApp() { quitCalled = true }
}

private struct CLITestHarness {
  let root: URL
  let engine: Engine
  let temporary: TemporaryBuff
  let backup: BackupBuff
  let keychain: TestBackupKeychain
  let storage: MultiMacLocalStorage
  let host: FakeCLIAppHost
  let service: CLIService

  @MainActor
  init(extraMacs: [(id: String, name: String, folder: URL)] = []) throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dirbuff-cli-e2e-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    self.root = root
    let store = try Store(path: root.appendingPathComponent("dirbuff.sqlite").path)
    self.engine = Engine(store: store)
    self.temporary = TemporaryBuff(engine: engine)
    self.keychain = TestBackupKeychain()
    let repoDir = root.appendingPathComponent("this-mac-repo")
    try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
    self.storage = MultiMacLocalStorage(
      store: store, defaultMacFolder: repoDir, extraMacs: extraMacs)
    let home = root.appendingPathComponent("fake-home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    self.backup = BackupBuff(
      engine: engine,
      storage: storage,
      keychain: keychain,
      executable: try Self.resticExecutable(),
      cacheDirectory: root.appendingPathComponent("restic-cache"),
      home: home,
      qualityOfService: .userInitiated)
    self.host = try FakeCLIAppHost(engine: engine, temporary: temporary, backup: backup)
    self.service = CLIService(host: host)
  }

  func cleanup() {
    try? FileManager.default.removeItem(at: root)
  }

  func makeFolder(_ name: String) throws -> URL {
    let dir = root.appendingPathComponent("folders/\(name)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  func send(
    _ command: String,
    params: [String: JSONValue] = [:],
    secrets: CLISecrets? = nil,
    confirmToken: String? = nil,
    waitSeconds: Double? = nil,
    requestID: String? = nil
  ) async -> CLIResponse {
    await service.handle(
      CLIRequest(
        command: command,
        params: params,
        secrets: secrets,
        requestID: requestID,
        confirmToken: confirmToken,
        waitSeconds: waitSeconds))
  }

  static func resticExecutable() throws -> URL {
    if let path = ProcessInfo.processInfo.environment["DIRBUFF_RESTIC"] {
      return URL(fileURLWithPath: path)
    }
    var project = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { project.deleteLastPathComponent() }
    let built = project.appendingPathComponent("apps/mac/.restic/restic")
    guard FileManager.default.isExecutableFile(atPath: built.path) else {
      throw CLIErrorPayload(
        code: .operationFailed,
        message: "Bundled restic not found at \(built.path). Run apps/mac/restic/build.sh first.")
    }
    return built
  }
}

@Suite("CLI Service End-to-End")
struct ServiceEndToEndTests {
  @Test @MainActor func accessGateBlocksBeforeValidationAndAllowsAccessRequest() async throws {
    let harness = try CLITestHarness()
    defer { harness.cleanup() }
    harness.host.isCLIAccessEnabled = false

    // Even a malformed command must fail with cli_disabled before parsing params.
    let blocked = await harness.send("folders add", params: ["bogus": .int(1)])
    #expect(!blocked.ok)
    #expect(blocked.error?.code == .cliDisabled)
    #expect(blocked.error?.exitCode == .authOrAccess)

    // `access request` is allowed while disabled and opens Settings.
    let req = await harness.send("access request")
    #expect(req.ok)
    #expect(req.data?["isEnabled"] == .bool(false))
    #expect(harness.host.openCLIAccessSettingsCount == 1)

    // Readiness gate returns `starting` when initial refresh hasn't finished yet.
    harness.host.isCLIAccessEnabled = true
    harness.host.isReady = false
    let starting = await harness.send("status")
    #expect(!starting.ok)
    #expect(starting.error?.code == .starting)
  }

  @Test @MainActor func systemSettingsSetupUpdatesAndAppHandoffs() async throws {
    let harness = try CLITestHarness()
    defer { harness.cleanup() }

    let status = await harness.send("status")
    #expect(status.ok)
    #expect(status.data?["app"]?["version"] == .string("0.3.2-test"))

    let setup = await harness.send("setup status")
    #expect(setup.ok)
    #expect(setup.data?["notificationsStatus"] == .string("not_determined"))

    let notif = await harness.send("setup request-notifications")
    #expect(notif.ok)
    #expect(notif.data?["status"] == .string("authorized"))

    let openPane = await harness.send("setup open", params: ["pane": .string("finder-extensions")])
    #expect(openPane.ok)
    #expect(harness.host.openedSetupPanes == ["finder-extensions"])

    let setSettings = await harness.send(
      "settings set",
      params: [
        "openAtLogin": .bool(true),
        "showInMenuBar": .bool(false),
        "getDevBuilds": .bool(true),
      ])
    #expect(setSettings.ok)
    #expect(setSettings.data?["current"]?["openAtLogin"] == .bool(true))
    #expect(setSettings.data?["current"]?["showInMenuBar"] == .bool(false))
    #expect(setSettings.data?["current"]?["getsDevBuilds"] == .bool(true))

    let upd = await harness.send("updates check", params: ["background": .bool(true)])
    #expect(upd.ok)
    #expect(upd.data?["mode"] == .string("background"))
    #expect(harness.host.updatesCheckModes == [true])

    let openSurface = await harness.send("app open", params: ["surface": .string("settings")])
    #expect(openSurface.ok)
    #expect(harness.host.openedSurfaces.count == 1)

    // Quit requires confirmation.
    let quitAsk = await harness.send("app quit")
    #expect(!quitAsk.ok)
    #expect(quitAsk.error?.code == .confirmationRequired)
    let token = try #require(quitAsk.error?.confirmToken)
    let quitGo = await harness.send("app quit", confirmToken: token)
    #expect(quitGo.ok)
    #expect(quitGo.data?["status"] == .string("quitting"))
  }

  @Test @MainActor func foldersValidationMissingLocateAndRemoval() async throws {
    let harness = try CLITestHarness()
    defer { harness.cleanup() }

    // Plain file must be rejected.
    let plainFile = harness.root.appendingPathComponent("note.txt")
    try Data("hi".utf8).write(to: plainFile)
    let fileResp = await harness.send("folders add", params: ["path": .string(plainFile.path)])
    #expect(!fileResp.ok)
    #expect(fileResp.error?.code == .notADirectory)

    // Add a real folder.
    let inbox = try harness.makeFolder("Inbox")
    let added = await harness.send("folders add", params: ["path": .string(inbox.path)])
    #expect(added.ok)
    let folderID = try #require(added.data?["folder"]?["id"]?.intValue)

    // Remove the folder from disk; `folders get` by ID and stored path still resolves!
    try FileManager.default.removeItem(at: inbox)
    await harness.host.refresh()

    let byID = await harness.send("folders get", params: ["folder": .string("\(folderID)")])
    #expect(byID.ok)
    #expect(byID.data?["locationStatus"] == .string("missing"))

    // Relocate to a new directory.
    let moved = try harness.makeFolder("InboxMoved")
    let located = await harness.send(
      "folders locate",
      params: ["folder": .string("\(folderID)"), "newPath": .string(moved.path)])
    #expect(located.ok)
    let afterLocate = await harness.send("folders get", params: ["folder": .string("\(folderID)")])
    #expect(afterLocate.ok)
    #expect(afterLocate.data?["locationStatus"] == .string("available"))

    // Remove requires confirmation.
    let rmAsk = await harness.send("folders remove", params: ["folder": .string("\(folderID)")])
    #expect(!rmAsk.ok)
    #expect(rmAsk.error?.code == .confirmationRequired)
    let token = try #require(rmAsk.error?.confirmToken)
    let rmGo = await harness.send(
      "folders remove", params: ["folder": .string("\(folderID)")], confirmToken: token)
    #expect(rmGo.ok)
    #expect(rmGo.data?["removed"] == .bool(true))
  }

  @Test @MainActor func temporaryBoundsConfirmationsLicenceGateAndPreview() async throws {
    let harness = try CLITestHarness()
    defer { harness.cleanup() }
    let folder = try harness.makeFolder("TempBox")
    try Data(repeating: 0x41, count: 512).write(to: folder.appendingPathComponent("old.bin"))

    // Bounds validation matches UI (1-3650 days, 1-100,000 GB).
    let zeroDays = await harness.send(
      "temporary on",
      params: ["folder": .string(folder.path), "rule": .string("age"), "maxAgeDays": .int(0)])
    #expect(!zeroDays.ok)
    #expect(zeroDays.error?.code == .validationError)

    let hugeSize = await harness.send(
      "temporary on",
      params: [
        "folder": .string(folder.path), "rule": .string("size"), "sizeLimitGb": .int(100_001),
      ])
    #expect(!hugeSize.ok)
    #expect(hugeSize.error?.code == .validationError)

    // Preview works on a plain folder before enabling Temporary.
    let preview = await harness.send(
      "temporary preview",
      params: ["folder": .string(folder.path), "rule": .string("age"), "maxAgeDays": .int(30)])
    #expect(preview.ok)
    #expect(preview.data?["isWearingTemporary"] == .bool(false))
    #expect(preview.data?["totalItemCount"] == .int(1))

    // `temporary set` fails if folder does not wear Temporary (never silent no-op).
    let setNotWorn = await harness.send(
      "temporary set", params: ["folder": .string(folder.path), "maxAgeDays": .int(14)])
    #expect(!setNotWorn.ok)
    #expect(setNotWorn.error?.code == .folderNotFound)

    // Protected root refused.
    let protectedResp = await harness.send("temporary on", params: ["folder": .string("/")])
    #expect(!protectedResp.ok)
    #expect(protectedResp.error?.code == .protectedFolder)

    // Atomic `temporary on` with safe Bin disposal succeeds without confirmation.
    let onBin = await harness.send(
      "temporary on",
      params: [
        "folder": .string(folder.path), "rule": .string("age"), "maxAgeDays": .int(14),
        "disposal": .string("bin"),
      ])
    #expect(onBin.ok)
    let folderID = try #require(onBin.data?["folder"]?["id"]?.intValue)
    let wear = try #require(try harness.temporary.wear(folderID: folderID))
    #expect(wear.settings.maxAgeDays == 14)

    // Switching to `automatic` (which ALWAYS permanently deletes!) requires confirmation even
    // when `--disposal` wasn't changed.
    let autoAsk = await harness.send(
      "temporary set",
      params: ["folder": .string("\(folderID)"), "rule": .string("automatic")])
    #expect(!autoAsk.ok)
    #expect(autoAsk.error?.code == .confirmationRequired)
    let autoToken = try #require(autoAsk.error?.confirmToken)
    let autoGo = await harness.send(
      "temporary set",
      params: ["folder": .string("\(folderID)"), "rule": .string("automatic")],
      confirmToken: autoToken)
    #expect(autoGo.ok)
    #expect(autoGo.data?["settings"]?["rule"] == .string("automatic"))
    #expect(autoGo.data?["settings"]?["effectiveDisposal"] == .string("delete"))

    // `temporary off` requires confirmation.
    let offAsk = await harness.send("temporary off", params: ["folder": .string("\(folderID)")])
    #expect(!offAsk.ok)
    #expect(offAsk.error?.code == .confirmationRequired)
    let offToken = try #require(offAsk.error?.confirmToken)
    let offGo = await harness.send(
      "temporary off", params: ["folder": .string("\(folderID)")], confirmToken: offToken)
    #expect(offGo.ok)

    // Licence gate blocks enabling buffs when trial ended.
    harness.host.licenceRecord = LicenceRecord(
      trialStartedAt: Date().addingTimeInterval(-30 * 86_400))
    let gated = await harness.send("temporary on", params: ["folder": .string(folder.path)])
    #expect(!gated.ok)
    #expect(gated.error?.code == .licenceRequired)
  }

  @Test @MainActor func backupAtomicPutOnLeaveOutsPreviewAndHistoryShortening() async throws {
    let harness = try CLITestHarness()
    defer { harness.cleanup() }
    let work = try harness.makeFolder("Work")
    let secretDir = work.appendingPathComponent("Secrets")
    try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
    try Data("top-secret".utf8).write(to: secretDir.appendingPathComponent("a.txt"))
    try Data("public".utf8).write(to: work.appendingPathComponent("readme.md"))

    // Verify atomic putOn commits history + leave-outs BEFORE the first refresh runs!
    var leftOutSeenOnFirstRefresh: [LeaveOut] = []
    harness.host.onRefresh = {
      if leftOutSeenOnFirstRefresh.isEmpty,
        let f = try? harness.engine.store.folders().first, let id = f.id
      {
        leftOutSeenOnFirstRefresh = (try? harness.engine.store.backupLeftOut(folderID: id)) ?? []
      }
    }

    let onResp = await harness.send(
      "backup on",
      params: [
        "folder": .string(work.path),
        "history": .string("one-year"),
        "leaveOutName": .array([.string("dist")]),
        "leaveOutPath": .array([.string(secretDir.path)]),
      ])
    #expect(onResp.ok)
    let folderID = try #require(onResp.data?["folder"]?["id"]?.intValue)
    #expect(leftOutSeenOnFirstRefresh.contains(.name("dist")))
    #expect(leftOutSeenOnFirstRefresh.contains(.path("Secrets")))

    // Re-running `backup on` with a shorter history must return a confirm retry accepted by CLIParser
    // AND preserve requested exclusions.
    let onShortAsk = await harness.send(
      "backup on",
      params: [
        "folder": .string("\(folderID)"),
        "history": .string("thirty-days"),
        "leaveOutName": .array([.string("tmp")]),
      ])
    #expect(!onShortAsk.ok)
    #expect(onShortAsk.error?.code == .confirmationRequired)
    let retryArgv = try #require(onShortAsk.error?.next)
    #expect(retryArgv.contains("--confirm"))
    #expect(retryArgv.contains("--leave-out-name"))
    let parsedRetry = try CLIParser.parse(arguments: Array(retryArgv.dropFirst()))
    if case .invocation(let inv) = parsedRetry {
      #expect(inv.spec.id == "backup on")
      #expect(inv.confirmToken == onShortAsk.error?.confirmToken)
    } else {
      Issue.record("Expected backup on retry command to parse cleanly")
    }

    // Shortening history (one-year -> thirty-days) requires confirmation; lengthening does not!
    let shortenAsk = await harness.send(
      "backup set",
      params: ["folder": .string("\(folderID)"), "history": .string("thirty-days")])
    #expect(!shortenAsk.ok)
    #expect(shortenAsk.error?.code == .confirmationRequired)
    let shortenToken = try #require(shortenAsk.error?.confirmToken)
    let shortenGo = await harness.send(
      "backup set",
      params: ["folder": .string("\(folderID)"), "history": .string("thirty-days")],
      confirmToken: shortenToken)
    #expect(shortenGo.ok)

    let lengthen = await harness.send(
      "backup set",
      params: ["folder": .string("\(folderID)"), "history": .string("forever")])
    #expect(lengthen.ok)

    // `left-out add --path` rejects non-existent items (decision 109).
    let badPath = await harness.send(
      "backup left-out add",
      params: [
        "folder": .string("\(folderID)"),
        "paths": .array([.string(work.appendingPathComponent("DoesNotExist").path)]),
      ])
    #expect(!badPath.ok)
    #expect(badPath.error?.code == .notFound)

    // `left-out remove` still works AFTER the left-out folder was deleted from disk, accepting
    // both absolute paths inside the Backup folder (symmetric with `add`) and relative paths!
    let dotDir = work.appendingPathComponent(".lume")
    try FileManager.default.createDirectory(at: dotDir, withIntermediateDirectories: true)
    let addDot = await harness.send(
      "backup left-out add",
      params: ["folder": .string("\(folderID)"), "paths": .array([.string(dotDir.path)])])
    #expect(addDot.ok)
    try FileManager.default.removeItem(at: dotDir)
    let removeAbs = await harness.send(
      "backup left-out remove",
      params: ["folder": .string("\(folderID)"), "paths": .array([.string(dotDir.path)])])
    #expect(removeAbs.ok)

    try FileManager.default.removeItem(at: secretDir)
    let removeStored = await harness.send(
      "backup left-out remove",
      params: ["folder": .string("\(folderID)"), "paths": .array([.string("Secrets")])])
    #expect(removeStored.ok)
    #expect(harness.host.markedChangedFolderIDs.contains(folderID))

    // `backup status --attempts-limit` validates bounds and respects requested limit.
    let badLimitLow = await harness.send(
      "backup status", params: ["folder": .string("\(folderID)"), "attemptsLimit": .int(0)])
    #expect(!badLimitLow.ok)
    #expect(badLimitLow.error?.code == .validationError)
    let badLimitHigh = await harness.send(
      "backup status", params: ["folder": .string("\(folderID)"), "attemptsLimit": .int(201)])
    #expect(!badLimitHigh.ok)
    #expect(badLimitHigh.error?.code == .validationError)
    let now = Date()
    _ = try harness.engine.store.beginBackupRun(
      folderID: folderID, at: now.addingTimeInterval(-120))
    _ = try harness.engine.store.beginBackupRun(
      folderID: folderID, at: now.addingTimeInterval(-60))
    try harness.engine.store.closeInterruptedRuns(at: now)
    let defaultStatus = await harness.send(
      "backup status", params: ["folder": .string("\(folderID)")])
    #expect(defaultStatus.ok)
    let defaultFolders = try #require(defaultStatus.data?["folders"]?.arrayValue)
    #expect(defaultFolders.first?["attempts"]?.arrayValue?.count == 2)
    let limitedStatus = await harness.send(
      "backup status", params: ["folder": .string("\(folderID)"), "attemptsLimit": .int(1)])
    #expect(limitedStatus.ok)
    let statusFolders = try #require(limitedStatus.data?["folders"]?.arrayValue)
    #expect(statusFolders.first?["attempts"]?.arrayValue?.count == 1)

    // Removing a non-existent leave-out returns not_found (never silent no-op).
    let removeMissing = await harness.send(
      "backup left-out remove",
      params: ["folder": .string("\(folderID)"), "names": .array([.string("never-existed")])])
    #expect(!removeMissing.ok)
    #expect(removeMissing.error?.code == .notFound)

    // `backup preview` reports unreadable subdirectories as partial instead of silently empty!
    let blockedDir = work.appendingPathComponent("Unreadable")
    try FileManager.default.createDirectory(at: blockedDir, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blockedDir.path)
    defer {
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: blockedDir.path)
    }
    let previewResp = await harness.send(
      "backup preview",
      params: ["folder": .string("\(folderID)")],
      waitSeconds: 10)
    #expect(previewResp.ok)
    #expect(previewResp.data?["isPartial"] == .bool(true))

    // `backup now` returns exact disposition.
    harness.host.backUpNowDisposition = .held(reason: "Low Power Mode")
    let nowResp = await harness.send("backup now")
    #expect(nowResp.ok)
    #expect(nowResp.data?["disposition"] == .string("held"))

    // `backup off --delete-backup` requires confirmation and reports scheduled deletion.
    let offAsk = await harness.send(
      "backup off",
      params: ["folder": .string("\(folderID)"), "deleteBackup": .bool(true)])
    #expect(!offAsk.ok)
    #expect(offAsk.error?.code == .confirmationRequired)
    let offToken = try #require(offAsk.error?.confirmToken)
    let offGo = await harness.send(
      "backup off",
      params: ["folder": .string("\(folderID)"), "deleteBackup": .bool(true)],
      confirmToken: offToken)
    #expect(offGo.ok)
    #expect(offGo.data?["remoteBackupDeletion"] == .string("scheduled_at_next_upkeep"))
  }

  @Test @MainActor func realResticBrowseRestoreDownloadPasswordAndDriveAdopt() async throws {
    // 1. Seed another Mac's real restic repository with a backed-up folder.
    let otherRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("dirbuff-other-mac-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: otherRoot) }

    let otherRepo = otherRoot.appendingPathComponent("other-mac-repo")
    try FileManager.default.createDirectory(at: otherRepo, withIntermediateDirectories: true)
    let otherStore = try Store(path: otherRoot.appendingPathComponent("other.sqlite").path)
    let otherEngine = Engine(store: otherStore)
    let otherKeychain = TestBackupKeychain()
    let otherBackup = BackupBuff(
      engine: otherEngine,
      storage: LocalRepository(folder: otherRepo),
      keychain: otherKeychain,
      executable: try CLITestHarness.resticExecutable(),
      cacheDirectory: otherRoot.appendingPathComponent("other-cache"),
      home: otherRoot,
      qualityOfService: .userInitiated)
    let otherPhotos = otherRoot.appendingPathComponent("OldPhotos")
    try FileManager.default.createDirectory(at: otherPhotos, withIntermediateDirectories: true)
    try Data("from-old-mac".utf8).write(to: otherPhotos.appendingPathComponent("trip.txt"))
    let otherFolderID = try #require(try otherEngine.add(otherPhotos).id)
    try otherBackup.putOn(folderID: otherFolderID)
    _ = try await otherBackup.run(
      try otherEngine.locate(folderID: otherFolderID),
      try #require(try otherBackup.wear(folderID: otherFolderID)),
      context: RunContext(runID: nil, scheduledAt: Date()))

    // 2. Create this Mac's harness seeing both its own repo and the other Mac's repo.
    let harness = try CLITestHarness(extraMacs: [
      (id: "mac-old", name: "Old MacBook", folder: otherRepo)
    ])
    defer { harness.cleanup() }
    try harness.engine.store.confirmBackupOwner(harness.host.googleOwner)

    let docs = try harness.makeFolder("Docs")
    try FileManager.default.createDirectory(
      at: docs.appendingPathComponent("Sub"), withIntermediateDirectories: true)
    try Data("hello world".utf8).write(to: docs.appendingPathComponent("hello.txt"))
    try Data("nested file".utf8).write(to: docs.appendingPathComponent("Sub/nested.txt"))

    let onResp = await harness.send("backup on", params: ["folder": .string(docs.path)])
    #expect(onResp.ok)
    let docsID = try #require(onResp.data?["folder"]?["id"]?.intValue)

    // Run two real restic backups of Docs (editing hello.txt in between) so file-history records a change.
    let runID1 = try harness.engine.store.beginBackupRun(folderID: docsID, at: Date())
    _ = try await harness.backup.run(
      try harness.engine.locate(folderID: docsID),
      try #require(try harness.backup.wear(folderID: docsID)),
      context: RunContext(runID: runID1, scheduledAt: Date()))
    try harness.engine.store.endRun(id: runID1)

    try Data("hello world v2".utf8).write(to: docs.appendingPathComponent("hello.txt"))
    let runID2 = try harness.engine.store.beginBackupRun(folderID: docsID, at: Date())
    _ = try await harness.backup.run(
      try harness.engine.locate(folderID: docsID),
      try #require(try harness.backup.wear(folderID: docsID)),
      context: RunContext(runID: runID2, scheduledAt: Date()))
    try harness.engine.store.endRun(id: runID2)
    await harness.host.refresh()

    // Snapshots + Browse (resolves `latest` to a real snapshot ID).
    let snaps = await harness.send(
      "backup snapshots", params: ["folder": .string("\(docsID)")], waitSeconds: 30)
    #expect(snaps.ok)
    #expect(snaps.data?["snapshots"]?.arrayValue?.count == 2)

    let browse = await harness.send(
      "backup browse",
      params: ["folder": .string("\(docsID)"), "path": .string("Sub")],
      waitSeconds: 30)
    #expect(browse.ok)
    #expect(browse.data?["snapshotId"]?.stringValue != nil)
    let entries = try #require(browse.data?["items"]?.arrayValue)
    #expect(entries.contains { $0["name"] == .string("nested.txt") })

    // `backup file-history` works offline from DB and records the v2 modification.
    let hist = await harness.send(
      "backup file-history",
      params: ["folder": .string("\(docsID)"), "path": .string("hello.txt")])
    #expect(hist.ok)
    #expect(hist.data?["versions"]?.arrayValue?.isEmpty == false)

    // `backup restore-item` rejects empty / `.` / `..` cleanly (never crashes precondition!).
    for bad in ["", ".", "..", "a/../b"] {
      let badResp = await harness.send(
        "backup restore-item",
        params: ["folder": .string("\(docsID)"), "path": .string(bad)],
        waitSeconds: 10)
      #expect(!badResp.ok)
      #expect(badResp.error?.code == .validationError)
    }

    // Valid `backup restore-item` restores without overwriting the existing hello.txt!
    let restoredItem = await harness.send(
      "backup restore-item",
      params: ["folder": .string("\(docsID)"), "path": .string("hello.txt")],
      waitSeconds: 30)
    #expect(restoredItem.ok)
    let restoredPath = try #require(restoredItem.data?["restoredPath"]?.stringValue)
    #expect(restoredPath != docs.appendingPathComponent("hello.txt").path)
    #expect(try String(contentsOfFile: restoredPath, encoding: .utf8) == "hello world v2")

    // `backup download-item` writes to exact new path and refuses existing destination.
    let downloadTarget = harness.root.appendingPathComponent("downloaded.txt")
    let dl1 = await harness.send(
      "backup download-item",
      params: [
        "folder": .string("\(docsID)"),
        "path": .string("Sub/nested.txt"),
        "to": .string(downloadTarget.path),
      ],
      waitSeconds: 30)
    #expect(dl1.ok)
    #expect(try String(contentsOfFile: downloadTarget.path, encoding: .utf8) == "nested file")

    let dlConflict = await harness.send(
      "backup download-item",
      params: [
        "folder": .string("\(docsID)"),
        "path": .string("Sub/nested.txt"),
        "to": .string(downloadTarget.path),
      ],
      waitSeconds: 30)
    #expect(!dlConflict.ok)
    #expect(dlConflict.error?.code == .conflict)

    // `backup restore-folder` restores into `--into`.
    let restoreParent = try harness.makeFolder("RestoreDest")
    let rf = await harness.send(
      "backup restore-folder",
      params: ["folder": .string("\(docsID)"), "into": .string(restoreParent.path)],
      waitSeconds: 30)
    #expect(rf.ok)
    let rfPath = try #require(rf.data?["restoredPath"]?.stringValue)
    #expect(FileManager.default.fileExists(atPath: rfPath + "/hello.txt"))

    // Password lifecycle: < 12 chars rejected; valid password set, checked, and removed with confirm.
    let shortPw = await harness.send(
      "backup password set", secrets: CLISecrets(password: "too-short"), waitSeconds: 10)
    #expect(!shortPw.ok)
    #expect(shortPw.error?.code == .validationError)

    let strongPw = "correct-horse-battery-staple"
    let setPw = await harness.send(
      "backup password set", secrets: CLISecrets(password: strongPw), waitSeconds: 30)
    #expect(setPw.ok)
    #expect(setPw.data?["isProtected"] == .bool(true))

    let checkOk = await harness.send(
      "backup password check", secrets: CLISecrets(password: strongPw), waitSeconds: 30)
    #expect(checkOk.ok)
    #expect(checkOk.data?["opensRepository"] == .bool(true))

    let checkBad = await harness.send(
      "backup password check", secrets: CLISecrets(password: "wrong-password-12345"),
      waitSeconds: 30)
    #expect(checkBad.ok)
    #expect(checkBad.data?["opensRepository"] == .bool(false))

    let rmPwAsk = await harness.send("backup password remove", waitSeconds: 30)
    #expect(!rmPwAsk.ok)
    #expect(rmPwAsk.error?.code == .confirmationRequired)
    let rmPwToken = try #require(rmPwAsk.error?.confirmToken)
    let rmPwGo = await harness.send(
      "backup password remove", confirmToken: rmPwToken, waitSeconds: 30)
    #expect(rmPwGo.ok)
    #expect(rmPwGo.data?["isProtected"] == .bool(false))

    // Drive restore + receipt-based adopt ("Keep Backing Up Here")!
    let macs = await harness.send("backup drive macs", waitSeconds: 30)
    #expect(macs.ok)
    let macList = try #require(macs.data?["macs"]?.arrayValue)
    #expect(macList.contains { $0["id"] == .string("mac-old") })

    let otherFoldersResp = await harness.send(
      "backup drive folders", params: ["macId": .string("mac-old")], waitSeconds: 30)
    #expect(otherFoldersResp.ok)
    let otherFolders = try #require(otherFoldersResp.data?["folders"]?.arrayValue)
    let series = try #require(otherFolders.first?["series"]?.stringValue)

    let adoptDest = try harness.makeFolder("AdoptedParent")
    let driveRestore = await harness.send(
      "backup drive restore",
      params: [
        "macId": .string("mac-old"),
        "series": .string(series),
        "into": .string(adoptDest.path),
      ],
      waitSeconds: 30)
    #expect(driveRestore.ok)
    let restoreJobID = try #require(driveRestore.data?["jobId"]?.stringValue)

    // Duplicate receipt for same series is rejected.
    let dupAdopt = await harness.send(
      "backup drive adopt",
      params: ["restoreJobIds": .array([.string(restoreJobID), .string(restoreJobID)])],
      waitSeconds: 30)
    #expect(!dupAdopt.ok)
    #expect(dupAdopt.error?.code == .conflict)

    // First adopt call returns confirmation_required naming existing Backup folder & old Mac.
    let adoptAsk = await harness.send(
      "backup drive adopt",
      params: ["restoreJobIds": .array([.string(restoreJobID)])],
      waitSeconds: 30)
    #expect(!adoptAsk.ok)
    #expect(adoptAsk.error?.code == .confirmationRequired)
    let adoptToken = try #require(adoptAsk.error?.confirmToken)

    let adoptGo = await harness.send(
      "backup drive adopt",
      params: ["restoreJobIds": .array([.string(restoreJobID)])],
      confirmToken: adoptToken,
      waitSeconds: 30)
    #expect(adoptGo.ok)
    #expect(adoptGo.data?["adopted"] == .bool(true))
    #expect(try harness.engine.store.backupDriveFolders().repository?.rawValue == "mac-old")

    // Reusing a request-id for a DIFFERENT command must fail with conflict.
    let reqConflict = await harness.send(
      "backup drive macs", waitSeconds: 10, requestID: "req-unique-1")
    #expect(reqConflict.ok)
    let reqReuseBad = await harness.send(
      "backup drive folders", params: ["macId": .string("mac-old")], waitSeconds: 10,
      requestID: "req-unique-1")
    #expect(!reqReuseBad.ok)
    #expect(reqReuseBad.error?.code == .conflict)

    // Job list returns compact summaries without bulky `result` payloads; `job get` returns full record.
    let jobList = await harness.send("job list")
    #expect(jobList.ok)
    let listedJobs = try #require(jobList.data?["jobs"]?.arrayValue)
    #expect(listedJobs.count >= 5)
    #expect(listedJobs.allSatisfy { $0["result"] == nil })

    let jobGet = await harness.send("job get", params: ["jobId": .string(restoreJobID)])
    #expect(jobGet.ok)
    #expect(jobGet.data?["state"] == .string("succeeded"))
    #expect(jobGet.data?["result"] != nil)
  }

  @Test @MainActor func accountGuardsLicenceMaskingHistoryPartialUndoAndRunnerOverSocket()
    async throws
  {
    let harness = try CLITestHarness()
    defer { harness.cleanup() }

    // Account confirm rejects wrong email and accepts matching email.
    harness.host.awaitingConfirmation = true
    let wrongEmail = await harness.send(
      "backup account confirm", params: ["email": .string("other@example.com")])
    #expect(!wrongEmail.ok)
    #expect(wrongEmail.error?.code == .wrongAccount)

    let rightEmail = await harness.send(
      "backup account confirm", params: ["email": .string("USER@example.com")])
    #expect(rightEmail.ok)
    #expect(rightEmail.data?["confirmed"] == .bool(true))

    // `start-again` refused when backup is NOT gone.
    let badStartAgain = await harness.send("backup account start-again")
    #expect(!badStartAgain.ok)
    #expect(badStartAgain.error?.code == .invalidState)

    // `start-new-backup` refused when NOT in `.otherAccount`.
    let badStartNew = await harness.send("backup account start-new-backup")
    #expect(!badStartNew.ok)
    #expect(badStartNew.error?.code == .invalidState)

    // Licence activate masks key and supports `--paused-folders resume`.
    let tempFolder = try harness.makeFolder("PausedFolder")
    let fID = try #require(try harness.engine.add(tempFolder).id)
    try harness.temporary.putOn(folderID: fID)
    try harness.temporary.setPausedByLicence(true, folderID: fID)

    let act = await harness.send(
      "licence activate",
      params: ["pausedFolders": .string("resume")],
      secrets: CLISecrets(licenceKey: "DIRBUFF-LIVE-KEY-987654"))
    #expect(act.ok)
    #expect(act.data?["licence"]?["maskedKey"] == .string("****-987654"))
    #expect(act.data?["resumedFolderIds"] == .array([.int(fID)]))
    #expect(try harness.temporary.wear(folderID: fID)?.isPausedByLicence == false)

    // Licence deactivate requires confirmation.
    let deactAsk = await harness.send("licence deactivate")
    #expect(!deactAsk.ok)
    #expect(deactAsk.error?.code == .confirmationRequired)
    let deactToken = try #require(deactAsk.error?.confirmToken)
    let deactGo = await harness.send("licence deactivate", confirmToken: deactToken)
    #expect(deactGo.ok)
    #expect(deactGo.data?["hasKey"] == .bool(false))

    // History put-back returns per-entry results (partial success when one Bin file is missing).
    let binDir = try harness.makeFolder("FakeBin")
    let binnedOK = binDir.appendingPathComponent("ok.txt")
    try Data("restorable".utf8).write(to: binnedOK)
    let restoreTo1 = tempFolder.appendingPathComponent("ok.txt")

    let runID = try harness.engine.store.beginRun(of: .temporary, at: Date())
    _ = try harness.engine.store.insert(
      JournalEntry(
        runID: runID, folderID: fID, disposal: .bin, name: "ok.txt",
        binnedPath: binnedOK.path, size: 10, reasons: [.age],
        performedAt: Date()))
    _ = try harness.engine.store.insert(
      JournalEntry(
        runID: runID, folderID: fID, disposal: .bin, name: "gone.txt",
        binnedPath: binDir.appendingPathComponent("missing.txt").path, size: 10, reasons: [.age],
        performedAt: Date()))
    try harness.engine.store.endRun(id: runID)

    let entries = try harness.engine.store.journal(runID: runID)
    let entryIDs = entries.compactMap(\.id)
    let putBack = await harness.send(
      "history put-back", params: ["entryIds": .array(entryIDs.map(JSONValue.int))])
    #expect(putBack.ok)
    #expect(putBack.data?["succeeded"] == .int(1))
    #expect(putBack.data?["failed"] == .int(1))
    #expect(FileManager.default.fileExists(atPath: restoreTo1.path))

    // Full CLIRunner over a live Unix domain socket!
    let sockPath = harness.root.appendingPathComponent("sock/cli.sock").path
    let server = try CLISocketServer(path: sockPath) { request in
      await harness.service.handle(request)
    }
    defer { server.stop() }

    let out = await CLIRunner.run(arguments: ["--socket", sockPath, "status"])
    #expect(out.exitCode == .ok)
    #expect(out.stdout.contains("0.3.2-test"))
  }

  @Test @MainActor func consolidationRegressionsForJobsSnapshotsPasswordAndSignIn() async throws {
    let harness = try CLITestHarness()
    defer { harness.cleanup() }

    // 1. Ambiguous and empty snapshot resolution must never silently pick a snapshot.
    let fakeSnaps = ["abc11111", "abc22222", "def99999"]
    #expect(throws: CLIErrorPayload.self) {
      _ = try CLIService.resolveSnapshot(
        "", in: fakeSnaps, id: { $0 }, latest: { fakeSnaps.first },
        emptyMessage: "empty", notFoundMessage: "missing", hint: nil)
    }
    do {
      _ = try CLIService.resolveSnapshot(
        "abc", in: fakeSnaps, id: { $0 }, latest: { fakeSnaps.first },
        emptyMessage: "empty", notFoundMessage: "missing", hint: nil)
      Issue.record("Expected conflict on ambiguous snapshot prefix")
    } catch let error as CLIErrorPayload {
      #expect(error.code == .conflict)
      #expect(error.details?["matchingSnapshotIds"]?.arrayValue?.count == 2)
    }
    let unique = try CLIService.resolveSnapshot(
      "abc2", in: fakeSnaps, id: { $0 }, latest: { fakeSnaps.first },
      emptyMessage: "empty", notFoundMessage: "missing", hint: nil)
    #expect(unique == "abc22222")

    // 2. `backup account sign-in --expect-email` mismatch must fail with `wrong_account` and NEVER
    //    suggest confirming the wrong email.
    harness.host.googleOwner = BackupOwner(accountID: "acct-real", email: "actual@example.com")
    let wrongSignIn = await harness.send(
      "backup account sign-in",
      params: [
        "purpose": .string("backup"),
        "expectEmail": .string("expected@example.com"),
      ],
      waitSeconds: 5)
    #expect(!wrongSignIn.ok)
    #expect(wrongSignIn.error?.code == .wrongAccount)
    #expect(wrongSignIn.error?.next == nil)

    // 3. CLIJobManager: `waitingFor: .set(nil)` clears waitingFor, exclusiveGroup rejects a
    //    concurrent second job with `app_busy`, and `--request-id` conflicts across different
    //    fingerprints (including different secrets on `backup password check`).
    let gate = AsyncStream<Void>.makeStream()
    let blockerJob = try await harness.service.jobs.submit(
      command: "backup password set",
      dedupKey: nil,
      exclusiveGroup: "backup_password_change",
      fingerprint: "fp-password-1",
      requestID: "req-pw-1",
      waitSeconds: 0,
      waitingFor: "restic_gate"
    ) { context in
      await context.update(waitingFor: .set(nil), progress: .set(CLIJobProgress(phase: "changing")))
      for await _ in gate.stream { break }
      return .object(["isProtected": .bool(true)])
    }
    let blockerID = try #require(blockerJob["jobId"]?.stringValue)
    try await Task.sleep(for: .milliseconds(30))
    let runningRec = try await harness.service.jobs.get(jobID: blockerID)
    #expect(runningRec.waitingFor == nil)
    #expect(runningRec.progress?.phase == "changing")

    // A second password set with a different password must fail with `app_busy` (never join).
    let secondPw = await harness.send(
      "backup password set",
      secrets: CLISecrets(password: "different-secret-password"))
    #expect(!secondPw.ok)
    #expect(secondPw.error?.code == .appBusy)

    // Reusing the same `--request-id` with a different password must return `conflict`.
    let reusedReqID = await harness.send(
      "backup password set",
      secrets: CLISecrets(password: "different-secret-password"),
      requestID: "req-pw-1")
    #expect(!reusedReqID.ok)
    #expect(reusedReqID.error?.code == .conflict)

    gate.continuation.yield()
    gate.continuation.finish()
    _ = try await harness.service.jobs.wait(jobID: blockerID, timeoutSeconds: 2)

    // 4. Typed errors survive `submitAuthorizedJob` and `--request-id` fingerprints secrets.
    let folder = try harness.makeFolder("ErrCheck")
    try Data("hello".utf8).write(to: folder.appendingPathComponent("present.txt"))
    let fID = try #require(try harness.engine.add(folder).id)
    try harness.backup.putOn(folderID: fID)
    try harness.engine.store.confirmBackupOwner(harness.host.googleOwner)
    _ = try await harness.backup.run(
      try harness.engine.locate(folderID: fID),
      try #require(try harness.backup.wear(folderID: fID)),
      context: RunContext(runID: nil, scheduledAt: Date()))

    // Restoring a non-existent file inside a job must surface typed `.notFound` (not `.operationFailed`).
    let missingItem = await harness.send(
      "backup restore-item",
      params: ["folder": .string("\(fID)"), "path": .string("does-not-exist.txt")],
      waitSeconds: 30)
    #expect(!missingItem.ok)
    #expect(missingItem.error?.code == .notFound)

    // Reusing `--request-id` on `backup password check` with a different password returns `conflict`.
    let pwCheck1 = await harness.send(
      "backup password check",
      secrets: CLISecrets(password: "first-wrong-password"),
      waitSeconds: 30,
      requestID: "req-check-1")
    #expect(pwCheck1.ok)
    let pwCheck2 = await harness.send(
      "backup password check",
      secrets: CLISecrets(password: "second-wrong-password"),
      waitSeconds: 30,
      requestID: "req-check-1")
    #expect(!pwCheck2.ok)
    #expect(pwCheck2.error?.code == .conflict)
  }
}
