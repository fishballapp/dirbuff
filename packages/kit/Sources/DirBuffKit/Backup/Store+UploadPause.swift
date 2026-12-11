import Foundation
import GRDB

/// Google's daily upload limit, once a backup has met it: no backup starts until uploads may go
/// on again, and none is recorded as failed for it. It is the account's, kept with this Mac's
/// repository, so Start Again (a new `backupAccount` row) and signing out drop it.
extension Store {
  /// Registered last: the column is new, and empty until a backup meets the limit.
  static func registerUploadPauseMigrations(_ migrator: inout DatabaseMigrator) {
    migrator.registerMigration("backup uploads paused") { db in
      try db.alter(table: "backupAccount") { t in t.add(column: "uploadsPausedUntil", .datetime) }
    }
  }

  /// When uploads may go on again; nil when they may now.
  public func uploadsPausedUntil(now: Date) throws -> Date? {
    try database.read { db in
      try Date.fetchOne(db, sql: "SELECT uploadsPausedUntil FROM backupAccount WHERE id = 1")
    }.flatMap { $0 > now ? $0 : nil }
  }

  func recordUploadsPaused(until date: Date) throws {
    try database.write {
      try $0.execute(
        sql: "UPDATE backupAccount SET uploadsPausedUntil = ? WHERE id = 1", arguments: [date])
    }
  }

  /// Signing out leaves no account whose uploads are paused.
  public func clearUploadsPause() throws {
    try database.write {
      try $0.execute(sql: "UPDATE backupAccount SET uploadsPausedUntil = NULL")
    }
  }
}
