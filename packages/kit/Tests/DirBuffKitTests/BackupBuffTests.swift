import DirBuffCore
import Foundation
import Testing
import os

@testable import DirBuffKit

/// Backup against a repository in a folder, with the real restic.
@Suite(.runsRestic) struct BackupBuffTests {
  let fixture: BackupFixture

  init() throws {
    fixture = try BackupFixture()
  }

  private var scratch: Scratch { fixture.scratch }
  private var backup: BackupBuff { fixture.backup }

  @Test func wearingKeepsTheSettingAndASeriesOfItsOwn() throws {
    let folderID = try fixture.addWearing("docs")
    let tag = try fixture.record(folderID).tag

    try backup.save(BackupSettings(history: .thirtyDays), folderID: folderID)
    try backup.setPausedByLicence(true, folderID: folderID)
    // Put on again: the pause lifts, the setting and the series stay.
    try backup.putOn(folderID: folderID)

    let wear = try #require(try backup.wear(folderID: folderID))
    #expect(wear.settings == BackupSettings(history: .thirtyDays))
    #expect(!wear.isPausedByLicence)
    #expect(try fixture.record(folderID).tag == tag)
    #expect(try backup.wearers().map(\.folderID) == [folderID])

    try backup.takeOff(folderID: folderID)
    #expect(try backup.wear(folderID: folderID) == nil)
    try backup.putOn(folderID: folderID)
    #expect(try fixture.record(folderID).tag != tag)
  }

  @Test func theFirstRunMakesTheRepositoryWithNoPassword() async throws {
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt", bytes: 100)
    try scratch.file("docs/deep/b.txt", bytes: 200)
    let runID = try fixture.store.beginRun(of: .backup, at: fixtureNow)

    let summary = try await fixture.run(folderID, runID: runID)

    #expect(summary == RunSummary(items: 2, bytes: summary.bytes, failures: 0))
    #expect(try fixture.keychain.key() == nil)
    #expect(try !backup.isPasswordProtected())
    #expect(!exists(fixture.repositoryFolder.appendingPathComponent("password.txt")))
    let snapshots = try await fixture.snapshots(folderID)
    #expect(snapshots.map(\.hostname) == [try Machine.id()])
    #expect(snapshots.map(\.id) == [try fixture.record(folderID).lastSnapshotID])
    #expect(
      try contents(of: try await fixture.restoredLatest(folderID)).keys.sorted() == [
        "a.txt", "deep/b.txt",
      ])
    // History keeps the run: opening the next one drops only empty runs.
    try fixture.store.endRun(id: runID)
    _ = try fixture.store.beginRun(of: .backup, at: fixtureNow)
    let recorded = try fixture.store.backupRuns(runID: runID)
    #expect(recorded.map(\.snapshotID) == snapshots.map(\.id))
    #expect(recorded.map(\.filesNew) == [2])
    let status = try backup.read(
      fixture.engine.locate(folderID: folderID), #require(try backup.wear(folderID: folderID)))
    #expect(status.lastSuccessAt != nil)
    #expect(status.lastError == nil)
  }

