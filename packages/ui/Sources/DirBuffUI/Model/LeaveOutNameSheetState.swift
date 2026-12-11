import DirBuffCore
import Foundation

/// Leave Out by Name…: one name that every backup of the folder leaves out, wherever it is inside.
public struct LeaveOutNameSheetState: Sendable, Equatable, Identifiable {
  public var id: Int64 { folderID }
  public var folderID: Int64
  public var folderName: String
  public var folderPath: String
  /// What the user already left out of the folder, so a name isn't left out twice.
  public var existingLeftOut: [LeaveOut]
  /// While the name is saved.
  public var isSaving: Bool
  /// Why the last try failed, in words.
  public var failure: String?

  public init(
    folderID: Int64, folderName: String, folderPath: String, existingLeftOut: [LeaveOut],
    isSaving: Bool = false, failure: String? = nil
  ) {
    self.folderID = folderID
    self.folderName = folderName
    self.folderPath = folderPath
    self.existingLeftOut = existingLeftOut
    self.isSaving = isSaving
    self.failure = failure
  }

  /// Why `name` can't be left out; nil when it can, or when nothing is typed yet.
  public static func problem(for name: String, existing: [LeaveOut]) -> String? {
    if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
    do {
      let validated = try LeaveOut.name(name).validated()
      if existing.contains(validated) { return "Already left out." }
      if case .name(let text) = validated,
        (BackupDefaults.leftOutNames + BackupDefaults.volumeMetadataNames).contains(text)
      {
        return "Already left out by default."
      }
      return nil
    } catch {
      switch error {
      case .empty, .invalidPath: return nil
      case .hasNewline: return "Enter one name at a time."
      case .hasSurroundingSpace: return "No space at the start or the end."
      case .nameWithSlash: return "Names can't include /. Use Choose Files or Folders… instead."
      case .reservedName: return "“.” and “..” can't be left out."
      }
    }
  }

  /// Whether Leave Out can save `name`: something is typed, nothing is wrong with it, and no save
  /// is running.
  public func canSubmit(_ name: String) -> Bool {
    !isSaving && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && Self.problem(for: name, existing: existingLeftOut) == nil
  }

  /// The line beside the buttons: the last failure until the user edits, then what's wrong with
  /// what they typed, if anything.
  public func footnote(for name: String, isEdited: Bool) -> String? {
    if !isEdited, let failure { return failure }
    return Self.problem(for: name, existing: existingLeftOut)
  }
}
