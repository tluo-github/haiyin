import AccountCore
import Foundation
import XCTest
@testable import HaiyinApp

final class LiveQuotaSummaryTests: XCTestCase {
  private func makeDate(year: Int = 2026, month: Int, day: Int, hour: Int, minute: Int) -> Date {
    var comps = DateComponents()
    comps.calendar = Calendar.current
    comps.year = year
    comps.month = month
    comps.day = day
    comps.hour = hour
    comps.minute = minute
    return comps.date!
  }

  private func makeInfo(tool: String = "claude", windows: [QuotaWindow]) -> QuotaInfo {
    QuotaInfo(tool: tool, email: "user@example.com", windows: windows, source: .official(observedAt: nil))
  }

  func testBothWindowsSummaryAndTooltip() {
    let now = makeDate(month: 12, day: 16, hour: 11, minute: 0)
    let fiveReset = makeDate(month: 12, day: 16, hour: 14, minute: 50)
    let weekReset = makeDate(month: 12, day: 21, hour: 17, minute: 2)
    let info = makeInfo(windows: [
      QuotaWindow(kind: .fiveHour, name: "five_hour", group: nil, usedPercent: 5, resetsAt: fiveReset, estimated: false),
      QuotaWindow(kind: .week, name: "seven_day", group: nil, usedPercent: 79, resetsAt: weekReset, estimated: false),
    ])

    let summary = LiveQuota.remainingSummary(info, now: now)
    XCTAssertNotNil(summary)
    XCTAssertEqual(summary?.text, "剩 95%/21%")
    XCTAssertEqual(summary?.level, .warning)
    XCTAssertEqual(summary?.tooltip, "5 小时剩 95%（14:50 重置）· 本周剩 21%（12-21 17:02 重置）")
  }

  func testOnlyFiveHourWindow() {
    let now = makeDate(month: 12, day: 16, hour: 11, minute: 0)
    let fiveReset = makeDate(month: 12, day: 16, hour: 14, minute: 50)
    let info = makeInfo(windows: [
      QuotaWindow(kind: .fiveHour, name: "five_hour", group: nil, usedPercent: 5, resetsAt: fiveReset, estimated: false),
    ])

    let summary = LiveQuota.remainingSummary(info, now: now)
    XCTAssertEqual(summary?.text, "剩 5h 95%")
    XCTAssertEqual(summary?.level, .normal)
    XCTAssertEqual(summary?.tooltip, "5 小时剩 95%（14:50 重置）")
  }

  func testOnlyWeekWindow() {
    let now = makeDate(month: 12, day: 16, hour: 11, minute: 0)
    let weekReset = makeDate(month: 12, day: 21, hour: 17, minute: 2)
    let info = makeInfo(windows: [
      QuotaWindow(kind: .week, name: "seven_day", group: nil, usedPercent: 79, resetsAt: weekReset, estimated: false),
    ])

    let summary = LiveQuota.remainingSummary(info, now: now)
    XCTAssertEqual(summary?.text, "剩 周 21%")
    XCTAssertEqual(summary?.level, .warning)
    XCTAssertEqual(summary?.tooltip, "本周剩 21%（12-21 17:02 重置）")
  }

  func testNoUsableWindowsReturnsNil() {
    let now = makeDate(month: 12, day: 16, hour: 11, minute: 0)
    XCTAssertNil(LiveQuota.remainingSummary(makeInfo(windows: []), now: now))

    let onlyOther = makeInfo(windows: [
      QuotaWindow(kind: .other, name: "daily", group: nil, usedPercent: 50, resetsAt: nil, estimated: false),
    ])
    XCTAssertNil(LiveQuota.remainingSummary(onlyOther, now: now))
  }

