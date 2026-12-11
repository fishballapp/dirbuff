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