  @Test func whatEveryBackupLeavesOutAndWhatTheUserLeftOutAreNotSaved() async throws {
    let folderID = try fixture.addWearing("home")
    for path in [
      "keep.txt", "Library/Preferences/p.plist", "code/node_modules/x/i.js", "code/.venv/bin/py",
      "code/.next/c", "code/.turbo/c", "code/.terraform/c", "code/__pycache__/c.pyc",
      "code/.DS_Store", "code/main.swift", "cache/data", "excluded.db", "sticky/inside.txt",
      "Projects/old.zip", "Projects/new.zip", "a/odd*[name]$HOME/x", "b/odd*[name]$HOME",
      "c/#hash",
    ] {
      try scratch.file("home/" + path)
    }
    try Data((BackupDefaults.cacheDirectorySignature + "\n").utf8).write(
      to: fixture.home.appendingPathComponent("cache/CACHEDIR.TAG"))
    for path in ["excluded.db", "sticky"] {
      try setTimeMachineExclusion(on: fixture.home.appendingPathComponent(path))
    }
    try backup.leaveOut(.path("/Projects/old.zip/"), folderID: folderID)
    try backup.leaveOut(.name("odd*[name]$HOME"), folderID: folderID)
    try backup.leaveOut(.name("#hash"), folderID: folderID)

    try await fixture.run(folderID)

    let restored = try contents(of: try await fixture.restoredLatest(folderID)).keys.sorted()
    #expect(restored == ["Projects/new.zip", "cache/CACHEDIR.TAG", "code/main.swift", "keep.txt"])
    #expect(
      try backup.leftOut(folderID: folderID) == [
        .name("#hash"), .name("odd*[name]$HOME"), .path("Projects/old.zip"),
      ])
    // What the walk found is kept for What's Left Out: what a rule names by path (Library) or
    // by name alone (.DS_Store) isn't listed.
    let wear = try #require(try backup.wear(folderID: folderID))
    let walk = try #require(try backup.read(wear).walk)
    #expect(
      Set(walk.buildFolders.paths) == [
        "code/node_modules", "code/.venv", "code/.next", "code/.turbo", "code/.terraform",
        "code/__pycache__",
      ])
    #expect(walk.buildFolders.totalCount == 6)
    #expect(walk.caches == BackupWalk.Found(totalCount: 1, paths: ["cache"]))
    #expect(walk.timeMachine == BackupWalk.Found(totalCount: 2, paths: ["excluded.db", "sticky"]))
    #expect(walk.onlyInICloud == BackupWalk.Found())
  }

  /// macOS keeps the media libraries and the Bin from an app without Full Disk Access: read,
  /// they would fail every backup of Home. `.cache` is tools' caches, made again.
  @Test func homeLeavesOutItsLibraryBinCacheAndMediaLibrariesEvenUnreadable() async throws {
    let folderID = try fixture.addWearing("home")
    for path in [
      "keep.txt", "Library/Preferences/p.plist", ".Trash/old.txt", ".cache/pip/wheel.whl",
      "Pictures/Photos Library.photoslibrary/database/Photos.sqlite", "Pictures/kept.jpg",
      "Pictures/Photo Booth Library/Pictures/snap.jpg",
      "Pictures2/Photos Library.photoslibrary/kept.jpg",
      "Music/Music/Music Library.musiclibrary/Library.musicdb", "Music/Music/Media/song.m4a",
      "Movies/TV/TV Library.tvlibrary/Library.tvdb", "Movies/clip.mov", "code/.cache/kept.txt",
    ] {
      try scratch.file("home/" + path)
    }
    try lock(
      try scratch.file("home/.Trash/locked.txt"),
      try scratch.file("home/Pictures/Photos Library.photoslibrary/locked.txt"),
      try scratch.file("home/Pictures/Photo Booth Library/locked.txt"),
      try scratch.file("home/Music/Music/Music Library.musiclibrary/locked.txt"),
      try scratch.file("home/Movies/TV/TV Library.tvlibrary/locked.txt"))

    let summary = try await fixture.run(folderID)

    #expect(summary.failures == 0)
    #expect(
      try contents(of: try await fixture.restoredLatest(folderID)).keys.sorted() == [
        "Movies/clip.mov", "Music/Music/Media/song.m4a", "Pictures/kept.jpg",
        "Pictures2/Photos Library.photoslibrary/kept.jpg", "code/.cache/kept.txt", "keep.txt",
      ])
  }

  /// What macOS keeps on a drive for itself is left out at the top of the folder and below it,
  /// and only under its exact name.
  @Test func macOSVolumeFoldersAreLeftOutAtAnyDepth() async throws {
    let folderID = try fixture.addWearing("drive")
    for path in [
      "keep.txt", ".Spotlight-V100/Store-V2/store.db", ".fseventsd/0000000000000001",
      ".Trashes/501/old.txt", ".DocumentRevisions-V100/db-V1/db.sqlite",
      "Backups/old disk/.Spotlight-V100/store.db", "Backups/old disk/kept.txt",
      ".Spotlight-V100-notes/kept.txt",
    ] {
      try scratch.file("drive/" + path)
    }

    try await fixture.run(folderID)

    #expect(
      try contents(of: try await fixture.restoredLatest(folderID)).keys.sorted() == [
        ".Spotlight-V100-notes/kept.txt", "Backups/old disk/kept.txt", "keep.txt",
      ])
  }

  @Test func picturesLeavesOutThePhotosLibrary() async throws {
    let folderID = try fixture.addWearing("home/Pictures")
    try scratch.file("home/Pictures/kept.jpg")
    try scratch.file("home/Pictures/Photos Library.photoslibrary/originals/a.heic")
    try lock(
      try scratch.file("home/Pictures/Photos Library.photoslibrary/locked.txt"),
      try scratch.file("home/Pictures/Photo Booth Library/locked.txt"))

    let summary = try await fixture.run(folderID)

    #expect(summary.failures == 0)
    #expect(
      try contents(of: try await fixture.restoredLatest(folderID)).keys.sorted() == ["kept.jpg"])
  }

  /// A name is left out at any depth below the folder, exactly and literally, but never the
  /// folder itself: a backup of `target` leaving out `target` still saves what is in it.
  @Test func aNameLeftOutMatchesOnlyBelowTheFolderExactlyAndLiterally() async throws {
    let folderID = try fixture.addWearing("work/target")
    for path in [
      "keep.txt", "target/a.txt", "sub/target/b.txt", "sub2/Target/f.txt", "!bang/c.txt",
      "c/#hash", "a/odd*[name]$HOME/x", "b/odd*[name]$HOME", "oddX[name]$HOME/kept.txt",
      "Cafe\u{0301}/decomposed.txt",
    ] {
      try scratch.file("work/target/" + path)
    }
    try backup.leaveOut(
      [
        .name("target"), .name("!bang"), .name("#hash"), .name("odd*[name]$HOME"),
        // Composed keyboard spelling excludes the decomposed on-disk directory too.
        .name("Caf\u{00E9}"),
      ],
      folderID: folderID)

    try await fixture.run(folderID)

    #expect(
      try contents(of: try await fixture.restoredLatest(folderID)).keys.sorted() == [
        "keep.txt", "oddX[name]$HOME/kept.txt", "sub2/Target/f.txt",
      ])
  }

  @Test func aFileThatCouldNotBeReadIsSkippedUntilItIsLeftOut() async throws {
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/readable.txt")
    try lock(
      try scratch.file("docs/private/locked.txt"), try scratch.file("docs/secret/locked.txt"))

    let summary = try await fixture.run(folderID)

    #expect(summary.failures == 2)
    let wear = try #require(try backup.wear(folderID: folderID))
    let located = try fixture.engine.locate(folderID: folderID)
    #expect(
      try backup.read(located, wear).skipped.map(\.path) == [
        "private/locked.txt", "secret/locked.txt",
      ])
    #expect(try fixture.record(folderID).lastSnapshotID != nil)

    try backup.leaveOut([.path("private"), .name("secret")], folderID: folderID)
    #expect(try backup.read(located, wear).skipped.isEmpty)
    #expect(try await fixture.run(folderID).failures == 0)
  }

  /// restic reports a folder it can't open twice, once as it scans and once as it saves: it is
  /// one skipped item on Show Files, the card, History and the status file alike.
  @Test func aFolderThatCouldNotBeReadIsSkippedOnce() async throws {
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/readable.txt")
    let locked = try scratch.file("docs/private/locked.txt").deletingLastPathComponent()
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
    }
    try #require(!FileManager.default.isReadableFile(atPath: locked.path), "Running as root")
    let runID = try fixture.store.beginRun(of: .backup, at: fixtureNow)

    let summary = try await fixture.run(folderID, runID: runID)

    #expect(summary.failures == 1)
    #expect(try fixture.store.backupSkipped(folderID: folderID).map(\.path) == ["private"])
    #expect(try fixture.record(folderID).skippedCount == 1)
    #expect(try fixture.store.backupRuns(runID: runID).map(\.skippedCount) == [1])
  }

  /// Makes `files` unreadable, as macOS makes what an app may not read.
  private func lock(_ files: URL...) throws {
    for file in files {
      try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
      try #require(!FileManager.default.isReadableFile(atPath: file.path), "Running as root")
    }
  }

  @Test func aWatcherIgnoresTheSamePathsABackupLeavesOut() throws {
    let folderID = try fixture.addWearing("home")
    let home = try canonicalPath(of: fixture.home)

    let paths = try backup.excludedWatchPaths(
      for: fixture.engine.locate(folderID: folderID).url,
      leftOut: [.path("Projects/old"), .name("node_modules")])

    #expect(
      paths == [
        home + "/Library", home + "/.Trash", home + "/.cache",
        home + "/Pictures/Photos Library.photoslibrary",
        home + "/Pictures/Photo Booth Library",
        home + "/Music/Music/Music Library.musiclibrary", home + "/Movies/TV/TV Library.tvlibrary",
        home + "/Projects/old",
      ])
  }

  @Test func eachBackupRecordsWhatChangedAsVersions() async throws {
    let folderID = try fixture.addWearing("docs")
    let a = try scratch.file("docs/a.txt", bytes: 10)
    let b = try scratch.file("docs/sub/b.txt", bytes: 20)
    try await fixture.run(folderID)
    #expect(try fixture.store.backupVersions(folderID: folderID).isEmpty)

    try Data(count: 30).write(to: a)
    try FileManager.default.removeItem(at: b)
    try scratch.file("docs/sub/c.txt", bytes: 40)
    try await fixture.run(folderID)

    let snapshotID = try #require(try fixture.record(folderID).lastSnapshotID)
    let versions = try fixture.store.backupVersions(folderID: folderID)
    #expect(
      versions.map { "\($0.change) \($0.path) \($0.size.map(String.init) ?? "-")" } == [
        "changed a.txt 30", "removed sub/b.txt -", "added sub/c.txt 40",
      ])
    #expect(Set(versions.map(\.snapshotID)) == [snapshotID])
  }

  @Test func maintenanceThinsAFoldersHistoryOnceADay() async throws {
    let folderID = try fixture.addWearing("docs")
    let file = try scratch.file("docs/a.txt")
    // The latest 10 count, and the oldest, and the newest of each hour, day, week, month and year
    // the backups fall in: of 13 made within minutes of each other, the second and third go, unless
    // they cross a change of one of those, which keeps one of the two. (It happens at one instant,
    // so it can't keep both: with 12, the second alone could be saved.) So the test never counts
    // what is kept, and asks the policy what is left to forget.
    for count in 1...13 {
      try Data(count: count).write(to: file)
      if count == 2 { try scratch.file("docs/b.txt") }
      try await fixture.run(folderID)
    }
    let second = try await fixture.snapshots(folderID).sorted { $0.time < $1.time }[1]
    let today = fixtureNow

    try await backup.maintain(now: today, calendar: utcCalendar)

    let snapshots = try await fixture.snapshots(folderID).sorted { $0.time < $1.time }
    #expect(snapshots.count < 13)
    #expect(try await fixture.stillToForget(folderID).isEmpty)
    let versions = try fixture.store.backupVersions(folderID: folderID)
    // Each snapshot kept after the first holds one version of a.txt, which changed in all of them.
    #expect(versions.filter { $0.path == "a.txt" }.count == snapshots.count - 1)
    // b.txt was saved in the second snapshot: it is in that one, or in the first kept after it.
    let holder = try #require(snapshots.first { $0.time >= second.time })
    #expect(versions.filter { $0.path == "b.txt" }.map(\.snapshotID) == [holder.id])

    // The same day, nothing is forgotten again; the next day, the policy is applied again.
    try await fixture.run(folderID)
    try await backup.maintain(now: today, calendar: utcCalendar)
    #expect(try await fixture.snapshots(folderID).count == snapshots.count + 1)

    let tomorrow = today.addingTimeInterval(day)
    try await backup.maintain(now: tomorrow, calendar: utcCalendar)
    #expect(try await fixture.stillToForget(folderID).isEmpty)
    #expect(try fixture.record(folderID).lastForgetAt == tomorrow)
    #expect(try await fixture.isHealthy())
  }

  @Test func aFolderWhoseSnapshotsAreGoneDoesNotStopMaintenance() async throws {
    let emptied = try fixture.addWearing("emptied")
    let gone = try fixture.addWearing("gone")
    try scratch.file("emptied/a.txt")
    try scratch.file("gone/b.txt")
    try await fixture.run(emptied)
    try await fixture.run(gone)
    try backup.takeOff(folderID: gone, isDeletingBackup: true)
    // Removed by something other than Backup: a repair, or by hand.
    try await fixture.restic().forget(snapshotIDs: try await fixture.snapshots(emptied).map(\.id))

    try await backup.maintain(now: fixtureNow)

    #expect(try fixture.record(emptied).lastForgetAt == fixtureNow)
    #expect(try fixture.store.pendingBackupDeletions().isEmpty)
  }

  @Test func aFileThatBecameAFolderIsRemovedFromVersions() async throws {
    let folderID = try fixture.addWearing("docs")
    let file = try scratch.file("docs/report")
    try await fixture.run(folderID)
    try FileManager.default.removeItem(at: file)
    try scratch.file("docs/report/page.txt")

    try await fixture.run(folderID)

    let versions = try fixture.store.backupVersions(folderID: folderID)
    #expect(versions.map { "\($0.change) \($0.path)" } == ["removed report"])
  }

  @Test func takingBackupOffAndDeletingItsBackupForgetsAndPrunesOnlyItsSnapshots() async throws {
    let gone = try fixture.addWearing("gone")
    let kept = try fixture.addWearing("kept")
    try randomData(2_000_000).write(to: try scratch.file("gone/big.bin"))
    try scratch.file("kept/a.txt")
    try await fixture.run(gone)
    try await fixture.run(kept)
    let goneTag = try fixture.record(gone).resticTag

    try backup.takeOff(folderID: gone, isDeletingBackup: true)
    #expect(try backup.wear(folderID: gone) == nil)
    try await backup.maintain(now: fixtureNow)

    let restic = try fixture.restic()
    #expect(try await restic.snapshots(tags: [goneTag]).isEmpty)
    #expect(try await fixture.snapshots(kept).count == 1)
    #expect(try fixture.store.pendingBackupDeletions().isEmpty)
    #expect(try fixture.store.backupAccount()?.lastPrunedAt == fixtureNow)
    #expect(try await fixture.isHealthy())
  }

  @Test func theRepositoryIsPrunedOnceAWeek() async throws {
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt")
    try await fixture.run(folderID)
    let now = fixtureNow

    try await backup.maintain(now: now)
    #expect(try fixture.store.backupAccount()?.lastPrunedAt == nil)

    let nextWeek = now.addingTimeInterval(7 * day)
    try await backup.maintain(now: nextWeek)
    #expect(try fixture.store.backupAccount()?.lastPrunedAt == nextWeek)
  }

  @Test func aPasswordProtectsTheBackupAndCanBeChangedOrRemoved() async throws {
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt")
    try await fixture.run(folderID)
    let first = "correct horse battery"
    let second = "another long password"

    try await backup.setPassword(first)

    #expect(try fixture.keychain.key() == first)
    #expect(try backup.isPasswordProtected())
    try await expectOnlyOpens(with: first)
    try scratch.file("docs/b.txt")
    #expect(try await fixture.run(folderID).failures == 0)

    try await backup.setPassword(second)

    #expect(try fixture.keychain.key() == second)
    try await expectOnlyOpens(with: second)
    await expectWrongPassword(first)

    try await backup.removePassword()

    #expect(try fixture.keychain.key() == nil)
    try await expectOnlyOpens(with: nil)
    await expectWrongPassword(second)
    #expect(try await fixture.snapshots(folderID).count == 2)
  }

  @Test func aPasswordTooShortOrWithSpaceAroundItChangesNothing() async throws {
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt")
    try await fixture.run(folderID)

    await #expect(throws: BackupBuff.Failure.passwordTooShort(minimum: 12)) {
      try await backup.setPassword("eleven char")
    }
    await #expect(throws: BackupBuff.Failure.passwordHasSurroundingSpace) {
      try await backup.setPassword(" twelve chars or more")
    }

    #expect(try fixture.keychain.key() == nil)
    try await expectOnlyOpens(with: nil)
  }

  @Test func aPasswordChangeCutShortStillOpensWithTheOldOrTheNew() async throws {
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt")
    try await fixture.run(folderID)

    // Cut short after the key was added, before the Keychain kept it: the old one opens.
    _ = try await fixture.restic().addKey(newPassword: "never kept anywhere")
    try scratch.file("docs/b.txt")
    #expect(try await fixture.run(folderID).failures == 0)

    // After the Keychain kept it, before the old key went: the new one opens.
    _ = try await fixture.restic().addKey(newPassword: "kept in the Keychain")
    try fixture.keychain.save("kept in the Keychain")
    try scratch.file("docs/c.txt")
    #expect(try await fixture.run(folderID).failures == 0)

    // Removing the password, cut short before the Keychain forgot it.
    _ = try await fixture.restic().addKey(newPassword: nil)
    try scratch.file("docs/d.txt")
    #expect(try await fixture.run(folderID).failures == 0)

    // The next change leaves only its own key.
    try await backup.setPassword("the one to keep")
    try await expectOnlyOpens(with: "the one to keep")
    await expectWrongPassword("never kept anywhere")
    #expect(try await fixture.snapshots(folderID).count == 4)
  }

  @Test func aPasswordTheKeychainLostOrGotWrongIsAskedFor() async throws {
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt")
    try await fixture.run(folderID)
    try await backup.setPassword("correct horse battery")

    try fixture.keychain.delete()
    await #expect(throws: BackupBuff.Failure.passwordNeeded) { try await fixture.run(folderID) }

    try fixture.keychain.save("a password it never had")
    await #expect(throws: BackupBuff.Failure.passwordDoesNotOpen) {
      try await fixture.run(folderID)
    }
  }

  @Test func aPasswordChangeCancelledWhileItWaitsChangesNothing() async throws {
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt")
    try await fixture.run(folderID)
    let first = "correct horse battery"
    try await backup.setPassword(first)
    let (buff, hold) = (backup, Hold())
    let waits = OSAllocatedUnfairLock(initialState: 0)
    let starts = OSAllocatedUnfairLock(initialState: 0)
    // Another command has the gate, as the weekly check would.
    let holder = Task { try await buff.commands.run { await hold.hold() } }
    await hold.waitUntilHeld()
    let change = Task {
      try await buff.setPassword(
        "another long password",
        onWaiting: { waits.withLock { $0 += 1 } }, onStarted: { starts.withLock { $0 += 1 } })
    }
    let removal = Task {
      try await buff.removePassword(
        onWaiting: { waits.withLock { $0 += 1 } }, onStarted: { starts.withLock { $0 += 1 } })
    }
    let queued = try await wait { await buff.commands.waitingCount == 2 }
    #expect(queued, "The changes never queued behind the other command")
    #expect(waits.withLock { $0 } == 2)

    change.cancel()
    removal.cancel()

    // Both leave while the gate is still held; check bounded before awaiting so a regression fails
    // instead of hanging.
    let left = try await wait { await buff.commands.waitingCount == 0 }
    #expect(left, "Cancelled changes stayed queued while the gate was held")
    if !left { await hold.letGo() }
    await #expect(throws: CancellationError.self) { try await change.value }
    await #expect(throws: CancellationError.self) { try await removal.value }
    await hold.letGo()
    try await holder.value
    #expect(starts.withLock { $0 } == 0)
    #expect(try fixture.keychain.key() == first)
    try await expectOnlyOpens(with: first)
  }

  /// `onStarted` is awaited before `openRepository` or any Keychain write, so a cancel that lands
  /// during the handoff stops the change cleanly without touching Keychain or Drive.
  @Test func aPasswordChangeCancelledDuringOnStartedChangesNothing() async throws {
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt")
    try await fixture.run(folderID)
    let first = "correct horse battery"
    try await backup.setPassword(first)
    let (buff, entered, canFinish) = (backup, Signal(), Hold())
    let change = Task {
      try await buff.setPassword(
        "another long password",
        onStarted: {
          await entered.send()
          await canFinish.hold()
        })
    }
    await entered.wait()

    change.cancel()
    await canFinish.letGo()

    await #expect(throws: CancellationError.self) { try await change.value }
    #expect(try fixture.keychain.key() == first)
    #expect(try fixture.store.backupAccount()?.isKeyChangePending == false)
    try await expectOnlyOpens(with: first)
  }

  /// A cancel while opening the repository leaves Keychain and the pending flag untouched.
  @Test func aPasswordChangeCancelledWhileOpeningRepositoryChangesNothing() async throws {
    let storage = HoldingStorage(local: LocalRepository(folder: fixture.repositoryFolder))
    let backup = BackupBuff(
      engine: fixture.engine, storage: storage, keychain: fixture.keychain,
      executable: try resticExecutable(),
      cacheDirectory: scratch.url.appendingPathComponent("cache"), home: fixture.home,
      qualityOfService: .userInitiated)
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt")
    let located = try fixture.engine.locate(folderID: folderID)
    let wear = try #require(try backup.wear(folderID: folderID))
    _ = try await backup.run(
      located, wear, context: RunContext(runID: nil, scheduledAt: fixtureNow))
    let first = "correct horse battery"
    try await backup.setPassword(first)
    storage.isHolding.withLock { $0 = true }
    let change = Task { try await backup.setPassword("another long password") }
    await storage.hold.waitUntilHeld()

    change.cancel()

    await #expect(throws: CancellationError.self) { try await change.value }
    #expect(try fixture.keychain.key() == first)
    #expect(try fixture.store.backupAccount()?.isKeyChangePending == false)
    try await expectOnlyOpens(with: first)
  }

  /// Settings stops a running backup to change the key: the change goes as soon as the backup
  /// lets go, and the stopped backup is no failure.
  @Test func aPasswordChangeWaitingBehindABackupGoesOnceTheBackupIsStopped() async throws {
    let storage = HoldingStorage(local: LocalRepository(folder: fixture.repositoryFolder))
    let backup = BackupBuff(
      engine: fixture.engine, storage: storage, keychain: fixture.keychain,
      executable: try resticExecutable(),
      cacheDirectory: scratch.url.appendingPathComponent("cache"), home: fixture.home,
      qualityOfService: .userInitiated)
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt")
    let located = try fixture.engine.locate(folderID: folderID)
    let wear = try #require(try backup.wear(folderID: folderID))
    _ = try await backup.run(
      located, wear, context: RunContext(runID: nil, scheduledAt: fixtureNow))
    try scratch.file("docs/b.txt")
    storage.isHolding.withLock { $0 = true }
    let later = fixtureNow.addingTimeInterval(3_600)
    let run = Task {
      try await backup.run(located, wear, context: RunContext(runID: nil, scheduledAt: later))
    }
    await storage.hold.waitUntilHeld()
    let waits = OSAllocatedUnfairLock(initialState: 0)
    let starts = OSAllocatedUnfairLock(initialState: 0)
    let password = "correct horse battery"
    let change = Task {
      try await backup.setPassword(
        password,
        onWaiting: { waits.withLock { $0 += 1 } }, onStarted: { starts.withLock { $0 += 1 } })
    }
    let queued = try await wait { await backup.commands.waitingCount == 1 }
    #expect(queued, "The change never queued behind the backup")
    #expect(waits.withLock { $0 } == 1)
    #expect(starts.withLock { $0 } == 0)

    run.cancel()

    await #expect(throws: CancellationError.self) { try await run.value }
    try await change.value
    #expect(starts.withLock { $0 } == 1)
    #expect(try fixture.keychain.key() == password)
    try await expectOnlyOpens(with: password)
    let record = try fixture.record(folderID)
    #expect(record.lastRunAt == fixtureNow)
    #expect(record.failedRunsInARow == 0)
    #expect(record.lastError == nil)
    #expect(storage.notedFailures.withLock { $0 } == 0)
  }

  /// The repository has one key, and it's `password`'s (nil: none).
  private func expectOnlyOpens(with password: String?) async throws {
    let keys = try await testRestic(in: scratch, password: password).keys()
    #expect(keys.count == 1)
    #expect(keys.first?.isCurrent == true)
  }

  private func expectWrongPassword(_ password: String?) async {
    await #expect {
      try await testRestic(in: scratch, password: password).snapshots()
    } throws: { error in
      guard case ResticFailure.exited(.wrongPassword, _) = error else { return false }
      return true
    }
  }

  @Test func runsOfTwoFoldersAtOnceTakeTurns() async throws {
    let first = try fixture.addWearing("first")
    let second = try fixture.addWearing("second")
    try scratch.file("first/a.txt")
    try scratch.file("second/b.txt")

    let backup = backup
    let runs = try [first, second].map { folderID in
      (
        try fixture.engine.locate(folderID: folderID),
        try #require(try backup.wear(folderID: folderID))
      )
    }
    let context = RunContext(runID: nil, scheduledAt: fixtureNow)
    async let firstRun = backup.run(runs[0].0, runs[0].1, context: context)
    async let secondRun = backup.run(runs[1].0, runs[1].1, context: context)
    let summaries = try await [firstRun, secondRun]

    #expect(summaries.map(\.items) == [1, 1])
    #expect(try await fixture.restic().snapshots().count == 2)
  }

  @Test func aFolderTheLicencePausedIsNotBackedUp() async throws {
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt")
    try backup.setPausedByLicence(true, folderID: folderID)

    #expect(try await fixture.run(folderID) == RunSummary(items: 0, bytes: 0, failures: 0))
    #expect(!exists(fixture.repositoryFolder.appendingPathComponent("config")))
  }

  @Test func aFailedRunIsRecordedForHistoryAndCountsTowardsFailing() async throws {
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt")
    try await fixture.run(folderID)
    // A password the repository doesn't have.
    try fixture.keychain.save("not the password")
    let runID = try fixture.store.beginRun(of: .backup, at: fixtureNow)

    await #expect(throws: BackupBuff.Failure.passwordDoesNotOpen) {
      try await fixture.run(folderID, runID: runID)
    }
    await #expect(throws: BackupBuff.Failure.passwordDoesNotOpen) {
      try await fixture.run(folderID)
    }

    let record = try fixture.record(folderID)
    #expect(record.failedRunsInARow == 2)
    #expect(record.failingSince != nil)
    #expect(record.lastError == backupRunErrorMessage(BackupBuff.Failure.passwordDoesNotOpen))
    #expect(try fixture.store.backupRuns(runID: runID).map(\.snapshotID) == [nil])
    #expect(
      try fixture.store.backupAttempts(folderID: folderID, limit: 1).first?.error
        == backupRunErrorMessage(BackupBuff.Failure.passwordDoesNotOpen))
    // Recorded run errors stay concise for Drive causes and keep restic's full stderr for details;
    // public log summaries never leak file paths or server text.
    #expect(
      backupRunErrorMessage(BridgeFailure.drive(.unreachable))
        == "Google Drive couldn't be reached.")
    #expect(
      backupRunErrorMessage(ResticFailure.exited(.failed, message: "line 1\nline 2"))
        == "line 1\nline 2")
    let pathSummary = backupErrorLogSummary(
      BackupBuff.Failure.cannotWrite(URL(fileURLWithPath: "/secret/path/file.txt")))
    #expect(!pathSummary.contains("secret"))
    let driveSummary = backupErrorLogSummary(
      DriveProblem.rejected(status: 403, reason: "forbidden", message: "private detail"))
    #expect(!driveSummary.contains("private detail"))
  }

  @Test func aRunWhoseSeriesWentWhileItRanRecordsNothing() throws {
    let folderID = try fixture.addWearing("docs")
    let old = try fixture.record(folderID)
    // Taken off, with its backup to delete, and put on again while the run waited on restic.
    try backup.takeOff(folderID: folderID, isDeletingBackup: true)
    try backup.putOn(folderID: folderID)
    let runID = try fixture.store.beginRun(of: .backup, at: fixtureNow)

    try fixture.store.recordBackup(
      SavedBackup(
        snapshotID: "old", savedAt: fixtureNow, filesNew: 1, filesChanged: 1, bytesAdded: 10,
        skipped: [SkippedFile(path: "a", reason: "locked")],
        walk: BackupWalk(walkedAt: fixtureNow),
        versions: [SavedVersion(path: "b", change: .changed, size: 1)]),
      for: old, runID: runID, startedAt: fixtureNow, at: fixtureNow)
    try fixture.store.recordBackupFailure(
      "boom", for: old, runID: runID, startedAt: fixtureNow, at: fixtureNow)

    let new = try fixture.record(folderID)
    #expect(new.tag != old.tag)
    #expect(new.lastSnapshotID == nil)
    #expect(new.lastError == nil)
    #expect(new.failedRunsInARow == 0)
    #expect(new.skippedCount == 0)
    #expect(try fixture.store.backupVersions(folderID: folderID).isEmpty)
    #expect(try fixture.store.backupRuns(runID: runID).isEmpty)
  }

  @Test func aLeaveOutResticCantReadLiterallyIsRefused() throws {
    let folderID = try fixture.addWearing("docs")
    let refused: [(LeaveOut, BackupBuff.Failure)] = [
      (.name(""), .emptyLeaveOut), (.path("//"), .emptyLeaveOut),
      (.name(" a"), .leaveOutHasSurroundingSpace), (.path("a/b "), .leaveOutHasSurroundingSpace),
      (.name("a\nb"), .leaveOutHasNewline), (.path("a\rb"), .leaveOutHasNewline),
      (.name("a/b"), .nameWithSlash("a/b")), (.name(".."), .reservedLeaveOutName),
      (.path("a/../b"), .invalidLeaveOutPath), (.path("./a"), .invalidLeaveOutPath),
    ]
    for (item, failure) in refused {
      #expect(throws: failure, "\(item)") { try backup.leaveOut(item, folderID: folderID) }
    }
    // One refused item saves none of the others.
    #expect(throws: BackupBuff.Failure.emptyLeaveOut) {
      try backup.leaveOut([.name("fine"), .path("")], folderID: folderID)
    }
    #expect(try backup.leftOut(folderID: folderID).isEmpty)
  }

  @Test func whatAnEarlierVersionLeftOutCanAlwaysBeBroughtBack() throws {
    let folderID = try fixture.addWearing("docs")
    try fixture.store.leaveOut([.name(" spaced"), .path("a/../b")], folderID: folderID)

    try backup.bringBack(.name(" spaced"), folderID: folderID)
    try backup.bringBack(.path("/a/../b/"), folderID: folderID)

    #expect(try backup.leftOut(folderID: folderID).isEmpty)
  }

  @Test func aLeaveOutSavedDuringARunIsNotRestoredAsSkippedWhenTheRunFinishes() throws {
    let folderID = try fixture.addWearing("docs")
    let record = try fixture.record(folderID)
    try backup.leaveOut(.path("private"), folderID: folderID)
    let runID = try fixture.store.beginBackupRun(folderID: folderID, at: fixtureNow)

    try fixture.store.recordBackup(
      SavedBackup(
        snapshotID: "snap1", savedAt: fixtureNow, filesNew: 1, filesChanged: 0, bytesAdded: 10,
        skipped: [
          SkippedFile(path: "private/locked.txt", reason: "permission denied"),
          SkippedFile(path: "other.txt", reason: "permission denied"),
        ],
        walk: BackupWalk(walkedAt: fixtureNow), versions: nil),
      for: record, runID: runID, startedAt: fixtureNow, at: fixtureNow)

    #expect(try fixture.store.backupSkipped(folderID: folderID).map(\.path) == ["other.txt"])
    #expect(try fixture.store.backupRuns(runID: runID).map(\.skippedCount) == [1])
  }

  /// A run is cancelled when what it leaves out changes, to start again: that is no failure, and
  /// its persisted `lastRunAt` stays at the previous finished run.
  @Test func aCancelledRunRecordsNoFailureAndKeepsLastRunAt() async throws {
    let storage = CancellingStorage(local: LocalRepository(folder: fixture.repositoryFolder))
    let backup = BackupBuff(
      engine: fixture.engine, storage: storage, keychain: fixture.keychain,
      executable: try resticExecutable(),
      cacheDirectory: scratch.url.appendingPathComponent("cache"), home: fixture.home,
      qualityOfService: .userInitiated)
    let folderID = try fixture.addWearing("docs")
    try scratch.file("docs/a.txt")
    let located = try fixture.engine.locate(folderID: folderID)
    let wear = try #require(try backup.wear(folderID: folderID))
    _ = try await backup.run(
      located, wear, context: RunContext(runID: nil, scheduledAt: fixtureNow))
    try scratch.file("docs/b.txt")
    storage.isCancelling.withLock { $0 = true }
    let later = fixtureNow.addingTimeInterval(3_600)
    let runID = try fixture.store.beginBackupRun(folderID: folderID, at: later)

    // A task of its own, so the cancel stops the run and not the test.
    let run = Task {
      try await backup.run(located, wear, context: RunContext(runID: runID, scheduledAt: later))
    }

    await #expect(throws: CancellationError.self) { try await run.value }

    let record = try fixture.record(folderID)
    #expect(record.lastRunAt == fixtureNow)
    #expect(record.failedRunsInARow == 0)
    #expect(record.lastError == nil)
    #expect(storage.notedFailures.withLock { $0 } == 0)
    #expect(try await fixture.snapshots(folderID).count == 1)
    try fixture.store.endRun(id: runID)
    #expect(try fixture.store.backupRuns(runID: runID).isEmpty)
  }

  @Test(arguments: [
    (
      BackupHistory.forever,
      [
        "--keep-last", "10", "--keep-yearly", "unlimited", "--keep-within-hourly", "48h",
        "--keep-within-daily", "30d", "--keep-within-weekly", "84d", "--keep-within-monthly", "24m",
      ]
    ),
    (
      .oneYear,
      [
        "--keep-last", "10", "--keep-within-hourly", "48h", "--keep-within-daily", "30d",
        "--keep-within-weekly", "84d", "--keep-within-monthly", "1y",
      ]
    ),
    (
      .thirtyDays,
      [
        "--keep-last", "10", "--keep-within-hourly", "48h", "--keep-within-daily", "30d",
      ]
    ),
  ])
  func eachHistoryKeepsWhatItSays(history: BackupHistory, arguments: [String]) {
    #expect(BackupBuff.policy(history).arguments == arguments)
  }
}

