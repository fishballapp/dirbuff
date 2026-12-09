import Foundation

/// Backup's side of Sparkle relaunching DirBuff into an update: what is stopped so the relaunch
/// needn't wait, which folders' backups pick up again after it, and how long they are told as
/// resuming. `AfterChangeDriver` holds one and keeps `stopped` across the relaunch.
public struct UpdateRelaunch: Sendable, Equatable {
  /// How long a backup stopped for an update is still treated as resuming on a later launch:
  /// a folder signed out or unplugged for weeks shouldn't still say "Resuming after update".
  public static let resumeLifetime: TimeInterval = 86_400

  /// The restic work running when Sparkle asks to relaunch.
  public enum Running: Sendable, Equatable {
    case nothing
    case backup(folderID: Int64)
    /// The daily upkeep or the weekly check: stopped, the unfinished pass stays due after the
    /// relaunch.
    case upkeepOrCheck
  }

  /// What happens before Sparkle relaunches.
  public enum Plan: Sendable, Equatable {
    /// Nothing runs: Sparkle relaunches at once.
    case relaunchNow
    /// Sparkle relaunches once the driver is idle, after what runs is stopped. A change of the
    /// backup's key is waited for, never stopped: it takes seconds, and stopping it halfway leaves
    /// keys to tidy up.
    case relaunchWhenIdle(stopping: Running)
  }

  /// Sparkle is relaunching DirBuff: nothing new starts until it has, or calls it off.
  public private(set) var isUnderWay = false
  /// The folders whose backups this relaunch stopped, to resume once DirBuff is back.
  public private(set) var stopped: Set<Int64> = []
  /// The folders resuming a backup an update stopped, each until that backup ends.
  public private(set) var resuming: Set<Int64> = []

  public init() {}

  /// Sparkle asks to relaunch while `running` runs, and while a change of the key is under way or
  /// not.
  public mutating func begin(running: Running, isChangingKey: Bool) -> Plan {
    isUnderWay = true
    if case .backup(let folderID) = running { stopped.insert(folderID) }
    guard running != .nothing || isChangingKey else { return .relaunchNow }
    return .relaunchWhenIdle(stopping: running)
  }

  /// Sparkle ended the update without relaunching: work goes on, and the backups it stopped are
  /// no longer kept to resume. Returns them, for the driver to forget.
  public mutating func callOff() -> Set<Int64> {
    let forgotten = stopped
    isUnderWay = false
    stopped = []
    return forgotten
  }

  /// Reconciles persisted stopped backups against the folders followed at `now`: drops entries
  /// older than `resumeLifetime`, keeps unexpired ones until their resumed backup finishes (so an
  /// unplugged disk or an offline restart doesn't lose them), and returns the newly resuming
  /// folders to owe at once alongside the entries to keep persisted.
  public mutating func relaunched(
    pending: [Int64: Date], following followed: Set<Int64>, now: Date
  ) -> (owed: Set<Int64>, kept: [Int64: Date]) {
    let kept = pending.filter { now.timeIntervalSince($0.value) < Self.resumeLifetime }
    // Drop in-memory flags for folders no longer followed (signed out, unplugged, taken off).
    resuming.formIntersection(followed)
    let eligible = Set(kept.keys).intersection(followed)
    let newlyResumed = eligible.subtracting(resuming)
    resuming.formUnion(newlyResumed)
    return (owed: newlyResumed, kept: kept)
  }

  /// A folder's backup ended. When it was cancelled for an update currently under way, it stays
  /// in `resuming` (in case the update is later called off) and kept on disk for the launch after;
  /// otherwise it leaves `resuming` and `stopped`, returning true so the driver removes its
  /// persisted marker too (including a backup that saved right after the update click).
  @discardableResult
  public mutating func backupEnded(_ folderID: Int64, isCancelled: Bool) -> Bool {
    if isCancelled, isUnderWay { return false }
    resuming.remove(folderID)
    stopped.remove(folderID)
    return true
  }
}
