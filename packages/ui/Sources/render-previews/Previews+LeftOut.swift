import DirBuffCore
import DirBuffKit
import DirBuffUI
import SwiftUI

/// What's Left Out…: Home with what its user and its last backup left out, Documents before its
/// first backup, and a folder on a drive that isn't connected.
@MainActor
func leftOutPreviews() -> [Preview] {
  let tall = CGSize(width: 1240, height: 1100)
  let full = CGSize(width: 1240, height: 800)

  /// The page pushed over `report`'s folder; every path the page asks about is on disk.
  func window(
    _ report: FolderReport, home: String = Samples.home,
    toggled: Set<LeftOutGroup.Kind> = [], showingAll: Set<LeftOutGroup.Kind> = []
  ) -> AnyView {
    let id = report.folder.id ?? 0
    let state = LeftOutPageState(
      report, home: home, binName: Samples.binName, pathExists: { _ in true })
    return AnyView(
      MainView(
        state: Samples.backupShelf([report]),
        navigation: .constant(MainNavigation(opening: .leftOut(id))),
        page: { _ in
          AnyView(
            LeftOutPage(
              state: state, folderName: URL(fileURLWithPath: report.folder.path).lastPathComponent,
              folderPath: report.folder.path, toggledGroups: toggled,
              groupsShowingAll: showingAll))
        }))
  }

  return [
    ("left-out-home", window(Samples.leftOutHome), tall),
    ("left-out-before-first-backup", window(Samples.leftOutBeforeFirstBackup), full),
    ("left-out-unplugged", window(Samples.leftOutUnplugged), full),
    // A long group, folded after five and opened.
    (
      "left-out-unplugged-folded",
      window(Samples.leftOutUnplugged, toggled: [.buildFolders, .timeMachine]), full
    ),
    (
      "left-out-unplugged-opened",
      window(
        Samples.leftOutUnplugged, toggled: [.buildFolders], showingAll: [.buildFolders]), tall
    ),
  ]
}

extension Samples {
  private static func walk(
    onlyInICloud: [String] = [], timeMachine: [String] = [], caches: [String] = [],
    buildFolders: [String] = [], buildFolderCount: Int? = nil
  ) -> BackupWalk {
    BackupWalk(
      walkedAt: pageMoment.addingTimeInterval(-12 * 60),
      onlyInICloud: BackupWalk.Found(totalCount: onlyInICloud.count, paths: onlyInICloud),
      timeMachine: BackupWalk.Found(totalCount: timeMachine.count, paths: timeMachine),
      caches: BackupWalk.Found(totalCount: caches.count, paths: caches),
      buildFolders: BackupWalk.Found(
        totalCount: buildFolderCount ?? buildFolders.count, paths: buildFolders))
  }

  /// Home, backed up 12 minutes ago, with what its user left out and what the walk found.
  static var leftOutHome: FolderReport {
    backupReport(
      id: 2, "sample",
      status: BackupStatus(
        lastRunAt: pageMoment, lastSuccessAt: pageMoment.addingTimeInterval(-12 * 60),
        leftOut: [
          .path("Downloads/Installers"), .path(".ollama"), .path("Movies/Renders/final-cut.mov"),
          .name("target"),
        ],
        walk: walk(
          onlyInICloud: [
            "Desktop/Scans/2019 tax return.pdf", "Documents/Thesis/Draft 3.docx",
            "Documents/Thesis/Figures.key",
          ],
          timeMachine: ["Developer/app/DerivedData", "Documents/Parallels/Windows 11.pvm"],
          caches: ["Developer/app/.gradle-cache"],
          buildFolders: [
            "Developer/app/node_modules", "Developer/site/.next", "Developer/site/node_modules",
            "Developer/tools/.venv", "Developer/tools/__pycache__", "Developer/web/.turbo",
            "Developer/web/node_modules",
          ])),
      path: home)
  }

  /// Documents, Backup just put on: the walk hasn't run.
  static var leftOutBeforeFirstBackup: FolderReport {
    backupReport(
      id: 1, "Documents",
      status: BackupStatus(lastRunAt: pageMoment, lastSuccessAt: nil))
  }

  /// Exports on a drive that isn't connected: the page shows its last backup's walk.
  static var leftOutUnplugged: FolderReport {
    let path = "/Volumes/T7 Shuttle/Exports"
    var report = backupReport(id: 3, "Exports", path: path)
    report.location = .failure(.unreachable)
    report.buffs = [
      .backup(
        Wear(
          folderID: 3, settings: BackupSettings(), isPausedByLicence: false,
          lastRunAt: pageMoment),
        .success(
          BackupStatus(
            lastRunAt: pageMoment, lastSuccessAt: pageMoment.addingTimeInterval(-2 * 86_400),
            leftOut: [.path("Proxies"), .name("Render Cache")],
            walk: walk(
              timeMachine: ["Archive/old.sparsebundle"],
              buildFolders: (1...100).map { String(format: "Client %03d/web/node_modules", $0) },
              buildFolderCount: 240))))
    ]
    return report
  }
}
