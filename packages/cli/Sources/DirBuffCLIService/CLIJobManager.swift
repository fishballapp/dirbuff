import DirBuffCLICore
import Foundation

/// Progress snapshot reported by a running CLI job.
public struct CLIJobProgress: Codable, Sendable, Equatable {
  public var phase: String
  public var itemsDone: Int?
  public var itemsTotal: Int?
  public var bytesDone: Int64?
  public var bytesTotal: Int64?
  public var detail: String?

  public init(
    phase: String,
    itemsDone: Int? = nil,
    itemsTotal: Int? = nil,
    bytesDone: Int64? = nil,
    bytesTotal: Int64? = nil,
    detail: String? = nil
  ) {
    self.phase = phase
    self.itemsDone = itemsDone
    self.itemsTotal = itemsTotal
    self.bytesDone = bytesDone
    self.bytesTotal = bytesTotal
    self.detail = detail
  }
}

/// Receipt kept in memory for a completed `backup drive restore` job so `backup drive adopt`
/// ("Keep Backing Up Here") can bind ONLY genuinely restored folders from this app session.
public struct CLIRestoreReceipt: Sendable, Equatable {
  public var jobID: String
  public var accountID: String?
  public var macID: String
  public var macName: String
  public var isThisMac: Bool
  public var series: String
  public var snapshotID: String
  public var savedAt: Date
  public var restoredPath: String
  public var directoryDevice: UInt64
  public var directoryInode: UInt64
  public var folderName: String
  public var sourcePath: String

  public init(
    jobID: String,
    accountID: String?,
    macID: String,
    macName: String,
    isThisMac: Bool,
    series: String,
    snapshotID: String,
    savedAt: Date,
    restoredPath: String,
    directoryDevice: UInt64,
    directoryInode: UInt64,
    folderName: String,
    sourcePath: String
  ) {
    self.jobID = jobID
    self.accountID = accountID
    self.macID = macID
    self.macName = macName
    self.isThisMac = isThisMac
    self.series = series
    self.snapshotID = snapshotID
    self.savedAt = savedAt
    self.restoredPath = restoredPath
    self.directoryDevice = directoryDevice
    self.directoryInode = directoryInode
    self.folderName = folderName
    self.sourcePath = sourcePath
  }
}

