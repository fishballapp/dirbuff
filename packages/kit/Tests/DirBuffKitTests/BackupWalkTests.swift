import DirBuffCore
import Foundation
import GRDB
import Testing

@testable import DirBuffKit

/// What a backup's walk finds to leave out, by category, and how the latest walk of a folder is
/// kept: What's Left Out lists it while the folder is missing or unplugged too.
@Suite struct BackupWalkTests {
  let store: Store
  let walkedAt = Date(timeIntervalSince1970: 1_800_000_000)

  init() throws {
    store = try Store.inMemory()
  }

  /// A folder wearing Backup.
  private func wearing(_ path: String = "\(fixtureHome)/Documents") throws -> Int64 {
    let folder = try store.insert(Folder(bookmark: Data([1]), path: path, createdAt: walkedAt))
    let folderID = try #require(folder.id)
    try store.putOnBackup(folderID: folderID, settings: BackupSettings(), now: walkedAt)
    return folderID
  }

  @Test func theWalkSortsWhatItFindsIntoCategoriesAndListsNoRuleOnlyName() throws {
    let scratch = try Scratch()
    let root = try canonicalPath(of: scratch.folder("folder"))
    for path in [
      "kept.txt", "node_modules/a/node_modules/x.js", "app/.venv/bin/py", "app/__pycache__/c.pyc",
      ".DS_Store", "app/.DS_Store", ".Spotlight-V100/store.db", "app/.fseventsd/0001",
      "extra/inside.txt", "left/out/node_modules/x.js", "build-cache/CACHEDIR.TAG",
      "build-cache/node_modules/x.js", "marked.db", "node_modules.txt",
    ] {
      try scratch.file("folder/" + path)
    }
    try Data((BackupDefaults.cacheDirectorySignature + "\n").utf8).write(
      to: URL(fileURLWithPath: root + "/build-cache/CACHEDIR.TAG"))
    try setTimeMachineExclusion(on: URL(fileURLWithPath: root + "/marked.db"))

    let found = Exclusions.scan(
      root, leftOut: [.path("left/out"), .name("extra")], home: "/elsewhere", own: []
    ).found

    // A build folder inside one already found, or inside what is left out, isn't counted again.
    #expect(
      found.buildFolders.sorted() == [
        root + "/app/.venv", root + "/app/__pycache__", root + "/node_modules",
      ])
    #expect(found.caches == [root + "/build-cache"])
    #expect(found.timeMachine == [root + "/marked.db"])
    #expect(found.onlyInICloud.isEmpty)
  }

  @Test func aWalkKeepsEachExactCountAndTheFirstHundredPathsAsFinderSortsThem() throws {
    let root = "\(fixtureHome)/Documents"
    let files = (1...240).map { "\(root)/Sub/file\($0).txt" }.shuffled()
    let walk = BackupWalk(
      Exclusions.Found(caches: ["\(root)/b", "\(root)/a"]), root: root, walkedAt: walkedAt)
    let large = BackupWalk(Exclusions.Found(onlyInICloud: files), root: root, walkedAt: walkedAt)

    #expect(walk.caches == BackupWalk.Found(totalCount: 2, paths: ["a", "b"]))
    #expect(large.onlyInICloud.totalCount == 240)
    #expect(large.onlyInICloud.paths.count == BackupWalk.storedPathLimit)
    // Numbers in names sort as Finder sorts them: 2 before 10.
    #expect(
      large.onlyInICloud.paths.prefix(3) == ["Sub/file1.txt", "Sub/file2.txt", "Sub/file3.txt"])
    #expect(large.onlyInICloud.paths.last == "Sub/file100.txt")
  }

  /// The backup `walk` was walked for, saved.
  private func save(_ walk: BackupWalk, for record: BackupRecord) throws {
    try store.recordBackup(
      SavedBackup(
        snapshotID: "snap", savedAt: walk.walkedAt, filesNew: 0, filesChanged: 0, bytesAdded: 0,
        skipped: [], walk: walk, versions: []),
      for: record, runID: nil, at: walk.walkedAt)
  }

  private func record(_ folderID: Int64) throws -> BackupRecord {
    try #require(try store.backupRecord(folderID: folderID))
  }

  @Test func theLatestSavedBackupsWalkIsKeptInPlaceOfTheOneBefore() throws {
    let folderID = try wearing()
    #expect(try store.backupWalk(folderID: folderID) == nil)
    let first = BackupWalk(
      walkedAt: walkedAt,
      onlyInICloud: BackupWalk.Found(totalCount: 240, paths: ["a.txt", "b.txt"]),
      buildFolders: BackupWalk.Found(totalCount: 1, paths: ["node_modules"]))
    try save(first, for: try record(folderID))
    #expect(try store.backupWalk(folderID: folderID) == first)

    // A walk that found nothing still counts as one: the page says so.
    let empty = BackupWalk(walkedAt: walkedAt.addingTimeInterval(3_600))
    try save(empty, for: try record(folderID))
    #expect(try store.backupWalk(folderID: folderID) == empty)
  }

  /// Only a backup that saved its snapshot replaces the walk: before the first, the page still
  /// waits for it, and after, it keeps the last saved backup's findings.
  @Test func aFailedBackupKeepsTheWalkBeforeIt() throws {
    let folderID = try wearing()
    try store.recordBackupFailure("boom", for: try record(folderID), runID: nil, at: walkedAt)
    #expect(try store.backupWalk(folderID: folderID) == nil)

    let saved = BackupWalk(
      walkedAt: walkedAt, caches: BackupWalk.Found(totalCount: 1, paths: ["cache"]))
    try save(saved, for: try record(folderID))
    try store.recordBackupFailure("boom", for: try record(folderID), runID: nil, at: walkedAt)
    #expect(try store.backupWalk(folderID: folderID) == saved)
  }

  @Test func aBackupWhoseSeriesWentKeepsNoWalk() throws {
    let folderID = try wearing()
    let old = try record(folderID)
    try store.takeOffBackup(folderID: folderID, isDeletingBackup: false)
    try store.putOnBackup(folderID: folderID, settings: BackupSettings(), now: walkedAt)

    try save(BackupWalk(walkedAt: walkedAt), for: old)

    #expect(try store.backupWalk(folderID: folderID) == nil)
  }

  /// A series that starts again (Start Again, taking over another Mac's backup, continuing one)
  /// is owed a first backup, and What's Left Out waits for it.
  @Test func aSeriesThatStartsAgainForgetsItsWalk() throws {
    let walk = BackupWalk(walkedAt: walkedAt)
    let started = try wearing()
    let adopted = try wearing("\(fixtureHome)/Desktop")
    let continued = try wearing("\(fixtureHome)/Pictures")

    for folderID in [started, adopted, continued] { try save(walk, for: try record(folderID)) }
    try store.continueBackupSeries([continued: "other"], settings: BackupSettings(), now: walkedAt)
    #expect(try store.backupWalk(folderID: continued) == nil)
    #expect(try store.backupWalk(folderID: started) == walk)

    try store.startAgainBackupRepository(repository: "new", host: "Test Mac", now: walkedAt)
    #expect(try store.backupWalk(folderID: started) == nil)

    try save(walk, for: try record(adopted))
    try store.adoptBackupRepository(
      host: "Old Mac", repository: "old", series: [:], settings: BackupSettings(), now: walkedAt)
    #expect(try store.backupWalk(folderID: adopted) == nil)
  }

  /// What the user left out, and what is left out by rule alone, is in no category, even when it
  /// carries Time Machine's attribute or is a build folder too.
  @Test func whatIsLeftOutByNameOrPathIsInNoCategory() throws {
    let scratch = try Scratch()
    let root = try canonicalPath(of: scratch.folder("folder"))
    for path in [
      "mine.db", "app/named.db", ".DS_Store", ".Spotlight-V100/store.db", "app/node_modules/x.js",
      "web/node_modules/x.js",
    ] {
      try scratch.file("folder/" + path)
    }
    for path in ["mine.db", "app/named.db", ".DS_Store", ".Spotlight-V100", "app/node_modules"] {
      try setTimeMachineExclusion(on: URL(fileURLWithPath: root + "/" + path))
    }

    let found = Exclusions.scan(
      root, leftOut: [.path("mine.db"), .name("named.db"), .path("app/node_modules")],
      home: "/elsewhere", own: []
    ).found

    #expect(found.timeMachine.isEmpty)
    #expect(found.buildFolders == [root + "/web/node_modules"])
    #expect(found.caches.isEmpty)
    #expect(found.onlyInICloud.isEmpty)
  }

  /// A database from before the walk was kept upgrades with its folders' records and what they
  /// left out, and no walk: What's Left Out waits for the next backup.
  @Test func aDatabaseFromBeforeTheWalkUpgrades() throws {
    let database = try DatabaseQueue()
    let migrations = Store.migrator.migrations
    let walkMigration = try #require(migrations.firstIndex(of: "backup walk"))
    try Store.migrator.migrate(database, upTo: migrations[walkMigration - 1])
    try database.write { db in
      try db.execute(
        sql: "INSERT INTO folder (id, bookmark, path, createdAt) VALUES (1, ?, ?, ?)",
        arguments: [Data([1]), "\(fixtureHome)/Documents", walkedAt])
      try db.execute(
        sql: """
          INSERT INTO backup (folderID, tag, history, lastRunAt, lastSuccessAt, cloudOnlyCount,
            versionsTrackedSince)
          VALUES (1, 'tag', 'forever', ?, ?, 120, ?)
          """,
        arguments: [walkedAt, walkedAt, walkedAt])
      try db.execute(
        sql: "INSERT INTO backupLeftOut (folderID, kind, value) VALUES (1, 'path', 'Old')")
    }

    let store = try Store(database)

    let record = try #require(try store.backupRecord(folderID: 1))
    #expect(record.tag == "tag")
    #expect(record.lastSuccessAt == walkedAt)
    #expect(try store.backupLeftOut(folderID: 1) == [.path("Old")])
    #expect(try store.backupWalk(folderID: 1) == nil)
  }

  @Test func takingBackupOffOrRemovingTheFolderForgetsItsWalk() throws {
    let walk = BackupWalk(
      walkedAt: walkedAt, caches: BackupWalk.Found(totalCount: 1, paths: ["cache"]))
    let takenOff = try wearing()
    let removed = try wearing("\(fixtureHome)/Desktop")
    try save(walk, for: try record(takenOff))
    try save(walk, for: try record(removed))

    try store.takeOffBackup(folderID: takenOff, isDeletingBackup: false)
    try store.deleteFolder(id: removed)
    try store.putOnBackup(folderID: takenOff, settings: BackupSettings(), now: walkedAt)

    #expect(try store.backupWalk(folderID: takenOff) == nil)
    #expect(try store.backupWalk(folderID: removed) == nil)
    let leftovers = try store.database.read { db in
      try Int.fetchOne(
        db,
        sql: """
          SELECT (SELECT count(*) FROM backupWalk) + (SELECT count(*) FROM backupWalkCategory)
            + (SELECT count(*) FROM backupWalkPath)
          """)
    }
    #expect(leftovers == 0)
  }
}
