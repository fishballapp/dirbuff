/// How Backup's daily upkeep (forget and prune) ended.
public enum UpkeepOutcome: Sendable, Equatable {
  case done
  /// It failed; the weekly check may still run.
  case failed
  /// Nothing more may run now: stopped for an update, or the account is held.
  case stopped
}

/// The day's upkeep, then the weekly check (`check` says whether it ran to its end), whatever the
/// upkeep did unless it was stopped: a prune that keeps failing must not starve the check that
/// proves the backup whole. Whether both are done; a failed upkeep stays owed. Both run on the
/// caller's actor.
public func upkeepThenCheck(
  isolation: isolated (any Actor)? = #isolation,
  _ upkeep: () async -> UpkeepOutcome, check: () async -> Bool
) async -> Bool {
  let upkeepOutcome = await upkeep()
  guard upkeepOutcome != .stopped else { return false }
  let isCheckDone = await check()
  return upkeepOutcome == .done && isCheckDone
}
