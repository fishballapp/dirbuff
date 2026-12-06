import DirBuffCore
import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

private let downloads = WelcomeFolder(name: "Downloads", path: "\(home)/Downloads")

@Suite struct WelcomeWindow {
  private let projects = WelcomeFolder(name: "Projects", path: "\(home)/Projects")

  private func state(
    _ reports: [FolderReport] = [], chosen: WelcomeFolder? = nil,
    otherFolder: WelcomeFolder? = nil, addedHere: Set<WelcomeFolder.ID> = []
  ) -> WelcomeState {
    WelcomeState(
      setup: SetupState(), licence: .trial(daysLeft: 14), folders: [downloads], reports: reports,
      chosen: chosen, otherFolder: otherFolder, addedHere: addedHere, now: now,
      calendar: calendar, binName: "Bin")
  }

  private func wearing(_ path: String, _ settings: TemporarySettings = TemporarySettings())
    -> FolderReport
  {
    report(1, path: path, settings)
  }

  @Test func dropsTheTileOnceTheFolderIsPlainAgain() {
    let plain = report(1, path: downloads.path, wearsTemporary: false)
    let state = state([plain], chosen: downloads)
    #expect(state.placement(on: downloads) == nil)
    #expect(state.chosenPlacement == nil)
    #expect(!state.isDone)
  }

  @Test func showsAFolderThatAlreadyWoreTemporaryAsDoneWithNoUndo() {
    let state = state([wearing(downloads.path)], chosen: downloads)
    let placement = state.chosenPlacement
    #expect(placement != nil)
    #expect(placement.map(state.canUndo) == false)
  }

  @Test func offersUndoOnlyForWhatThisWindowPutOn() {
    let state = state([wearing(downloads.path)], chosen: downloads, addedHere: [downloads.id])
    #expect(state.chosenPlacement.map(state.canUndo) == true)
  }

  @Test func showsAFolderOutsideTheUsualOnesInOtherFolder() {
    #expect(state([wearing(projects.path)]).otherPlacement == nil)
    #expect(
      state([wearing(projects.path)], otherFolder: projects).otherPlacement?.folder == projects)
    #expect(state([], otherFolder: projects).otherPlacement == nil)
  }
}
