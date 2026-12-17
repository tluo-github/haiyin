import Foundation
import XCTest
@testable import HaiyinApp

final class TodoBoardAndMindMapTests: XCTestCase {

  // MARK: - TodoBoard.parse：同时认「编号」和「条目」列

  func testParseRecognizesNumberColumnHeader() {
    let md = """
    # 海印待办

    ## 任务表

    | 编号 | 内容 | 谁做 | 状态 |
    |---|---|---|---|
    | T71 | 收件面板选已有会话接着处理 | agy-t71 | 进行中 |
    | T73 | 会话行任务标签取错：优先用 members.json | 待派 | 待办 |
    | T74 | **全景脑图修复**：移到最后 + 多项目展开 | agy-t74 | 进行中 |
    | T5b | 知量云端跨电脑协调 | — | 暂缓 |
    """

    let board = TodoBoard.parse(project: "haiyin", file: "/tmp/haiyin/TODO.md", text: md)
    XCTAssertEqual(board.sections, ["任务表"])
    XCTAssertEqual(board.items.map(\.id), ["T71", "T73", "T74", "T5b"])
    XCTAssertEqual(board.items[0].column, .active)
    XCTAssertEqual(board.items[0].owner, "agy-t71")
    XCTAssertEqual(board.items[1].column, .waiting)
    XCTAssertEqual(board.items[1].title, "会话行任务标签取错")
    XCTAssertEqual(board.items[2].title, "全景脑图修复")
    XCTAssertEqual(board.items[2].detail, "移到最后 + 多项目展开")
    XCTAssertEqual(board.items[3].column, .paused)
  }

  func testParseStillRecognizesLegacyItemColumnHeader() {
    let md = """
    ## 计划

    | 条目 | 内容 | 负责 | 状态 |
    |---|---|---|---|
    | T10 | **老格式任务**：保持兼容 | codex | 已合并 |
    | T11 | 新需求 | claude | 待验收 |
    """

    let board = TodoBoard.parse(project: "quotlet", file: "/tmp/quotlet/TODO.md", text: md)
    XCTAssertEqual(board.items.map(\.id), ["T10", "T11"])
    XCTAssertEqual(board.items[0].column, .done)
    XCTAssertEqual(board.items[1].column, .review)
  }

  // MARK: - 脑图融合 events.jsonl 合并记录与去重

  func testBuildTasksMergesEventsAndDeduplicatesWithTodoPriority() {
    let md = """
    ## 任务表

    | 编号 | 内容 | 谁做 | 状态 |
    |---|---|---|---|
    | T74 | **脑图修复**：多项目展开 | agy-t74 | 进行中 |
    | T60 | **TODO 里的详细标题**：以清单为准 | claude-t60 | 已合并 |
    """
    let board = TodoBoard.parse(project: "haiyin", file: "/tmp/haiyin/TODO.md", text: md)

    func makeEvent(ts: String, kind: String, project: String, task: String, agent: String? = nil, text: String) -> HaiyinEvent {
      var e = HaiyinEvent(ts: ts, kind: kind, project: project, task: task, agent: agent, by: "claude-haiyin", commit: nil, text: text)
      e.date = ISO.date(ts)
      return e
    }

    let events: [HaiyinEvent] = [
      // T68：已从 TODO.md 归档移除，有派活 + 两次合并（应合并去重保留较晚的）
      makeEvent(ts: "2026-12-14T16:50:00+08:00", kind: "dispatch", project: "haiyin", task: "T68", agent: "agy-t68", text: "派活 T68"),
      makeEvent(ts: "2026-12-14T17:10:00+08:00", kind: "merge", project: "haiyin", task: "T68", agent: "agy-t68", text: "合并 T68：初版"),
      makeEvent(ts: "2026-12-14T17:14:56+08:00", kind: "merge", project: "haiyin", task: "T68", agent: "agy-t68", text: "合并 T68：撤海印助手 AI，改名全景"),
      // T60：同时在 TODO.md 与 events.jsonl，应按任务 ID 去重，以 TODO.md 标题优先，但吃上合并时间
      makeEvent(ts: "2026-12-14T14:20:00+08:00", kind: "merge", project: "haiyin", task: "T60", agent: "claude-t60", text: "合并 T60：事件简短标题"),
      // T56：带 + 号的复合描述不应被错切成 "+ T56b..."
      makeEvent(ts: "2026-12-14T11:36:09+08:00", kind: "merge", project: "haiyin", task: "T56", agent: "agy-t56b", text: "T56 + T56b 海印助手页面"),
      // T74：TODO.md 里仍在进行中，即使有同名 merge 事件也以 TODO.md 优先，不重复出已完成卡片
      makeEvent(ts: "2026-12-14T17:20:00+08:00", kind: "merge", project: "haiyin", task: "T74", agent: "agy-t74", text: "合并 T74"),
      // 其他项目的 merge 不应混入 haiyin
      makeEvent(ts: "2026-12-14T17:13:36+08:00", kind: "merge", project: "WeChatKB", task: "W1", agent: "agy-w1", text: "合并 W1：微信流不留 zip"),
    ]

    var merges = MergeTimes()
    for e in events { merges.record(e) }

    let tasks = TaskBoardView.buildTasks(project: "haiyin", board: board, events: events, merges: merges)

    // 应有 4 条去重任务：T74(进行中)、T60(已完成)、T68(已完成)、T56(已完成)
    XCTAssertEqual(Set(tasks.map(\.id)), Set(["T74", "T60", "T68", "T56"]))
    XCTAssertEqual(tasks.filter { $0.id == "T60" }.count, 1)
    XCTAssertEqual(tasks.filter { $0.id == "T68" }.count, 1)
    XCTAssertEqual(tasks.filter { $0.id == "T74" }.count, 1)
    XCTAssertFalse(tasks.contains { $0.id == "W1" })

    let t74 = tasks.first { $0.id == "T74" }
    XCTAssertEqual(t74?.branch, .active)

    let t60 = tasks.first { $0.id == "T60" }
    XCTAssertEqual(t60?.branch, .done)
    XCTAssertEqual(t60?.item.title, "TODO 里的详细标题", "同 ID 任务应以 TODO.md 条目优先")
    XCTAssertEqual(t60?.merged, ISO.date("2026-12-14T14:20:00+08:00"))

    let t68 = tasks.first { $0.id == "T68" }
    XCTAssertEqual(t68?.branch, .done)
    XCTAssertEqual(t68?.item.title, "撤海印助手 AI，改名全景")
    XCTAssertEqual(t68?.item.owner, "agy-t68")
    XCTAssertEqual(t68?.start, ISO.date("2026-12-14T16:50:00+08:00"))
    XCTAssertEqual(t68?.merged, ISO.date("2026-12-14T17:14:56+08:00"))

    let t56 = tasks.first { $0.id == "T56" }
    XCTAssertEqual(t56?.item.title, "T56 + T56b 海印助手页面")
  }

