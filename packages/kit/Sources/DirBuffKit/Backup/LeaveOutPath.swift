import Darwin
import DirBuffCore
import Foundation

/// Resolves an on-disk item inside a Backup folder into a validated `.path` `LeaveOut` in exact
/// on-disk casing, keeping a final symlink unresolved so restic matches it literally.
public enum LeaveOutPath {
  public enum Failure: Error, Equatable, Sendable {
    case doesNotExist(String)
    case isFolderItself(folderName: String)
    case outsideFolder(itemName: String, folderName: String)
    case validation(LeaveOutValidationError)
  }

  /// Resolves `itemURL` inside `folderURL` into a relative `.path` leave-out.
  ///
  /// Both `NSOpenPanel` (Leave Out › Choose Files or Folders…) and the CLI share this rule so a
  /// mistyped path can never silently fail to exclude on case-insensitive APFS, and a symlink is
  /// excluded as the link itself rather than its target.
  public static func resolve(_ itemURL: URL, inside folderURL: URL, folderName: String? = nil)
    throws -> LeaveOut
  {
    let folderDisplayName = folderName ?? folderURL.lastPathComponent
    let root = try resolvedCanonicalPath(of: folderURL)
    let itemPath = try pathKeepingLastLink(of: itemURL)
    let isInside = BackupDefaults.isPath(itemPath, inside: root)
    // A link inside the folder that points at it is an item of its own; the folder, by any path
    // to it, isn't.
    if BackupDefaults.trimmedPath(itemPath) == root
      || (!isInside && (try? resolvedCanonicalPath(of: itemURL)) == root)
    {
      throw Failure.isFolderItself(folderName: folderDisplayName)
    }
    guard isInside else {
      throw Failure.outsideFolder(
        itemName: itemURL.lastPathComponent, folderName: folderDisplayName)
    }
    var status = stat()
    guard lstat(itemPath, &status) == 0 else {
      throw Failure.doesNotExist(itemURL.path)
    }
    let relativePath = String(
      BackupDefaults.trimmedPath(itemPath).dropFirst(root == "/" ? 1 : root.count + 1))
    do {
      return try LeaveOut.path(relativePath).validated()
    } catch {
      throw Failure.validation(error)
    }
  }

  /// Resolves every symlink along a directory path (including its own final component, such as
  /// `/var` -> `/private/var`) and returns its exact on-disk casing.
  public static func resolvedCanonicalPath(of url: URL) throws -> String {
    guard let resolved = realpath(url.path, nil) else {
      return try canonicalPath(of: url)
    }
    defer { free(resolved) }
    return try canonicalPath(of: URL(fileURLWithPath: String(cString: resolved)))
  }

  /// The item's canonical path with its own name unresolved and in exact on-disk casing: a symlink
  /// is left out as the link, as restic backs it up, not as what it points to, and `.nameKey`
  /// reads the link's own on-disk spelling even if typed in another case.
  public static func pathKeepingLastLink(of url: URL) throws -> String {
    let parent = try resolvedCanonicalPath(of: url.deletingLastPathComponent())
    let name = (try? url.resourceValues(forKeys: [.nameKey]).name) ?? url.lastPathComponent
    return BackupDefaults.joining(parent, relativePath: name)
  }
}
