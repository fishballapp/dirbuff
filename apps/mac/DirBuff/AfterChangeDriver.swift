import AppKit
import DirBuffCLIService
import DirBuffCore
import DirBuffKit
import DirBuffUI
import os

private let logger = Logger(subsystem: "app.fishball.dirbuff", category: "backup")

/// A folder that wears Backup and can be reached now.
struct FollowedFolder: Sendable {
  var folderID: Int64
  var url: URL
  /// When it was last backed up or tried; nil if never, so it is owed at once.
  var lastRunAt: Date?
  /// Canonical paths inside it that its backups leave out: a change only there starts no backup.
  var excludedPaths: [String] = []
}

/// How a backup ended.
enum BackupOutcome: Sendable, Equatable {
  case saved
  case failed
  /// Stopped before it finished, as when what the folder leaves out changed while it ran.
  case cancelled
  /// Google's daily upload limit stopped it; nothing was recorded against the folder, and the
  /// runs wait until `AfterChangeWork.uploadsPausedUntil`.
  case uploadsPaused
}

/// What the `.afterChange` driver does to the Mac and the account. `AppModel` supplies it.
@MainActor
protocol AfterChangeWork: AnyObject {
  /// Backup's licence gate, the one Temporary has: nothing runs, or is checked, while it's shut.
  var isAllowed: Bool { get }
  /// The Google account can't be used until the user fixes something (signed out, Drive full, the
  /// backup gone or in the Bin): no run or upkeep starts, and the hourly check goes on.
  var isAccountHeld: Bool { get }
  /// Until when Google takes no more uploads from the account (its daily limit); nil when it
  /// does now. Owed runs wait until then, and run then.
  func uploadsPausedUntil(now: Date) -> Date?
  /// The folders that wear Backup and aren't paused, found now; an unplugged one is left out.
  func followedFolders() async -> [FollowedFolder]
  /// Backs the folder up; how it ended. `startedAt` is when the run begins.
  func backUp(folderID: Int64, startedAt: Date) async -> BackupOutcome
  func checkAccount() async
  /// Thins the histories and prunes; whether it did.
  func maintain() async -> Bool
  /// The weekly check, due or not (`dirbuff://check-now`).
  func checkNow() async
  /// Stops the backup running, or about to start, as though it never began; whether one was.
  @discardableResult func cancelRunningBackup() -> Bool
  /// Stops the upkeep or the weekly check running. Neither records that it ran, so each is owed
  /// again.
  func cancelRunningMaintenanceOrCheck()
}

/// Times Backup's runs (`BuffSchedule.afterChange`): an FSEvents stream per Backup folder marks it
/// changed, `AfterChangeTimer` says what is owed and when, and the driver does one thing at a time.
/// The timing is the timer's, and tested there; this holds the system's side of it.
@MainActor
final class AfterChangeDriver {
  /// After waking, the network takes a few seconds to come back; a run started at once would fail.
  static let wakeGrace: TimeInterval = 10

