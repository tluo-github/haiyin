import HaiyinCore
import Foundation
import XCTest
@testable import HaiyinApp

final class ResultsAggregatorTests: XCTestCase {

  func testPanoramaTabOrderStartsWithTasks() {
    XCTAssertEqual(
      AssistantTab.allCases.map(\.title),
      ["任务", "成果", "完成时间线", "协作时间线", "脑图", "消息队列"]
    )
    XCTAssertEqual(AssistantTab.allCases.first, .tasks)
    XCTAssertEqual(AssistantTimelineRange.quickCases.map(\.title), ["今天", "昨天", "近 7 天", "全部"])
    XCTAssertEqual(AssistantTimelineRange.standardCases.map(\.title), ["今天", "昨天", "近 7 天"])
    XCTAssertTrue(AssistantTab.tasks.allowsAll)
    XCTAssertTrue(AssistantTab.results.allowsAll)
    XCTAssertFalse(AssistantTab.done.allowsAll)
    XCTAssertFalse(AssistantTab.collab.allowsAll)
    XCTAssertEqual(Pane.assistant.title, "全景")
  }

  func testTokenFormatCompactAndDuration() {
    XCTAssertEqual(TokenFormat.compact(nil), "—")
    XCTAssertEqual(TokenFormat.compact(820), "820")
    XCTAssertEqual(TokenFormat.compact(12_450), "12.4K")
    XCTAssertEqual(TokenFormat.compact(301_660), "302K")
    XCTAssertEqual(TokenFormat.compact(1_450_000), "1.45M")

    XCTAssertEqual(TokenFormat.duration(30), "<1 分")
    XCTAssertEqual(TokenFormat.duration(840), "14 分")
    XCTAssertEqual(TokenFormat.duration(4920), "1 时 22 分")
  }

