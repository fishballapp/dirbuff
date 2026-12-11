import AppKit
import DirBuffUI
import Foundation
import SwiftUI

extension MainContainerView {
  /// What is cleared next from a folder.
  @ViewBuilder
  func filesPage(_ id: Int64, state: MainState, now: Date) -> some View {
    if let folder = state.folders.first(where: { $0.id == id }) {
      FolderFilesPage(
        folder: folder,
        folderState: state.shelfFolders.first { $0.id == id },
        now: now,
        isPaused: !state.mayClean,
        onShowInFinder: appModel.showInFinder,
        onFix: { appModel.perform($0, on: id) },
        onShowHistory: { windowState.navigation.open(.folderHistory(id)) }
      )
    }
  }

  /// Show Files: what the last backup of a folder couldn't read, each with Leave Out.
  @ViewBuilder
  func unreadFilesPage(_ id: Int64) -> some View {
    if let folder = appModel.folder(id: id) {
      UnreadFilesPage(
        state: appModel.unreadFiles(folderID: id),
        folderName: URL(fileURLWithPath: folder.path).lastPathComponent,
        folderPath: folder.path,
        onLeaveOut: { file in Task { await appModel.leaveOut(file, folderID: id) } },
        onShowInFinder: appModel.showInFinder,
        onBrowseBackup: { windowState.navigation.open(.backup(id)) }
      )
    }
  }

  /// What's Left Out…: what a Backup folder's backups leave out, with Leave Out and Bring Back.
  @ViewBuilder
  func leftOutPage(_ id: Int64) -> some View {
    if let folder = appModel.folder(id: id) {
      LeftOutPageHost(
        appModel: appModel,
        folderID: id,
        folderName: URL(fileURLWithPath: folder.path).lastPathComponent,
        folderPath: folder.path,
        onBrowseBackup: { windowState.navigation.open(.backup(id)) }
      )
    }
  }
}

/// What's Left Out… with its Finder checks off the main actor: the paths it would show in Finder
/// are checked once each time they change, never on a redraw (the window's timeline redraws every
/// second before a clean-up), and the page is built from the answers. Until the first answers
/// come, rows show without Finder buttons.
private struct LeftOutPageHost: View {
  let appModel: AppModel
  let folderID: Int64
  let folderName: String
  let folderPath: String
  let onBrowseBackup: () -> Void
  @State private var existingPaths: Set<String> = []

  var body: some View {
    let id = folderID
    let candidates = appModel.leftOutPathsToCheck(folderID: id)
    LeftOutPage(
      state: appModel.leftOut(folderID: id, existingPaths: existingPaths),
      folderName: folderName,
      folderPath: folderPath,
      onChooseFilesToLeaveOut: {
        Task { await appModel.chooseFilesToLeaveOut(folderID: id, window: NSApp.keyWindow) }
      },
      onLeaveOutByName: { appModel.askToLeaveOutByName(folderID: id) },
      onBringBack: { item in Task { await appModel.bringBack(item, folderID: id) } },
      onShowInFinder: appModel.showInFinder,
      onBrowseBackup: onBrowseBackup
    )
    .task(id: candidates) {
      let found = await Task.detached(priority: .userInitiated) {
        candidates.filter(LeftOutPageState.pathExists)
      }.value
      guard !Task.isCancelled else { return }
      existingPaths = found
    }
  }
}
