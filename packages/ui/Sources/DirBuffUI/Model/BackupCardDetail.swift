import DirBuffCore
import DirBuffKit
import Foundation

/// What Backup's card shows besides its status and setting: whose Drive the files go to, what is
/// left out in words (nothing is left out silently), and the folder's latest backups.
public struct BackupCardDetail: Sendable, Equatable {
  /// How many of the latest backups the card lists.
  static let recentCount = 5

  /// The Google account the files go to: "mei.chan@gmail.com"; nil when DirBuff doesn't know it.
  public var account: String?
  /// What every backup of this folder leaves out, a sentence each; fixed.
  public var leftOut: [String]
  /// What the user left out (Show Files' Leave Out), each with **Bring Back**.
  public var userLeftOut: [LeftOutItem]
  /// The latest backups, newest first.
  public var recent: [BackupRunLine]
  /// Whether the card offers Google sign-in: Backup waits for it.
  public var canSignIn: Bool
  /// Whether Show Details… has something to show: a failed backup's error, or what the weekly
  /// check found.
  public var hasDetails: Bool
  /// Why Leave Out's Choose Files or Folders… can't open: the folder can't be reached to choose
  /// from. nil while it can.
  public var chooseFilesDisabledReason: String?

  public init(
    account: String?, leftOut: [String], userLeftOut: [LeftOutItem] = [],
    recent: [BackupRunLine], canSignIn: Bool, hasDetails: Bool,
    chooseFilesDisabledReason: String? = nil
  ) {
    self.account = account
    self.leftOut = leftOut
    self.userLeftOut = userLeftOut
    self.recent = recent
    self.canSignIn = canSignIn
    self.hasDetails = hasDetails
    self.chooseFilesDisabledReason = chooseFilesDisabledReason
  }
}

/// Something the user left out of a folder's backups, which **Bring Back** puts in again.
public struct LeftOutItem: Sendable, Equatable, Identifiable {
  public var id: LeaveOut { leaveOut }
  public var leaveOut: LeaveOut
  /// "Taxes/receipts.zip", "Everything called build".
  public var title: String
  /// Bring Back's tooltip: "Back up Taxes/receipts.zip again", "Back up everything called build
  /// again".
  public var bringBackHelp: String

  public init(_ leaveOut: LeaveOut) {
    self.leaveOut = leaveOut
    switch leaveOut {
    case .path(let path):
      title = path
      bringBackHelp = "Back up \(path) again"
    case .name(let name):
      title = "Everything called \(name)"
      bringBackHelp = "Back up everything called \(name) again"
    }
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

/// What a backup of `folder` leaves out whatever the user does, in words: Home's Library, Bin
/// and `.cache`, and the media libraries in one sentence, when the folder holds them
/// (`BackupDefaults.homeExclusions`), then what every backup leaves out
/// (`BackupDefaults.leftOutNames`, `BackupDefaults.volumeMetadataNames`).
func backupLeftOut(folder: String, home: String, binName: String) -> [String] {
  let kinds = BackupDefaults.homeExclusions(inside: folder, home: home).map(\.kind)
  let homeLines = kinds.compactMap { kind -> String? in
    switch kind {
    case .library: "Library isn't backed up: it holds apps' own files and settings."
    case .bin: "The \(binName) isn't backed up: it holds deleted items."
    case .cache: ".cache isn't backed up: tools make it again."
    case .photosLibrary, .musicLibrary, .tvLibrary: nil
    }
  }
  let libraryNames = kinds.compactMap { kind -> String? in
    switch kind {
    case .photosLibrary: "Photos"
    case .musicLibrary: "Music"
    case .tvLibrary: "TV"
    case .library, .bin, .cache: nil
    }
  }
  let rebuilt = BackupDefaults.leftOutNames.filter { $0 != ".DS_Store" }
  return homeLines + mediaLibrariesLine(libraryNames) + [
    "Left out everywhere: caches, what macOS keeps out of Time Machine, Finder's .DS_Store files, macOS system folders, and what a build makes again ("
      + rebuilt.joined(separator: ", ") + ")."
  ]
}

/// "Photos library isn't backed up: …", "Photos, Music and TV libraries aren't backed up: …".
private func mediaLibrariesLine(_ names: [String]) -> [String] {
  guard let last = names.last else { return [] }
  guard names.count > 1 else {
    return ["\(last) library isn't backed up: DirBuff can't read it without Full Disk Access."]
  }
  let listed = names.dropLast().joined(separator: ", ") + " and " + last
  return ["\(listed) libraries aren't backed up: DirBuff can't read them without Full Disk Access."]
}
