import DirBuffCore
import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

private func page(
  _ reports: [FolderReport], id: Int64 = 1, licence: Licence = .licensed,
  working: Set<Int64> = [], progress: RunProgress? = nil
) -> FolderPageState? {
  let shelf = MainState(
    reports: reports, licence: licence, working: working, progress: progress, now: now,
    calendar: calendar, binName: "Bin", home: home, startupVolumeName: "Macintosh HD",
    protectedPaths: [])
  return FolderPageState(
    folderID: id, reports: reports, shelf: shelf, progress: progress, now: now,
    calendar: calendar, binName: "Bin", home: home)
}

private func card(_ report: FolderReport, working: Bool = false) -> BuffCard? {
  page(
    [report], working: working ? [1] : [],
    progress: working
      ? RunProgress(
        folderID: 1, itemsDone: 3, itemsTotal: 12, bytesDone: 0, bytesTotal: 1_300,
        current: "a.zip") : nil)?.cards.first
}

// The fixtures' `now` is Thu 15 Oct, 08:00, so the next clean-up is at 09:00.

@Suite struct FolderPageHead {
  @Test func offersOnlyTheBuffsTheFolderDoesntWear() {
    let state = page([report(1)])
    #expect(state?.addBuffItems.contains { $0.buff == .temporary } == false)
    #expect(state?.canAddBuff == true)
    #expect(page([report(1)], licence: .trialEnded)?.canAddBuff == false)
  }
}

@Suite struct TemporaryCardSummary {
  @Test func gaugesTheFolderAgainstItsSizeAndNamesItInTheSentence() {
    let card = card(
      report(
        1, TemporarySettings(rule: .size, sizeLimit: 100_000), items: [item("a", size: 47_000)])
    )
    #expect(card?.headline == FolderSentence("Nothing to clear yet"))
    #expect(card?.detail?.pill == .before)
    #expect(card?.detail?.text.hasPrefix("holds \(bytes(47_000)). Past \(bytes(100_000)),") == true)
    #expect(card?.gauge?.kind == .level)
    #expect(card?.gauge?.fraction == 0.47)
    #expect(card?.gauge?.figure == "47 of 100 kB")
  }

  @Test func saysAFolderOverItsSizeIsOver() {
    let card = card(
      report(
        1, TemporarySettings(rule: .size, sizeLimit: 1_000),
        items: [item("a", size: 1_500)], dueNow: [item("b", size: 500)]))
    #expect(
      card?.detail?.text.hasPrefix("holds \(bytes(2_000)), over its \(bytes(1_000)).") == true)
    #expect(card?.gauge?.fraction == 1)
  }
}

@Suite struct TemporaryCardSetting {
  @Test(arguments: [
    (TemporarySettings(maxAgeDays: 30), TemporarySettings(maxAgeDays: 14), true),
    (TemporarySettings(maxAgeDays: 14), TemporarySettings(maxAgeDays: 30), false),
    (
      TemporarySettings(rule: .size, sizeLimit: 50_000_000_000),
      TemporarySettings(rule: .size, sizeLimit: 10_000_000_000), true
    ),
    (
      TemporarySettings(rule: .size, sizeLimit: 10_000_000_000),
      TemporarySettings(rule: .size, sizeLimit: 50_000_000_000), false
    ),
    (TemporarySettings(), TemporarySettings(rule: .emptyOnRestart), true),
    (TemporarySettings(rule: .automatic), TemporarySettings(), true),
    (TemporarySettings(), TemporarySettings(disposal: .delete), true),
    (TemporarySettings(disposal: .delete), TemporarySettings(), false),
    // The age kept while another rule is chosen isn't what clears.
    (
      TemporarySettings(rule: .emptyOnRestart, maxAgeDays: 30),
      TemporarySettings(rule: .emptyOnRestart, maxAgeDays: 14), false
    ),
  ])
  func onlyAChangeThatClearsSoonerOffersUndo(
    old: TemporarySettings, new: TemporarySettings, offersUndo: Bool
  ) {
    #expect(mayDeleteSooner(from: old, to: new) == offersUndo)
  }
}
