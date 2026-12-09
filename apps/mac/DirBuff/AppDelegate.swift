import AppKit

/// Owns the app's model and windows from launch, so the Finder extension's `dirbuff://` URL opens
/// a window even when none is open yet.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  let appModel: AppModel
  let updates: Updates
  /// Kept up to date for the Finder extension from launch, whether or not a window opens.
  private let volumeTopFolders = VolumeTopFolders()
  lazy var windows = WindowCoordinator(appModel: appModel, updates: updates)
  private lazy var statusItem = StatusItem(appModel: appModel, windows: windows)

  override init() {
    let appModel = AppModel()
    self.appModel = appModel
    updates = Updates(
      licence: { appModel.licenceRecord }, checkLicence: { await appModel.checkLicenceNow() },
      postponeRelaunch: { appModel.prepareForUpdate(then: $0) },
      updateDidEnd: { appModel.abortUpdateShutdown() })
    super.init()
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    setUpNotifications()
  }

  /// Opened by the user, DirBuff shows its window, and the welcome over it the first time;
  /// started by macOS at login, it stays in the menu bar.
  func applicationDidFinishLaunching(_ notification: Notification) {
    statusItem.start()
    guard !isLoginLaunch else { return }
    windows.openMain()
    windows.openWelcomeIfNew()
  }

  /// Opening DirBuff again while it runs, from Finder or Spotlight, brings its window back.
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    windows.openMain()
    return false
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    handleFinder(urls: urls)
  }

  /// macOS marks the open-application event of a login launch, `SMAppService`'s included.
  private var isLoginLaunch: Bool {
    guard let event = NSAppleEventManager.shared().currentAppleEvent,
      event.eventID == kAEOpenApplication
    else { return false }
    return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
      == keyAELaunchedAsLogInItem
  }
}
