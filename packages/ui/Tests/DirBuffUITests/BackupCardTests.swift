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
    let sheet = BackupPasswordSheetState(mode: .set, isSaving: true)
      .afterFailure("Google Drive can't be reached.", isNewPasswordKept: true)
    #expect(sheet.isFinishing)
    #expect(!sheet.isSaving)
    #expect(sheet.failure == nil)
  }

  @Test func aFailureBeforeItSaysWhy() {
    let sheet = BackupPasswordSheetState(mode: .set, isSaving: true)
      .afterFailure("Google Drive can't be reached.", isNewPasswordKept: false)
    #expect(!sheet.isFinishing)
    #expect(sheet.failure == "Google Drive can't be reached.")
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