/// In-memory manager of app-owned CLI jobs (restic reads/restores, exclusion scans, Google OAuth
/// sign-in, password changes, Drive adoption).
///
/// Design invariants:
/// - Secrets are NEVER stored in job records.
/// - Disconnecting a CLI socket NEVER cancels a job; callers explicitly use `job cancel`.
/// - Jobs that pass a point of no return (e.g. key swap `onStarted`) call `markNonCancellable()`,
///   after which `cancel()` returns `.tooLate`.
/// - Deduplicates by caller-supplied `requestID` or active `dedupKey`.
public actor CLIJobManager {
  public enum State: String, Codable, Sendable {
    case running
    case succeeded
    case failed
    case cancelled
  }

  public enum CancelOutcome: String, Sendable {
    case cancelled
    case tooLate = "too_late"
    case alreadyFinished = "already_finished"
    case notFound = "not_found"
  }

  public struct Record: Sendable {
    public var id: String
    public var command: String
    public var state: State
    public var startedAt: Date
    public var endedAt: Date?
    public var waitingFor: String?
    public var progress: CLIJobProgress?
    public var isCancellable: Bool
    public var result: JSONValue?
    public var error: CLIErrorPayload?
    public var restoreReceipt: CLIRestoreReceipt?

    public func json() -> JSONValue {
      encode(includeResult: true)
    }

    public func summaryJSON() -> JSONValue {
      encode(includeResult: false)
    }

    private func encode(includeResult: Bool) -> JSONValue {
      var obj: [String: JSONValue] = [
        "jobId": .string(id),
        "command": .string(command),
        "state": .string(state.rawValue),
        "startedAt": .string(CLICoding.iso8601(startedAt)),
        "isCancellable": .bool(state == .running && isCancellable),
      ]
      if let endedAt { obj["endedAt"] = .string(CLICoding.iso8601(endedAt)) }
      if let waitingFor, state == .running { obj["waitingFor"] = .string(waitingFor) }
      if let progress, state == .running {
        if let encoded = try? JSONValue.from(progress) { obj["progress"] = encoded }
      }
      if includeResult, let result { obj["result"] = result }
      if let error, let encoded = try? JSONValue.from(error) { obj["error"] = encoded }
      if state == .running {
        obj["next"] = .array([.string("dirbuff"), .string("job"), .string("wait"), .string(id)])
      }
      return .object(obj)
    }
  }

  /// Explicit update for an optional job status field so callers can intentionally clear a field
  /// with `.set(nil)` rather than confusing `nil` with "leave unchanged".
  public enum FieldUpdate<Value: Sendable>: Sendable {
    case unchanged
    case set(Value?)
  }

  /// Control handle handed to a running job closure so it can report progress, record a restore
  /// receipt, or mark itself past the cancellation point of no return.
  public struct Context: Sendable {
    public let jobID: String
    private let manager: CLIJobManager

    init(jobID: String, manager: CLIJobManager) {
      self.jobID = jobID
      self.manager = manager
    }

    public func update(
      waitingFor: FieldUpdate<String> = .unchanged,
      progress: FieldUpdate<CLIJobProgress> = .unchanged
    ) async {
      await manager.update(jobID: jobID, waitingFor: waitingFor, progress: progress)
    }

    public func markNonCancellable() async {
      await manager.markNonCancellable(jobID: jobID)
    }

    public func setRestoreReceipt(_ receipt: CLIRestoreReceipt) async {
      await manager.setRestoreReceipt(jobID: jobID, receipt: receipt)
    }
  }

  private struct Entry {
    var record: Record
    var dedupKey: String?
    var exclusiveGroup: String?
    var fingerprint: String
    var requestIDs: Set<String>
    var task: Task<Void, Never>?
    var cancelHook: (@Sendable () -> Void)?
    var waiters: [UUID: CheckedContinuation<Record, Never>] = [:]
  }

  private static let maxRetainedFinishedJobs = 200
  private var entries: [String: Entry] = [:]
  private var order: [String] = []
  private var requestIDIndex: [String: String] = [:]

  public init() {}

  public func hasRequestID(_ requestID: String) -> Bool {
    requestIDIndex[requestID] != nil
  }

  /// Submits a job (or returns an existing matching one by `requestID` or active `dedupKey`),
  /// waits up to `waitSeconds` (0 returns immediately), and returns the terminal JSON or running
  /// job envelope.
  public func submit(
    command: String,
    dedupKey: String? = nil,
    exclusiveGroup: String? = nil,
    fingerprint: String? = nil,
    requestID: String? = nil,
    waitSeconds: Double,
    waitingFor: String? = nil,
    cancelHook: (@Sendable () -> Void)? = nil,
    work: @escaping @Sendable (Context) async throws -> JSONValue
  ) async throws -> JSONValue {
    let opFingerprint = fingerprint ?? "\(command)::\(dedupKey ?? "")"
    let jobID: String
    if let requestID, let existingID = requestIDIndex[requestID], let existing = entries[existingID]
    {
      guard existing.record.command == command, existing.fingerprint == opFingerprint else {
        throw CLIErrorPayload(
          code: .conflict,
          message:
            "Request ID '\(requestID)' was already used for a different operation ('\(existing.record.command)').",
          hint: "Generate a fresh --request-id for each distinct command.")
      }
      jobID = existingID
    } else if let exclusiveGroup,
      entries.values.contains(where: {
        $0.exclusiveGroup == exclusiveGroup && $0.record.state == .running
      })
    {
      throw CLIErrorPayload(
        code: .appBusy,
        message: "Another '\(exclusiveGroup)' operation is already in progress.",
        hint: "Run 'dirbuff job list' to check the running job and retry after it finishes.")
    } else if let dedupKey,
      let existing = entries.values.first(where: {
        $0.dedupKey == dedupKey && $0.record.state == .running
      })
    {
      guard existing.record.command == command, existing.fingerprint == opFingerprint else {
        throw CLIErrorPayload(
          code: .appBusy,
          message: "A conflicting '\(existing.record.command)' job is already running.",
          hint: "Run 'dirbuff job list' to monitor it and retry once it finishes.")
      }
      jobID = existing.record.id
      if let requestID {
        requestIDIndex[requestID] = jobID
        entries[jobID]?.requestIDs.insert(requestID)
      }
    } else {
      let id = UUID().uuidString.lowercased()
      let record = Record(
        id: id,
        command: command,
        state: .running,
        startedAt: Date(),
        endedAt: nil,
        waitingFor: waitingFor,
        progress: nil,
        isCancellable: true,
        result: nil,
        error: nil,
        restoreReceipt: nil)
      entries[id] = Entry(
        record: record, dedupKey: dedupKey, exclusiveGroup: exclusiveGroup,
        fingerprint: opFingerprint, requestIDs: requestID.map { [$0] } ?? [], task: nil,
        cancelHook: cancelHook)
      order.append(id)
      if let requestID { requestIDIndex[requestID] = id }

      let context = Context(jobID: id, manager: self)
      let task = Task { [weak self] in
        guard let self else { return }
        do {
          let result = try await work(context)
          await self.finish(jobID: id, result: .success(result))
        } catch is CancellationError {
          await self.finishCancelled(jobID: id)
        } catch let cliError as CLIErrorPayload {
          await self.finish(jobID: id, result: .failure(cliError))
        } catch {
          await self.finish(
            jobID: id,
            result: .failure(
              CLIErrorPayload(code: .operationFailed, message: error.localizedDescription)))
        }
      }
      entries[id]?.task = task
      pruneIfNeeded()
      jobID = id
    }

    if waitSeconds <= 0 {
      guard let record = entries[jobID]?.record else {
        throw CLIErrorPayload(code: .jobNotFound, message: "Job '\(jobID)' no longer exists.")
      }
      return try presentJobOrResult(record, unwrapSucceeded: false)
    }

    let record = try await wait(jobID: jobID, timeoutSeconds: waitSeconds)
    return try presentJobOrResult(record, unwrapSucceeded: true)
  }

  /// Waits up to `timeoutSeconds` for `jobID` to complete, returning the current record on timeout
  /// without cancelling the job.
  public func wait(jobID: String, timeoutSeconds: Double) async throws -> Record {
    guard let entry = entries[jobID] else {
      throw CLIErrorPayload(
        code: .jobNotFound,
        message: "Job '\(jobID)' was not found.",
        hint:
          "Jobs live in DirBuff.app memory; if DirBuff restarted, run 'dirbuff status' to verify the current state before retrying."
      )
    }
    if entry.record.state != .running || timeoutSeconds <= 0 {
      return entry.record
    }

    let waiterID = UUID()
    let clamped = max(0.05, min(timeoutSeconds, 3600))
    return await withCheckedContinuation { continuation in
      guard var current = entries[jobID] else {
        continuation.resume(returning: entry.record)
        return
      }
      if current.record.state != .running {
        continuation.resume(returning: current.record)
        return
      }
      current.waiters[waiterID] = continuation
      entries[jobID] = current

      Task { [weak self] in
        try? await Task.sleep(for: .seconds(clamped))
        await self?.expireWaiter(jobID: jobID, waiterID: waiterID)
      }
    }
  }

  public func get(jobID: String) throws -> Record {
    guard let record = entries[jobID]?.record else {
      throw CLIErrorPayload(
        code: .jobNotFound,
        message: "Job '\(jobID)' was not found.",
        hint:
          "Jobs live in DirBuff.app memory; if DirBuff restarted, run 'dirbuff status' to verify the current state."
      )
    }
    return record
  }

  public func list() -> [Record] {
    order.reversed().compactMap { entries[$0]?.record }
  }

  public func cancel(jobID: String) -> (outcome: CancelOutcome, record: Record?) {
    guard var entry = entries[jobID] else { return (.notFound, nil) }
    guard entry.record.state == .running else { return (.alreadyFinished, entry.record) }
    guard entry.record.isCancellable else { return (.tooLate, entry.record) }
    entry.record.isCancellable = false
    entries[jobID] = entry
    entry.cancelHook?()
    entry.task?.cancel()
    return (.cancelled, entry.record)
  }

  /// Cancels every currently cancellable running job (called when CLI access is toggled off or
  /// Sparkle prepares to relaunch).
  public func cancelAllCancellable() {
    for id in order {
      guard var entry = entries[id], entry.record.state == .running, entry.record.isCancellable
      else { continue }
      entry.record.isCancellable = false
      entries[id] = entry
      entry.cancelHook?()
      entry.task?.cancel()
    }
  }

  public func restoreReceipt(forJobID jobID: String) throws -> CLIRestoreReceipt {
    guard let entry = entries[jobID] else {
      throw CLIErrorPayload(
        code: .staleReceipt,
        message: "Restore job '\(jobID)' was not found in this app session.",
        hint:
          "Restore receipts live in memory while DirBuff runs. Run 'dirbuff backup drive restore' again before adopting."
      )
    }
    guard entry.record.state == .succeeded, let receipt = entry.record.restoreReceipt else {
      throw CLIErrorPayload(
        code: .staleReceipt,
        message:
          "Job '\(jobID)' is not a completed 'backup drive restore' receipt (state: \(entry.record.state.rawValue))."
      )
    }
    return receipt
  }

  // MARK: Internal mutations

  private func update(
    jobID: String, waitingFor: FieldUpdate<String>, progress: FieldUpdate<CLIJobProgress>
  ) {
    guard var entry = entries[jobID], entry.record.state == .running else { return }
    if case .set(let value) = waitingFor { entry.record.waitingFor = value }
    if case .set(let value) = progress { entry.record.progress = value }
    entries[jobID] = entry
  }

  private func markNonCancellable(jobID: String) {
    guard var entry = entries[jobID], entry.record.state == .running else { return }
    entry.record.isCancellable = false
    entries[jobID] = entry
  }

  private func setRestoreReceipt(jobID: String, receipt: CLIRestoreReceipt) {
    guard var entry = entries[jobID] else { return }
    entry.record.restoreReceipt = receipt
    entries[jobID] = entry
  }

  private func finish(jobID: String, result: Result<JSONValue, CLIErrorPayload>) {
    guard var entry = entries[jobID], entry.record.state == .running else { return }
    entry.record.endedAt = Date()
    entry.record.waitingFor = nil
    entry.record.isCancellable = false
    switch result {
    case .success(let value):
      entry.record.state = .succeeded
      entry.record.result = value
    case .failure(let error):
      entry.record.state = .failed
      entry.record.error = error
    }
    let waiters = entry.waiters
    entry.waiters = [:]
    entry.task = nil
    entry.cancelHook = nil
    entries[jobID] = entry
    for continuation in waiters.values {
      continuation.resume(returning: entry.record)
    }
    pruneIfNeeded()
  }

  private func finishCancelled(jobID: String) {
    guard var entry = entries[jobID], entry.record.state == .running else { return }
    entry.record.endedAt = Date()
    entry.record.waitingFor = nil
    entry.record.isCancellable = false
    entry.record.state = .cancelled
    entry.record.error = CLIErrorPayload(code: .cancelled, message: "The job was cancelled.")
    let waiters = entry.waiters
    entry.waiters = [:]
    entry.task = nil
    entry.cancelHook = nil
    entries[jobID] = entry
    for continuation in waiters.values {
      continuation.resume(returning: entry.record)
    }
    pruneIfNeeded()
  }

  private func expireWaiter(jobID: String, waiterID: UUID) {
    guard var entry = entries[jobID], let continuation = entry.waiters.removeValue(forKey: waiterID)
    else { return }
    entries[jobID] = entry
    continuation.resume(returning: entry.record)
  }

  private func pruneIfNeeded() {
    let finishedIDs = order.filter { entries[$0]?.record.state != .running }
    guard finishedIDs.count > Self.maxRetainedFinishedJobs else { return }
    var excess = finishedIDs.count - Self.maxRetainedFinishedJobs
    // Prefer evicting non-receipt jobs first so restore receipts stay usable for adoption.
    for id in finishedIDs where excess > 0 {
      if entries[id]?.record.restoreReceipt != nil { continue }
      removeEntry(id: id)
      excess -= 1
    }
    if excess > 0 {
      for id in finishedIDs where excess > 0 {
        guard entries[id] != nil else { continue }
        removeEntry(id: id)
        excess -= 1
      }
    }
  }

  private func removeEntry(id: String) {
    if let requestIDs = entries[id]?.requestIDs {
      for requestID in requestIDs {
        requestIDIndex.removeValue(forKey: requestID)
      }
    }
    entries.removeValue(forKey: id)
    order.removeAll { $0 == id }
  }

  private func presentJobOrResult(_ record: Record, unwrapSucceeded: Bool) throws -> JSONValue {
    switch record.state {
    case .running:
      return record.json()
    case .succeeded:
      if unwrapSucceeded, var obj = record.result?.objectValue {
        obj["jobId"] = .string(record.id)
        return .object(obj)
      }
      return record.json()
    case .failed:
      throw record.error
        ?? CLIErrorPayload(code: .operationFailed, message: "Job '\(record.id)' failed.")
    case .cancelled:
      throw record.error
        ?? CLIErrorPayload(code: .cancelled, message: "Job '\(record.id)' was cancelled.")
    }
  }
}
