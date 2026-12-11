import DirBuffCore
import Foundation
import GRDB

/// What a backup's walk of a folder left out besides the rules that name it, kept per folder from
/// the walk of its latest saved backup: What's Left Out lists it. `backupWalk` has a row once a
/// backup has saved its snapshot, even when its walk found nothing, and hangs off `backup`, so
/// Take Off and removing the folder take it with them; a series that starts again forgets it.
extension Store {
  /// Registered last: migrations run in the order they're registered.
  static func registerBackupWalkMigrations(_ migrator: inout DatabaseMigrator) {
    migrator.registerMigration("backup walk") { db in
      try db.create(table: "backupWalk") { t in
        t.primaryKey("folderID", .integer)
          .references("backup", column: "folderID", onDelete: .cascade)
        t.column("walkedAt", .datetime).notNull()
      }
      // Every category of every walk, found or not, with how many it found.
      try db.create(table: "backupWalkCategory") { t in
        t.column("folderID", .integer).notNull()
          .references("backupWalk", column: "folderID", onDelete: .cascade)
        t.column("category", .text).notNull()
        t.column("totalCount", .integer).notNull()
        t.primaryKey(["folderID", "category"])
      }
      // The first of each category's paths, inside the folder, in the order the page lists them.
      try db.create(table: "backupWalkPath") { t in
        t.column("folderID", .integer).notNull()
          .references("backupWalk", column: "folderID", onDelete: .cascade)
        t.column("category", .text).notNull()
        t.column("position", .integer).notNull()
        t.column("path", .text).notNull()
        t.primaryKey(["folderID", "category", "position"])
      }
      // The walk's findings replace the count of files only in iCloud.
      try db.alter(table: "backup") { t in t.drop(column: "cloudOnlyCount") }
    }
  }

  /// Keeps `walk` as the folder's latest, in place of the one before, in the transaction that
  /// records the backup it was walked for, so only a backup that saved its snapshot replaces it.
  static func recordBackupWalk(_ walk: BackupWalk, folderID: Int64, in db: Database) throws {
    try forgetBackupWalk(folderID: folderID, in: db)
    try db.execute(
      sql: "INSERT INTO backupWalk (folderID, walkedAt) VALUES (?, ?)",
      arguments: [folderID, walk.walkedAt])
    for category in BackupWalk.Category.allCases {
      let found = walk[category]
      try db.execute(
        sql: "INSERT INTO backupWalkCategory (folderID, category, totalCount) VALUES (?, ?, ?)",
        arguments: [folderID, category.rawValue, found.totalCount])
      for (position, path) in found.paths.enumerated() {
        try db.execute(
          sql: """
            INSERT INTO backupWalkPath (folderID, category, position, path) VALUES (?, ?, ?, ?)
            """,
          arguments: [folderID, category.rawValue, position, path])
      }
    }
  }

  /// Forgets the folder's walk, or every folder's with no `folderID`: its series starts again,
  /// and What's Left Out waits for its first backup.
  static func forgetBackupWalk(folderID: Int64? = nil, in db: Database) throws {
    if let folderID {
      try db.execute(sql: "DELETE FROM backupWalk WHERE folderID = ?", arguments: [folderID])
    } else {
      try db.execute(sql: "DELETE FROM backupWalk")
    }
  }

  /// The folder's latest walk to its end; nil before its first.
  func backupWalk(folderID: Int64) throws -> BackupWalk? {
    try database.read { db in
      guard
        let walkedAt = try Date.fetchOne(
          db, sql: "SELECT walkedAt FROM backupWalk WHERE folderID = ?", arguments: [folderID])
      else { return nil }
      var walk = BackupWalk(walkedAt: walkedAt)
      for row in try Row.fetchAll(
        db, sql: "SELECT category, totalCount FROM backupWalkCategory WHERE folderID = ?",
        arguments: [folderID])
      {
        guard let category = BackupWalk.Category(rawValue: row["category"]) else { continue }
        walk[category].totalCount = row["totalCount"]
      }
      for row in try Row.fetchAll(
        db,
        sql: """
          SELECT category, path FROM backupWalkPath WHERE folderID = ? ORDER BY category, position
          """,
        arguments: [folderID])
      {
        guard let category = BackupWalk.Category(rawValue: row["category"]) else { continue }
        walk[category].paths.append(row["path"])
      }
      return walk
    }
  }
}

/// What a folder's latest backup walk left out that no rule names by its path, by category: the
/// exact count of each, and the first `storedPathLimit` of its paths inside the folder, A to Z as
/// Finder sorts. `.DS_Store` and macOS's drive folders are left out by rule alone and never listed.
public struct BackupWalk: Sendable, Equatable {
  public enum Category: String, Sendable, CaseIterable {
    case onlyInICloud
    case timeMachine
    case caches
    case buildFolders
  }

  public struct Found: Sendable, Equatable {
    public var totalCount: Int
    /// Inside the folder, A to Z; at most `storedPathLimit`.
    public var paths: [String]

    public init(totalCount: Int = 0, paths: [String] = []) {
      self.totalCount = totalCount
      self.paths = paths
    }
  }

  /// How many paths of each category are kept.
  public static let storedPathLimit = 100

  /// When the walk finished.
  public var walkedAt: Date
  public var onlyInICloud: Found
  public var timeMachine: Found
  public var caches: Found
  public var buildFolders: Found

  public init(
    walkedAt: Date, onlyInICloud: Found = Found(), timeMachine: Found = Found(),
    caches: Found = Found(), buildFolders: Found = Found()
  ) {
    self.walkedAt = walkedAt
    self.onlyInICloud = onlyInICloud
    self.timeMachine = timeMachine
    self.caches = caches
    self.buildFolders = buildFolders
  }

  public subscript(category: Category) -> Found {
    get {
      switch category {
      case .onlyInICloud: onlyInICloud
      case .timeMachine: timeMachine
      case .caches: caches
      case .buildFolders: buildFolders
      }
    }
    set {
      switch category {
      case .onlyInICloud: onlyInICloud = newValue
      case .timeMachine: timeMachine = newValue
      case .caches: caches = newValue
      case .buildFolders: buildFolders = newValue
      }
    }
  }
}

extension BackupWalk {
  /// The walk of `root` (a canonical path) that found `found`, its absolute paths made relative.
  init(_ found: Exclusions.Found, root: String, walkedAt: Date) {
    func kept(_ paths: [String]) -> Found {
      let inside = paths.map { path in
        BackupDefaults.isPath(path, inside: root)
          ? String(path.dropFirst(BackupDefaults.trimmedPath(root).count).drop { $0 == "/" })
          : path
      }
      return Found(
        totalCount: inside.count,
        paths: Array(
          inside.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .prefix(Self.storedPathLimit)))
    }
    self.init(
      walkedAt: walkedAt, onlyInICloud: kept(found.onlyInICloud),
      timeMachine: kept(found.timeMachine), caches: kept(found.caches),
      buildFolders: kept(found.buildFolders))
  }
}
