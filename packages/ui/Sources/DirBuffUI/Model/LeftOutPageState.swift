import Darwin
import DirBuffCore
import DirBuffKit
import Foundation

/// What's Left Out…: what a Backup folder's backups leave out. First what the user left out, with
/// **Leave Out** to add to it and **Bring Back** on each; then what DirBuff leaves out, in groups:
/// what the latest walk found (only in iCloud, Time Machine's, caches, build folders) and Home's
/// defaults; then, in words, what is left out by rule alone. Built from the database, so it holds
/// while the folder is missing or unplugged.
public struct LeftOutPageState: Sendable, Equatable {
  public var folderID: Int64
  public var folderName: String
  public var folderPath: String
  /// Whether the folder is on this Mac to show in Finder: not while it is missing, unplugged or
  /// unreadable.
  public var isFolderAvailable: Bool
  /// Why the page shows the last backup's findings, not the folder's: "T7 Shuttle isn't
  /// connected. Showing what the last backup left out."; nil while the folder is available.
  public var unavailableNote: String?
  /// Why Choose Files or Folders… can't open: there is no folder to choose from.
  public var chooseFilesDisabledReason: String?
  /// What the user left out: paths A to Z as Finder sorts them, then names A to Z.
  public var userLeftOut: [LeftOutEntry]
  /// What DirBuff leaves out that it can list, in fixed order; only groups with something in them.
  public var groups: [LeftOutGroup]
  /// What is left out by rule alone, in words, under the groups.
  public var footer: LeftOutFooter

  /// Nil when the folder wears no Backup, or its reading failed.
  ///
  /// - Parameters:
  ///   - ownFolders: DirBuff's own folders, left out wherever they are.
  ///   - pathExists: Whether an absolute path is on disk, a link not followed and nothing
  ///     downloaded from iCloud; only asked while the folder is available.
  public init?(
    _ report: FolderReport,
    home: String = NSHomeDirectory(),
    binName: String = SystemBin.name,
    ownFolders: [String] = [],
    pathExists: (String) -> Bool = LeftOutPageState.pathExists
  ) {
    guard let id = report.folder.id, let status = report.backupStatus else { return nil }
    let folderPath = report.folder.path
    let problem = report.problem
    let isAvailable = problem == nil
    folderID = id
    folderName = report.name
    self.folderPath = folderPath
    isFolderAvailable = isAvailable

    /// The absolute path of `relative` to show in Finder; nil when it can't be shown.
    func revealable(_ relative: String) -> String? {
      guard isAvailable else { return nil }
      let path = BackupDefaults.joining(folderPath, relativePath: relative)
      return pathExists(path) ? path : nil
    }

    let unavailableReason = problem.map { Self.unavailableReason($0, folderPath: folderPath) }
    chooseFilesDisabledReason = unavailableReason
    unavailableNote = unavailableReason.map {
      status.walk == nil ? $0 : "\($0) Showing what the last backup left out."
    }
    userLeftOut = Self.sorted(status.leftOut).map { item in
      switch item {
      case .path(let path): LeftOutEntry(path: path, revealPath: revealable(path), bringBack: item)
      case .name(let name): LeftOutEntry(name: name)
      }
    }

    let walk = status.walk
    func walkGroup(_ kind: LeftOutGroup.Kind, _ category: BackupWalk.Category) -> LeftOutGroup? {
      guard let found = walk?[category], found.totalCount > 0 else { return nil }
      return LeftOutGroup(
        kind: kind, totalCount: found.totalCount,
        entries: found.paths.map { LeftOutEntry(path: $0, revealPath: revealable($0)) })
    }
    groups = [
      walkGroup(.onlyInICloud, .onlyInICloud),
      Self.homeGroup(
        folder: folderPath, home: home, binName: binName, ownFolders: ownFolders,
        isAvailable: isAvailable, pathExists: pathExists),
      walkGroup(.timeMachine, .timeMachine),
      walkGroup(.caches, .caches),
      walkGroup(.buildFolders, .buildFolders),
    ].compactMap(\.self)
    footer = LeftOutFooter(walk: walk, hasGroupsAbove: !groups.isEmpty)
  }