  private var timer: AfterChangeTimer
  private let work: any AfterChangeWork
  private var memory: BackupTriggerMemory
  private let now: @MainActor () -> Date
  private var conditions: BackupConditions
  private var monitor: BackupConditionsMonitor?
  private var streams: [Int64: (id: UUID, path: String, stream: FolderChangeStream)] = [:]
  /// Drops an out-of-order `reload()` whose `followedFolders()` read finished behind a newer one.
  private var reloadGeneration: UInt64 = 0
  /// Events up to this ID happened before a folder's run began, so the run saw them.
  private var seenUpTo: [Int64: UInt64] = [:]
  /// The ID each running folder began at, kept as its place once the run succeeds.
  private var beganAt: [Int64: FolderChangeStream.Place] = [:]
  private var wakeTimer: Timer?
  private var holdsUntil: Date?
  private var isWorking = false
  /// How many callers have paused the driver: while any has, nothing new starts.
  private var pauseCount = 0
  /// The folder whose backup runs now, from the moment the driver starts it.
  private var backingUpFolder: Int64?
  /// Sparkle relaunching DirBuff into an update, and the backups that resume after one.
  private var updateRelaunch = UpdateRelaunch() {
    didSet {
      if updateRelaunch.resuming != oldValue.resuming { onResuming(updateRelaunch.resuming) }
    }
  }
  /// When `dirbuff://back-up-now` came before the folders were read (the request that launched
  /// DirBuff), and when `dirbuff://check-now` came and hasn't run yet. Each is honoured for a
  /// minute: a request that waits for hours would be a surprise.
  private var backUpNowAskedAt: Date?
  private var checkNowAskedAt: Date?
  private static let requestLifetime: TimeInterval = 60
  /// If Sparkle hasn't terminated DirBuff this long after hand-off (for instance, an installer
  /// error alert left unacknowledged while the user is away), Backup's schedule resumes.
  private static let relaunchFallbackTimeout: TimeInterval = 120
  private var relaunchFallbackTimer: Timer?
  private var sleepAssertion: SleepAssertion?
  private var idleCallbacks: [@MainActor () -> Void] = []
  /// Active CLI restic jobs (restores, checks, browse, key changes) tracked so Sparkle's Install
  /// and Relaunch stops and drains them cleanly alongside scheduled restic work.
  private var externalResticJobs: [UUID: @Sendable () -> Void] = [:]
  private let onHoldChange: @MainActor (BackupHold?) -> Void
  private(set) var hold: BackupHold?
  /// Told the folders resuming a backup an update stopped, whenever they change.
  var onResuming: @MainActor (Set<Int64>) -> Void = { _ in }
  /// Sparkle is relaunching DirBuff into an update: nothing new starts.
  var isPausedForUpdate: Bool { updateRelaunch.isUnderWay }

  /// Nil if `schedule` isn't `.afterChange`.
  init?(
    schedule: BuffSchedule, work: any AfterChangeWork, memory: BackupTriggerMemory = .init(),
    now: @escaping @MainActor () -> Date = { Date() },
    onHoldChange: @escaping @MainActor (BackupHold?) -> Void = { _ in }
  ) {
    guard let timer = AfterChangeTimer(schedule, lastMaintainedAt: memory.maintainedAt) else {
      return nil
    }
    self.timer = timer
    self.work = work
    self.memory = memory
    self.now = now
    self.onHoldChange = onHoldChange
    conditions = BackupConditions(network: .offline, isLowPowerMode: false, power: .mains)
  }

