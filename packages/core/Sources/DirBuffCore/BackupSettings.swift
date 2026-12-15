import Foundation

/// How long a Backup folder's history goes back. Each keeps the latest snapshots, then fewer the
/// older they get.
public enum BackupHistory: String, Sendable, Codable, CaseIterable {
  /// Every version, thinning with age, and one a year for ever.
  case forever
  case oneYear
  case thirtyDays

  /// Whether this history keeps fewer old versions than `other`: changing to it deletes some at
  /// the next daily upkeep.
  public func keepsLess(than other: BackupHistory) -> Bool {
    func reach(_ history: BackupHistory) -> Int {
      switch history {
      case .forever: 2
      case .oneYear: 1
      case .thirtyDays: 0
      }
    }
    return reach(self) < reach(other)
  }
}

/// A Backup folder's one setting.
public struct BackupSettings: Sendable, Equatable {
  public var history: BackupHistory

  public init(history: BackupHistory = .forever) {
    self.history = history
  }
}

/// Something a Backup folder leaves out, besides what every Backup folder does (`BackupDefaults`).
public enum LeaveOut: Hashable, Sendable {
  /// One file or folder, by its path inside the backed-up folder ("Projects/old.zip").
  case path(String)
  /// Every file or folder of this name, anywhere inside it.
  case name(String)
}

/// Why a `LeaveOut` cannot be saved or represented literally in restic's `--exclude-file`.
public enum LeaveOutValidationError: Error, Equatable, Sendable {
  case empty
  case hasSurroundingSpace
  case hasNewline
  case nameWithSlash(String)
  case reservedName
  case invalidPath
}

extension LeaveOut {
  /// Validates and normalises a leave-out so Kit and UI enforce the same contract.
  ///
  /// Paths drop leading, trailing and repeated `/` separators and reject `.` or `..` segments;
  /// names reject `/`, `.`, `..`, newlines and surrounding whitespace (restic trims lines in its
  /// exclude file and splits on line breaks).
  public func validated() throws(LeaveOutValidationError) -> LeaveOut {
    switch self {
    case .name(let name):
      guard !name.isEmpty else { throw .empty }
      guard !Self.hasLineBreak(name) else { throw .hasNewline }
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { throw .empty }
      guard trimmed == name else { throw .hasSurroundingSpace }
      guard !name.unicodeScalars.contains("/") else { throw .nameWithSlash(name) }
      guard name != "." && name != ".." else { throw .reservedName }
      return .name(name)
    case .path(let rawPath):
      guard !rawPath.isEmpty else { throw .empty }
      guard !Self.hasLineBreak(rawPath) else { throw .hasNewline }
      let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { throw .empty }
      guard trimmed == rawPath else { throw .hasSurroundingSpace }
      let segments = rawPath.unicodeScalars.split(separator: "/").map(String.init)
      guard !segments.isEmpty else { throw .empty }
      guard !segments.contains(where: { $0 == "." || $0 == ".." }) else {
        throw .invalidPath
      }
      let normalized = segments.joined(separator: "/")
      guard normalized.trimmingCharacters(in: .whitespacesAndNewlines) == normalized else {
        throw .hasSurroundingSpace
      }
      return .path(normalized)
    }
  }

  /// Scalar-level check so a combining mark after a line break can never hide it from restic's
  /// line-split `--exclude-file` parser.
  private static func hasLineBreak(_ text: String) -> Bool {
    text.unicodeScalars.contains { CharacterSet.newlines.contains($0) }
  }
}

/// What every Backup folder leaves out, so What's Left Out… can list it: nothing is left out
/// silently.
public enum BackupDefaults {
  /// Home-relative paths left out by default whenever a backed-up folder contains them, in the
  /// order What's Left Out… lists them. Shared by `Exclusions`, `LeftOutPageState` and
  /// `FolderChangeStream` so what is skipped and what the page says never drift apart.
  public enum HomeExclusion: String, CaseIterable, Sendable, Equatable {
    case library = "Library"
    case bin = ".Trash"
    /// Where command-line tools keep their caches (XDG's `~/.cache`).
    case cache = ".cache"
    /// The media libraries macOS keeps from an app without Full Disk Access.
    case photosLibrary = "Pictures/Photos Library.photoslibrary"
    case photoBoothLibrary = "Pictures/Photo Booth Library"
    case musicLibrary = "Music/Music/Music Library.musiclibrary"
    case tvLibrary = "Movies/TV/TV Library.tvlibrary"

    public func path(in home: String) -> String {
      BackupDefaults.joining(home, relativePath: rawValue)
    }
  }

  /// The folders a build or a tool makes again, left out by name anywhere in the folder.
  public static let buildFolderNames = [
    "node_modules", ".venv", ".next", ".turbo", ".terraform", "__pycache__",
  ]
  /// What a build, a tool or Finder makes again, left out by name anywhere in the folder.
  public static let leftOutNames = buildFolderNames + [".DS_Store"]
  /// What macOS keeps on a drive for itself (Spotlight's index, the event log, the drive's Bin,
  /// documents' versions), left out by name anywhere in the folder like `leftOutNames`.
  public static let volumeMetadataNames = [
    ".Spotlight-V100", ".fseventsd", ".Trashes", ".DocumentRevisions-V100",
  ]
  /// The extended attribute macOS's apps set on what Time Machine must skip (a cache, a database
  /// that can be rebuilt); `tmutil addexclusion` sets it too.
  public static let timeMachineExclusionAttribute =
    "com.apple.metadata:com_apple_backup_excludeItem"
  /// A folder holding a file of this name that begins with `cacheDirectorySignature` is a cache.
  public static let cacheDirectoryTag = "CACHEDIR.TAG"
  public static let cacheDirectorySignature = "Signature: 8a477f597d28d172789f06886806bc55"

  /// Strips trailing `/` separators from `path`, keeping `"/"` intact.
  public static func trimmedPath(_ path: String) -> String {
    var scalars = path.unicodeScalars[...]
    while scalars.count > 1, scalars.last == "/" { scalars = scalars.dropLast() }
    return String(scalars)
  }

  /// Joins `relativePath` onto `folder` without doubling a leading `/`.
  public static func joining(_ folder: String, relativePath: String) -> String {
    let base = trimmedPath(folder)
    return base == "/" ? "/\(relativePath)" : "\(base)/\(relativePath)"
  }

  /// Whether `path` sits strictly inside `folder` (a descendant, not `folder` itself or a sibling
  /// sharing a name prefix such as `…/Pictures2` for `…/Pictures`).
  public static func isPath(_ path: String, inside folder: String) -> Bool {
    let candidate = trimmedPath(path)
    let root = trimmedPath(folder)
    guard !candidate.isEmpty, !root.isEmpty else { return false }
    if root == "/" { return candidate.unicodeScalars.first == "/" && candidate != "/" }
    return candidate.hasPrefix(root + "/")
  }

  /// Whether `path` is `directory` itself or strictly inside it.
  public static func isPath(_ path: String, equalToOrInside directory: String) -> Bool {
    let candidate = trimmedPath(path)
    let root = trimmedPath(directory)
    guard !candidate.isEmpty, !root.isEmpty else { return false }
    return candidate == root || isPath(candidate, inside: root)
  }

  /// Default home-relative exclusions that sit strictly inside `folder`.
  public static func homeExclusions(inside folder: String, home: String)
    -> [(kind: HomeExclusion, path: String)]
  {
    HomeExclusion.allCases.compactMap { kind in
      let fullPath = kind.path(in: home)
      return isPath(fullPath, inside: folder) ? (kind, fullPath) : nil
    }
  }
}
