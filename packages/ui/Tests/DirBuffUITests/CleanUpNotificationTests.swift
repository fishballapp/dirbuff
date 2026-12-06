import DirBuffCore
import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

private let gigabytes: Int64 = 2_300_000_000

private func entry(
  _ id: Int64,
  _ disposal: Disposal = .bin,
  size: Int64 = gigabytes,
  undone: Bool = false,
  runID: Int64? = 42
) -> JournalEntry {
  JournalEntry(
    id: id,
    runID: runID,
    folderID: 1,
    disposal: disposal,
    name: "item\(id)",
    binnedPath: disposal == .bin ? "\(home)/.Trash/item\(id)" : nil,
    size: size,
    reasons: [.age],
    performedAt: now,
    undoneAt: undone ? now : nil
  )
}

private func notification(
  _ folders: [CleanUpFolder],
  binName: String = "Bin"
) -> CleanUpNotification? {
  CleanUpNotification(folders: folders, binName: binName)
}

@Suite struct CleanUpWording {
  @Test func nothingMovedMeansNoNotification() {
    #expect(notification([]) == nil)
    #expect(notification([CleanUpFolder(path: "\(home)/Downloads", entries: [])]) == nil)
  }
}

@Suite struct CleanUpPutBack {
  @Test func offeredWhenSomethingWentToTheBin() {
    let note = notification([
      CleanUpFolder(path: "\(home)/Downloads", entries: [entry(7), entry(8)])
    ])
    #expect(note?.canPutBack == true)
    #expect(note?.putBackEntryIDs == [7, 8])
    #expect(note?.actions == [.putBack, .show])
    #expect(note?.actions.map(\.title) == ["Put Back", "Show"])
    #expect(note?.category == .withPutBack)
  }

  @Test func notOfferedWhenEverythingWasDeleted() {
    let note = notification([
      CleanUpFolder(path: "\(home)/Scratch", entries: [entry(7, .delete), entry(8, .delete)])
    ])
    #expect(note?.canPutBack == false)
    #expect(note?.putBackEntryIDs == [])
    #expect(note?.actions == [.show])
    #expect(note?.category == .showOnly)
  }

  @Test func putBackCoversOnlyWhatWentToTheBin() {
    let note = notification([
      CleanUpFolder(
        path: "\(home)/Downloads",
        entries: [entry(1), entry(2, .delete), entry(3)]
      )
    ])
    #expect(note?.putBackEntryIDs == [1, 3])
  }

  @Test func skipsEntriesAlreadyPutBack() {
    let note = notification([
      CleanUpFolder(path: "\(home)/Downloads", entries: [entry(1, undone: true), entry(2)])
    ])
    #expect(note?.putBackEntryIDs == [2])
  }

  @Test func roundTripsUserInfoThroughNSNumberBridging() {
    let note = notification([
      CleanUpFolder(path: "\(home)/Scratch", entries: [entry(10), entry(20)])
    ])
    guard let userInfo = note?.userInfo else {
      Issue.record("Expected notification userInfo")
      return
    }
    #expect(CleanUpNotification.runID(from: userInfo) == 42)
    #expect(CleanUpNotification.putBackEntryIDs(from: userInfo) == [10, 20])

    let bridged: [AnyHashable: Any] = [
      "runID": NSNumber(value: 42),
      "putBackEntryIDs": [NSNumber(value: 10), NSNumber(value: 20)],
    ]
    #expect(CleanUpNotification.runID(from: bridged) == 42)
    #expect(CleanUpNotification.putBackEntryIDs(from: bridged) == [10, 20])
  }
}