  /// The driver lives as long as the app, so the observers below hold it strongly.
  func start() {
    let monitor = BackupConditionsMonitor { [self] conditions in
      self.conditions = conditions
      evaluate()
    }
    conditions = monitor.conditions
    monitor.start()
    self.monitor = monitor

    let workspace = NSWorkspace.shared.notificationCenter
    workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
      _ in MainActor.assumeIsolated { self.wakeTimer?.invalidate() }
    }
    workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
      _ in
      MainActor.assumeIsolated {
        self.holdsUntil = self.now().addingTimeInterval(Self.wakeGrace)
        self.evaluate()
      }
    }
    for change in [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
      NotificationCenter.default.addObserver(forName: change, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { self.evaluate() }
      }
    }
    Task { await reload() }
  }

  /// The restic work running: a backup, the weekly check or the upkeep, so the Mac is kept
  /// awake. Anything else that runs restic (the backup page) waits for it to end.
  private var resticJob: BackupBusy? {
    didSet { if resticJob != oldValue { onResticJob(resticJob) } }
  }
  private var isRunningRestic: Bool { resticJob != nil }
  /// True while the driver runs restic or is paused for another restic operation (like a key
  /// change), so Sparkle waits to relaunch until neither is running. A pause for an update isn't
  /// counted: it is what the relaunch waits on the others for.
  private var isBusy: Bool { isRunningRestic || pauseCount > 0 || !externalResticJobs.isEmpty }
  /// Told when `resticJob` changes, for the backup page to say what it waits for.
  var onResticJob: @MainActor (BackupBusy?) -> Void = { _ in }

  func beginExternalResticJob(cancel: @escaping @Sendable () -> Void) -> UUID? {
    guard !isPausedForUpdate else { return nil }
    let id = UUID()
    externalResticJobs[id] = cancel
    return id
  }

  func endExternalResticJob(_ id: UUID) {
    externalResticJobs.removeValue(forKey: id)
    flushIdleCallbacks()
  }

  private func flushIdleCallbacks() {
    guard !isBusy, !idleCallbacks.isEmpty else { return }
    let callbacks = idleCallbacks
    idleCallbacks = []
    for callback in callbacks { callback() }
    if isPausedForUpdate { armRelaunchFallback() }
  }

  // MARK: - Following

  /// Reads which folders wear Backup and watches each, after a folder was added, removed, moved
  /// or paused, or the licence changed.
  func reload() async {
    reloadGeneration &+= 1
    let generation = reloadGeneration
    let folders = await work.followedFolders()
    guard generation == reloadGeneration else { return }
    timer.follow(folders.map { .init(folderID: $0.folderID, lastRunAt: $0.lastRunAt) })
    if let asked = backUpNowAskedAt {
      backUpNowAskedAt = nil
      if now().timeIntervalSince(asked) < Self.requestLifetime { timer.owedNow() }
    }
    let wanted = Dictionary(
      folders.compactMap { folder in
        (try? canonicalPath(of: folder.url)).map {
          (folder.folderID, (path: $0, excludedPaths: folder.excludedPaths))
        }
      }, uniquingKeysWith: { first, _ in first })
    for (id, watched) in streams where wanted[id]?.path != watched.path {
      watched.stream.stop()
      streams[id] = nil
    }
    for (id, folder) in wanted {
      // A stream already watching the path keeps running, so no change falls between two.
      if let watched = streams[id] {
        watched.stream.updateExcludedPaths(folder.excludedPaths)
      } else {
        watch(id, at: folder.path, excluding: folder.excludedPaths)
      }
    }
    seenUpTo = seenUpTo.filter { wanted[$0.key] != nil }
    resumeAfterUpdate(following: Set(folders.map(\.folderID)))
    evaluate()
  }

  /// Reconciles backups stopped for an update against the folders followed now: unexpired
  /// followed folders become owed at once without the settle, while unplugged or offline ones
  /// stay persisted until their resumed run finishes or expires.
  private func resumeAfterUpdate(following followed: Set<Int64>) {
    guard !updateRelaunch.isUnderWay else { return }
    let pending = memory.pausedForUpdate
    guard !pending.isEmpty || !updateRelaunch.resuming.isEmpty else { return }
    let result = updateRelaunch.relaunched(pending: pending, following: followed, now: now())
    if result.kept != pending { memory.pausedForUpdate = result.kept }
    if !result.owed.isEmpty { timer.owedNow(result.owed) }
  }

  /// A folder with no place to resume from is new here, or lost its journal: it counts as changed.
  private func watch(_ folderID: Int64, at path: String, excluding excludedPaths: [String]) {
    let uuid = FolderChangeStream.volumeUUID(ofPath: path)
    let place = memory.places[folderID].flatMap { $0.volumeUUID == uuid ? $0 : nil }
    let streamID = UUID()
    guard
      let stream = FolderChangeStream(
        path: path, resuming: place?.eventID, excludedPaths: excludedPaths,
        onEvent: { [weak self] event in
          Task { @MainActor in
            guard self?.streams[folderID]?.id == streamID else { return }
            self?.handle(event, of: folderID)
          }
        })
    else {
      // The daily run still backs it up.
      logger.error("Couldn't watch folder \(folderID)")
      return
    }
    streams[folderID] = (streamID, path, stream)
    if place == nil { timer.changed(folderID, at: now()) }
  }

  private func handle(_ event: FolderChangeStream.Event, of folderID: Int64) {
    switch event {
    case .changed(let eventID):
      if let seen = seenUpTo[folderID], eventID <= seen { return }
      markChanged(folderID)
    case .rootChanged:
      // The folder moved, was renamed or went: the stream follows it again from where it is now,
      // and the move counts as a change.
      Task {
        await reload()
        if timer.follows(folderID) { markChanged(folderID) }
      }
    case .topologyChanged:
      // A volume came or went inside: its event IDs say nothing of what the last run saw.
      markChanged(folderID)
    }
  }

  // MARK: - Asked from outside

  /// The folder counts as changed now, as when the user brought something back into its backups.
  func markChanged(_ folderID: Int64) {
    timer.changed(folderID, at: now())
    evaluate()
  }

  /// `dirbuff://back-up-now` and `dirbuff backup now`: every folder wearing Backup is owed a run
  /// now. Returns the exact disposition so the CLI can report whether a backup started, queued,
  /// was already running, is held by conditions/account, or was blocked by licence/update.
  @discardableResult
  func backUpNow() -> CLIBackupTriggerDisposition {
    guard work.isAllowed else {
      return .blocked(reason: "DirBuff's trial or licence does not allow Backup runs.")
    }
    guard !isPausedForUpdate else {
      return .blocked(reason: "DirBuff is preparing to relaunch for an update.")
    }
    if let job = resticJob {
      let label: String =
        switch job {
        case .backup: "backup"
        case .check: "check"
        case .upkeep: "upkeep"
        }
      return .alreadyRunning(job: label)
    }
    if work.isAccountHeld {
      return .held(reason: "Google Drive account needs attention before backups can run.")
    }
    if pauseCount > 0 {
      return .queued(
        reason: "Backup scheduler is paused while a backup password change is in progress.")
    }
    guard timer.followsAny else {
      backUpNowAskedAt = now()
      return .queued(
        reason:
          "No Backup folder is currently followed (sign in to Google or wait for initial refresh)."
      )
    }
    timer.owedNow()
    evaluate()
    if let hold {
      return .held(reason: hold.reason)
    }
    return .started(folderCount: streams.count)
  }

  /// `dirbuff://check-now`: the weekly check runs once nothing else does. A check or a backup
  /// already running makes it a no-op.
  func checkNow() {
    guard work.isAllowed, !isRunningRestic, !isPausedForUpdate else { return }
    checkNowAskedAt = now()
    evaluate()
  }

  /// Starts nothing new until as many `resume()`s: a change of the backup's key goes first, and
  /// the backup it stopped starts again after, with the new key. What runs already runs on.
  func pause() {
    pauseCount += 1
    wakeTimer?.invalidate()
  }

  func resume() {
    guard pauseCount > 0 else { return }
    pauseCount -= 1
    guard pauseCount == 0 else { return }
    flushIdleCallbacks()
    evaluate()
  }

  // MARK: - Updates

  /// Sparkle is about to relaunch into an update. Nothing new starts from now. A backup is
  /// stopped and kept to resume after the relaunch, the upkeep or the weekly check is stopped
  /// (unfinished upkeep stays due after the relaunch), and a change of the backup's key is waited
  /// for. Calls `relaunch` once nothing runs; returns false, calling nothing, if nothing does now.
  func prepareForUpdate(then relaunch: @escaping @MainActor () -> Void) -> Bool {
    wakeTimer?.invalidate()
    let running: UpdateRelaunch.Running = {
      if let backingUpFolder { return .backup(folderID: backingUpFolder) }
      return isRunningRestic ? .upkeepOrCheck : .nothing
    }()
    switch updateRelaunch.begin(running: running, isChangingKey: pauseCount > 0) {
    case .relaunchNow:
      if !externalResticJobs.isEmpty {
        for cancel in externalResticJobs.values { cancel() }
        idleCallbacks.append(relaunch)
        return true
      }
      armRelaunchFallback()
      return false
    case .relaunchWhenIdle(let stopping):
      for cancel in externalResticJobs.values { cancel() }
      switch stopping {
      case .backup(let folderID):
        memory.pausedForUpdate[folderID] = now()
        work.cancelRunningBackup()
      case .upkeepOrCheck:
        work.cancelRunningMaintenanceOrCheck()
      case .nothing:
        break
      }
      idleCallbacks.append(relaunch)
      return true
    }
  }

  /// Sparkle ended the update without relaunching (it failed, or was called off): the relaunch
  /// waiting is dropped, the backup it stopped no longer waits for the next launch, and the
  /// schedule goes on, starting that backup again at once.
  func abortUpdateShutdown() {
    relaunchFallbackTimer?.invalidate()
    relaunchFallbackTimer = nil
    guard isPausedForUpdate else { return }
    idleCallbacks = []
    for folderID in updateRelaunch.callOff() {
      memory.pausedForUpdate.removeValue(forKey: folderID)
    }
    evaluate()
  }

  private func armRelaunchFallback() {
    relaunchFallbackTimer?.invalidate()
    let timer = Timer(
      fire: now().addingTimeInterval(Self.relaunchFallbackTimeout), interval: 0, repeats: false
    ) { _ in
      Task { @MainActor in self.abortUpdateShutdown() }
    }
    RunLoop.main.add(timer, forMode: .common)
    relaunchFallbackTimer = timer
  }

  // MARK: - Doing

  /// Asks the timer what is owed and does it, or sleeps until something is.
  func evaluate() {
    wakeTimer?.invalidate()
    guard !isWorking, pauseCount == 0, !isPausedForUpdate else { return }
    let now = now()
    if let holdsUntil, holdsUntil > now {
      arm(at: holdsUntil)
      return
    }
    guard work.isAllowed else {
      setHold(nil)
      return
    }
    if let asked = checkNowAskedAt {
      if now.timeIntervalSince(asked) >= Self.requestLifetime {
        checkNowAskedAt = nil
      } else if conditions.network != .offline {
        checkNowAskedAt = nil
        perform(running: .check) { await self.work.checkNow() }
        return
      }
    }
    switch timer.next(
      now: now, conditions: conditions, isAccountHeld: work.isAccountHeld,
      uploadsPausedUntil: work.uploadsPausedUntil(now: now))
    {
    case .wait(let until, let heldBy):
      setHold(heldBy)
      if let until { arm(at: until) }
    case .check:
      perform(running: nil) {
        await self.work.checkAccount()
        self.timer.checked(at: self.now())
      }
    case .run(let folderID, _):
      setHold(nil)
      backingUpFolder = folderID
      perform(running: .backup) {
        await self.backUp(folderID)
        self.backingUpFolder = nil
      }
    case .maintain:
      setHold(nil)
      perform(running: .upkeep) {
        let isDone = await self.work.maintain()
        // Stopped for an update: leave the retry clock untouched so an aborted update doesn't
        // push upkeep back by `spacing`.
        guard isDone || !self.isPausedForUpdate else { return }
        self.timer.maintained(at: self.now(), succeeded: isDone)
        if isDone { self.memory.maintainedAt = self.now() }
      }
    }
  }

  private func backUp(_ folderID: Int64) async {
    let startedAt = now()
    timer.began(folderID, at: startedAt)
    let id = FolderChangeStream.currentEventID()
    seenUpTo[folderID] = id
    let outcome = await work.backUp(folderID: folderID, startedAt: startedAt)
    if updateRelaunch.backupEnded(folderID, isCancelled: outcome == .cancelled) {
      memory.pausedForUpdate.removeValue(forKey: folderID)
    }
    switch outcome {
    case .saved:
      timer.ended(folderID, succeeded: true)
    case .failed:
      timer.ended(folderID, succeeded: false)
      return
    case .cancelled:
      // Owed again at once; `perform` evaluates as it ends, so the next run starts straight away.
      timer.cancelled(folderID)
      return
    case .uploadsPaused:
      // `evaluate` holds it until Google takes uploads again, or as a failed run with no pause.
      timer.metUploadLimit(folderID, isPauseKept: work.uploadsPausedUntil(now: now()) != nil)
      return
    }
    // The place is kept only when the backup is: after a failure or a cancel, a relaunch finds
    // this folder's changes since the last good backup again.
    guard let watched = streams[folderID],
      let uuid = FolderChangeStream.volumeUUID(ofPath: watched.path)
    else { return }
    var places = memory.places
    places[folderID] = .init(eventID: id, volumeUUID: uuid)
    memory.places = places
  }

  private func perform(running restic: BackupBusy?, _ job: @escaping @MainActor () async -> Void) {
    isWorking = true
    resticJob = restic
    sleepAssertion =
      restic != nil ? SleepAssertion(reason: "DirBuff is backing up your folders") : nil
    Task {
      await job()
      isWorking = false
      resticJob = nil
      sleepAssertion = nil
      flushIdleCallbacks()
      evaluate()
    }
  }

  private func arm(at date: Date) {
    let timer = Timer(fire: date, interval: 0, repeats: false) { _ in
      Task { @MainActor in self.evaluate() }
    }
    RunLoop.main.add(timer, forMode: .common)
    wakeTimer = timer
  }

  private func setHold(_ newHold: BackupHold?) {
    guard newHold != hold else { return }
    hold = newHold
    onHoldChange(newHold)
  }
}