/// A repository in a folder whose `thisMac` cancels the task asking for it once `isCancelling`,
/// as the app cancels a backup whose left-out items changed, and which counts the failures it is
/// told of.
private struct CancellingStorage: BackupStorage {
  let local: LocalRepository
  let isCancelling = OSAllocatedUnfairLock(initialState: false)
  let notedFailures = OSAllocatedUnfairLock(initialState: 0)

  func thisMac() async throws -> any BackupRepository {
    if isCancelling.withLock({ $0 }) { withUnsafeCurrentTask { $0?.cancel() } }
    return local
  }

  func macs() async throws -> [BackedUpMac] { try await local.macs() }

  func repository(of mac: BackedUpMac) async throws -> any BackupRepository {
    try await local.repository(of: mac)
  }

  func noteFailure(_ error: any Error) async { notedFailures.withLock { $0 += 1 } }
}

/// A repository in a folder whose `thisMac`, once `isHolding`, holds the first task asking for
/// it until that task is cancelled, as a long backup holds the gate; and which counts the
/// failures it is told of.
private struct HoldingStorage: BackupStorage {
  let local: LocalRepository
  let hold = Hold()
  let isHolding = OSAllocatedUnfairLock(initialState: false)
  let notedFailures = OSAllocatedUnfairLock(initialState: 0)

  func thisMac() async throws -> any BackupRepository {
    let shouldHold = isHolding.withLock { isHolding in
      defer { isHolding = false }
      return isHolding
    }
    if shouldHold {
      await withTaskCancellationHandler {
        await hold.hold()
      } onCancel: { [hold] in
        Task { await hold.letGo() }
      }
      try Task.checkCancellation()
    }
    return local
  }

  func macs() async throws -> [BackedUpMac] { try await local.macs() }

  func repository(of mac: BackedUpMac) async throws -> any BackupRepository {
    try await local.repository(of: mac)
  }

  func noteFailure(_ error: any Error) async { notedFailures.withLock { $0 += 1 } }
}

func setTimeMachineExclusion(on url: URL) throws {
  let value = Data("com.apple.backupd".utf8)
  let result = value.withUnsafeBytes { bytes in
    setxattr(
      url.path, BackupDefaults.timeMachineExclusionAttribute, bytes.baseAddress, bytes.count, 0, 0)
  }
  guard result == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
}