  func testLevelThresholdsCriticalAndWarning() {
    let now = makeDate(month: 12, day: 16, hour: 11, minute: 0)

    // 剩 8%（已用 92%）→ critical
    let critical = LiveQuota.remainingSummary(makeInfo(windows: [
      QuotaWindow(kind: .fiveHour, name: "five_hour", group: nil, usedPercent: 92, resetsAt: nil, estimated: false),
      QuotaWindow(kind: .week, name: "seven_day", group: nil, usedPercent: 40, resetsAt: nil, estimated: false),
    ]), now: now)
    XCTAssertEqual(critical?.text, "剩 8%/60%")
    XCTAssertEqual(critical?.level, .critical)

    // 剩 20%（已用 80%）→ warning
    let warning = LiveQuota.remainingSummary(makeInfo(windows: [
      QuotaWindow(kind: .fiveHour, name: "five_hour", group: nil, usedPercent: 10, resetsAt: nil, estimated: false),
      QuotaWindow(kind: .week, name: "seven_day", group: nil, usedPercent: 80, resetsAt: nil, estimated: false),
    ]), now: now)
    XCTAssertEqual(warning?.text, "剩 90%/20%")
    XCTAssertEqual(warning?.level, .warning)

    // 两窗口都 >25% → normal
    let normal = LiveQuota.remainingSummary(makeInfo(windows: [
      QuotaWindow(kind: .fiveHour, name: "five_hour", group: nil, usedPercent: 10, resetsAt: nil, estimated: false),
      QuotaWindow(kind: .week, name: "seven_day", group: nil, usedPercent: 74, resetsAt: nil, estimated: false),
    ]), now: now)
    XCTAssertEqual(normal?.text, "剩 90%/26%")
    XCTAssertEqual(normal?.level, .normal)
  }

  func testMultipleSameKindPicksHighestUsed() {
    let now = makeDate(month: 12, day: 16, hour: 11, minute: 0)
    let info = makeInfo(tool: "agy", windows: [
      QuotaWindow(kind: .fiveHour, name: "five_hour", group: "Gemini Flash", usedPercent: 10, resetsAt: nil, estimated: false),
      QuotaWindow(kind: .fiveHour, name: "five_hour", group: "Gemini Pro", usedPercent: 35, resetsAt: nil, estimated: false),
      QuotaWindow(kind: .week, name: "weekly", group: "Gemini Pro", usedPercent: 60, resetsAt: nil, estimated: false),
      QuotaWindow(kind: .week, name: "weekly", group: "Claude 3P", usedPercent: 95, resetsAt: nil, estimated: false),
    ])

    let summary = LiveQuota.remainingSummary(info, now: now)
    // agy 优先取主力 Gemini 分组，且同类取已用最高（5h 35% -> 剩 65%，周 60% -> 剩 40%）
    XCTAssertEqual(summary?.text, "剩 65%/40%")
    XCTAssertEqual(summary?.level, .normal)
  }

  func testMergedCurrentProfileDeduplicatesAgyAccountByEmail() {
    let p1 = AccountProfileInfo(tool: .agy, name: "alice", email: "alice.dev@example.com", isDefault: false, isCurrent: true)
    let p2 = AccountProfileInfo(tool: .agy, name: "other", email: "other@example.com", isDefault: false, isCurrent: false)
    let merged = NewSessionSheet.mergedCurrentProfile(in: [p1, p2], current: p1)
    XCTAssertEqual(merged?.id, p1.id)

    // 同邮箱大小写不同也能去重
    let aliasCurrent = AccountProfileInfo(tool: .agy, name: "unsaved", email: "Alice.Dev@example.com", isDefault: false, isCurrent: true)
    XCTAssertEqual(NewSessionSheet.mergedCurrentProfile(in: [p1, p2], current: aliasCurrent)?.id, p1.id)

    // 当前邮箱不在列表里时不合并（保留单独的「（当前）」胶囊）
    let external = AccountProfileInfo(tool: .agy, name: "temp", email: "fresh@example.com", isDefault: false, isCurrent: true)
    XCTAssertNil(NewSessionSheet.mergedCurrentProfile(in: [p1, p2], current: external))

    // 列表已有 isDefault（如 claude/codex）时不触发合并标记
    let claudeDefault = AccountProfileInfo(tool: .claude, name: "default", email: "a@example.com", isDefault: true, isCurrent: true)
    XCTAssertNil(NewSessionSheet.mergedCurrentProfile(in: [claudeDefault], current: claudeDefault))
  }
}