  /// The absolute paths the page would ask `pathExists` about: none while the folder isn't
  /// available. The app checks them off the main actor, then builds the page with the answers.
  public static func pathsToCheck(
    _ report: FolderReport,
    home: String = NSHomeDirectory(),
    binName: String = SystemBin.name,
    ownFolders: [String] = []
  ) -> Set<String> {
    var asked: Set<String> = []
    _ = LeftOutPageState(
      report, home: home, binName: binName, ownFolders: ownFolders,
      pathExists: { path in
        asked.insert(path)
        return false
      })
    return asked
  }

  /// lstat: a link isn't followed, and a file only in iCloud isn't downloaded.
  public static func pathExists(_ path: String) -> Bool {
    var status = stat()
    return lstat(path, &status) == 0
  }

  /// Why the folder can't be shown: the same words as Choose Files or Folders…'s.
  private static func unavailableReason(_ problem: FolderProblem, folderPath: String) -> String {
    switch problem {
    case .missing: "DirBuff can't find this folder."
    case .unreachable: "\(volumeName(folderPath) ?? "The drive") isn't connected."
    case .noAccess: "DirBuff doesn't have access to this folder."
    }
  }

  /// Paths A to Z as Finder sorts them, then names A to Z.
  static func sorted(_ leftOut: [LeaveOut]) -> [LeaveOut] {
    func isOrdered(_ first: String, _ second: String) -> Bool {
      first.localizedStandardCompare(second) == .orderedAscending
    }
    let paths = leftOut.compactMap { if case .path(let path) = $0 { path } else { nil } }
    let names = leftOut.compactMap { if case .name(let name) = $0 { name } else { nil } }
    return paths.sorted(by: isOrdered).map(LeaveOut.path)
      + names.sorted(by: isOrdered).map(LeaveOut.name)
  }

  /// Home's defaults that sit inside the folder, and DirBuff's own folders, each with why. While
  /// the folder is available only what is on disk is listed, so each can be shown in Finder.
  private static func homeGroup(
    folder: String, home: String, binName: String, ownFolders: [String], isAvailable: Bool,
    pathExists: (String) -> Bool
  ) -> LeftOutGroup? {
    let defaults = BackupDefaults.homeExclusions(inside: folder, home: home)
    let defaultEntries = defaults.map { kind, path in
      (kind: kind as BackupDefaults.HomeExclusion?, path: path)
    }
    // An own folder inside a default (Library holds the cache) is left out with it already.
    let own = ownFolders.filter { ownFolder in
      BackupDefaults.isPath(ownFolder, inside: folder)
        && !defaults.contains { BackupDefaults.isPath(ownFolder, equalToOrInside: $0.path) }
    }.map { (kind: BackupDefaults.HomeExclusion?.none, path: $0) }
    let listed = (defaultEntries + own).filter { !isAvailable || pathExists($0.path) }
    guard !listed.isEmpty else { return nil }
    let entries = listed.map { kind, path in
      let relative = String(
        path.dropFirst(BackupDefaults.trimmedPath(folder).count).drop { $0 == "/" })
      var entry = LeftOutEntry(path: relative, revealPath: isAvailable ? path : nil)
      entry.why = kind.map(why) ?? "DirBuff's own files"
      if kind == .bin {
        entry.title = binName
        entry.parent = relative
      }
      return entry
    }
    let isMediaOnly = listed.allSatisfy { $0.kind?.isMediaLibrary == true }
    return LeftOutGroup(
      kind: isMediaOnly ? .mediaLibraries : .homeDefaults, totalCount: entries.count,
      entries: entries)
  }

  private static func why(_ kind: BackupDefaults.HomeExclusion) -> String {
    switch kind {
    case .library: "Apps' own files and settings"
    case .bin: "Deleted items"
    case .cache: "App and tool caches"
    case .photosLibrary, .photoBoothLibrary, .musicLibrary, .tvLibrary: "Needs Full Disk Access"
    }
  }
}

extension BackupDefaults.HomeExclusion {
  fileprivate var isMediaLibrary: Bool {
    switch self {
    case .photosLibrary, .photoBoothLibrary, .musicLibrary, .tvLibrary: true
    case .library, .bin, .cache: false
    }
  }
}

