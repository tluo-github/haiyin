import XCTest
@testable import HaiyinApp

final class ToolStepNoteTests: XCTestCase {
  private var tempURLs: [URL] = []

  override func tearDownWithError() throws {
    for u in tempURLs { try? FileManager.default.removeItem(at: u) }
    tempURLs = []
  }

  private func makeTempFile(_ content: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("toolstep-note-\(UUID().uuidString).jsonl")
    tempURLs.append(url)
    try Data(content.utf8).write(to: url)
    return url
  }

  private func parseISO(_ raw: String) -> Date {
    let f = ISO8601DateFormatter()
    return f.date(from: raw)!
  }

  // MARK: - 1. Claude Bash 与其他工具提取 description / startedAt

  func testClaudeBashDescriptionAndStartedAt() throws {
    let jsonl = [
      #"{"type":"assistant","timestamp":"2026-12-22T03:00:00Z","message":{"content":[{"type":"tool_use","id":"tu_1","name":"Bash","input":{"command":"swift test --filter ToolStepNoteTests","description":"  跑 T183 单测  "}},{"type":"tool_use","id":"tu_2","name":"Bash","input":{"command":"git status"}}]}}"#,
      #"{"type":"assistant","timestamp":"2026-12-22T03:00:15Z","message":{"content":[{"type":"tool_use","id":"tu_3","name":"Bash","input":{"command":"echo ok","description":"   \n  "}}]}}"#
    ].joined(separator: "\n") + "\n"

    let url = try makeTempFile(jsonl)
    let session = SessionRef(tool: "claude", id: "c-note", file: url.path)
    let page = try SessionReader.page(session, baseDir: "/repo")
    XCTAssertEqual(page.items.count, 1)

    let tools = page.items[0].tools
    XCTAssertEqual(tools.count, 3)

    // 带 description：去首尾空白，target 仍保留命令原文，startedAt 等于该行时间
    XCTAssertEqual(tools[0].note, "跑 T183 单测")
    XCTAssertEqual(tools[0].target, "swift test --filter ToolStepNoteTests")
    XCTAssertEqual(tools[0].startedAt, parseISO("2026-12-22T03:00:00Z"))

    // 不带 description：note 为 nil，同组第 2 条也有 startedAt
    XCTAssertNil(tools[1].note)
    XCTAssertEqual(tools[1].target, "git status")
    XCTAssertEqual(tools[1].startedAt, parseISO("2026-12-22T03:00:00Z"))

    // 纯空白 description：note 为 nil，同组下一条消息使用自身时间
    XCTAssertNil(tools[2].note)
    XCTAssertEqual(tools[2].startedAt, parseISO("2026-12-22T03:00:15Z"))
  }

  func testDescriptionTruncationAndSingleLine() throws {
    let longDesc = String(repeating: "测", count: 95)
    let jsonl = #"{"type":"assistant","timestamp":"2026-12-22T03:01:00Z","message":{"content":[{"type":"tool_use","id":"tu_long","name":"Bash","input":{"command":"ls","description":"\#(longDesc)"}},{"type":"tool_use","id":"tu_ml","name":"Agent","input":{"description":"第一行\n第二行","prompt":"做分析"}}]}}"# + "\n"

    let url = try makeTempFile(jsonl)
    let session = SessionRef(tool: "claude", id: "c-trunc", file: url.path)
    let page = try SessionReader.page(session, baseDir: "/repo")
    let tools = page.items[0].tools
    XCTAssertEqual(tools.count, 2)

    XCTAssertEqual(tools[0].note, String(repeating: "测", count: 80) + "…")
    XCTAssertEqual(tools[1].note, "第一行 第二行")
  }

  func testCodexAndAgyWithoutDescriptionFallback() throws {
    let codexJsonl = [
      #"{"type":"response_item","timestamp":"2026-12-22T03:02:00Z","payload":{"type":"function_call","name":"exec_command","call_id":"c1","arguments":"{\"cmd\":\"echo 1\"}"}}"#,
      #"{"type":"response_item","timestamp":"2026-12-22T03:02:10Z","payload":{"type":"function_call","name":"exec_command","call_id":"c2","arguments":"{\"cmd\":\"echo 2\",\"description\":\"输出数字 2\"}"}}"#
    ].joined(separator: "\n") + "\n"

    let codexURL = try makeTempFile(codexJsonl)
    let codexPage = try SessionReader.page(SessionRef(tool: "codex", id: "x-note", file: codexURL.path), baseDir: "/repo")
    let codexTools = codexPage.items[0].tools
    XCTAssertEqual(codexTools.count, 2)
    XCTAssertNil(codexTools[0].note)
    XCTAssertEqual(codexTools[0].startedAt, parseISO("2026-12-22T03:02:00Z"))
    XCTAssertEqual(codexTools[1].note, "输出数字 2")
    XCTAssertEqual(codexTools[1].startedAt, parseISO("2026-12-22T03:02:10Z"))

    let agyJsonl = #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-22T03:03:00Z","content":"","tool_calls":[{"name":"run_command","args":{"CommandLine":"git status","toolSummary":"Git status check"}}]}"# + "\n"
    let agyURL = try makeTempFile(agyJsonl)
    let agyPage = try SessionReader.page(SessionRef(tool: "agy", id: "a-note", file: agyURL.path), baseDir: "/repo")
    let agyTools = agyPage.items[0].tools
    XCTAssertEqual(agyTools.count, 1)
    XCTAssertNil(agyTools[0].note)
    XCTAssertEqual(agyTools[0].startedAt, parseISO("2026-12-22T03:03:00Z"))
  }

