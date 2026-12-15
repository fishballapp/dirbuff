import DirBuffKit
import DirBuffUI
import SwiftUI

struct SettingsContainerView: View {
  var appModel: AppModel
  @ObservedObject var updates: Updates
  var coordinator: WindowCoordinator
  @AppStorage(AppModel.showInMenuBarKey) private var showInMenuBar = true
  @AppStorage(AppModel.allowCommandLineAccessKey) private var allowCommandLineAccess = false
  @AppStorage(Updates.getsDevBuildsKey) private var getsDevBuilds = false
  /// Protect with a Password… or Change Password…, while it's open.
  @State private var passwordSheet: BackupPasswordSheetState?

  var body: some View {
    SettingsView(
      state: SettingsState(
        openAtLogin: appModel.isLoginItemEnabled,
        openAtLoginRequiresApproval: appModel.loginItemNeedsApproval,
        showInMenuBar: showInMenuBar,
        isCLIAccessEnabled: allowCommandLineAccess,
        shouldGetDevBuilds: getsDevBuilds,
        version: BuildInfo.version,
        canCheckForUpdates: updates.canCheck,
        licence: appModel.licence,
        licenceKey: appModel.licenceRecord.key,
        backup: BackupAccountSettings(
          isSignedIn: appModel.isSignedInToGoogle, account: appModel.googleAccount,
          isPasswordProtected: appModel.isBackupPasswordProtected,
          passwordRemoval: appModel.passwordRemovalProgress)),
      onToggleOpenAtLogin: appModel.setOpenAtLogin,
      onToggleShowInMenuBar: { showInMenuBar = $0 },
      onToggleCLIAccess: { isOn in
        allowCommandLineAccess = isOn
        if !isOn { appModel.onCLIAccessRevoked() }
      },
      onToggleGetDevBuilds: { isOn in
        getsDevBuilds = isOn
        if isOn { updates.checkInBackground() }
      },
      onCheckForUpdates: updates.check,
      onOpenLoginItemsSettings: appModel.openLoginItemsSettings,
      onOpenSetup: coordinator.openWelcome,
      onLicenceAction: perform,
      onBackupAction: perform
    )
    .sheet(item: $passwordSheet) { sheet in
      BackupPasswordSheet(
        state: sheet,
        onSave: save,
        onCancel: cancelPasswordSheet)
    }
  }

  private func perform(_ action: BackupAccountSettings.Action) {
    switch action {
    case .signIn:
      coordinator.openMain(at: nil)
      appModel.askToSignIn(.settings)
    case .signOut: Task { await appModel.signOutOfGoogle() }
    case .setPassword: passwordSheet = BackupPasswordSheetState(mode: .set)
    case .changePassword: passwordSheet = BackupPasswordSheetState(mode: .change)
    case .removePassword: Task { await appModel.removeBackupPassword() }
    case .cancelPasswordRemoval: appModel.cancelBackupPasswordRemoval()
    case .restoreFromDrive:
      coordinator.openMain(at: nil)
      appModel.askToRestoreFromDrive()
    }
  }

  /// Changes the backup's key, keeping the sheet open with why if it couldn't.
  /// One change at a time: a second click while one runs does nothing.
  private func save(_ password: String) {
    guard passwordSheet?.isSaving == false else { return }
    passwordSheet?.failure = nil
    // Saving from this click on; the change says at once whether it waits.
    passwordSheet?.progress = .changingKey
    Task {
      let result = await appModel.setBackupPassword(password) { passwordSheet?.progress = $0 }
      guard let sheet = passwordSheet else { return }
      switch result {
      case .saved, .cancelled:
        passwordSheet = nil
      case .failed(let failure):
        passwordSheet = sheet.afterFailure(
          failure, isNewPasswordKept: appModel.keychainHoldsBackupPassword(password))
      }
    }
  }

  /// Cancel and Done: closes the sheet, or drops a change still waiting its turn.
  private func cancelPasswordSheet() {
    guard let sheet = passwordSheet else { return }
    guard sheet.isSaving, !sheet.isFinishing else {
      passwordSheet = nil
      return
    }
    guard sheet.canCancel else { return }
    passwordSheet?.progress = .cancelling
    appModel.cancelBackupPasswordChange()
  }

  private func perform(_ action: LicenceSettings.Action) {
    switch action {
    case .buy, .renew: appModel.openCheckout()
    case .checkNow: Task { await appModel.checkLicenceNow() }
    case .enterKey: coordinator.openKeyEntry()
    case .deactivate: Task { await appModel.deactivate() }
    case .manageSubscription: appModel.openCustomerPortal()
    }
  }
}