/// One thing left out: a file or folder by its path inside the folder, its name over the folders
/// it is in; or everything of one name.
public struct LeftOutEntry: Sendable, Equatable, Identifiable {
  public var id: String
  /// "receipts.zip", "Everything called build".
  public var title: String
  /// The folders it is in, inside the backed-up folder; empty at its top or for a name.
  public var parent: String
  /// Its whole path inside the folder, on hover; nil for a name.
  public var tooltip: String?
  /// Why DirBuff leaves it out: Home's defaults only.
  public var why: String?
  /// What Show in Finder shows; nil when there is nothing to show.
  public var revealPath: String?
  /// What **Bring Back** passes to `BackupBuff.bringBack`; nil for what DirBuff leaves out.
  public var bringBack: LeaveOut?

  /// "Back up Taxes/receipts.zip again", "Back up everything called build again".
  public var bringBackHelp: String? {
    switch bringBack {
    case .path(let path): "Back up \(path) again"
    case .name(let name): "Back up everything called \(name) again"
    case nil: nil
    }
  }

  init(path: String, revealPath: String?, bringBack: LeaveOut? = nil) {
    let parts = path.split(separator: "/")
    id = "path:" + path
    title = parts.last.map(String.init) ?? path
    parent = parts.dropLast().joined(separator: "/")
    tooltip = path
    self.revealPath = revealPath
    self.bringBack = bringBack
  }

  init(name: String) {
    id = "name:" + name
    title = "Everything called \(name)"
    parent = ""
    bringBack = .name(name)
  }
}

/// A group of what DirBuff leaves out, on a Well band that collapses.
public struct LeftOutGroup: Sendable, Equatable, Identifiable {
  public enum Kind: Sendable, Hashable {
    case onlyInICloud
    case homeDefaults
    case mediaLibraries
    case timeMachine
    case caches
    case buildFolders
  }

  /// What a folded group shows before its fold button.
  public static let foldedCount = 5
  /// The most a group shows without folding.
  public static let flatCount = 6

  public var kind: Kind
  /// How many the walk found, which may be more than `entries` holds.
  public var totalCount: Int
  /// The first of them, A to Z.
  public var entries: [LeftOutEntry]

  public var id: Kind { kind }

  public var title: String {
    switch kind {
    case .onlyInICloud: "Only in iCloud"
    case .homeDefaults: "Home folder defaults"
    case .mediaLibraries: "Media libraries"
    case .timeMachine: "Excluded from Time Machine"
    case .caches: "Caches"
    case .buildFolders: "Build and tool folders"
    }
  }

  /// "1 item", "240 items", "3 folders".
  public var countLabel: String {
    "\(totalCount.formatted()) \(totalCount == 1 ? unit.one : unit.many)"
  }

  private var unit: (one: String, many: String) {
    switch kind {
    case .caches, .buildFolders: ("folder", "folders")
    case .onlyInICloud, .homeDefaults, .mediaLibraries, .timeMachine: ("item", "items")
    }
  }

  /// One sentence under the band, saying what the group is and what to do about it.
  public var subline: String? {
    switch kind {
    case .onlyInICloud:
      totalCount == 1
        ? "Download it in Finder to include it in the next backup."
        : "Download them in Finder to include them in the next backup."
    case .timeMachine: "Marked by macOS or another app to skip backups."
    case .caches: "Marked as caches (CACHEDIR.TAG)."
    case .buildFolders:
      "Always skips \(listed(BackupDefaults.buildFolderNames))."
    case .homeDefaults, .mediaLibraries: nil
    }
  }

  /// Whether its rows say why: Home's defaults are left out for reasons of their own.
  public var hasWhy: Bool { kind == .homeDefaults || kind == .mediaLibraries }

  public var isExpandedAtFirst: Bool {
    switch kind {
    case .onlyInICloud, .homeDefaults, .mediaLibraries: true
    case .timeMachine, .caches, .buildFolders: false
    }
  }

