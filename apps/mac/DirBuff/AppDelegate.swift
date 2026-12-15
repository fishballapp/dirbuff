import AppKit
import DirBuffCLICore
import DirBuffCLIService
import os

private let logger = Logger(subsystem: "app.fishball.dirbuff", category: "app")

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
  private let isBackgroundLaunch: Bool
  private let cliLock: CLIInstanceLock?
  private var cliService: CLIService?
  private var cliServer: CLISocketServer?

  override init() {
    let isBackground = CommandLine.arguments.contains("--background")
    self.isBackgroundLaunch = isBackground

    // Acquire the single-instance lock BEFORE constructing AppModel so a duplicate process can
    // never call Store.closeInterruptedRuns() or unlink a live instance's CLI socket.
    let lock: CLIInstanceLock?
    switch CLIInstanceLock.acquire() {
    case .acquired(let acquired):
      lock = acquired
    case .alreadyRunning:
      logger.info("Another DirBuff instance already holds the instance lock; exiting.")
      exit(0)
    case .unavailable(let reason):
      logger.error("Couldn't acquire DirBuff instance lock: \(reason, privacy: .public)")
      lock = nil
    }
    self.cliLock = lock

    let appModel = AppModel(isBackground: isBackground)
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
  /// started by macOS at login or via `dirbuff app start` (`--background`), it stays in the menu bar.
  func applicationDidFinishLaunching(_ notification: Notification) {
    statusItem.start()
    startCLIServer()
    guard !isLoginLaunch, !isBackgroundLaunch else { return }
    windows.openMain()
    windows.openWelcomeIfNew()
  }

  func applicationWillTerminate(_ notification: Notification) {
    cliServer?.stop()
    cliServer = nil
    cliLock?.release()
  }

  /// Opening DirBuff again while it runs, from Finder or Spotlight, brings its window back.
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    windows.openMain()
    return false
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    handleFinder(urls: urls)
  }

  /// Starts the local Unix domain socket server for the bundled `dirbuff` CLI.
  /// Always binds when the instance lock is held; when "Allow command-line access" is off in
  /// Settings, every request except `access request` is rejected before parameter parsing.
  private func startCLIServer() {
    guard cliLock != nil else { return }
    do {
      let socketPath = try CLISocketPath.resolve()
      let host = AppCLIHost(appModel: appModel, windows: windows, updates: updates)
      let service = CLIService(host: host)
      let server = try CLISocketServer(path: socketPath) { request in
        await service.handle(request)
      }
      self.cliService = service
      self.cliServer = server
      appModel.onCLIAccessRevoked = {
        Task { await service.cancelAllJobs() }
      }
      logger.info("CLI IPC socket listening at \(socketPath, privacy: .public)")
    } catch {
      logger.error("Couldn't start CLI IPC server: \(error.localizedDescription, privacy: .public)")
    }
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