  // MARK: - 2. 计时格式 m:ss

  func testFormatElapsed() {
    XCTAssertEqual(ToolStep.formatElapsed(-5), "0:00")
    XCTAssertEqual(ToolStep.formatElapsed(0), "0:00")
    XCTAssertEqual(ToolStep.formatElapsed(5.9), "0:05")
    XCTAssertEqual(ToolStep.formatElapsed(59), "0:59")
    XCTAssertEqual(ToolStep.formatElapsed(60), "1:00")
    XCTAssertEqual(ToolStep.formatElapsed(103), "1:43")
    XCTAssertEqual(ToolStep.formatElapsed(3661), "61:01")
  }

  // MARK: - 3. 底栏 working 活动提取

  func testWorkingActivityFromTimeline() {
    let t0 = parseISO("2026-12-22T03:00:00Z")
    let t1 = parseISO("2026-12-22T03:05:00Z")

    // 有未完成工具（带 note）
    let itemsWithNote: [TimelineItem] = [
      TimelineItem(id: 0, role: .user, text: "先测一轮", date: t0),
      TimelineItem(id: 1, role: .tools, text: "运行 2", date: t0, tools: [
        ToolStep(id: 0, name: "Bash", kind: .run, target: "git status", status: .ok, note: "看仓库状态"),
        ToolStep(id: 1, name: "Bash", kind: .run, target: "swift test", status: .pending, note: "跑全量单测")
      ])
    ]
    let act1 = ToolStep.workingActivity(from: itemsWithNote)
    XCTAssertEqual(act1.toolLabel, "跑全量单测")
    XCTAssertEqual(act1.roundStartedAt, t0)

    // 未完成工具无 note 时退回工具名称
    let itemsWithoutNote: [TimelineItem] = [
      TimelineItem(id: 0, role: .user, text: "查一下", date: t1),
      TimelineItem(id: 1, role: .tools, text: "运行 1", date: t1, tools: [
        ToolStep(id: 0, name: "exec_command", kind: .run, target: "ls", status: .pending, note: nil)
      ])
    ]
    let act2 = ToolStep.workingActivity(from: itemsWithoutNote)
    XCTAssertEqual(act2.toolLabel, "exec_command")
    XCTAssertEqual(act2.roundStartedAt, t1)

    // 没有未完成工具时 toolLabel 为 nil，保留本轮开始时间
    let itemsAllDone: [TimelineItem] = [
      TimelineItem(id: 0, role: .user, text: "总结", date: t1),
      TimelineItem(id: 1, role: .tools, text: "读 1", date: t1, tools: [
        ToolStep(id: 0, name: "Read", kind: .read, target: "A.swift", status: .ok)
      ]),
      TimelineItem(id: 2, role: .reply, text: "正在写总结", date: t1)
    ]
    let act3 = ToolStep.workingActivity(from: itemsAllDone)
    XCTAssertNil(act3.toolLabel)
    XCTAssertEqual(act3.roundStartedAt, t1)

    // 上一轮遗留的 pending 不应串到新一轮
    let itemsNextRound: [TimelineItem] = [
      TimelineItem(id: 0, role: .user, text: "第一轮", date: t0),
      TimelineItem(id: 1, role: .tools, text: "运行 1", date: t0, tools: [
        ToolStep(id: 0, name: "Bash", kind: .run, target: "sleep 10", status: .pending, note: "上一轮未闭合")
      ]),
      TimelineItem(id: 2, role: .user, text: "第二轮", date: t1)
    ]
    let act4 = ToolStep.workingActivity(from: itemsNextRound)
    XCTAssertNil(act4.toolLabel)
    XCTAssertEqual(act4.roundStartedAt, t1)
  }
}
