import DirBuffCore
import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

private func page(_ reports: [FolderReport], licence: Licence = .licensed) -> BuffsPageState {
  MainState(
    reports: reports, licence: licence, now: now, calendar: calendar, binName: "Bin", home: home,
    startupVolumeName: "Macintosh HD"
  ).buffsPage(binName: "Bin")
}

private let reports = [
  report(1, name: "Screenshots"),
  report(2, name: "Downloads"),
  report(3, name: "Scratch", wearsTemporary: false),
  report(4, name: "Library", wearsTemporary: false),
]

@Suite struct BuffsPageCards {
  @Test func offersTheFoldersThatDontWearIt() throws {
    let temporary = try #require(page(reports).cards.first)
    #expect(
      temporary.targets == [
        AddToFolderItem(
          folderID: 4, title: "Library", isEnabled: false,
          subtitle: "Library is protected. DirBuff never clears it."),
        AddToFolderItem(folderID: 3, title: "Scratch", isEnabled: true, subtitle: nil),
      ])
    #expect(temporary.canAdd)
  }

  @Test func offersBackupToProtectedFoldersToo() throws {
    let backup = try #require(page(reports).cards.first { $0.buff == .backup })
    #expect(backup.canAdd)
    #expect(!backup.targets.contains { !$0.isEnabled })
    #expect(backup.targets.map(\.title) == ["Downloads", "Library", "Scratch", "Screenshots"])
  }

  @Test func addsNothingSoonOrWhileEveryBuffIsPaused() {
    #expect(page(reports).cards.dropFirst(2).allSatisfy { !$0.canAdd })
    #expect(page(reports, licence: .trialEnded).cards.allSatisfy { !$0.canAdd })
  }
}
