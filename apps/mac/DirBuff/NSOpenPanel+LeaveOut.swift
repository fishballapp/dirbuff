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
  private let root: String
  private let folderName: String

  init(folderURL: URL, folderName: String) throws {
    root = try Self.resolvedCanonicalPath(of: folderURL)
    self.folderName = folderName
  }

  func panel(_ sender: Any, validate url: URL) throws {
    _ = try leaveOut(for: url)
  }

  /// The item as a path inside the folder, or an error in words for the panel to show.
  func leaveOut(for url: URL) throws -> LeaveOut {
    let itemPath = try Self.pathKeepingLastLink(of: url)
    let isInside = BackupDefaults.isPath(itemPath, inside: root)
    // A link inside the folder that points at it is an item of its own; the folder, by any path
    // to it, isn't.
    if BackupDefaults.trimmedPath(itemPath) == root
      || (!isInside && (try? Self.resolvedCanonicalPath(of: url)) == root)
    {
      throw Self.refusal(
        "You can't leave out \(folderName) itself. Choose files or folders inside it, or take Backup off \(folderName)."
      )
    }
    guard isInside else {
      throw Self.refusal(
        "\(url.lastPathComponent) isn't inside \(folderName). Choose files or folders inside \(folderName)."
      )
    }
    let relativePath = String(
      BackupDefaults.trimmedPath(itemPath).dropFirst(root == "/" ? 1 : root.count + 1))
    do {
      return try LeaveOut.path(relativePath).validated()
    } catch {
      throw Self.refusal(Self.words(error))
    }
  }

  /// Resolves every symlink along a directory path (including its own final component, such as
  /// `/var` -> `/private/var`) and returns its exact on-disk casing.
  private static func resolvedCanonicalPath(of url: URL) throws -> String {
    guard let resolved = realpath(url.path, nil) else {
      return try canonicalPath(of: url)
    }
    defer { free(resolved) }
    return try canonicalPath(of: URL(fileURLWithPath: String(cString: resolved)))
  }

  /// The item's canonical path with its own name unresolved and in exact on-disk casing: a symlink
  /// is left out as the link, as restic backs it up, not as what it points to, and `.nameKey`
  /// reads the link's own on-disk spelling even if typed in another case via `⌘⇧G`.
  private static func pathKeepingLastLink(of url: URL) throws -> String {
    let parent = try resolvedCanonicalPath(of: url.deletingLastPathComponent())
    let name = (try? url.resourceValues(forKeys: [.nameKey]).name) ?? url.lastPathComponent
    return BackupDefaults.joining(parent, relativePath: name)
  }

  /// Said as Backup says it when the leave-out is saved.
  private static func words(_ error: LeaveOutValidationError) -> String {
    backupErrorWords(BackupBuff.Failure(error)) ?? "That file or folder can't be left out."
  }

  private static func refusal(_ message: String) -> NSError {
    NSError(
      domain: "app.fishball.dirbuff", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
  }
}
