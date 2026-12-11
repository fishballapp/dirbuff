import DirBuffCore
import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

@Suite struct BackupPassword {
  @Test func needsTwelveCharactersTypedTwice() {
    #expect(BackupPasswordSheetState.minimumLength == 12)
    #expect(
      BackupPasswordSheetState.problem(password: "short", confirmation: "short")
        == "At least 12 characters.")
    #expect(
      BackupPasswordSheetState.problem(password: "correct horse", confirmation: "correct hors")
        == "The two don't match yet.")
    #expect(
      BackupPasswordSheetState.problem(password: " correct horse", confirmation: " correct horse")
        == "No space at the start or the end.")
    #expect(
      BackupPasswordSheetState.problem(password: "correct horse", confirmation: "correct horse")
        == nil)
  }

}

@Suite struct BackupAlertWords {
  @Test func takeOffNeedsNoPossessiveOfTheFolder() {
    let alert = BackupAlert.takeOff(folderName: "Documents")
    #expect(alert.title == "Take Backup off Documents?")
    #expect(
      alert.checkbox
        == "Also delete this folder's backup from Google Drive. Its versions can't be brought back."
    )
    #expect(alert.buttons == ["Take Off", "Cancel"])
  }

  @Test func startAgainSaysTheHistoryIsLost() {
    #expect(BackupAlert.startAgain.message.contains("versions are lost"))
    #expect(BackupAlert.startAgain.buttons.first == "Start Again")
  }
}

@Suite struct OtherGoogleAccount {
  @Test func startingANewBackupThereAsksFirst() {
    let alert = BackupAlert.startNewBackup(owner: "jo@example.com", signedIn: "sam@example.com")
    #expect(alert.title == "Start a new backup in sam@example.com’s Drive?")
    #expect(alert.message.contains("stays in jo@example.com’s Drive"))
    #expect(alert.buttons == ["Start New Backup", "Cancel"])
  }

  @Test func theRowNeedsTheUserWithItsOwnFix() {
    let folder = Folder(id: 1, bookmark: Data(), path: "\(home)/Documents", createdAt: now)
    let wear = Wear(
      folderID: 1, settings: BackupSettings(), isPausedByLicence: false, lastRunAt: now)
    let report = FolderReport(
      folder: folder, location: .success(URL(fileURLWithPath: folder.path)),
      buffs: [.backup(wear, .success(BackupStatus(lastRunAt: now, lastSuccessAt: now)))],
      drive: .otherAccount(owner: "jo@example.com"))
    let row = FolderState.all([report], licence: .licensed, now: now, calendar: calendar)[0]
      .buffs[0]
    #expect(row.state == .needsYou(.chooseAccount))
    #expect(row.status == "Signed in to another Google account")
    #expect(Fix.chooseAccount.isSharedByFolders)
  }
}

@Suite struct PasswordSheetAfterAFailure {
  @Test func aFailureAfterTheKeychainChangedSaysThePasswordIsSet() {
    let sheet = BackupPasswordSheetState(mode: .set, progress: .changingKey)
      .afterFailure("Google Drive can't be reached.", isNewPasswordKept: true)
    #expect(sheet.isFinishing)
    #expect(!sheet.isSaving)
    #expect(sheet.failure == nil)
  }

  @Test func aFailureBeforeItSaysWhy() {
    let sheet = BackupPasswordSheetState(mode: .set, progress: .changingKey)
      .afterFailure("Google Drive can't be reached.", isNewPasswordKept: false)
    #expect(!sheet.isFinishing)
    #expect(sheet.failure == "Google Drive can't be reached.")
  }

  @Test func cancelDropsTheChangeOnlyUntilTheKeyStartsChanging() {
    let cancellable: [BackupPasswordProgress] = [
      .stoppingBackup, .waitingFor(.check), .waitingFor(.upkeep), .waitingFor(.restore),
      .waitingFor(.other),
    ]
    let settled: [BackupPasswordProgress] = [.changingKey, .cancelling]
    #expect(cancellable.allSatisfy { $0.canCancel })
    #expect(settled.allSatisfy { !$0.canCancel })
    #expect(BackupPasswordSheetState(mode: .change).canCancel)
    #expect(BackupPasswordSheetState(mode: .change, progress: .waitingFor(.check)).canCancel)
    #expect(!BackupPasswordSheetState(mode: .change, progress: .changingKey).canCancel)
  }

