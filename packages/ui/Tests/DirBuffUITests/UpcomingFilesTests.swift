import DirBuffCore
import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

private func preview(
  _ settings: TemporarySettings = TemporarySettings(),
  items: [Item] = [],
  dueNow: [Item] = [],
  upcoming: [(Item, TimeInterval)] = []
) -> FolderPreview {
  guard let status = report(1, items: items, dueNow: dueNow, upcoming: upcoming).temporaryStatus
  else {
    preconditionFailure("report(1) is readable")
  }
  return FolderPreview(status, settings: settings, now: now, calendar: calendar, binName: "Bin")
}

/// A time of day as the app writes it, whatever the Mac's clock style.
private func clock(_ date: Date) -> String {
  date.formatted(
    Date.FormatStyle(
      date: .omitted, time: .shortened, calendar: calendar, timeZone: calendar.timeZone))
}

/// A day as the app writes it, whatever the Mac's language: "Sat 17 Oct" in UK English.
private func dayAndDate(_ date: Date) -> String {
  date.formatted(dateStyle.weekday(.abbreviated).day().month(.abbreviated))
}

private let dateStyle = Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)

// The fixtures' `now` is Thu 08:00, so the next clean-up is at 09:00, an hour away.

@Suite struct UpcomingFiles {
  @Test func groupsTheNextCleanUpTheNextDayAndLater() {
    let groups = preview(
      dueNow: [item("a"), item("b")],
      upcoming: [(item("c"), 2 * oneDay), (item("d"), 2 * oneDay), (item("e"), 9 * oneDay)]
    ).files
    #expect(groups.map(\.kind) == [.nextCleanUp, .nextDay, .later])
    #expect(
      groups.map(\.title) == [
        "Today, \(clock(now.addingTimeInterval(3_600)))", dayAndDate(now + 2 * oneDay), "Later",
      ])
    #expect(groups.map { $0.files.map(\.name) } == [["a", "b"], ["c", "d"], ["e"]])
  }

  @Test func listsEveryFileOfAGroupInNameOrder() {
    let files = preview(dueNow: [item("c"), item("a"), item("b")]).files[0].files
    #expect(files.map(\.name) == ["a", "b", "c"])
  }

  @Test func listsAFileAlreadyDueOnlyAtTheNextCleanUp() {
    let due = item("due")
    let groups = preview(
      TemporarySettings(rule: .emptyOnRestart),
      items: [due, item("kept")],
      dueNow: [due]
    ).files
    #expect(groups.map(\.kind) == [.nextCleanUp, .restart])
    #expect(groups.map { $0.files.map(\.name) } == [["due"], ["kept"]])
  }

  @Test func leavesOutWhatNoDateOrRuleReaches() {
    let undated = Item(url: URL(fileURLWithPath: "\(home)/F/undated"), freshness: nil, size: 1)
    #expect(preview(TemporarySettings(rule: .emptyOnRestart), items: [undated]).files.isEmpty)
    #expect(preview(items: [item("kept")]).files.isEmpty)
  }
}

@Suite struct FilesSearch {
  private let groups = preview(
    dueNow: [item("Report.pdf"), item("photo.png")],
    upcoming: [(item("report-2.pdf"), 2 * oneDay), (item("zip.zip"), 9 * oneDay)]
  ).files

  @Test func keepsTheFilesWhoseNameHasTheText() {
    let matches = groups.matching("report")
    #expect(matches.map(\.kind) == [.nextCleanUp, .nextDay])
    #expect(matches.map { $0.files.map(\.name) } == [["Report.pdf"], ["report-2.pdf"]])
  }
}

@Suite struct FilesEmptinessReasons {
  private func folder(_ report: FolderReport, isPaused: Bool = false) -> FilesEmptiness? {
    MainState(
      reports: [report], licence: .licensed, now: now, calendar: calendar, binName: "Bin",
      home: home, startupVolumeName: "Macintosh HD"
    ).folders[0].filesEmptiness(isPaused: isPaused)
  }

  @Test func isNilWhileSomethingClearsNext() {
    #expect(folder(report(1, dueNow: [item("a")])) == nil)
  }

  @Test func saysCleaningIsPausedBeforeAnythingElse() {
    #expect(folder(report(1, problem: .unreachable), isPaused: true) == .isPaused)
  }
}

@Suite struct FilesProblems {
  private func problem(_ report: FolderReport, licence: Licence = .licensed) -> FilesProblem? {
    FolderState.all([report], licence: licence, now: now, calendar: calendar, home: home)
      .first.flatMap { FilesProblem($0, now: now) }
  }

  @Test func leavesAPausedLicenceToTheFilesPage() {
    #expect(problem(report(1, problem: .noAccess), licence: .trialEnded) == nil)
  }
}
