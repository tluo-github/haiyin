import HaiyinCore
import Foundation
import XCTest
@testable import HaiyinApp

final class DateRangeCalendarTests: XCTestCase {

  private var tz: TimeZone { TimeZone(secondsFromGMT: 8 * 3600)! }

  private func makeCalendar() -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = tz
    return cal
  }

  private func day(_ y: Int, _ m: Int, _ d: Int, hour: Int = 0, minute: Int = 0) -> Date {
    let cal = makeCalendar()
    return cal.date(from: DateComponents(year: y, month: m, day: d, hour: hour, minute: minute))!
  }

  // MARK: - 1. dateInterval：今天、昨天、近 7 天、全部、单日、区间、跨月

  func testDateIntervalsForAllRangeKinds() {
    let cal = makeCalendar()
    let now = day(2026, 12, 16, hour: 15, minute: 30)

    // 今天：12-16 00:00 ~ 12-17 00:00
    let today = AssistantTimelineRange.today.dateInterval(now: now, calendar: cal)
    XCTAssertEqual(today.start, day(2026, 12, 16))
    XCTAssertEqual(today.end, day(2026, 12, 17))
    XCTAssertEqual(AssistantTimelineRange.today.dayCount(now: now, calendar: cal), 1)
    XCTAssertTrue(AssistantTimelineRange.today.isSingleDay(calendar: cal))

    // 昨天：12-15 00:00 ~ 12-16 00:00
    let yesterday = AssistantTimelineRange.yesterday.dateInterval(now: now, calendar: cal)
    XCTAssertEqual(yesterday.start, day(2026, 12, 15))
    XCTAssertEqual(yesterday.end, day(2026, 12, 16))
    XCTAssertEqual(AssistantTimelineRange.yesterday.dayCount(now: now, calendar: cal), 1)
    XCTAssertTrue(AssistantTimelineRange.yesterday.isSingleDay(calendar: cal))

    // 近 7 天：12-10 00:00 ~ 12-17 00:00（含首尾 7 天）
    let week = AssistantTimelineRange.week.dateInterval(now: now, calendar: cal)
    XCTAssertEqual(week.start, day(2026, 12, 10))
    XCTAssertEqual(week.end, day(2026, 12, 17))
    XCTAssertEqual(AssistantTimelineRange.week.dayCount(now: now, calendar: cal), 7)
    XCTAssertFalse(AssistantTimelineRange.week.isSingleDay(calendar: cal))

    // 全部：distantPast ~ distantFuture
    let all = AssistantTimelineRange.all.dateInterval(now: now, calendar: cal)
    XCTAssertEqual(all.start, .distantPast)
    XCTAssertEqual(all.end, .distantFuture)
    XCTAssertNil(AssistantTimelineRange.all.dayCount(now: now, calendar: cal))

    // 自定义单日：12-14 00:00 ~ 12-15 00:00
    let single = AssistantTimelineRange.custom(start: day(2026, 12, 14, hour: 9), end: day(2026, 12, 14, hour: 21))
    let singleInt = single.dateInterval(now: now, calendar: cal)
    XCTAssertEqual(singleInt.start, day(2026, 12, 14))
    XCTAssertEqual(singleInt.end, day(2026, 12, 15))
    XCTAssertEqual(single.dayCount(now: now, calendar: cal), 1)
    XCTAssertTrue(single.isSingleDay(calendar: cal))

    // 自定义同月区间：12-10 ~ 12-14（含首尾 5 天，结束边界 12-15 00:00）
    let span = AssistantTimelineRange.custom(start: day(2026, 12, 10), end: day(2026, 12, 14))
    let spanInt = span.dateInterval(now: now, calendar: cal)
    XCTAssertEqual(spanInt.start, day(2026, 12, 10))
    XCTAssertEqual(spanInt.end, day(2026, 12, 15))
    XCTAssertEqual(span.dayCount(now: now, calendar: cal), 5)
    XCTAssertFalse(span.isSingleDay(calendar: cal))

    // 跨月区间：11-28 ~ 12-03（11 月有 30 天：28,29,30,1,2,3 共 6 天，结束边界 12-04 00:00）
    let crossMonth = AssistantTimelineRange.custom(start: day(2026, 11, 28), end: day(2026, 12, 3))
    let crossInt = crossMonth.dateInterval(now: now, calendar: cal)
    XCTAssertEqual(crossInt.start, day(2026, 11, 28))
    XCTAssertEqual(crossInt.end, day(2026, 12, 4))
    XCTAssertEqual(crossMonth.dayCount(now: now, calendar: cal), 6)
  }

  // MARK: - 2. 点击状态机：单日 → 区间 → 重来，反向排序，未来日期忽略

  func testDayTapStateMachineSingleRangeResetAndReverse() {
    let cal = makeCalendar()
    let now = day(2026, 12, 16, hour: 12)

    // 未来日期（12-17）忽略
    XCTAssertNil(DateRangeCalendarLogic.handleDayTap(day(2026, 12, 17), anchor: nil, now: now, calendar: cal))

    // 第一次点 12-14：选中单日，记录锚点 12-14
    let tap1 = DateRangeCalendarLogic.handleDayTap(day(2026, 12, 14), anchor: nil, now: now, calendar: cal)
    XCTAssertEqual(tap1?.range, .custom(start: day(2026, 12, 14), end: day(2026, 12, 14)))
    XCTAssertEqual(tap1?.nextAnchor, day(2026, 12, 14))
    XCTAssertEqual(tap1?.wasClamped, false)

    // 第二次反向点 12-10：自动排序成 12-10 ~ 12-14，并清空锚点
    let tap2 = DateRangeCalendarLogic.handleDayTap(day(2026, 12, 10), anchor: tap1?.nextAnchor, now: now, calendar: cal)
    XCTAssertEqual(tap2?.range, .custom(start: day(2026, 12, 10), end: day(2026, 12, 14)))
    XCTAssertNil(tap2?.nextAnchor)
    XCTAssertEqual(tap2?.wasClamped, false)

    // 第三次点 12-12：重新开始选单日，锚点回到 12-12
    let tap3 = DateRangeCalendarLogic.handleDayTap(day(2026, 12, 12), anchor: tap2?.nextAnchor, now: now, calendar: cal)
    XCTAssertEqual(tap3?.range, .custom(start: day(2026, 12, 12), end: day(2026, 12, 12)))
    XCTAssertEqual(tap3?.nextAnchor, day(2026, 12, 12))

    // 第四次正向点 12-16：成为 12-12 ~ 12-16
    let tap4 = DateRangeCalendarLogic.handleDayTap(day(2026, 12, 16), anchor: tap3?.nextAnchor, now: now, calendar: cal)
    XCTAssertEqual(tap4?.range, .custom(start: day(2026, 12, 12), end: day(2026, 12, 16)))
    XCTAssertNil(tap4?.nextAnchor)
  }

  // MARK: - 3. 31 天截断与页签规范化

  func testClampTo31DaysAndTabNormalization() {
    let cal = makeCalendar()
    let now = day(2026, 12, 16, hour: 12)

    // 刚好 31 天（11-16 ~ 12-16）：不截断
    let exact31 = AssistantTimelineRange.custom(start: day(2026, 11, 16), end: day(2026, 12, 16))
    XCTAssertEqual(exact31.dayCount(now: now, calendar: cal), 31)
    XCTAssertEqual(exact31.clamped(maxDays: 31, calendar: cal), exact31)

    // 32 天（11-15 ~ 12-16）：截成结束日往前 31 天（11-16 ~ 12-16）
    let over32 = AssistantTimelineRange.custom(start: day(2026, 11, 15), end: day(2026, 12, 16))
    XCTAssertEqual(over32.dayCount(now: now, calendar: cal), 32)
    let clamped = over32.clamped(maxDays: 31, calendar: cal)
    XCTAssertEqual(clamped, exact31)
    XCTAssertEqual(clamped.dayCount(now: now, calendar: cal), 31)

    // 点击状态机在 maxDays = 31 时超限返回 wasClamped = true 并正确截断
    let first = DateRangeCalendarLogic.handleDayTap(day(2026, 10, 1), anchor: nil, maxDays: 31, now: now, calendar: cal)
    let second = DateRangeCalendarLogic.handleDayTap(day(2026, 12, 16), anchor: first?.nextAnchor, maxDays: 31, now: now, calendar: cal)
    XCTAssertEqual(second?.wasClamped, true)
    XCTAssertEqual(second?.range, .custom(start: day(2026, 11, 16), end: day(2026, 12, 16)))

    // 切到时间线页（不允许全部、最多 31 天）：.all → .week；超 31 天 → 截断
    XCTAssertEqual(AssistantTimelineRange.all.normalized(allowsAll: false, maxDays: 31, calendar: cal), .week)
    XCTAssertEqual(AssistantTimelineRange.all.normalized(allowsAll: true, maxDays: nil, calendar: cal), .all)
    XCTAssertEqual(over32.normalized(allowsAll: false, maxDays: 31, calendar: cal), exact31)
  }

  // MARK: - 4. 对比区间与对比文字

  func testPreviousIntervalAndCompareLabel() {
    let cal = makeCalendar()
    let now = day(2026, 12, 16, hour: 15)

    // 今天对比昨天
    let todayPrev = AssistantTimelineRange.today.previousDateInterval(now: now, calendar: cal)
    XCTAssertEqual(todayPrev?.start, day(2026, 12, 15))
    XCTAssertEqual(todayPrev?.end, day(2026, 12, 16))
    XCTAssertEqual(AssistantTimelineRange.today.compareLabel(calendar: cal), "昨天")

    // 昨天对比前天，文字「前一天」
    let yestPrev = AssistantTimelineRange.yesterday.previousDateInterval(now: now, calendar: cal)
    XCTAssertEqual(yestPrev?.start, day(2026, 12, 14))
    XCTAssertEqual(yestPrev?.end, day(2026, 12, 15))
    XCTAssertEqual(AssistantTimelineRange.yesterday.compareLabel(calendar: cal), "前一天")

    // 近 7 天对比前 7 天（12-03 ~ 12-09，即 [12-03, 12-10)）
    let weekPrev = AssistantTimelineRange.week.previousDateInterval(now: now, calendar: cal)
    XCTAssertEqual(weekPrev?.start, day(2026, 12, 3))
    XCTAssertEqual(weekPrev?.end, day(2026, 12, 10))
    XCTAssertEqual(AssistantTimelineRange.week.compareLabel(calendar: cal), "前 7 天")

    // 自定义单日（12-10）对比 12-09，文字「前一天」
    let oneDay = AssistantTimelineRange.custom(start: day(2026, 12, 10), end: day(2026, 12, 10))
    let onePrev = oneDay.previousDateInterval(now: now, calendar: cal)
    XCTAssertEqual(onePrev?.start, day(2026, 12, 9))
    XCTAssertEqual(onePrev?.end, day(2026, 12, 10))
    XCTAssertEqual(oneDay.compareLabel(calendar: cal), "前一天")

    // 自定义 5 天（12-10 ~ 12-14）对比紧挨前 5 天（12-05 ~ 12-09），文字「前 5 天」
    let fiveDays = AssistantTimelineRange.custom(start: day(2026, 12, 10), end: day(2026, 12, 14))
    let fivePrev = fiveDays.previousDateInterval(now: now, calendar: cal)
    XCTAssertEqual(fivePrev?.start, day(2026, 12, 5))
    XCTAssertEqual(fivePrev?.end, day(2026, 12, 10))
    XCTAssertEqual(fiveDays.compareLabel(calendar: cal), "前 5 天")

    // 全部无对比
    XCTAssertNil(AssistantTimelineRange.all.previousDateInterval(now: now, calendar: cal))
    XCTAssertNil(AssistantTimelineRange.all.compareLabel(calendar: cal))
  }

  // MARK: - 5. title 文字（含跨年与非今年）

  func testTitleFormattingIncludingCrossYear() {
    let cal = makeCalendar()
    let now = day(2026, 12, 16, hour: 10)

    XCTAssertEqual(AssistantTimelineRange.today.title(now: now, calendar: cal), "今天")
    XCTAssertEqual(AssistantTimelineRange.yesterday.title(now: now, calendar: cal), "昨天")
    XCTAssertEqual(AssistantTimelineRange.week.title(now: now, calendar: cal), "近 7 天")
    XCTAssertEqual(AssistantTimelineRange.all.title(now: now, calendar: cal), "全部")

    // 同年单日与区间
    let single = AssistantTimelineRange.custom(start: day(2026, 12, 14), end: day(2026, 12, 14))
    XCTAssertEqual(single.title(now: now, calendar: cal), "12-14")

    let sameYearRange = AssistantTimelineRange.custom(start: day(2026, 12, 10), end: day(2026, 12, 14))
    XCTAssertEqual(sameYearRange.title(now: now, calendar: cal), "12-10 ~ 12-14")

    // 跨年区间带年份
    let crossYear = AssistantTimelineRange.custom(start: day(2025, 12, 28), end: day(2026, 1, 3))
    XCTAssertEqual(crossYear.title(now: now, calendar: cal), "2025-12-28 ~ 2026-01-03")

    // 去年单日带年份
    let lastYearSingle = AssistantTimelineRange.custom(start: day(2025, 11, 5), end: day(2025, 11, 5))
    XCTAssertEqual(lastYearSingle.title(now: now, calendar: cal), "2025-11-05")
  }

  // MARK: - 6. 快捷按钮、完成日期集合与结束边界过滤

  func testQuickPresetsAndCompletedDaysSet() {
    let cal = makeCalendar()
    // 2026-12-16 是周三：本周一 = 12-14；上周 = 12-07 ~ 12-13；本月 = 12-01 ~ 12-16；上月 = 11-01 ~ 11-30
    let now = day(2026, 12, 16, hour: 16)

    XCTAssertEqual(
      DateRangeQuickPreset.dayBeforeYesterday.range(now: now, calendar: cal),
      .custom(start: day(2026, 12, 14), end: day(2026, 12, 14))
    )
    XCTAssertEqual(
      DateRangeQuickPreset.thisWeek.range(now: now, calendar: cal),
      .custom(start: day(2026, 12, 14), end: day(2026, 12, 16))
    )
    XCTAssertEqual(
      DateRangeQuickPreset.lastWeek.range(now: now, calendar: cal),
      .custom(start: day(2026, 12, 7), end: day(2026, 12, 13))
    )
    XCTAssertEqual(
      DateRangeQuickPreset.thisMonth.range(now: now, calendar: cal),
      .custom(start: day(2026, 12, 1), end: day(2026, 12, 16))
    )
    XCTAssertEqual(
      DateRangeQuickPreset.lastMonth.range(now: now, calendar: cal),
      .custom(start: day(2026, 11, 1), end: day(2026, 11, 30))
    )

    // completedDays 只记录 merge / deploy，忽略 dispatch 与隐藏项目
    let events: [HaiyinEvent] = [
      HaiyinEvent(ts: "2026-12-10T10:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T1", agent: "a", by: nil, commit: nil, text: "", line: 1),
      HaiyinEvent(ts: "2026-12-11T10:00:00+08:00", kind: "merge", project: "haiyin", task: "T1", agent: "a", by: nil, commit: "c1", text: "", line: 2),
      HaiyinEvent(ts: "2026-12-12T10:00:00+08:00", kind: "deploy", project: "haiyin", task: nil, agent: nil, by: "b", commit: "c2", text: "", line: 3),
      HaiyinEvent(ts: "2026-12-13T10:00:00+08:00", kind: "merge", project: "hidden-proj", task: "T2", agent: "a", by: nil, commit: "c3", text: "", line: 4),
    ]
    let dots = DateRangeCalendarLogic.completedDays(from: events, hiddenProjects: ["hidden-proj"], calendar: cal)
    XCTAssertEqual(dots, Set([day(2026, 12, 11), day(2026, 12, 12)]))
  }

  func testEndBoundaryFilteringInTimelineResultsAndTimeRangeText() {
    let now = day(2026, 12, 16, hour: 18)

    func ev(_ line: Int, _ ts: String, _ kind: String, _ task: String) -> HaiyinEvent {
      var e = HaiyinEvent(ts: ts, kind: kind, project: "haiyin", task: task, agent: "claude-1", by: "claude-haiyin", commit: "abc", text: "合并 \(task)", line: line)
      e.date = HaiyinTime.parse(ts)
      return e
    }

    let events: [HaiyinEvent] = [
      ev(1, "2026-12-12T10:00:00+08:00", "dispatch", "T1"),
      ev(2, "2026-12-12T10:20:00+08:00", "merge", "T1"),
      ev(3, "2026-12-14T10:00:00+08:00", "dispatch", "T2"),
      ev(4, "2026-12-14T10:10:00+08:00", "merge", "T2"),
      ev(5, "2026-12-15T10:00:00+08:00", "dispatch", "T3"),
      ev(6, "2026-12-15T10:30:00+08:00", "merge", "T3"),
      ev(7, "2026-12-16T10:00:00+08:00", "dispatch", "T4"),
      ev(8, "2026-12-16T10:40:00+08:00", "merge", "T4"),
    ]

    // 自定义区间 12-14 ~ 12-15：应只包含 T2 和 T3，不含早先的 T1 与之后的 T4
    let customRange = AssistantTimelineRange.custom(start: day(2026, 12, 14), end: day(2026, 12, 15))
    let tl = AssistantTimelineData.build(events: events, range: customRange, now: now, timeZone: tz).onlyCompleted()
    XCTAssertEqual(tl.nodes.compactMap(\.task), ["T2", "T3"])

    let snap = ResultsAggregator.build(
      events: events,
      members: [],
      config: HaiyinConfig(),
      range: customRange,
      laneColorMap: ["haiyin": 0],
      now: now,
      timeZone: tz
    )
    XCTAssertEqual(snap.completedCards.compactMap(\.taskCode), ["T3", "T2"])
    // 本期 12-14 ~ 12-15 平均耗时 = (10 + 30) / 2 = 20 分 = 1200s；上期 12-12 ~ 12-13 有 T1 (20 分 = 1200s) -> 环比 0%
    XCTAssertEqual(snap.durationSummary.validCount, 2)
    XCTAssertEqual(snap.durationSummary.previousValidCount, 1)
    XCTAssertEqual(snap.durationSummary.changePercent ?? -999, 0.0, accuracy: 0.01)

    // 昨天单日：只包含 T3；timeRangeText 在单日且完成落在该日时简写 HH:mm → HH:mm
    let yestSnap = ResultsAggregator.build(
      events: events,
      members: [],
      config: HaiyinConfig(),
      range: .yesterday,
      laneColorMap: ["haiyin": 0],
      now: now,
      timeZone: tz
    )
    XCTAssertEqual(yestSnap.completedCards.compactMap(\.taskCode), ["T3"])
    let t3 = yestSnap.completedCards[0]
    XCTAssertEqual(
      CompletedTasksQuery.timeRangeText(startedAt: t3.startedAt, completedAt: t3.completedAt, range: .yesterday, now: now, timeZone: tz),
      "10:00 → 10:30"
    )
    // 多日区间下同一张卡带日期前缀
    XCTAssertEqual(
      CompletedTasksQuery.timeRangeText(startedAt: t3.startedAt, completedAt: t3.completedAt, range: customRange, now: now, timeZone: tz),
      "12-15 10:00 → 10:30"
    )
  }
}