  @Test func anEditAfterAFailureShowsWhatIsWrongNow() {
    let failed = BackupPasswordSheetState(mode: .set, failure: "Google Drive can't be reached.")
    #expect(
      failed.footnote(password: "correct horse", confirmation: "correct horse", isEdited: false)
        == "Google Drive can't be reached.")
    #expect(
      failed.footnote(password: "short", confirmation: "", isEdited: true)
        == "At least 12 characters.")
    #expect(
      failed.footnote(password: "correct horse", confirmation: "correct horse", isEdited: true)
        == nil)
  }
}

@Suite struct UndoingTheHistory {
  @Test func onlyAShorterHistoryOffersUndo() {
    // A shorter history deletes versions at the next upkeep, so the toast offers Undo; a longer
    // one deletes nothing, and the card's recount says it.
    #expect(mayDeleteSooner(from: BackupSettings(), to: BackupSettings(history: .oneYear)))
    #expect(
      mayDeleteSooner(
        from: BackupSettings(history: .oneYear), to: BackupSettings(history: .thirtyDays)))
    #expect(
      !mayDeleteSooner(from: BackupSettings(history: .thirtyDays), to: BackupSettings()))
    #expect(!mayDeleteSooner(from: BackupSettings(), to: BackupSettings()))
  }
}

@Suite struct BackupCardLeftOut {
  private let everywhere =
    "Left out everywhere: caches, what macOS keeps out of Time Machine, Finder's .DS_Store files, macOS system folders, and what a build makes again (node_modules, .venv, .next, .turbo, .terraform, __pycache__)."
  private let library = "Library isn't backed up: it holds apps' own files and settings."
  private let cache = ".cache isn't backed up: tools make it again."
  private let photos =
    "Photos library isn't backed up: DirBuff can't read it without Full Disk Access."

  @Test func homeListsItsLibraryBinCacheAndMediaLibrariesInTheSystemsWordForTheBin() {
    #expect(
      backupLeftOut(folder: home, home: home, binName: "Bin") == [
        library, "The Bin isn't backed up: it holds deleted items.", cache,
        "Photos, Music and TV libraries aren't backed up: DirBuff can't read them without Full Disk Access.",
        everywhere,
      ])
    #expect(
      backupLeftOut(folder: home, home: home, binName: "Trash")[1]
        == "The Trash isn't backed up: it holds deleted items.")
  }

  @Test func onlyAFolderHoldingAMediaLibraryNamesIt() {
    #expect(
      backupLeftOut(folder: "\(home)/Pictures", home: home, binName: "Bin") == [
        photos, everywhere,
      ])
    #expect(
      backupLeftOut(folder: "\(home)/Music", home: home, binName: "Bin") == [
        "Music library isn't backed up: DirBuff can't read it without Full Disk Access.",
        everywhere,
      ])
    #expect(
      backupLeftOut(folder: "\(home)/Movies", home: home, binName: "Bin") == [
        "TV library isn't backed up: DirBuff can't read it without Full Disk Access.", everywhere,
      ])
    // A sibling sharing the name's start doesn't hold it.
    #expect(backupLeftOut(folder: "\(home)/Pictures2", home: home, binName: "Bin") == [everywhere])
    #expect(backupLeftOut(folder: "\(home)/Documents", home: home, binName: "Bin") == [everywhere])
    // Library itself, backed up on purpose, isn't left out of itself.
    #expect(backupLeftOut(folder: "\(home)/Library", home: home, binName: "Bin") == [everywhere])
  }
}

@Suite struct ChoosingFilesToLeaveOut {
  private func detail(path: String, problem: FolderProblem?) throws -> BackupCardDetail {
    let folder = Folder(id: 1, bookmark: Data(), path: path, createdAt: now)
    let wear = Wear(
      folderID: 1, settings: BackupSettings(), isPausedByLicence: false, lastRunAt: now)
    let report = FolderReport(
      folder: folder,
      location: problem.map { .failure($0) } ?? .success(URL(fileURLWithPath: path)),
      buffs: [
        .backup(wear, problem == nil ? .success(BackupStatus(lastRunAt: now)) : nil)
      ])
    let shelf = MainState(
      reports: [report], licence: .licensed, now: now, calendar: calendar, binName: "Bin",
      home: home, startupVolumeName: "Macintosh HD")
    let page = try #require(
      FolderPageState(
        folderID: 1, reports: [report], shelf: shelf, now: now, calendar: calendar,
        binName: "Bin", home: home))
    return try #require(page.cards.first?.backup)
  }

  @Test func opensOnlyWhileTheFolderCanBeReached() throws {
    #expect(try detail(path: "\(home)/Documents", problem: nil).chooseFilesDisabledReason == nil)
    #expect(
      try detail(path: "\(home)/Documents", problem: .missing).chooseFilesDisabledReason
        == "DirBuff can't find this folder.")
    #expect(
      try detail(path: "/Volumes/T7 Shuttle/Exports", problem: .unreachable)
        .chooseFilesDisabledReason == "T7 Shuttle isn't connected.")
    #expect(
      try detail(path: "\(home)/Documents", problem: .noAccess).chooseFilesDisabledReason
        == "DirBuff doesn't have access to this folder.")
  }
}

