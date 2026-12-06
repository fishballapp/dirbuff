import DirBuffCore
import DirBuffKit
import Foundation
import Testing

@testable import DirBuffUI

private func groups(_ reports: [FolderReport], at moment: Date = now) -> [ForecastGroup] {
  forecastGroups(
    reports.compactMap { report in
      report.temporaryWear.flatMap { wear in report.temporaryStatus.map { (wear.settings, $0) } }
    },
    now: moment,
    calendar: calendar,
    binName: "Bin"
  )
}

// The fixtures' `now` is 08:00, so the next clean-up is at 09:00, an hour away.

@Suite struct Forecast {
  @Test func listsUndoableBeforePermanentThenByMoment() {
    let deleting = TemporarySettings(rule: .emptyOnRestart, disposal: .delete)
    let forecast = groups([
      report(1, dueNow: [item("a")], upcoming: [(item("b"), oneDay)]),
      report(
        2, deleting,
        items: [item("kept"), Item(url: URL(fileURLWithPath: "/u"), freshness: nil, size: 1)],
        dueNow: [item("c")]),
    ])
    #expect(
      forecast.map(\.header) == [
        "In 1 hr · Move to Bin", "Tomorrow · Move to Bin", "In 1 hr · Delete Permanently",
        "After a restart · Delete Permanently",
      ])
    #expect(forecast.map(\.isPermanent) == [false, false, true, true])
    #expect(forecast.map(\.isAtRestart) == [false, false, false, true])
    #expect(forecast.last?.names == ["kept"])
  }

  @Test func countsDownToTodaysCleanUps() {
    let forecast = groups([
      report(1, dueNow: [item("due")], upcoming: [(item("soon"), 1_800), (item("later"), 7_200)])
    ])
    #expect(
      forecast.map(\.when) == [
        "In 1 hr", "In 3 hr",
      ])
    #expect(forecast[0].names == ["due", "soon"])
  }

  @Test func countsDownToMidnightsCleanUp() {
    // Due at 23:30, so it clears at midnight: still today's last clean-up, not "Tomorrow".
    let forecast = groups([report(1, upcoming: [(item("late"), 15.5 * 3_600)])])
    #expect(forecast.map(\.when) == ["In 16 hr"])
  }

  @Test func looksOnlyAWeekAhead() {
    #expect(groups([report(1, upcoming: [(item("far"), 20 * oneDay)])]).isEmpty)
  }
}

@Suite struct Countdown {
  @Test func ticksEachMinuteThenEachSecondBeforeACleanUp() {
    let schedule = CountdownSchedule(calendar: calendar)
    // 08:00 is a clean-up; the next is 09:00.
    #expect(schedule.tick(after: now.addingTimeInterval(30)) == now.addingTimeInterval(60))
    let lastMinute = now.addingTimeInterval(59 * 60)
    #expect(schedule.tick(after: lastMinute) == lastMinute.addingTimeInterval(1))
    let lastSecond = now.addingTimeInterval(3_599)
    #expect(schedule.tick(after: lastSecond) == lastSecond.addingTimeInterval(1))
    #expect(schedule.tick(after: now.addingTimeInterval(3_600)) == now.addingTimeInterval(3_660))
  }
}
