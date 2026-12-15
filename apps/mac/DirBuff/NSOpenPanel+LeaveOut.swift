import AppKit
import Darwin
import DirBuffCore
import DirBuffKit
import DirBuffUI

extension NSOpenPanel {
  /// Leave Out › Choose Files or Folders…: what inside a Backup folder its next backups leave out;
  /// nil when cancelled. Hidden files show, since a dotfolder (`.cache`) is often what's wanted,
  /// and a symlink is left out as itself, not as what it points to.
  @MainActor
  static func chooseItemsToLeaveOut(in folderURL: URL, folderName: String, window: NSWindow?)
    async throws -> [LeaveOut]?
  {
    let validator = try LeaveOutValidator(folderURL: folderURL, folderName: folderName)
    let panel = NSOpenPanel()
    // The panel holds its delegate weakly.
    panel.delegate = validator
    defer { withExtendedLifetime(validator) {} }
    panel.directoryURL = folderURL
    panel.showsHiddenFiles = true
    panel.canChooseFiles = true
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = true
    panel.treatsFilePackagesAsDirectories = false
    panel.resolvesAliases = false
    panel.message =
      "Choose files or folders inside \(folderName) to leave out of future backups. Existing copies stay in your backup history."
    panel.prompt = "Leave Out"
    let response =
      if let window {
        await panel.beginSheetModal(for: window)
      } else {
        panel.runModal()
      }
    guard response == .OK else { return nil }
    var seen = Set<LeaveOut>()
    return try panel.urls.map { try validator.leaveOut(for: $0) }.filter {
      seen.insert($0).inserted
    }
  }
}

/// Refuses, when Leave Out is clicked, anything that isn't strictly inside the folder or that a
/// backup couldn't leave out, so the panel stays open and says why.
private final class LeaveOutValidator: NSObject, NSOpenSavePanelDelegate {
  private let folderURL: URL
  private let folderName: String

  init(folderURL: URL, folderName: String) throws {
    self.folderURL = folderURL
    self.folderName = folderName
  }

  func panel(_ sender: Any, validate url: URL) throws {
    _ = try leaveOut(for: url)
  }

  /// The item as a path inside the folder, or an error in words for the panel to show.
  func leaveOut(for url: URL) throws -> LeaveOut {
    do {
      return try LeaveOutPath.resolve(url, inside: folderURL, folderName: folderName)
    } catch LeaveOutPath.Failure.isFolderItself(let name) {
      throw Self.refusal(
        "You can't leave out \(name) itself. Choose files or folders inside it, or take Backup off \(name)."
      )
    } catch LeaveOutPath.Failure.outsideFolder(let itemName, let name) {
      throw Self.refusal(
        "\(itemName) isn't inside \(name). Choose files or folders inside \(name).")
    } catch LeaveOutPath.Failure.doesNotExist {
      throw Self.refusal("That file or folder could not be found.")
    } catch LeaveOutPath.Failure.validation(let validationError) {
      throw Self.refusal(
        backupErrorWords(BackupBuff.Failure(validationError))
          ?? "That file or folder can't be left out.")
    }
  }

  private static func refusal(_ message: String) -> NSError {
    NSError(
      domain: "app.fishball.dirbuff", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
  }
}
