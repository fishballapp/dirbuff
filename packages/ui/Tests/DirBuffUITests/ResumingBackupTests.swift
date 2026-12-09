import DirBuffCore
import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

/// A backup an update stopped, picked up after the relaunch: every surface reads it from the
/// Backup row's `isResuming`, and says so for the whole run, since its count starts again from 0.

private let resumingDetail =
  "Picking up where it left off after the update. Progress starts from 0 while DirBuff checks your files. Nothing already uploaded is sent again."

private func backupFolder(_ id: Int64, name: String) -> FolderReport {
  var folder = report(id, name: name, wearsTemporary: false)
  let wear = Wear(
    folderID: id, settings: BackupSettings(), isPausedByLicence: false,
    lastRunAt: now.addingTimeInterval(-oneDay))
  let status = BackupStatus(
    lastRunAt: now.addingTimeInterval(-3_600), lastSuccessAt: now.addingTimeInterval(-3_600))
  folder.buffs.append(.backup(wear, .success(status)))
  return folder
}

private func progress(_ id: Int64 = 1) -> RunProgress {
  RunProgress(
    folderID: id, itemsDone: 10, itemsTotal: 40, bytesDone: 12_000_000_000,
    bytesTotal: 40_000_000_000, current: "IMG_2041.heic")
}

private func states(
  _ reports: [FolderReport], backingUp: Set<Int64>, resuming: Set<Int64>,
  progress: RunProgress? = nil
) -> [FolderState] {
  FolderState.all(
    reports, licence: .licensed, backingUp: backingUp, backupProgress: progress,
    resumingBackup: resuming, now: now, calendar: calendar, binName: "Bin", home: home)
}

private func backupRow(_ folder: FolderState) -> BuffRow? {
  folder.buffs.first { $0.buff == .backup }
}

@Suite struct ResumingBackupTile {
  @Test func saysResumingBeforeAndWhileProgressComesIn() {
    let documents = backupFolder(1, name: "Documents")
    let before = backupRow(states([documents], backingUp: [1], resuming: [1])[0])
    #expect(before?.state == .working)
    #expect(before?.isResuming == true)
    #expect(before?.status == "Resuming")

    let during = backupRow(
      states([documents], backingUp: [1], resuming: [1], progress: progress())[0])
    #expect(during?.status == "Resuming · 12 of 40 GB")
  }

  @Test func isResumingOnlyWhileItsBackupRuns() {
    // Held offline, or between runs: the row says what it is, not that it resumes.
    let waiting = backupRow(
      states([backupFolder(1, name: "Documents")], backingUp: [], resuming: [1])[0])
    #expect(waiting?.isResuming == false)
    #expect(waiting?.state == .atRest)
  }

  @Test func anotherFoldersBackupIsNotResuming() {
    let two = states(
      [backupFolder(1, name: "Documents"), backupFolder(2, name: "Pictures")],
      backingUp: [2], resuming: [1])
    #expect(backupRow(two[1])?.isResuming == false)
    #expect(backupRow(two[1])?.status == "Backing up")
  }
}

@Suite struct ResumingBackupCard {
  private func card(progress: RunProgress?, attempts: [BackupAttempt] = []) throws -> BuffCard {
    let reports = [backupFolder(1, name: "Documents")]
    let shelf = MainState(
      reports: reports, licence: .licensed, backingUp: [1], backupProgress: progress,
      resumingBackup: [1], now: now, calendar: calendar, binName: "Bin", home: home,
      startupVolumeName: "Macintosh HD")
    let page = try #require(
      FolderPageState(
        folderID: 1, reports: reports, shelf: shelf, backupProgress: progress,
        backupAttempts: attempts, now: now, calendar: calendar, binName: "Bin", home: home))
    return try #require(page.cards.first { $0.buff == .backup })
  }

  @Test func keepsItsExplanationForTheWholeRunEvenOnceFilesAreNamed() throws {
    let before = try card(progress: nil)
    #expect(before.headline == FolderSentence("Resuming backup"))
    #expect(before.detail == FolderSentence(resumingDetail))
    #expect(before.gauge == nil)

    let during = try card(progress: progress())
    #expect(during.headline == FolderSentence("Resuming backup"))
    #expect(during.detail == FolderSentence(resumingDetail))
    #expect(during.gauge?.figure == "12 of 40 GB")
  }

  @Test func latestBackupsSaysTheRunningOneResumes() throws {
    let running = BackupAttempt(
      startedAt: now, endedAt: nil, snapshotID: nil, filesNew: 0, filesChanged: 0,
      bytesAdded: 0, skippedCount: 0, error: nil)
    let saved = BackupAttempt(
      startedAt: now.addingTimeInterval(-3_600), endedAt: now.addingTimeInterval(-3_000),
      snapshotID: "abc", filesNew: 0, filesChanged: 0, bytesAdded: 0, skippedCount: 0, error: nil)
    let recent = try #require(try card(progress: nil, attempts: [running, saved]).backup?.recent)
    #expect(recent.map(\.summary) == ["Resuming after update", "No changes"])
  }
}

@Suite struct ResumingBackupPopover {
  private func popover(
    _ reports: [FolderReport], backingUp: Set<Int64>, resuming: Set<Int64>,
    progress: RunProgress? = nil
  ) -> PopoverState {
    PopoverState(
      folders: states(reports, backingUp: backingUp, resuming: resuming, progress: progress),
      backupProgress: progress, licence: .licensed, now: now, calendar: calendar)
  }

  @Test func saysItResumesForTheWholeRunInPlaceOfTheFile() throws {
    let documents = [backupFolder(1, name: "Documents")]
    let before = popover(documents, backingUp: [1], resuming: [1])
    #expect(before.headline == "Resuming backup of Documents")
    let beforeRun = try #require(before.run)
    #expect(beforeRun.isResuming)
    #expect(beforeRun.current == "After the update · nothing is re-uploaded")
    #expect(beforeRun.counts == nil)

    let during = try #require(
      popover(documents, backingUp: [1], resuming: [1], progress: progress()).run)
    #expect(during.current == "After the update · nothing is re-uploaded")
    #expect(during.counts == "12 of 40 GB")
  }

  @Test func countsTheFoldersWhenSeveralResume() {
    let state = popover(
      [backupFolder(1, name: "Documents"), backupFolder(2, name: "Pictures")],
      backingUp: [1, 2], resuming: [1, 2])
    #expect(state.headline == "Resuming backup of 2 folders")
  }

  @Test func anOrdinaryBackupNamesTheFileAsBefore() throws {
    let state = popover(
      [backupFolder(1, name: "Documents")], backingUp: [1], resuming: [], progress: progress())
    #expect(state.headline == "Backing up Documents")
    let run = try #require(state.run)
    #expect(!run.isResuming)
    #expect(run.current == "IMG_2041.heic")
  }
}