  func testAggregatorReadsWorkerAndBrainWithoutDoubleCounting() throws {
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("t67-agg-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let workerFile = tmp.appendingPathComponent("worker.jsonl").path
    let brainFile = tmp.appendingPathComponent("brain.jsonl").path
    try #"{"timestamp":"2026-12-14T02:10:00Z","message":{"id":"m1","usage":{"input_tokens":50,"cache_creation_input_tokens":1000,"cache_read_input_tokens":5000,"output_tokens":450}}}"#
      .write(toFile: workerFile, atomically: true, encoding: .utf8)
    try #"{"timestamp":"2026-12-14T02:20:00Z","message":{"id":"b1","usage":{"input_tokens":100,"cache_creation_input_tokens":2000,"cache_read_input_tokens":10000,"output_tokens":900}}}"#
      .write(toFile: brainFile, atomically: true, encoding: .utf8)

    let members: [MemberRecord] = [
      MemberRecord(
        id: "claude-t99", name: "Claude · T99", tool: .claude,
        sessionFile: workerFile, path: "/tmp/wt", project: "haiyin",
        role: .worker, updatedAt: "2026-12-14T10:15:00+08:00"
      ),
      MemberRecord(
        id: "claude-haiyin", name: "claude-haiyin", tool: .claude,
        sessionFile: brainFile, path: "/tmp/main", project: "haiyin",
        role: .brain, updatedAt: "2026-12-14T10:25:00+08:00"
      ),
    ]

    let events: [HaiyinEvent] = [
      HaiyinEvent(ts: "2026-12-14T10:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T99", agent: "claude-t99", by: "claude-haiyin", commit: nil, text: "派活 T99", line: 1),
      HaiyinEvent(ts: "2026-12-14T10:14:00+08:00", kind: "merge", project: "haiyin", task: "T99", agent: "claude-t99", by: "claude-haiyin", commit: "abc1234", text: "合并 T99：测试功能", line: 2),
      HaiyinEvent(ts: "2026-12-14T10:18:00+08:00", kind: "merge", project: "haiyin", task: "T98", agent: nil, by: "claude-haiyin", commit: "def5678", text: "T98：大脑直改", line: 3),
      HaiyinEvent(ts: "2026-12-14T10:22:00+08:00", kind: "deploy", project: "haiyin", task: nil, agent: nil, by: "claude-haiyin", commit: "fff0000", text: "海印 v2.1", line: 4),
    ]

    var cfg = HaiyinConfig()
    cfg.workspaces = [HaiyinProject(name: "haiyin", path: "/tmp/main", note: nil, icon: "tray", color: "red", pinned: false, displayName: "海印")]

    let now = HaiyinTime.parse("2026-12-14T16:00:00+08:00")!
    let snap = ResultsAggregator.build(
      events: events,
      members: members,
      config: cfg,
      range: .today,
      laneColorMap: ["haiyin": 0],
      now: now,
      timeZone: TimeZone(secondsFromGMT: 8 * 3600)!
    )

    XCTAssertEqual(snap.completedTasks, 2)
    XCTAssertEqual(snap.deployCount, 1)
    XCTAssertEqual(snap.projects.count, 1)
    XCTAssertEqual(snap.projects.first?.displayName, "海印")
    // 总 token（对齐知量含缓存读写）= 工人(50+1000+5000+450=6500) + 大脑(100+2000+10000+900=13000) = 19500（T98 归在大脑里不重复算）
    XCTAssertEqual(snap.totalUsage.totalTokens, 19500)
    XCTAssertEqual(snap.dailyDurations.last?.taskCount, 2)
    XCTAssertEqual(snap.dailyDurations.last?.deployCount, 1)
    XCTAssertEqual(snap.dailyDurations.last?.totalTokens, 19500)
    XCTAssertEqual(snap.missingTokenEntries, 0)
    let t98 = snap.entries.first { $0.taskCode == "T98" }
    XCTAssertEqual(t98?.countedInBrain, true)
    let t99 = snap.entries.first { $0.taskCode == "T99" }
    XCTAssertEqual(t99?.durationSeconds, 14 * 60)
    XCTAssertEqual(t99?.title, "测试功能")
  }

  func testDurationPreciseAndChangePercentFormat() {
    XCTAssertEqual(TokenFormat.durationPrecise(nil), "—")
    XCTAssertEqual(TokenFormat.durationPrecise(40), "<1 分")
    XCTAssertEqual(TokenFormat.durationPrecise(8.4 * 60), "8.4 分")
    XCTAssertEqual(TokenFormat.durationPrecise(10 * 60), "10 分")
    XCTAssertEqual(TokenFormat.durationPrecise(4920), "1 时 22 分")
    XCTAssertEqual(TokenFormat.durationPrecise(7200), "2 时")

    XCTAssertEqual(TokenFormat.changePercent(nil), "—")
    XCTAssertEqual(TokenFormat.changePercent(0.2), "0%")
    XCTAssertEqual(TokenFormat.changePercent(24.6), "↑ 25%")
    XCTAssertEqual(TokenFormat.changePercent(-18.2), "↓ 18%")
  }

  func testTodayDurationStatsOutliersBucketsAndVsYesterday() {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    let now = HaiyinTime.parse("2026-12-14T18:00:00+08:00")!

    let members: [MemberRecord] = [
      MemberRecord(id: "claude-w1", name: "Claude 工人", tool: .claude, sessionFile: nil, path: "/tmp/w1", project: "haiyin", role: .worker, updatedAt: "2026-12-14T15:00:00+08:00"),
      MemberRecord(id: "codex-w1", name: "Codex 工人", tool: .codex, sessionFile: nil, path: "/tmp/w2", project: "wechatkb", role: .worker, updatedAt: "2026-12-14T15:00:00+08:00"),
      MemberRecord(id: "agy-w1", name: "agy 工人", tool: .agy, sessionFile: nil, path: "/tmp/w3", project: "haiyin", role: .worker, updatedAt: "2026-12-14T15:00:00+08:00"),
      MemberRecord(id: "claude-brain", name: "海印大脑", tool: .claude, sessionFile: nil, path: "/tmp/b", project: "haiyin", role: .brain, updatedAt: "2026-12-14T15:00:00+08:00"),
      MemberRecord(id: "claude-qa", name: "验收员", tool: .claude, sessionFile: nil, path: "/tmp/qa", project: "haiyin", role: .qa, updatedAt: "2026-12-14T15:00:00+08:00"),
      MemberRecord(id: "claude-ship", name: "投产", tool: .claude, sessionFile: nil, path: "/tmp/ship", project: "haiyin", role: .worker, updatedAt: "2026-12-14T15:00:00+08:00"),
    ]

    let events: [HaiyinEvent] = [
      // === 昨天（2026-12-13）正式任务：haiyin (claude) 20分，wechatkb (codex) 40分，外加 1 条超 3h 异常 ===
      HaiyinEvent(ts: "2026-12-13T10:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T1", agent: "claude-w1", by: "claude-brain", commit: nil, text: "派活 T1", line: 1),
      HaiyinEvent(ts: "2026-12-13T10:20:00+08:00", kind: "merge", project: "haiyin", task: "T1", agent: "claude-w1", by: "claude-brain", commit: "c1", text: "合并 T1", line: 2),

      HaiyinEvent(ts: "2026-12-13T11:00:00+08:00", kind: "dispatch", project: "wechatkb", task: "W1", agent: "codex-w1", by: "claude-brain", commit: nil, text: "派活 W1", line: 3),
      HaiyinEvent(ts: "2026-12-13T11:40:00+08:00", kind: "merge", project: "wechatkb", task: "W1", agent: "codex-w1", by: "claude-brain", commit: "c2", text: "合并 W1", line: 4),

      // 昨天超 3h 异常（5 小时），不应计入昨天均值
      HaiyinEvent(ts: "2026-12-13T12:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T2", agent: "claude-w1", by: "claude-brain", commit: nil, text: "派活 T2", line: 5),
      HaiyinEvent(ts: "2026-12-13T17:00:00+08:00", kind: "merge", project: "haiyin", task: "T2", agent: "claude-w1", by: "claude-brain", commit: "c3", text: "合并 T2", line: 6),

      // === 今天（2026-12-14）正式任务，覆盖全部 5 档分桶 + 超 3h 异常 + 刚好 3h 边界 + 无 dispatch 任务 ===
      // 1) haiyin / claude: 4 分 (<5分)
      HaiyinEvent(ts: "2026-12-14T09:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T10", agent: "claude-w1", by: "claude-brain", commit: nil, text: "派活 T10", line: 10),
      HaiyinEvent(ts: "2026-12-14T09:04:00+08:00", kind: "merge", project: "haiyin", task: "T10", agent: "claude-w1", by: "claude-brain", commit: "c10", text: "合并 T10", line: 11),

      // 2) haiyin / claude: 10 分 (5-15分)
      HaiyinEvent(ts: "2026-12-14T10:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T11", agent: "claude-w1", by: "claude-brain", commit: nil, text: "派活 T11", line: 12),
      HaiyinEvent(ts: "2026-12-14T10:10:00+08:00", kind: "merge", project: "haiyin", task: "T11", agent: "claude-w1", by: "claude-brain", commit: "c11", text: "合并 T11", line: 13),

      // 3) haiyin / agy: 20 分 (15-30分)
      HaiyinEvent(ts: "2026-12-14T11:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T12", agent: "agy-w1", by: "claude-brain", commit: nil, text: "派活 T12", line: 14),
      HaiyinEvent(ts: "2026-12-14T11:20:00+08:00", kind: "merge", project: "haiyin", task: "T12", agent: "agy-w1", by: "claude-brain", commit: "c12", text: "合并 T12", line: 15),

      // 4) wechatkb / codex: 46 分 (30-60分)
      HaiyinEvent(ts: "2026-12-14T12:00:00+08:00", kind: "dispatch", project: "wechatkb", task: "W10", agent: "codex-w1", by: "claude-brain", commit: nil, text: "派活 W10", line: 16),
      HaiyinEvent(ts: "2026-12-14T12:46:00+08:00", kind: "merge", project: "wechatkb", task: "W10", agent: "codex-w1", by: "claude-brain", commit: "c13", text: "合并 W10", line: 17),

      // 5) wechatkb / codex: 刚好 3 小时 = 180 分 (>60分，且未超过 10800s，算有效)
      HaiyinEvent(ts: "2026-12-14T13:00:00+08:00", kind: "dispatch", project: "wechatkb", task: "W11", agent: "codex-w1", by: "claude-brain", commit: nil, text: "派活 W11", line: 18),
      HaiyinEvent(ts: "2026-12-14T16:00:00+08:00", kind: "merge", project: "wechatkb", task: "W11", agent: "codex-w1", by: "claude-brain", commit: "c14", text: "合并 W11", line: 19),

      // 6) haiyin / claude: 3 小时 1 秒（10801s，超 3h 异常，剔除不入均但保留在明细）
      HaiyinEvent(ts: "2026-12-14T13:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T13", agent: "claude-w1", by: "claude-brain", commit: nil, text: "派活 T13", line: 20),
      HaiyinEvent(ts: "2026-12-14T16:00:01+08:00", kind: "merge", project: "haiyin", task: "T13", agent: "claude-w1", by: "claude-brain", commit: "c15", text: "合并 T13 过夜挂起", line: 21),

      // 7) 无 dispatch 起点的合并（不计入有效也不计入异常）
      HaiyinEvent(ts: "2026-12-14T16:30:00+08:00", kind: "merge", project: "haiyin", task: "T14", agent: "claude-w1", by: "claude-brain", commit: "c16", text: "合并 T14 无起点", line: 22),

      // 8) 发版事件（非正式任务，不参与耗时统计）
      HaiyinEvent(ts: "2026-12-14T17:00:00+08:00", kind: "deploy", project: "haiyin", task: nil, agent: nil, by: "claude-ship", commit: "d1", text: "海印 v2.2", line: 23),
    ]

    var cfg = HaiyinConfig()
    cfg.workspaces = [
      HaiyinProject(name: "haiyin", path: "/tmp/a", note: nil, icon: "tray", color: "red", pinned: false, displayName: "海印"),
      HaiyinProject(name: "wechatkb", path: "/tmp/w", note: nil, icon: "doc", color: "green", pinned: false, displayName: "微信流"),
    ]

    let snap = ResultsAggregator.build(
      events: events,
      members: members,
      config: cfg,
      range: .today,
      laneColorMap: ["haiyin": 0, "wechatkb": 1],
      now: now,
      timeZone: tz
    )

    // 仅正式任务：今天有效 5 件（4, 10, 20, 46, 180 分钟），异常剔除 1 件（T13）
    let s = snap.durationSummary
    XCTAssertEqual(s.validCount, 5)
    XCTAssertEqual(s.outlierCount, 1)
    // 总耗时 = (4 + 10 + 20 + 46 + 180) * 60 = 260 * 60 = 15600s，平均 = 52 分 = 3120s
    XCTAssertEqual(s.totalSeconds, 15_600, accuracy: 0.01)
    XCTAssertEqual(s.averageSeconds ?? -1, 3120, accuracy: 0.01)
    // 中位数 = 排第 3 个：20 分 = 1200s；最快 4 分 = 240s；最慢 180 分 = 10800s
    XCTAssertEqual(s.medianSeconds ?? -1, 1200, accuracy: 0.01)
    XCTAssertEqual(s.minSeconds ?? -1, 240, accuracy: 0.01)
    XCTAssertEqual(s.maxSeconds ?? -1, 10_800, accuracy: 0.01)

    // 昨天有效 2 件（20, 40 分），均 30 分 = 1800s；环比 = (3120 - 1800) / 1800 * 100 = +73.333%
    XCTAssertEqual(s.previousValidCount, 2)
    XCTAssertEqual(s.previousAverageSeconds ?? -1, 1800, accuracy: 0.01)
    XCTAssertEqual(s.changePercent ?? -999, (3120.0 - 1800.0) / 1800.0 * 100.0, accuracy: 0.01)

    // 异常任务仍在明细中并标记 isDurationOutlier = true
    let outlierEntry = snap.entries.first { $0.taskCode == "T13" }
    XCTAssertNotNil(outlierEntry)
    XCTAssertEqual(outlierEntry?.isDurationOutlier, true)
    let boundaryEntry = snap.entries.first { $0.taskCode == "W11" }
    XCTAssertEqual(boundaryEntry?.isDurationOutlier, false)

    // 5 档分桶刚好各 1 件
    XCTAssertEqual(snap.durationBuckets.count, 5)
    for bucket in snap.durationBuckets {
      XCTAssertEqual(bucket.count, 1, "分桶 \(bucket.kind.label) 应为 1 件")
    }

    // 按项目耗时分布：按平均耗时降序 -> wechatkb (均 113 分) 在前，haiyin (均 11.33 分) 在后
    XCTAssertEqual(snap.projectDurations.map(\.project), ["wechatkb", "haiyin"])
    let wkDur = snap.projectDurations[0]
    XCTAssertEqual(wkDur.validCount, 2)
    XCTAssertEqual(wkDur.outlierCount, 0)
    XCTAssertEqual(wkDur.averageSeconds, 113 * 60, accuracy: 0.01)
    // 偶数个样本中位数：(46 + 180) / 2 = 113 分
    XCTAssertEqual(wkDur.medianSeconds, 113 * 60, accuracy: 0.01)
    // wechatkb 昨天均 40 分 -> 环比 (113 - 40) / 40 * 100 = +182.5%
    XCTAssertEqual(wkDur.previousAverageSeconds ?? -1, 40 * 60, accuracy: 0.01)
    XCTAssertEqual(wkDur.changePercent ?? -999, 182.5, accuracy: 0.01)

    let adDur = snap.projectDurations[1]
    XCTAssertEqual(adDur.validCount, 3)
    XCTAssertEqual(adDur.outlierCount, 1)
    XCTAssertEqual(adDur.averageSeconds, (4.0 + 10.0 + 20.0) / 3.0 * 60.0, accuracy: 0.01)
    XCTAssertEqual(adDur.medianSeconds, 10 * 60, accuracy: 0.01)
    // haiyin 昨天均 20 分 -> 变快
    XCTAssertEqual(adDur.previousAverageSeconds ?? -1, 20 * 60, accuracy: 0.01)
    XCTAssertLessThan(adDur.changePercent ?? 0, 0)

    // 按工具耗时分布：codex (113分) > agy (20分，昨天无样本环比 nil) > claude (7分，较昨天 20分 变快 -65%)
    XCTAssertEqual(snap.toolDurations.map(\.tool), [.codex, .agy, .claude])
    XCTAssertNil(snap.toolDurations[1].previousAverageSeconds)
    XCTAssertNil(snap.toolDurations[1].changePercent)
    XCTAssertEqual(snap.toolDurations[2].averageSeconds, 7 * 60, accuracy: 0.01)
    XCTAssertEqual(snap.toolDurations[2].changePercent ?? -999, -65.0, accuracy: 0.01)
    XCTAssertEqual(snap.toolDurations[2].outlierCount, 1)

    // ProjectResult 同步携带总耗时供「按项目成果 - 按耗时」使用
    let wkProj = snap.projects.first { $0.project == "wechatkb" }
    XCTAssertEqual(wkProj?.validDurationTaskCount, 2)
    XCTAssertEqual(wkProj?.totalDurationSeconds ?? -1, 226 * 60, accuracy: 0.01)
  }

  func testWeekDurationVsPrevious7DaysAndDailySeries() {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    // 今天 2026-12-14 -> 本期近 7 天：12-08 ~ 12-14；前 7 天：12-01 ~ 12-07；11-30 应被排除
    let now = HaiyinTime.parse("2026-12-14T18:00:00+08:00")!

    let events: [HaiyinEvent] = [
      // 11-30（第 -14 天，早于前 7 天，不应计入上期）
      HaiyinEvent(ts: "2026-11-30T10:00:00+08:00", kind: "dispatch", project: "haiyin", task: "OLD", agent: "claude-1", by: nil, commit: nil, text: "", line: 1),
      HaiyinEvent(ts: "2026-11-30T11:30:00+08:00", kind: "merge", project: "haiyin", task: "OLD", agent: "claude-1", by: nil, commit: nil, text: "", line: 2),

      // 前 7 天（12-01 和 12-07）：20 分 + 40 分 -> 上期均 30 分
      HaiyinEvent(ts: "2026-12-01T10:00:00+08:00", kind: "dispatch", project: "haiyin", task: "P1", agent: "claude-1", by: nil, commit: nil, text: "", line: 3),
      HaiyinEvent(ts: "2026-12-01T10:20:00+08:00", kind: "merge", project: "haiyin", task: "P1", agent: "claude-1", by: nil, commit: nil, text: "", line: 4),

      HaiyinEvent(ts: "2026-12-07T10:00:00+08:00", kind: "dispatch", project: "haiyin", task: "P2", agent: "claude-1", by: nil, commit: nil, text: "", line: 5),
      HaiyinEvent(ts: "2026-12-07T10:40:00+08:00", kind: "merge", project: "haiyin", task: "P2", agent: "claude-1", by: nil, commit: nil, text: "", line: 6),

      // 本期近 7 天：12-08 (10分)、12-10 (20分 + 40分 -> 当日均 30分)、12-14 (10分 + 超 3h 异常)
      HaiyinEvent(ts: "2026-12-08T09:00:00+08:00", kind: "dispatch", project: "haiyin", task: "C1", agent: "claude-1", by: nil, commit: nil, text: "", line: 7),
      HaiyinEvent(ts: "2026-12-08T09:10:00+08:00", kind: "merge", project: "haiyin", task: "C1", agent: "claude-1", by: nil, commit: nil, text: "", line: 8),

      HaiyinEvent(ts: "2026-12-10T09:00:00+08:00", kind: "dispatch", project: "haiyin", task: "C2", agent: "claude-1", by: nil, commit: nil, text: "", line: 9),
      HaiyinEvent(ts: "2026-12-10T09:20:00+08:00", kind: "merge", project: "haiyin", task: "C2", agent: "claude-1", by: nil, commit: nil, text: "", line: 10),

      HaiyinEvent(ts: "2026-12-10T11:00:00+08:00", kind: "dispatch", project: "haiyin", task: "C3", agent: "agy-1", by: nil, commit: nil, text: "", line: 11),
      HaiyinEvent(ts: "2026-12-10T11:40:00+08:00", kind: "merge", project: "haiyin", task: "C3", agent: "agy-1", by: nil, commit: nil, text: "", line: 12),

      HaiyinEvent(ts: "2026-12-14T14:00:00+08:00", kind: "dispatch", project: "haiyin", task: "C4", agent: "agy-1", by: nil, commit: nil, text: "", line: 13),
      HaiyinEvent(ts: "2026-12-14T14:10:00+08:00", kind: "merge", project: "haiyin", task: "C4", agent: "agy-1", by: nil, commit: nil, text: "", line: 14),

      HaiyinEvent(ts: "2026-12-14T10:00:00+08:00", kind: "dispatch", project: "haiyin", task: "C5", agent: "agy-1", by: nil, commit: nil, text: "", line: 15),
      HaiyinEvent(ts: "2026-12-14T15:00:00+08:00", kind: "merge", project: "haiyin", task: "C5", agent: "agy-1", by: nil, commit: nil, text: "", line: 16),
    ]

    let snap = ResultsAggregator.build(
      events: events,
      members: [],
      config: HaiyinConfig(),
      range: .week,
      laneColorMap: ["haiyin": 0],
      now: now,
      timeZone: tz
    )

    // 本期有效 4 件（10, 20, 40, 10 分），均值 20 分 = 1200s；中位数 (10 + 20) / 2 = 15 分 = 900s
    let s = snap.durationSummary
    XCTAssertEqual(s.validCount, 4)
    XCTAssertEqual(s.outlierCount, 1)
    XCTAssertEqual(s.averageSeconds ?? -1, 1200, accuracy: 0.01)
    XCTAssertEqual(s.medianSeconds ?? -1, 900, accuracy: 0.01)

    // 前 7 天有效 2 件（20, 40 分），均值 30 分 = 1800s；环比 = (1200 - 1800) / 1800 * 100 = -33.33%
    XCTAssertEqual(s.previousValidCount, 2)
    XCTAssertEqual(s.previousAverageSeconds ?? -1, 1800, accuracy: 0.01)
    XCTAssertEqual(s.changePercent ?? -999, -100.0 / 3.0, accuracy: 0.01)

    // 7 天日均耗时序列：12-08 ~ 12-14 共 7 个点
    XCTAssertEqual(snap.dailyDurations.count, 7)
    XCTAssertEqual(snap.dailyDurations.first?.id, "2026-12-08")
    XCTAssertEqual(snap.dailyDurations.first?.averageSeconds ?? -1, 600, accuracy: 0.01)
    XCTAssertEqual(snap.dailyDurations[1].id, "2026-12-09")
    XCTAssertNil(snap.dailyDurations[1].averageSeconds)
    XCTAssertEqual(snap.dailyDurations[1].validCount, 0)
    XCTAssertEqual(snap.dailyDurations[2].id, "2026-12-10")
    XCTAssertEqual(snap.dailyDurations[2].validCount, 2)
    XCTAssertEqual(snap.dailyDurations[2].averageSeconds ?? -1, 1800, accuracy: 0.01)
    XCTAssertEqual(snap.dailyDurations.last?.id, "2026-12-14")
    XCTAssertEqual(snap.dailyDurations.last?.label, "今天")
    XCTAssertEqual(snap.dailyDurations.last?.validCount, 1)
    XCTAssertEqual(snap.dailyDurations.last?.outlierCount, 1)
    XCTAssertEqual(snap.dailyDurations.last?.averageSeconds ?? -1, 600, accuracy: 0.01)
  }

  func testChangePercentIsNilWhenPreviousPeriodHasNoValidTasks() {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    let now = HaiyinTime.parse("2026-12-14T18:00:00+08:00")!
    let events: [HaiyinEvent] = [
      HaiyinEvent(ts: "2026-12-14T10:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T1", agent: "claude-1", by: nil, commit: nil, text: "", line: 1),
      HaiyinEvent(ts: "2026-12-14T10:12:00+08:00", kind: "merge", project: "haiyin", task: "T1", agent: "claude-1", by: nil, commit: nil, text: "", line: 2),
    ]

    let snap = ResultsAggregator.build(
      events: events,
      members: [],
      config: HaiyinConfig(),
      range: .today,
      laneColorMap: [:],
      now: now,
      timeZone: tz
    )

    XCTAssertEqual(snap.durationSummary.validCount, 1)
    XCTAssertEqual(snap.durationSummary.previousValidCount, 0)
    XCTAssertNil(snap.durationSummary.previousAverageSeconds)
    XCTAssertNil(snap.durationSummary.changePercent)
    XCTAssertNil(snap.projectDurations.first?.changePercent)
    XCTAssertNil(snap.toolDurations.first?.changePercent)
  }

  // MARK: - T109 已完成任务卡片单测

  func testCompletedCardsMergeReworkPreserveSuffixesAndUnnumbered() throws {
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("t109-rework-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let f1 = tmp.appendingPathComponent("w1.jsonl").path
    let f2 = tmp.appendingPathComponent("w2.jsonl").path
    try #"{"timestamp":"2026-12-14T02:10:00Z","message":{"id":"m1","usage":{"input_tokens":100,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":400}}}"#
      .write(toFile: f1, atomically: true, encoding: .utf8)
    try #"{"timestamp":"2026-12-14T03:10:00Z","message":{"id":"m2","usage":{"input_tokens":200,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":800}}}"#
      .write(toFile: f2, atomically: true, encoding: .utf8)

    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    let now = HaiyinTime.parse("2026-12-14T18:00:00+08:00")!

    let members: [MemberRecord] = [
      MemberRecord(id: "claude-t62", name: "Claude · T62", tool: .claude, sessionFile: f1, path: "/tmp/w1", project: "haiyin", role: .worker, updatedAt: "2026-12-14T11:00:00+08:00"),
      MemberRecord(id: "claude-t62-r2", name: "Claude · T62 返工", tool: .claude, sessionFile: f2, path: "/tmp/w2", project: "haiyin", role: .worker, updatedAt: "2026-12-14T12:00:00+08:00"),
    ]

    let events: [HaiyinEvent] = [
      // T62a 两次合并（返工 1 次），第一轮 10 分（f1: 500 tok），第二轮重新派活 15 分（f2: 1000 tok）
      HaiyinEvent(ts: "2026-12-14T10:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T62a", agent: "claude-t62", by: "codex-haiyin", commit: nil, text: "派活 T62a：主列表布局", line: 1),
      HaiyinEvent(ts: "2026-12-14T10:10:00+08:00", kind: "merge", project: "haiyin", task: "T62a", agent: "claude-t62", by: "codex-haiyin", commit: "aaa1111", text: "合并 T62a：初版", line: 2),
      HaiyinEvent(ts: "2026-12-14T11:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T62a", agent: "claude-t62-r2", by: "codex-haiyin", commit: nil, text: "派活 T62a：返工修边界", line: 3),
      HaiyinEvent(ts: "2026-12-14T11:15:00+08:00", kind: "merge", project: "haiyin", task: "T62a", agent: "claude-t62-r2", by: "codex-haiyin", commit: "bbb2222", text: "合并 T62a：返工完成", line: 4),

      // T62b 是不同后缀，必须保留为独立卡片，且不可借用 T62a 的派活时间
      HaiyinEvent(ts: "2026-12-14T12:00:00+08:00", kind: "merge", project: "haiyin", task: "T62b", agent: "claude-deleted", by: "codex-haiyin", commit: "ccc3333", text: "合并 T62b：子页详情", line: 5),

      // 两条无编号 merge，各自保持独立
      HaiyinEvent(ts: "2026-12-14T13:00:00+08:00", kind: "merge", project: "haiyin", task: nil, agent: "codex-quick1", by: "codex-haiyin", commit: "ddd4444", text: "临时修个样式", line: 6),
      HaiyinEvent(ts: "2026-12-14T13:30:00+08:00", kind: "merge", project: "haiyin", task: nil, agent: "codex-quick2", by: "codex-haiyin", commit: "eee5555", text: "补充日志字段", line: 7),
    ]

    var cfg = HaiyinConfig()
    cfg.workspaces = [HaiyinProject(name: "haiyin", path: "/tmp/h", note: nil, icon: "tray.fill", color: "indigo", pinned: false, displayName: "海印")]

    let snap = ResultsAggregator.build(
      events: events,
      members: members,
      config: cfg,
      range: .today,
      laneColorMap: ["haiyin": 0],
      now: now,
      timeZone: tz,
      taskTitles: ["haiyin": ["T62a": "完成任务卡片主列表"]]
    )

    // 卡片数：T62a(合并返工) + T62b + 2 条无编号 = 4 张
    XCTAssertEqual(snap.completedCards.count, 4)
    XCTAssertEqual(snap.completedUniqueTaskCount, 4)
    // 原 entries 不受污染，仍含 5 条原始 merge
    XCTAssertEqual(snap.completedTasks, 5)

    let cardA = snap.completedCards.first { $0.taskCode == "T62a" }
    XCTAssertEqual(cardA?.mergeCount, 2)
    XCTAssertEqual(cardA?.reworkCount, 1)
    XCTAssertEqual(cardA?.records.count, 2)
    XCTAssertEqual(cardA?.title, "完成任务卡片主列表")
    XCTAssertEqual(cardA?.titleSource, .todo)
    // 两轮派活耗时累加：10 分 + 15 分 = 25 分（不包含中间 50 分钟间隔）
    XCTAssertEqual(cardA?.durationSeconds ?? -1, 25 * 60, accuracy: 0.01)
    XCTAssertEqual(cardA?.usage?.totalTokens, 1500)
    XCTAssertEqual(cardA?.participants, ["Claude · T62", "Claude · T62 返工"])
    XCTAssertEqual(cardA?.projectIcon, "tray.fill")
    XCTAssertEqual(cardA?.projectColorName, "indigo")

    // T62b 独立保留，缺 dispatch 不可借 T62a，成员已删也展示
    let cardB = snap.completedCards.first { $0.taskCode == "T62b" }
    XCTAssertNotNil(cardB)
    XCTAssertEqual(cardB?.mergeCount, 1)
    XCTAssertNil(cardB?.startedAt)
    XCTAssertNil(cardB?.durationSeconds)
    XCTAssertEqual(cardB?.isDeletedMember, true)
    XCTAssertEqual(cardB?.agentDisplayName, "claude-deleted")
    XCTAssertEqual(cardB?.tool, .claude)
    XCTAssertEqual(cardB?.title, "子页详情")

    // 无编号事件各自独立
    let unnumbered = snap.completedCards.filter { $0.taskCode == nil }
    XCTAssertEqual(unnumbered.count, 2)
  }

  func testCompletedCardsCrossDayAttributionAndTimeRangeFormat() {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    let now = HaiyinTime.parse("2026-12-14T18:00:00+08:00")!

    let events: [HaiyinEvent] = [
      // 1) 昨天 22:00 派活，今天 09:30 合并 → 归属今天，跨日显示双边日期
      HaiyinEvent(ts: "2026-12-13T22:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T101", agent: "claude-w1", by: nil, commit: nil, text: "派活 T101：跨夜实现", line: 1),
      HaiyinEvent(ts: "2026-12-14T09:30:00+08:00", kind: "merge", project: "haiyin", task: "T101", agent: "claude-w1", by: nil, commit: "c1", text: "合并 T101", line: 2),

      // 2) 昨天 16:00 第一次合并，今天 14:20 返工再次合并 → 按最后完成归属今天，并标返工 1 次
      HaiyinEvent(ts: "2026-12-13T15:40:00+08:00", kind: "dispatch", project: "haiyin", task: "T102", agent: "codex-w1", by: nil, commit: nil, text: "派活 T102：返工跨天任务", line: 3),
      HaiyinEvent(ts: "2026-12-13T16:00:00+08:00", kind: "merge", project: "haiyin", task: "T102", agent: "codex-w1", by: nil, commit: "c2", text: "合并 T102", line: 4),
      HaiyinEvent(ts: "2026-12-14T14:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T102", agent: "codex-w1", by: nil, commit: nil, text: "派活 T102：返工修复", line: 5),
      HaiyinEvent(ts: "2026-12-14T14:20:00+08:00", kind: "merge", project: "haiyin", task: "T102", agent: "codex-w1", by: nil, commit: "c3", text: "合并 T102", line: 6),

      // 3) 昨天完成、今天无新合并 → 今天视图不出现，近 7 天视图出现
      HaiyinEvent(ts: "2026-12-13T11:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T100", agent: "agy-w1", by: nil, commit: nil, text: "派活 T100：昨日任务", line: 7),
      HaiyinEvent(ts: "2026-12-13T11:25:00+08:00", kind: "merge", project: "haiyin", task: "T100", agent: "agy-w1", by: nil, commit: "c0", text: "合并 T100", line: 8),
    ]

    let todaySnap = ResultsAggregator.build(
      events: events,
      members: [],
      config: HaiyinConfig(),
      range: .today,
      laneColorMap: ["haiyin": 0],
      now: now,
      timeZone: tz
    )
    XCTAssertEqual(todaySnap.completedCards.map(\.taskCode), ["T102", "T101"])

    let t101 = todaySnap.completedCards.first { $0.taskCode == "T101" }!
    XCTAssertTrue(t101.isCrossDay(in: tz))
    XCTAssertEqual(
      CompletedTasksQuery.timeRangeText(startedAt: t101.startedAt, completedAt: t101.completedAt, range: .today, now: now, timeZone: tz),
      "12-13 22:00 → 12-14 09:30"
    )

    let t102 = todaySnap.completedCards.first { $0.taskCode == "T102" }!
    XCTAssertEqual(t102.mergeCount, 2)
    XCTAssertEqual(t102.reworkCount, 1)
    // 两轮工作耗时：20 分 + 20 分 = 40 分
    XCTAssertEqual(t102.durationSeconds ?? -1, 40 * 60, accuracy: 0.01)

    let weekSnap = ResultsAggregator.build(
      events: events,
      members: [],
      config: HaiyinConfig(),
      range: .week,
      laneColorMap: ["haiyin": 0],
      now: now,
      timeZone: tz
    )
    XCTAssertEqual(weekSnap.completedCards.map(\.taskCode), ["T102", "T101", "T100"])
  }

  func testCompletedCardsDeployFilteringTitlePriorityAndBrainTokenIsolation() throws {
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("t109-filter-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let brainFile = tmp.appendingPathComponent("brain.jsonl").path
    let sharedWorkerFile = tmp.appendingPathComponent("worker.jsonl").path
    try #"{"timestamp":"2026-12-14T02:00:00Z","message":{"id":"b1","usage":{"input_tokens":5000,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":5000}}}"#
      .write(toFile: brainFile, atomically: true, encoding: .utf8)
    try #"{"timestamp":"2026-12-14T02:05:00Z","message":{"id":"w1","usage":{"input_tokens":300,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":700}}}"#
      .write(toFile: sharedWorkerFile, atomically: true, encoding: .utf8)

    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    let now = HaiyinTime.parse("2026-12-14T18:00:00+08:00")!

    let members: [MemberRecord] = [
      MemberRecord(id: "codex-haiyin", name: "海印大脑", tool: .codex, sessionFile: brainFile, path: "/tmp/b", project: "haiyin", role: .brain, updatedAt: "2026-12-14T15:00:00+08:00"),
      MemberRecord(id: "claude-ship-wip", name: "投产会话（未发版）", tool: .claude, sessionFile: nil, path: "/tmp/ship", project: "haiyin", role: .worker, updatedAt: "2026-12-14T15:00:00+08:00"),
      MemberRecord(id: "claude-qa", name: "验收员", tool: .claude, sessionFile: nil, path: "/tmp/qa", project: "haiyin", role: .qa, updatedAt: "2026-12-14T15:00:00+08:00"),
      MemberRecord(id: "claude-w1", name: "Claude 工人", tool: .claude, sessionFile: sharedWorkerFile, path: "/tmp/w1", project: "haiyin", role: .worker, updatedAt: "2026-12-14T15:00:00+08:00"),
    ]

    let events: [HaiyinEvent] = [
      // 1) 自动开场白 dispatch，应过滤开场白并兜底清理 merge 文本
      HaiyinEvent(
        ts: "2026-12-14T09:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T109",
        agent: "claude-w1", by: "codex-haiyin", commit: nil,
        text: "你是 T109 工人（大脑 codex-haiyin）。先读 ~/Documents/海印/config/rules/WORKER.md 和 docs/tasks/T109.md，做完 haiyin say @codex-haiyin --file 汇报。",
        line: 1
      ),
      HaiyinEvent(
        ts: "2026-12-14T09:18:00+08:00", kind: "merge", project: "haiyin", task: "T109",
        agent: "claude-w1", by: "codex-haiyin", commit: "abc1234",
        text: "合并 T109：成果页已完成任务卡片（claude-w1 实现）",
        line: 2
      ),

      // 2) 同一个工人会话再完成 T110：Token 必须去重，不能重复记 1000
      HaiyinEvent(ts: "2026-12-14T09:20:00+08:00", kind: "dispatch", project: "haiyin", task: "T110", agent: "claude-w1", by: "codex-haiyin", commit: nil, text: "派活 T110：优化筛选条样式", line: 3),
      HaiyinEvent(ts: "2026-12-14T09:30:00+08:00", kind: "merge", project: "haiyin", task: "T110", agent: "claude-w1", by: "codex-haiyin", commit: "def5678", text: "合并 T110", line: 4),

      // 3) 大脑直接完成（甚至 agent 填成大脑 ID）：绝不把整段大脑 10000 token 记到单任务卡上
      HaiyinEvent(ts: "2026-12-14T10:00:00+08:00", kind: "merge", project: "haiyin", task: "T111", agent: "codex-haiyin", by: "codex-haiyin", commit: "ghi9999", text: "T111：大脑微调文案", line: 5),

      // 4) 真实发版事件（成员已删），应保留并标发版
      HaiyinEvent(ts: "2026-12-14T11:00:00+08:00", kind: "deploy", project: "haiyin", task: nil, agent: "codex-ship-deleted", by: "codex-haiyin", commit: "rel1234", text: "海印 v2.3.0 正式发版", line: 6),

      // 5) 非完成事件：纯 dispatch、verify、report，不应生成完成卡片
      HaiyinEvent(ts: "2026-12-14T11:30:00+08:00", kind: "dispatch", project: "haiyin", task: "T112", agent: "claude-w1", by: "codex-haiyin", commit: nil, text: "派活 T112：进行中任务", line: 7),
      HaiyinEvent(ts: "2026-12-14T11:40:00+08:00", kind: "verify", project: "haiyin", task: "T109", agent: "claude-qa", by: "codex-haiyin", commit: nil, text: "验收通过", line: 8),
      HaiyinEvent(ts: "2026-12-14T11:50:00+08:00", kind: "report", project: "haiyin", task: "T112", agent: "claude-w1", by: "codex-haiyin", commit: nil, text: "汇报进度", line: 9),
    ]

    let snap = ResultsAggregator.build(
      events: events,
      members: members,
      config: HaiyinConfig(),
      range: .today,
      laneColorMap: ["haiyin": 0],
      now: now,
      timeZone: tz
    )

    // 只有 3 条 merge + 1 条真实 deploy = 4 张卡片（排除大脑调度、未完成投产、验收员、纯 dispatch/verify/report）
    XCTAssertEqual(snap.completedCards.count, 4)

    let t109 = snap.completedCards.first { $0.taskCode == "T109" }!
    XCTAssertEqual(t109.title, "成果页已完成任务卡片")
    XCTAssertEqual(t109.titleSource, .merge)
    XCTAssertEqual(t109.usage?.totalTokens, 1000)
    XCTAssertEqual(ResultsAggregator.cleanTitle("合并 T107：AI 群成员名加项目前缀 (agy dev)", task: "T107"), "AI 群成员名加项目前缀")

    let t110 = snap.completedCards.first { $0.taskCode == "T110" }!
    XCTAssertEqual(t110.title, "优化筛选条样式")
    XCTAssertEqual(t110.titleSource, .dispatch)
    // 同会话文件去重：T110 不重复计 1000
    XCTAssertNil(t110.usage)
    XCTAssertTrue(t110.tokenNote?.contains("不重复") == true)

    let t111 = snap.completedCards.first { $0.taskCode == "T111" }!
    XCTAssertNil(t111.usage)
    XCTAssertEqual(t111.countedInBrain, true)
    XCTAssertNil(t111.startedAt)
    XCTAssertNil(t111.durationSeconds)
    XCTAssertEqual(
      CompletedTasksQuery.timeRangeText(startedAt: t111.startedAt, completedAt: t111.completedAt, range: .today, now: now, timeZone: tz),
      "— → 10:00"
    )

    let dep = snap.completedCards.first { $0.isDeploy }!
    XCTAssertEqual(dep.title, "海印 v2.3.0 正式发版")
    XCTAssertEqual(dep.isDeletedMember, true)
    XCTAssertEqual(dep.agentDisplayName, "codex-ship-deleted")
    XCTAssertEqual(dep.tool, .codex)
    XCTAssertNil(dep.startedAt)
    XCTAssertNil(dep.durationSeconds)
  }

  func testCompletedCardsFilterSortAndPagination() {
    let base = HaiyinTime.parse("2026-12-14T08:00:00+08:00")!
    var cards: [CompletedTaskCard] = []
    for i in 1...130 {
      let proj = (i % 3 == 0) ? "wechatkb" : "haiyin"
      let projName = (proj == "wechatkb") ? "微信流" : "海印"
      let completed = base.addingTimeInterval(TimeInterval(i * 60))
      let dur: TimeInterval? = (i == 5) ? nil : TimeInterval((200 - i) * 60)
      let tok: SessionTokenUsage? = (i == 7) ? nil : SessionTokenUsage(
        inputTokens: i * 100,
        outputTokens: i * 50,
        cacheReadTokens: 0,
        turns: 1,
        model: nil
      )
      cards.append(CompletedTaskCard(
        id: "c-\(i)",
        kind: .task,
        project: proj,
        projectDisplayName: projName,
        projectIcon: "folder.fill",
        projectColorName: nil,
        projectColorIndex: proj == "haiyin" ? 0 : 1,
        taskCode: "T\(i)",
        title: "任务 \(i)",
        titleSource: .todo,
        startedAt: dur.map { completed.addingTimeInterval(-$0) },
        completedAt: completed,
        durationSeconds: dur,
        tool: .claude,
        role: .worker,
        agentId: "claude-\(i)",
        agentDisplayName: "工人 \(i)",
        isDeletedMember: false,
        participants: ["工人 \(i)"],
        mergeCount: 1,
        usage: tok,
        tokenNote: nil,
        countedInBrain: false,
        sessionFiles: [],
        records: []
      ))
    }

    // 1. 项目筛选计数（全部 130，海印 87，微信流 43）
    let filters = CompletedTasksQuery.projectFilters(for: cards)
    XCTAssertEqual(filters.map(\.displayName), ["全部", "海印", "微信流"])
    XCTAssertEqual(filters.map(\.count), [130, 87, 43])

    // 2. 默认完成倒序
    let byTime = CompletedTasksQuery.filteredAndSorted(cards, project: nil, sort: .completedAt)
    XCTAssertEqual(byTime.first?.taskCode, "T130")
    XCTAssertEqual(byTime.last?.taskCode, "T1")

    // 3. 耗时倒序（缺失排最后）
    let byDur = CompletedTasksQuery.filteredAndSorted(cards, project: nil, sort: .duration)
    XCTAssertEqual(byDur.first?.taskCode, "T1")
    XCTAssertEqual(byDur.last?.taskCode, "T5")

    // 4. Token 倒序（缺失排最后）
    let byTok = CompletedTasksQuery.filteredAndSorted(cards, project: nil, sort: .tokens)
    XCTAssertEqual(byTok.first?.taskCode, "T130")
    XCTAssertEqual(byTok.last?.taskCode, "T7")

    // 5. 分页：每批 60 张（60 -> 120 -> 130）
    XCTAssertEqual(CompletedTasksQuery.pageSize, 60)
    let p1 = CompletedTasksQuery.paginate(byTime, limit: CompletedTasksQuery.pageSize)
    XCTAssertEqual(p1.items.count, 60)
    XCTAssertEqual(p1.remaining, 70)
    XCTAssertTrue(p1.hasMore)

    let p2 = CompletedTasksQuery.paginate(byTime, limit: CompletedTasksQuery.pageSize * 2)
    XCTAssertEqual(p2.items.count, 120)
    XCTAssertEqual(p2.remaining, 10)
    XCTAssertTrue(p2.hasMore)

    let p3 = CompletedTasksQuery.paginate(byTime, limit: CompletedTasksQuery.pageSize * 3)
    XCTAssertEqual(p3.items.count, 130)
    XCTAssertEqual(p3.remaining, 0)
    XCTAssertFalse(p3.hasMore)

    // 6. 筛选单项目并重置分页到 60
    let wechatOnly = CompletedTasksQuery.filteredAndSorted(cards, project: "wechatkb", sort: .completedAt)
    let pw = CompletedTasksQuery.paginate(wechatOnly, limit: CompletedTasksQuery.pageSize)
    XCTAssertEqual(pw.items.count, 43)
    XCTAssertEqual(pw.remaining, 0)
    XCTAssertFalse(pw.hasMore)
  }

  // MARK: - T114 「全部」范围与按天分组单测

  func testAllRangeIncludesHistoricalEventsWithoutCutoff() {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    let now = HaiyinTime.parse("2026-12-15T17:00:00+08:00")!

    let events: [HaiyinEvent] = [
      // 30 天前
      HaiyinEvent(ts: "2026-11-15T10:00:00+08:00", kind: "dispatch", project: "haiyin", task: "T1", agent: "claude-1", by: nil, commit: nil, text: "派活 T1：历史功能", line: 1),
      HaiyinEvent(ts: "2026-11-15T10:25:00+08:00", kind: "merge", project: "haiyin", task: "T1", agent: "claude-1", by: nil, commit: "c1", text: "合并 T1：历史功能", line: 2),
      // 10 天前（超出近 7 天）
      HaiyinEvent(ts: "2026-12-05T14:00:00+08:00", kind: "deploy", project: "haiyin", task: nil, agent: "claude-ship", by: nil, commit: "d1", text: "海印 v2.0 发版", line: 3),
      // 昨天
      HaiyinEvent(ts: "2026-12-14T15:00:00+08:00", kind: "merge", project: "haiyin", task: "T2", agent: "codex-1", by: nil, commit: "c2", text: "合并 T2：昨日任务", line: 4),
      // 今天
      HaiyinEvent(ts: "2026-12-15T11:00:00+08:00", kind: "merge", project: "haiyin", task: "T3", agent: "agy-1", by: nil, commit: "c3", text: "合并 T3：今日任务", line: 5),
    ]

    let todaySnap = ResultsAggregator.build(
      events: events, members: [], config: HaiyinConfig(),
      range: .today, laneColorMap: ["haiyin": 0], now: now, timeZone: tz
    )
    XCTAssertEqual(todaySnap.completedCards.count, 1)

    let weekSnap = ResultsAggregator.build(
      events: events, members: [], config: HaiyinConfig(),
      range: .week, laneColorMap: ["haiyin": 0], now: now, timeZone: tz
    )
    XCTAssertEqual(weekSnap.completedCards.count, 2)

    let allSnap = ResultsAggregator.build(
      events: events, members: [], config: HaiyinConfig(),
      range: .all, laneColorMap: ["haiyin": 0], now: now, timeZone: tz
    )
    XCTAssertEqual(allSnap.completedCards.count, 4)
    XCTAssertEqual(allSnap.completedCards.map(\.title), ["今日任务", "昨日任务", "海印 v2.0 发版", "历史功能"])
    // 「全部」范围无上期环比
    XCTAssertEqual(allSnap.durationSummary.previousValidCount, 0)
    XCTAssertNil(allSnap.durationSummary.changePercent)
  }

  func testGroupByDayTitlesCrossDayAndCompletedTimeText() {
    let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    // 2026-12-15 是周二，2026-12-14 周一（昨天），2026-12-13 周日，2026-12-12 周六
    let now = HaiyinTime.parse("2026-12-15T18:00:00+08:00")!

    func makeCard(id: String, ts: String) -> CompletedTaskCard {
      CompletedTaskCard(
        id: id,
        kind: .task,
        project: "haiyin",
        projectDisplayName: "海印",
        projectIcon: "folder.fill",
        projectColorName: "indigo",
        projectColorIndex: 0,
        taskCode: id,
        title: "任务 \(id)",
        titleSource: .todo,
        startedAt: nil,
        completedAt: HaiyinTime.parse(ts)!,
        durationSeconds: 600,
        tool: .claude,
        role: .worker,
        agentId: "claude-w",
        agentDisplayName: "工人",
        isDeletedMember: false,
        participants: ["工人"],
        mergeCount: 1,
        usage: nil,
        tokenNote: nil,
        countedInBrain: false,
        sessionFiles: [],
        records: []
      )
    }

    let cards: [CompletedTaskCard] = [
      makeCard(id: "T1", ts: "2026-12-15T16:30:00+08:00"),
      makeCard(id: "T2", ts: "2026-12-15T09:05:00+08:00"),
      makeCard(id: "T3", ts: "2026-12-14T21:15:00+08:00"),
      makeCard(id: "T4", ts: "2026-12-13T18:00:00+08:00"),
      makeCard(id: "T5", ts: "2026-12-12T11:20:00+08:00"),
    ]

    let groups = CompletedTasksQuery.groupByDay(cards, now: now, timeZone: tz)
    XCTAssertEqual(groups.count, 4)
    XCTAssertEqual(groups.map(\.headerTitle), [
      "今天 · 2 个",
      "昨天 · 1 个",
      "12-13 周日 · 1 个",
      "12-12 周六 · 1 个",
    ])
    XCTAssertEqual(groups[0].cards.map(\.id), ["T1", "T2"])

    // 分页截断时传入全量 dayCounts，吸顶标题保持真实总数
    let fullCounts = CompletedTasksQuery.dayCounts(for: cards, timeZone: tz)
    let partialGroups = CompletedTasksQuery.groupByDay(Array(cards.prefix(1)), totalCountsByDay: fullCounts, now: now, timeZone: tz)
    XCTAssertEqual(partialGroups.count, 1)
    XCTAssertEqual(partialGroups[0].headerTitle, "今天 · 2 个")
    XCTAssertEqual(partialGroups[0].cards.count, 1)

    // 卡片右侧完成时间格式：今天 HH:mm，非今天 MM-dd HH:mm
    XCTAssertEqual(CompletedTasksQuery.completedTimeText(cards[0].completedAt, now: now, timeZone: tz), "16:30")
    XCTAssertEqual(CompletedTasksQuery.completedTimeText(cards[2].completedAt, now: now, timeZone: tz), "12-14 21:15")
    XCTAssertEqual(CompletedTasksQuery.completedTimeText(cards[4].completedAt, now: now, timeZone: tz), "12-12 11:20")
  }
}
