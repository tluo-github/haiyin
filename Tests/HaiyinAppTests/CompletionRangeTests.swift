import XCTest
@testable import HaiyinApp

final class CompletionRangeTests: XCTestCase {
  private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value + "+08:00")! }
  private var calendar: CompletionCalendar {
    CompletionCalendar(now: date("2026-12-01T15:20:00"), timeZone: TimeZone(secondsFromGMT: 28800)!)
  }

  func testMondayAndFirstDayOfMonth() {
    let monday = date("2026-11-30T00:00:00")
    XCTAssertTrue(calendar.includes(monday, in: .week))
    XCTAssertFalse(calendar.includes(monday.addingTimeInterval(-1), in: .week))
    XCTAssertFalse(calendar.includes(monday, in: .month))
    let first = date("2026-12-01T00:00:00")
    for range in CompletionRange.allCases { XCTAssertTrue(calendar.includes(first, in: range)) }
    XCTAssertFalse(calendar.includes(first.addingTimeInterval(86400), in: .today))
    XCTAssertEqual(calendar.label(monday), "周一 00:00")
    XCTAssertEqual(calendar.label(first), "00:00")
    XCTAssertEqual(calendar.label(monday.addingTimeInterval(-1)), "11-29")
    XCTAssertEqual(calendar.label(nil), "时间未知")
  }

  func testLastMergeByExactProjectAndTask() {
    var index = MergeTimes()
    for (i, row) in [("甲","T2","merge"),("甲","T2","merge"),("甲","T2","report"),("甲","T2c","merge"),("乙","T2","merge")].enumerated() {
      index.record(HaiyinEvent(ts: "", kind: row.2, project: row.0, task: row.1, date: Date(timeIntervalSince1970: Double(i))))
    }
    index.record(HaiyinEvent(ts: "", kind: "merge", task: "T2", date: Date()))
    XCTAssertEqual(index["甲","T2"]?.timeIntervalSince1970, 1)
    XCTAssertEqual(index["甲","T2c"]?.timeIntervalSince1970, 3)
    XCTAssertNil(index["乙","T2c"])
  }

  private func task(_ date: Date?) -> MapTask {
    let item = TodoItem(id: "T1", order: "", title: "", detail: "", owner: "", status: "", column: .done, section: "")
    return MapTask(item: item, branch: .done, merged: date)
  }

  func testFallbackAndPreference() {
    let monday = task(date("2026-11-30T00:00:00"))
    let today = task(date("2026-12-01T11:42:00"))
    func selected(_ tasks: [MapTask], _ preferred: CompletionRange = .today) -> CompletionRange {
      CompletedTasks(tasks: tasks, calendar: calendar, preferred: preferred, expanded: false).selected
    }
    XCTAssertEqual(selected([monday]), .week)
    XCTAssertEqual(selected([today, monday]), .today)
    XCTAssertEqual(selected([today, monday], .all), .all)
    XCTAssertEqual(selected([task(nil)]), .all)
    XCTAssertEqual(selected([]), .today)
    let later = CompletionCalendar(now: date("2026-12-12T00:00:00"), timeZone: TimeZone(secondsFromGMT: 28800)!)
    XCTAssertEqual(CompletedTasks(tasks: [today], calendar: later, preferred: .today, expanded: false).selected, .month)
  }

  func testLimitSortAndUnknown() {
    let dates = (0..<14).map { date("2026-12-01T00:00:00").addingTimeInterval(Double($0)) }
    var active = task(dates[0])
    active.branch = .active
    let tasks = [task(nil), active] + dates.map(task)
    let page = CompletedTasks(tasks: tasks, calendar: calendar, preferred: .all, expanded: false)
    XCTAssertEqual(page.visible.count, 12)
    XCTAssertEqual(page.remaining, 3)
    XCTAssertEqual(page.groups[.today]?.count, 14)
    let full = CompletedTasks(tasks: tasks, calendar: calendar, preferred: .all, expanded: true)
    XCTAssertEqual(full.visible.map(\.merged), dates.reversed().map(Optional.some) + [nil])
    XCTAssertEqual(full.remaining, 0)
  }
}
