import DirBuffCore
import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

private func folders(
  _ reports: [FolderReport], licence: Licence = .licensed, working: Set<Int64> = [],
  progress: RunProgress? = nil, at time: Date = now
) -> [FolderState] {
  FolderState.all(
    reports, licence: licence, working: working, progress: progress, now: time,
    calendar: calendar, binName: "Bin", home: home)
}

private func row(_ report: FolderReport, licence: Licence = .licensed, working: Bool = false)
  -> BuffRow?
{
  folders([report], licence: licence, working: working ? [1] : []).first?.buffs.first
}

// The fixtures' `now` is 08:00, so the next clean-up is at 09:00, an hour away.

@Suite struct TemporaryRow {
  @Test func needsTheUserWhenMacOSTookAwayAccess() {
    let row = row(report(1, problem: .noAccess, accessLostAt: now - 3 * oneDay - 60))
    #expect(row?.state == .needsYou(.giveAccess))
    #expect(row?.status == "macOS took away access")
    #expect(row?.setting == "Nothing cleared for 3 days")
  }

  @Test func isPausedWhileItsDriveIsntConnected() {
    let report = report(1, path: "/Volumes/T7 Shuttle/Exports", problem: .unreachable)
    #expect(row(report)?.state == .paused(.driveUnplugged("T7 Shuttle")))
    #expect(row(report)?.status == "T7 Shuttle isn't connected")
  }

  @Test func needsTheUserToLocateAMissingFolder() {
    let since = Date(timeIntervalSince1970: 1_792_664_400)  // Thu 22 Oct 2026, 10:20 UTC
    let row = row(report(1, name: "Projects", problem: .missing, missingSince: since))
    #expect(row?.state == .needsYou(.locate))
    #expect(row?.status == "Can't find" && row?.statusFolder == "Projects")
    let weekday = since.formatted(
      Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).weekday(.abbreviated))
    #expect(row?.setting.hasPrefix("Missing since \(weekday)") == true)
    #expect(
      folders([report(1, name: "Projects", problem: .missing)]).first?.location
        == "Was at ~/Projects")
  }

  @Test func isPausedOnceTheLicenceEnds() {
    let ended = row(report(1, dueNow: [item("a")]), licence: .ended(paidThrough: now))
    #expect(ended?.state == .paused(.licence(.renew)))
    #expect(ended?.status == "Nothing is cleared while paused")
    #expect(row(report(1), licence: .trialEnded)?.state == .paused(.licence(.buy)))
  }

  @Test func staysPausedOnceTheLicenceEndTookItOff() {
    let report = report(1, wearsTemporary: false, isPausedByLicence: true)
    #expect(row(report, licence: .ended(paidThrough: now))?.state == .paused(.licence(.renew)))
  }

  @Test func fillsItsBarAsTheRunGoes() {
    let progress = RunProgress(
      folderID: 1, itemsDone: 3, itemsTotal: 12, bytesDone: 0, bytesTotal: 0, current: "a")
    #expect(folders([report(1)], working: [1], progress: progress).first?.progress == 0.25)
    #expect(folders([report(1)], working: [1]).first?.progress == 0)
    #expect(folders([report(1)], progress: progress).first?.progress == nil)
  }
}

@Suite struct ReadingProblem {
  @Test func tellsLostAccessFromAFolderThatIsGone() {
    #expect(FolderProblem(CocoaError(.fileReadNoPermission)) == .noAccess)
    #expect(FolderProblem(POSIXError(.EPERM)) == .noAccess)
    #expect(FolderProblem(CocoaError(.fileNoSuchFile)) == .unreachable)
  }
}
