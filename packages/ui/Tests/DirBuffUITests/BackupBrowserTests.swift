import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

private let day: TimeInterval = 86_400

private func kept(_ id: String, daysAgo: Double) -> KeptBackup {
  KeptBackup(id: id, savedAt: now.addingTimeInterval(-daysAgo * day))
}

/// Newest first, as the page lists them.
private let backups = [
  kept("new", daysAgo: 0.01), kept("mid", daysAgo: 3), kept("old", daysAgo: 20),
]

private func file(_ path: String, _ sinceThen: BackupItem.SinceThen? = nil, size: Int64 = 100)
  -> BackupItem
{
  BackupItem(path: path, kind: .file, size: size, sinceThen: sinceThen)
}

private func folder(_ path: String, _ sinceThen: BackupItem.SinceThen? = nil) -> BackupItem {
  BackupItem(path: path, kind: .folder, sinceThen: sinceThen)
}

private func place(_ backup: String, _ path: String) -> BackupPlace {
  BackupPlace(backupID: backup, path: path)
}

/// Documents, three backups, its top listed in the newest.
private func opened() -> BackupBrowserState {
  var state = BackupBrowserState(
    folderName: "Documents", folderPath: "\(home)/Documents", backups: .loaded(backups))
  state.didList(place("new", ""), [folder("Finance"), file("notes.txt")])
  return state
}

@Suite struct BackupBrowserSelectionTests {
  @Test func itOpensOnTheNewestBackupAtItsTopWithNothingSelected() {
    let state = opened()

    #expect(state.backupID == "new")
    #expect(state.selection == nil)
    #expect(state.columns.map(\.place) == [place("new", "")])
    #expect(state.listingsWanted.isEmpty)
  }

  @Test func aFolderSelectedOpensTheNextColumnWhichAsksForItsListing() {
    var state = opened()

    state.select(folder("Finance"))

    #expect(state.columns.map(\.place.path) == ["", "Finance"])
    #expect(state.listingsWanted == [place("new", "Finance")])
    #expect(state.columns[0].selectedPath == "Finance")
    #expect(state.columns[0].isActive)
    #expect(state.columns[1].listing == .loading)
  }

  @Test func aFileDeepDownShowsEveryFolderOnTheWayWithOnlyItsOwnColumnActive() {
    var state = opened()
    state.didList(place("new", "Finance"), [folder("Finance/2026")])
    state.didList(place("new", "Finance/2026"), [file("Finance/2026/Lease.pdf")])

    state.select(file("Finance/2026/Lease.pdf"))

    #expect(state.columns.map(\.place.path) == ["", "Finance", "Finance/2026"])
    #expect(
      state.columns.map(\.selectedPath) == ["Finance", "Finance/2026", "Finance/2026/Lease.pdf"])
    #expect(state.columns.map(\.isActive) == [false, false, true])
    #expect(state.selectedItem == file("Finance/2026/Lease.pdf"))
  }

  @Test func noColumnOpensPastOneThatIsntListed() {
    var state = opened()
    state.select(file("Finance/2026/Lease.pdf"))

    #expect(state.columns.map(\.place.path) == ["", "Finance"])
    #expect(state.listingsWanted == [place("new", "Finance")])
  }

  @Test func anotherBackupStartsAtItsTop() {
    var state = opened()
    state.select(file("notes.txt"))

    state.selectBackup("old")

    #expect(state.selection == nil)
    #expect(state.listingsWanted == [place("old", "")])
  }

  @Test func aBackupNoLongerKeptGivesWayToTheNewest() {
    var state = opened()
    state.selectBackup("old")

    state.show(.loaded(Array(backups.prefix(2))))

    #expect(state.backupID == "new")
  }

  @Test func aTimelineEntryShowsItsBackupWithTheSameFile() throws {
    var state = opened()
    state.select(file("notes.txt"))
    state.histories["notes.txt"] = FileHistory(
      path: "notes.txt",
      versions: [
        BackupVersion(
          path: "notes.txt", snapshotID: "old", savedAt: backups[2].savedAt, change: .added,
          size: 10),
        BackupVersion(
          path: "notes.txt", snapshotID: "mid", savedAt: backups[1].savedAt, change: .changed,
          size: 20),
      ])
    let entry = try #require(state.timeline(now: now, calendar: calendar)?.entries.last)

    state.show(entry)

    #expect(state.backupID == "old")
    #expect(state.selection?.path == "notes.txt")
    #expect(state.listingsWanted == [place("old", "")])
  }

  @Test func aSelectionTheBackupDoesntHoldStopsAtTheFolderThatLacksIt() {
    var state = opened()
    state.didList(place("new", "Finance"), [file("Finance/a.txt")])
    state.select(file("Finance/a.txt"))
    state.selectBackup("old")
    state.select(file("Finance/a.txt"))

    state.didList(place("old", ""), [folder("Finance")])
    state.didList(place("old", "Finance"), [file("Finance/b.txt")])

    #expect(state.selection?.path == "Finance")
  }

  @Test func theArrowKeysMoveAsFindersDo() {
    var state = opened()
    state.didList(place("new", "Finance"), [file("Finance/a.txt"), file("Finance/b.txt")])

    state.move(.down)
    #expect(state.selection?.path == "Finance")
    state.move(.right)
    #expect(state.selection?.path == "Finance/a.txt")
    state.move(.down)
    #expect(state.selection?.path == "Finance/b.txt")
    state.move(.down)
    #expect(state.selection?.path == "Finance/b.txt")
    state.move(.left)
    #expect(state.selection?.path == "Finance")
    state.move(.left)
    #expect(state.selection == nil)
  }
}

