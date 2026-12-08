import DirBuffKit
import Foundation

/// Settings › Backup: the Google account Backup goes to, and the backup's optional password.
public struct BackupAccountSettings: Sendable, Equatable {
  /// Whether DirBuff holds a Google sign-in.
  public var isSignedIn: Bool
  /// The account, when DirBuff knows it: "mei.chan@gmail.com".
  public var account: String?
  /// Whether the backup opens only with a password, which this Mac keeps in its Keychain.
  public var isPasswordProtected: Bool
  /// Where Remove Password… has got to, while it runs.
  public var passwordRemoval: BackupPasswordProgress?

  public init(
    isSignedIn: Bool, account: String? = nil, isPasswordProtected: Bool = false,
    passwordRemoval: BackupPasswordProgress? = nil
  ) {
    self.isSignedIn = isSignedIn
    self.account = account
    self.isPasswordProtected = isPasswordProtected
    self.passwordRemoval = passwordRemoval
  }

  /// Under "Google Drive".
  var accountLine: String {
    guard isSignedIn else { return "Not signed in. Backup folders wait until you sign in." }
    return account ?? "Signed in"
  }

  /// Under "Password".
  var passwordLine: String {
    isPasswordProtected
      ? "The backup opens only with your password. This Mac keeps it in its Keychain."
      : "None. Anyone who can open your Google account can read the backup, as they can your mail."
  }

  /// What the section's buttons do.
  public enum Action: Sendable, Equatable {
    case signIn
    case signOut
    case setPassword
    case changePassword
    case removePassword
    /// Cancel, while Remove Password… still waits its turn.
    case cancelPasswordRemoval
    /// Restore from Google Drive…: another Mac's backup, or this Mac's, into new folders.
    case restoreFromDrive
  }
}

/// Where a change of the backup's password has got to. The key changes only once no other restic
/// command holds the repository, so a running backup is stopped first, and anything else is
/// waited for; until the change itself begins, it can be cancelled.
public enum BackupPasswordProgress: Sendable, Equatable {
  case stoppingBackup
  case waitingFor(Wait)
  case changingKey
  case cancelling

  /// What a change waits behind, other than a backup.
  public enum Wait: Sendable, Equatable {
    case check
    case upkeep
    case restore
    case other

    /// A backup is stopped, not waited for, so it has no wait of its own.
    public init(_ busy: BackupBusy) {
      switch busy {
      case .check: self = .check
      case .upkeep: self = .upkeep
      case .backup: self = .other
      }
    }
  }

  /// Whether Cancel still drops the change: only until the key itself starts changing.
  public var canCancel: Bool {
    switch self {
    case .stoppingBackup, .waitingFor: true
    case .changingKey, .cancelling: false
    }
  }

  /// Beside the spinner, in the password sheet.
  public func changeText(for mode: BackupPasswordSheetState.Mode) -> String {
    guard self == .changingKey else { return waitingText }
    return mode == .set ? "Setting the backup's password…" : "Changing the backup's password…"
  }

  /// Beside the spinner, under Settings' Password.
  public var removeText: String {
    self == .changingKey ? "Removing the backup's password…" : waitingText
  }

  private var waitingText: String {
    switch self {
    case .stoppingBackup: "Pausing the current backup…"
    case .waitingFor(.check): "Waiting for the weekly check to finish…"
    case .waitingFor(.upkeep): "Waiting for the tidy-up to finish…"
    case .waitingFor(.restore): "Waiting for the restore to finish…"
    case .waitingFor(.other): "Waiting for another backup task to finish…"
    case .changingKey: "Changing the backup's password…"
    case .cancelling: "Cancelling…"
    }
  }
}

/// Protect with a Password… and Change Password…: the password typed twice, with what it costs to
/// lose it.
public struct BackupPasswordSheetState: Sendable, Equatable, Identifiable {
  public enum Mode: Sendable, Equatable {
    case set
    case change
  }

  public let id = UUID()
  public var mode: Mode
  /// Where the change has got to, while it runs.
  public var progress: BackupPasswordProgress?
  /// Why the last try failed, in words.
  public var failure: String?
  /// The change failed after the Keychain took the new password: the backup opens with it, and
  /// the next backup finishes the change.
  public var isFinishing: Bool

  public init(
    mode: Mode, progress: BackupPasswordProgress? = nil, failure: String? = nil,
    isFinishing: Bool = false
  ) {
    self.mode = mode
    self.progress = progress
    self.failure = failure
    self.isFinishing = isFinishing
  }

  /// While the change runs, from stopping a backup to the key's swap.
  public var isSaving: Bool { progress != nil }

  /// Whether Cancel is open: always, except once the key itself is changing.
  public var canCancel: Bool { progress?.canCancel ?? true }

  /// After a try that failed: if the Keychain holds the new password, the change is pending and
  /// the next command finishes it, so the password is set; else why it failed.
  public func afterFailure(_ words: String, isNewPasswordKept: Bool) -> Self {
    var next = self
    next.progress = nil
    next.isFinishing = isNewPasswordKept
    next.failure = isNewPasswordKept ? nil : words
    return next
  }

  /// The line beside the buttons: the last failure until the user edits, then what's still
  /// wrong with what they typed, if anything.
  public func footnote(password: String, confirmation: String, isEdited: Bool) -> String? {
    if let failure, !isEdited { return failure }
    guard !password.isEmpty else { return nil }
    return Self.problem(password: password, confirmation: confirmation)
  }

  /// The fewest characters a password may have.
  public static var minimumLength: Int { BackupBuff.minimumPasswordLength }

  /// Why `password` and `confirmation` can't be saved yet; nil when they can.
  public static func problem(password: String, confirmation: String) -> String? {
    if password.count < minimumLength {
      return "At least \(minimumLength) characters."
    }
    if password.trimmingCharacters(in: .whitespacesAndNewlines) != password {
      return "No space at the start or the end."
    }
    if confirmation != password { return "The two don't match yet." }
    return nil
  }
}