  /// How a long group folds. Home's defaults are a few and never fold.
  public func fold(isShowingAll: Bool) -> LeftOutFold {
    let stored = entries.count
    guard stored > Self.flatCount, !hasWhy else { return .flat }
    let isCapped = totalCount > stored
    guard isShowingAll else {
      return .folded(
        visible: Self.foldedCount,
        button: isCapped
          ? "Show first \(stored.formatted()) of \(totalCount.formatted())"
          : "and \((stored - Self.foldedCount).formatted()) more")
    }
    return .expanded(
      note: isCapped
        ? "Showing the first \(stored.formatted()) of \(totalCount.formatted()) \(unit.many)."
        : nil)
  }
}

/// How much of a list shows.
public enum LeftOutFold: Sendable, Equatable {
  /// All of it, with no button.
  case flat
  /// The first `visible`, then `button` to show the rest.
  case folded(visible: Int, button: String)
  /// All it holds, then `note` when it holds only the first of more, and "Show fewer".
  case expanded(note: String?)
}

extension LeftOutPageState {
  /// What "You left out" shows before "and N more".
  public static let userFoldedCount = 8
  /// The most "You left out" shows without folding.
  public static let userFlatCount = 9

  /// How "You left out" folds.
  public func userFold(isShowingAll: Bool) -> LeftOutFold {
    let count = userLeftOut.count
    guard count > Self.userFlatCount else { return .flat }
    guard isShowingAll else {
      return .folded(
        visible: Self.userFoldedCount,
        button: "and \((count - Self.userFoldedCount).formatted()) more")
    }
    return .expanded(note: nil)
  }

  /// Whether "You left out" shows all after it changes from `old` to `new`: a short list resets
  /// to folded, and something just left out that the fold would hide opens it, so the user sees
  /// it.
  public static func isShowingAllUserLeftOut(
    after old: [LeftOutEntry], _ new: [LeftOutEntry], wasShowingAll: Bool
  ) -> Bool {
    guard new.count > userFlatCount else { return false }
    if wasShowingAll { return true }
    let oldIDs = Set(old.map(\.id))
    let visibleIDs = Set(new.prefix(userFoldedCount).map(\.id))
    return new.contains { !oldIDs.contains($0.id) && !visibleIDs.contains($0.id) }
  }
}

/// What every backup leaves out by rule alone, in words under the groups.
public struct LeftOutFooter: Sendable, Equatable {
  public struct Line: Sendable, Equatable {
    public var text: String
    /// The one line that says what the page waits for, in Ink Secondary; the rest are quiet.
    public var isLead: Bool
  }

  /// "Always left out", only under a group: alone on the page, the lines need no head.
  public var heading: String?
  public var lines: [Line]

  init(walk: BackupWalk?, hasGroupsAbove: Bool) {
    heading = hasGroupsAbove ? "Always left out" : nil
    let systemFiles = Line(
      text:
        "Finder and macOS system files: \(([".DS_Store"] + BackupDefaults.volumeMetadataNames).joined(separator: ", ")).",
      isLead: false)
    guard let walk else {
      lines = [
        Line(text: "Matched items will appear here after the first backup finishes.", isLead: true),
        systemFiles,
        Line(
          text:
            "Build and tool folders: \(BackupDefaults.buildFolderNames.joined(separator: ", ")).",
          isLead: false),
        Line(
          text:
            "Also skipped automatically: files only in iCloud, Time Machine exclusions and caches (CACHEDIR.TAG).",
          isLead: false),
      ]
      return
    }
    let categoryNames: [(BackupWalk.Category, String)] = [
      (.onlyInICloud, "files only in iCloud"),
      (.timeMachine, "Time Machine exclusions"),
      (.caches, "caches (CACHEDIR.TAG)"),
      (
        .buildFolders,
        "build folders (\(BackupDefaults.buildFolderNames.joined(separator: ", ")))"
      ),
    ]
    let noneFound = categoryNames.filter { walk[$0.0].totalCount == 0 }.map(\.1)
    lines =
      [systemFiles]
      + (noneFound.isEmpty
        ? [] : [Line(text: "None found in the last backup: \(listed(noneFound)).", isLead: false)])
  }
}

/// "a", "a and b", "a, b and c": British, no Oxford comma.
func listed(_ items: [String]) -> String {
  guard let last = items.last else { return "" }
  guard items.count > 1 else { return last }
  return items.dropLast().joined(separator: ", ") + " and " + last
}
