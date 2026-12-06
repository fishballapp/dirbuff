import DirBuffCore
import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

private func folder(_ id: Int64, _ name: String, _ state: BuffState) -> FolderState {
  FolderState(
    id: id, name: name, path: "\(home)/\(name)", location: "~/\(name)", mark: state.mark,
    buffs: [
      BuffRow(
        buff: .temporary, state: state, status: "12 items to clear tomorrow · 1.3 GB",
        setting: "Older than 14 days, to the Bin")
    ])
}

private let fix = Fix.giveAccess

private func popover(_ folders: [FolderState], licence: Licence = .licensed) -> PopoverState {
  PopoverState(folders: folders, licence: licence, now: now, calendar: calendar)
}

// The fixtures' `now` is 08:00, so the next clean-up is at 09:00, an hour away.

@Suite struct PopoverCallouts {
  @Test func showsOneCalloutPerFolderThatNeedsYou() {
    let state = popover([
      folder(1, "Projects", .needsYou(fix)), folder(2, "Scratch", .atRest),
      folder(3, "Exports", .needsYou(fix)),
    ])
    #expect(state.needsYou.map(\.id) == [1, 3])
    #expect(state.needsYou.map(\.folderName) == ["Projects", "Exports"])
    #expect(state.needsYou.first?.fix == .giveAccess)
  }
}

@Suite struct PopoverSchedule {
  /// A folder at rest whose last clean-up ran `ago` seconds before `now`, or one that wears
  /// nothing.
  private func ran(_ id: Int64, ago: TimeInterval, isWearing: Bool = true) -> FolderReport {
    FolderReport(
      folder: Folder(
        id: id, bookmark: Data(), path: "\(home)/Folder\(id)",
        createdAt: now.addingTimeInterval(-30 * oneDay)),
      location: .failure(.unreachable),
      buffs: isWearing
        ? [
          .temporary(
            Wear(
              folderID: id, settings: TemporarySettings(), isPausedByLicence: false,
              lastRunAt: now.addingTimeInterval(-ago)), nil)
        ] : [])
  }

  private func calm(
    _ folders: [FolderState] = [folder(1, "Downloads", .atRest)], reports: [FolderReport]
  ) -> PopoverState {
    PopoverState(
      folders: folders, scheduleLines: scheduleLines(reports, now: now, calendar: calendar),
      licence: .licensed, now: now, calendar: calendar)
  }

  @Test func usesTheNewestRunAcrossFolders() {
    let state = calm(
      [folder(1, "Downloads", .atRest), folder(2, "Scratch", .atRest)],
      reports: [ran(1, ago: 2 * 3_600), ran(2, ago: 10 * 60)])
    #expect(state.subheadline == "Last clean-up 10 min ago · next in 1 hr")
  }

  @Test func leavesOutAFolderThatWearsNoBuff() {
    // Folder 2 has a report but wears no buff.
    let state = calm(
      [folder(1, "Downloads", .atRest)],
      reports: [ran(1, ago: 2 * 3_600), ran(2, ago: 60, isWearing: false)])
    #expect(state.subheadline == "Last clean-up 2 hr ago · next in 1 hr")
  }
}

@Suite struct PopoverRunSection {
  private func progress(
    _ folderID: Int64 = 1, done: Int = 3, total: Int = 12, current: String? = "zoom_bundle.zip"
  ) -> RunProgress {
    RunProgress(
      folderID: folderID, itemsDone: done, itemsTotal: total, bytesDone: 400_000_000,
      bytesTotal: 1_300_000_000, current: current)
  }

  private func running(_ progress: RunProgress?) -> PopoverRun? {
    PopoverState(
      folders: [folder(1, "Downloads", .working), folder(2, "Scratch", .atRest)],
      progress: progress, licence: .licensed, now: now, calendar: calendar
    ).run
  }

  @Test func showsTheItemGoingAndHowFarTheRunHasGot() {
    let run = running(progress())
    #expect(run?.folderName == "Downloads")
    #expect(run?.path == "\(home)/Downloads")
    #expect(run?.current == "zoom_bundle.zip")
    #expect(run?.counts == "3 of 12 items · 1.3 GB")
    #expect(run?.fraction == 0.25)
  }

  @Test func ignoresAReportForAFolderThatIsntClearing() {
    let run = running(progress(2))
    #expect(run?.folderName == "Downloads")
    #expect(run?.counts == nil)
  }

  @Test func leavesTheBarEmptyForARunWithNothingToClear() {
    let run = running(progress(done: 0, total: 0, current: nil))
    #expect(run?.fraction == 0)
    #expect(run?.counts?.hasPrefix("0 of 0 items ·") == true)
  }

  @Test func yieldsToAFolderThatNeedsYou() {
    let state = popover([folder(1, "Projects", .needsYou(fix)), folder(2, "Downloads", .working)])
    #expect(state.run == nil)
  }
}

@Suite struct PopoverGlyph {
  @Test func showsTheMostUrgentStateAcrossFolders() {
    #expect(popover([folder(1, "Downloads", .atRest)]).glyph == .atRest)
    #expect(popover([folder(1, "Downloads", .working), folder(2, "A", .atRest)]).glyph == .working)
    #expect(
      popover([folder(1, "Downloads", .working), folder(2, "Projects", .needsYou(fix))]).glyph
        == .needsYou)
  }

  @Test func leavesAPausedFolderAtRest() {
    #expect(
      popover([folder(1, "Exports", .paused(.driveUnplugged("T7"))), folder(2, "A", .atRest)]).glyph
        == .atRest)
    #expect(
      popover([folder(1, "Exports", .paused(.driveUnplugged("T7"))), folder(2, "A", .working)])
        .glyph == .working)
  }

  @Test func isTheNeedsYouGlyphOnceCleaningHasStopped() {
    #expect(popover([], licence: .trialEnded).glyph == .needsYou)
    #expect(
      popover([folder(1, "Downloads", .paused(.licence(.buy)))], licence: .paused).glyph
        == .needsYou)
  }
}
