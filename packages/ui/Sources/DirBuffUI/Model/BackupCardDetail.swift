import DirBuffCore
import DirBuffKit
import Foundation

/// What Backup's card shows besides its status and setting: whose Drive the files go to and the
/// folder's latest backups.
public struct BackupCardDetail: Sendable, Equatable {
  /// How many of the latest backups the card lists.
  static let recentCount = 5

  /// The Google account the files go to: "mei.chan@gmail.com"; nil when DirBuff doesn't know it.
  public var account: String?
  /// The latest backups, newest first.
  public var recent: [BackupRunLine]
  /// Whether the card offers Google sign-in: Backup waits for it.
  public var canSignIn: Bool
  /// Whether Show Details… has something to show: a failed backup's error, or what the weekly
  /// check found.
  public var hasDetails: Bool

  public init(
    account: String?, recent: [BackupRunLine], canSignIn: Bool, hasDetails: Bool
  ) {
    self.account = account
    self.recent = recent
    self.canSignIn = canSignIn
    self.hasDetails = hasDetails
  }
}

/// One of a folder's latest backups, on its card: when, then what it did.
public struct BackupRunLine: Sendable, Equatable, Identifiable {
  public var id: Date { startedAt }
  public var startedAt: Date
  public var outcome: BackupAttempt.Outcome
  /// "Today 09:40", "Mon 10:20", "Mon 3 Nov".
  public var when: String
  /// "12 new, 3 changed · 210 MB uploaded", "No changes", "Failed: the network is unreachable".
  public var summary: String

  /// - Parameter isResuming: The folder's backup running now picks up one an update stopped.
  init(_ attempt: BackupAttempt, now: Date, calendar: Calendar, isResuming: Bool = false) {
    startedAt = attempt.startedAt
    outcome = attempt.outcome
    let time = moment(attempt.startedAt, now: now, calendar: calendar)
    when =
      daysAhead(attempt.startedAt, now: now, calendar: calendar) == 0 ? "Today \(time)" : time
    summary =
      switch attempt.outcome {
      case .running: isResuming ? "Resuming after update" : "Backing up now"
      case .failed: "Failed: \(firstLine(attempt.error ?? "") ?? "no reason given")"
      case .saved: savedSummary(attempt)
      }
  }
}

/// "12 new, 3 changed · 210 MB uploaded · 2 files couldn't be read", or "No changes". The bytes
/// are what went up to Drive, compressed.
private func savedSummary(_ attempt: BackupAttempt) -> String {
  var counts: [String] = []
  if attempt.filesNew > 0 { counts.append("\(attempt.filesNew.formatted()) new") }
  if attempt.filesChanged > 0 { counts.append("\(attempt.filesChanged.formatted()) changed") }
  var parts = counts.isEmpty ? ["No changes"] : [counts.joined(separator: ", ")]
  if attempt.bytesAdded > 0 { parts.append("\(bytes(attempt.bytesAdded)) uploaded") }
  if attempt.skippedCount > 0 {
    parts.append(
      attempt.skippedCount == 1
        ? "1 file couldn't be read" : "\(attempt.skippedCount.formatted()) files couldn't be read")
  }
  return parts.joined(separator: " · ")
}

private func firstLine(_ text: String) -> String? {
  text.split(whereSeparator: \.isNewline).first.map {
    String($0).trimmingCharacters(in: .whitespaces)
  }
}