@Suite struct BackupBrowserWordsTests {
  @Test func eachColumnIsToldOnlyWhichOfItsItemsAreRestoring() {
    var state = opened()
    state.restores[place("new", "notes.txt")] = .restoring(
      RestoreRun(folderName: "notes.txt", path: "\(home)/Documents/notes.txt"))
    state.restores[place("new", "Finance")] = .done(path: "\(home)/Documents/Finance")
    state.restores[place("old", "notes.txt")] = .restoring(
      RestoreRun(folderName: "notes.txt", path: "\(home)/Documents/notes.txt"))

    #expect(state.restoringPaths(in: "new") == ["notes.txt"])
    #expect(state.restoringPaths(in: "mid").isEmpty)
  }

  @Test func quickLookTakesFilesUpToItsLimit() {
    let state = opened()
    let limit = BackupBrowserState.quickLookLimit

    #expect(state.canQuickLook(file("a.pdf", size: limit)))
    #expect(!state.canQuickLook(file("a.mov", size: limit + 1)))
    #expect(
      state.quickLookRefusal(for: file("a.mov", size: limit + 1))?.contains("Restore it") == true)
    #expect(!state.canQuickLook(folder("Finance")))
  }

  @Test func aRestoreBelongsToItsItemNotToTheSelection() {
    var state = opened()
    state.select(file("notes.txt"))
    state.restores[place("new", "notes.txt")] = .restoring(
      RestoreRun(folderName: "notes.txt", path: "\(home)/Documents/notes.txt"))

    #expect(state.selectedRestore != nil)
    state.select(folder("Finance"))
    #expect(state.selectedRestore == nil)
    state.selectBackup("old")
    state.select(file("notes.txt"))
    #expect(state.selectedRestore == nil)
  }
}

@Suite struct FileTimelineTests {
  /// The page showing `backup`, with `history` selected; this Mac has followed the folder since
  /// `trackedSince`, its first backup unless a test says otherwise.
  private func state(
    _ history: FileHistory, showing backup: String = "new",
    trackedSince: Date? = backups[2].savedAt
  ) -> BackupBrowserState {
    var history = history
    history.trackedSince = trackedSince
    var state = opened()
    state.selectBackup(backup)
    state.select(file(history.path))
    state.histories[history.path] = history
    return state
  }

  private func version(_ backup: Int, _ change: BackupVersion.Change, replacedBy: Int? = nil)
    -> BackupVersion
  {
    BackupVersion(
      path: "notes.txt", snapshotID: backups[backup].id, savedAt: backups[backup].savedAt,
      change: change, size: change == .removed ? nil : 100,
      replacedAt: replacedBy.map { backups[$0].savedAt })
  }

  @Test func theVersionTheBackupShownHoldsIsTheCurrentOne() throws {
    let history = FileHistory(
      path: "notes.txt", versions: [version(2, .changed, replacedBy: 1), version(1, .changed)])

    let newest = try #require(state(history).timeline(now: now, calendar: calendar))
    let oldest = try #require(state(history, showing: "old").timeline(now: now, calendar: calendar))

    #expect(newest.entries.map(\.isCurrent) == [true, false])
    #expect(oldest.entries.map(\.isCurrent) == [false, true])
    #expect(
      newest.entries.map(\.detail) == [
        "Changed · \(bytes(100))",
        "As backed up before \(versionDay(backups[1].savedAt, now: now, calendar: calendar))",
      ])
    #expect(newest.sentence == nil)
  }

  @Test func aDeletionCantBeShownNorABackupNoLongerKept() throws {
    var history = FileHistory(
      path: "notes.txt", versions: [version(2, .added), version(1, .removed)])
    history.versions.insert(
      BackupVersion(
        path: "notes.txt", snapshotID: "forgotten", savedAt: now.addingTimeInterval(-30 * day),
        change: .added, size: 1), at: 0)

    let timeline = try #require(state(history).timeline(now: now, calendar: calendar))

    #expect(timeline.entries.map(\.canShow) == [false, true, false])
    #expect(timeline.entries.first?.detail == "Deleted")
  }
}