@Suite struct LeaveOutByName {
  private let sheet = LeaveOutNameSheetState(
    folderID: 1, folderName: "Projects", folderPath: "\(home)/Projects",
    existingLeftOut: [.path("build"), .name("target")])

  @Test func saysNothingUntilSomethingIsTyped() {
    for name in ["", "   "] {
      #expect(sheet.footnote(for: name, isEdited: true) == nil)
      #expect(!sheet.canSubmit(name))
    }
  }

  @Test func rejectsWhatResticWouldReadAsAnotherNameOrAPath() {
    let rejected = [
      "target\nbuild": "Enter one name at a time.",
      " target": "No space at the start or the end.",
      "target ": "No space at the start or the end.",
      "a/b": "Names can't include /. Use Choose Files or Folders… instead.",
      ".": "“.” and “..” can't be left out.",
      "..": "“.” and “..” can't be left out.",
    ]
    for (name, problem) in rejected {
      #expect(LeaveOutNameSheetState.problem(for: name, existing: []) == problem)
      #expect(!sheet.canSubmit(name))
    }
  }

  @Test func rejectsANameAlreadyLeftOutButNotAPathOfThatName() {
    #expect(sheet.footnote(for: "target", isEdited: true) == "Already left out.")
    #expect(sheet.footnote(for: "node_modules", isEdited: true) == "Already left out by default.")
    // "build" is left out as one path, not everywhere, so the name still adds something.
    #expect(sheet.canSubmit("build"))
    #expect(sheet.canSubmit(".gradle"))
  }

  @Test func savesOneNameAtATime() {
    var saving = sheet
    saving.isSaving = true
    #expect(!saving.canSubmit(".gradle"))
  }

  @Test func aFailureShowsUntilTheNameIsEdited() {
    var failed = sheet
    failed.failure = "Google Drive can't be reached."
    #expect(failed.footnote(for: ".gradle", isEdited: false) == "Google Drive can't be reached.")
    #expect(failed.footnote(for: ".gradle", isEdited: true) == nil)
    #expect(failed.footnote(for: "a/b", isEdited: true)?.hasPrefix("Names can't include /") == true)
  }
}

@Suite struct LeftOutListFolding {
  private func items(_ names: [String]) -> [LeftOutItem] {
    names.map { LeftOutItem(.path($0)) }
  }

  @Test func foldsOnlyWhenItHidesTwoOrMore() {
    #expect(BackupCardSections.hiddenUserLeftOutCount(6, isShowingAll: false) == 0)
    #expect(BackupCardSections.hiddenUserLeftOutCount(7, isShowingAll: false) == 2)
    #expect(BackupCardSections.hiddenUserLeftOutCount(12, isShowingAll: false) == 7)
    #expect(BackupCardSections.hiddenUserLeftOutCount(12, isShowingAll: true) == 0)
  }

  @Test func opensWhenWhatWasJustLeftOutWouldBeHidden() {
    let six = items(["a", "b", "c", "d", "e", "f"])
    #expect(
      BackupCardSections.isShowingAllUserLeftOut(
        after: six, six + items(["z"]), wasShowingAll: false))
    // Sorted in among the first five, it's seen without opening.
    #expect(
      !BackupCardSections.isShowingAllUserLeftOut(
        after: six, items(["0"]) + six, wasShowingAll: false))
  }

  @Test func closesOnceShortAndStaysOpenOtherwise() {
    let eight = items(["a", "b", "c", "d", "e", "f", "g", "h"])
    #expect(
      !BackupCardSections.isShowingAllUserLeftOut(
        after: eight, Array(eight.prefix(6)), wasShowingAll: true))
    #expect(
      BackupCardSections.isShowingAllUserLeftOut(
        after: eight, Array(eight.prefix(7)), wasShowingAll: true))
  }
}
