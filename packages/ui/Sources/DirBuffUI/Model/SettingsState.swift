import DirBuffCore
import Foundation

/// Value type describing the state for DirBuff Settings.
public struct SettingsState: Sendable, Equatable {
  public var openAtLogin: Bool
  public var openAtLoginRequiresApproval: Bool
  public var showInMenuBar: Bool
  public var isCLIAccessEnabled: Bool
  public var shouldGetDevBuilds: Bool
  /// The version and build running, as `0.1.3 (2126)`.
  public var version: String
  public var canCheckForUpdates: Bool
  public var licence: Licence
  public var licenceKey: String?
  /// Settings › Backup.
  public var backup: BackupAccountSettings

  /// What the Licence section says and offers, priced in the reader's likely currency.
  public var licenceSettings: LicenceSettings {
    licence.settings(key: licenceKey, price: Pricing.yearly())
  }

  public init(
    openAtLogin: Bool = false,
    openAtLoginRequiresApproval: Bool = false,
    showInMenuBar: Bool = true,
    isCLIAccessEnabled: Bool = false,
    shouldGetDevBuilds: Bool = false,
    version: String,
    canCheckForUpdates: Bool = true,
    licence: Licence,
    licenceKey: String? = nil,
    backup: BackupAccountSettings = BackupAccountSettings(isSignedIn: false)
  ) {
    self.openAtLogin = openAtLogin
    self.openAtLoginRequiresApproval = openAtLoginRequiresApproval
    self.showInMenuBar = showInMenuBar
    self.isCLIAccessEnabled = isCLIAccessEnabled
    self.shouldGetDevBuilds = shouldGetDevBuilds
    self.version = version
    self.canCheckForUpdates = canCheckForUpdates
    self.licence = licence
    self.licenceKey = licenceKey
    self.backup = backup
  }
}