  func testBuildTasksForProjectWithoutTodoFileShowsMergedTasks() {
    var e1 = HaiyinEvent(
      ts: "2026-12-14T17:13:36+08:00", kind: "merge", project: "WeChatKB",
      task: "W1", agent: "agy-w1", by: "claude-haiyin",
      text: "合并 W1：微信流不留 zip、只交新增"
    )
    e1.date = ISO.date(e1.ts)
    var e2 = HaiyinEvent(
      ts: "2026-12-14T15:24:43+08:00", kind: "merge", project: "WeChatKB",
      task: "T62d", agent: "codex-t62d", by: "claude-haiyin",
      text: "合并 T62d：微信流关于页家族行加指月"
    )
    e2.date = ISO.date(e2.ts)

    let tasks = TaskBoardView.buildTasks(project: "WeChatKB", board: nil, events: [e1, e2])
    XCTAssertEqual(tasks.count, 2)
    XCTAssertTrue(tasks.allSatisfy { $0.branch == .done })

    let cal = CompletionCalendar(now: ISO.date("2026-12-14T18:00:00+08:00")!, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!)
    let completed = CompletedTasks(tasks: tasks, calendar: cal, preferred: .today, expanded: false)
    XCTAssertEqual(completed.groups[.today]?.count, 2)
    XCTAssertEqual(completed.visible.map(\.id), ["W1", "T62d"])
  }

  // MARK: - 多项目同时展开状态切换

  func testMultiProjectExpansionToggleAndCollapseAll() {
    let desk = Haiyin()
    XCTAssertTrue(desk.expandedBoardProjects.isEmpty)
    XCTAssertNil(desk.focusedBoardProject)

    desk.toggleBoardExpanded("haiyin")
    XCTAssertEqual(desk.expandedBoardProjects, ["haiyin"])
    XCTAssertEqual(desk.focusedBoardProject, "haiyin")

    // 再展开第二个项目，不挤掉第一个
    desk.toggleBoardExpanded("quotlet")
    XCTAssertEqual(desk.expandedBoardProjects, ["haiyin", "quotlet"])
    XCTAssertEqual(desk.focusedBoardProject, "quotlet")

    // 只收起第二个，第一个保持展开，焦点自动回到剩余展开项目
    desk.toggleBoardExpanded("quotlet")
    XCTAssertEqual(desk.expandedBoardProjects, ["haiyin"])
    XCTAssertEqual(desk.focusedBoardProject, "haiyin")

    // 全部收起清空集合与焦点
    desk.toggleBoardExpanded("WeChatKB")
    desk.collapseAllBoards()
    XCTAssertTrue(desk.expandedBoardProjects.isEmpty)
    XCTAssertNil(desk.focusedBoardProject)
  }
}
