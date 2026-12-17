import Foundation
import XCTest
@testable import HaiyinCore

final class SessionStepsTests: XCTestCase {

  private var tempDir: URL!

  override func setUpWithError() throws {
    SessionStepParser.clearCache()
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("HaiyinCoreStepsTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    SessionStepParser.clearCache()
    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
  }

  private func writeJSONL(_ name: String, lines: [String]) throws -> String {
    let url = tempDir.appendingPathComponent(name)
    let text = lines.joined(separator: "\n") + "\n"
    try text.write(to: url, atomically: true, encoding: .utf8)
    return url.path
  }

  private func appendJSONL(_ path: String, lines: [String]) throws {
    let text = lines.joined(separator: "\n") + "\n"
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
  }

  // MARK: - 1. agy update_steps

  func testAgyStringifiedStepsTakesLatest() throws {
    let firstSteps = #"[{"status":"in_progress","title":"第一步"},{"status":"pending","title":"第二步"}]"#
    let latestSteps = #"[{"status":"done","title":"第一步"},{"status":"done","title":"第二步"},{"status":"done","title":"第三步"},{"status":"done","title":"第四步"},{"status":"in_progress","title":"编译与截图"}]"#
    let line1 = #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"update_steps","args":{"steps":"\#(firstSteps.replacingOccurrences(of: "\"", with: "\\\""))"}}]}"#
    let line2 = #"{"step_index":2,"type":"GENERIC","status":"DONE","content":"OK"}"#
    let line3 = #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"update_steps","args":{"steps":"\#(latestSteps.replacingOccurrences(of: "\"", with: "\\\""))"}}]}"#

    let plan = try XCTUnwrap(SessionStepParser.parseAgy(lines: [line1, line2, line3]))
    XCTAssertEqual(plan.totalCount, 5)
    XCTAssertEqual(plan.completedCount, 4)
    XCTAssertEqual(plan.progress, 0.8, accuracy: 0.0001)
    XCTAssertEqual(plan.activeStepTitle, "编译与截图")
    XCTAssertEqual(plan.summaryText, "4/5 · 编译与截图")
    XCTAssertEqual(plan.steps.last?.status, .inProgress)
  }

  func testAgyDirectArrayAndAllStatuses() throws {
    let line = #"{"type":"PLANNER_RESPONSE","tool_calls":[{"name":"update_steps","args":{"steps":[{"status":"done","title":"A"},{"status":"skipped","title":"B"},{"status":"failed","title":"C"},{"status":"pending","title":"D"}]}}]}"#
    let plan = try XCTUnwrap(SessionStepParser.parseAgy(lines: [line]))
    XCTAssertEqual(plan.steps.map(\.status), [.done, .skipped, .failed, .pending])
    XCTAssertEqual(plan.completedCount, 2)
    XCTAssertEqual(plan.totalCount, 4)
    XCTAssertEqual(plan.activeStepTitle, "C")
  }

  func testAgyAllDoneSummary() throws {
    let line = #"{"type":"PLANNER_RESPONSE","tool_calls":[{"name":"update_steps","args":{"steps":[{"status":"done","title":"A"},{"status":"done","title":"B"}]}}]}"#
    let plan = try XCTUnwrap(SessionStepParser.parseAgy(lines: [line]))
    XCTAssertTrue(plan.isAllCompleted)
    XCTAssertEqual(plan.summaryText, "2/2 · 已完成")
  }

  // MARK: - 2. Claude Code TodoWrite & TaskCreate / TaskUpdate

  func testClaudeTodoWriteTakesLatestAndRespectsClear() throws {
    let l1 = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"TodoWrite","input":{"todos":[{"content":"写解析器","status":"completed"},{"content":"写界面","status":"in_progress"},{"content":"跑测试","status":"pending"}]}}]}}"#
    let plan1 = try XCTUnwrap(SessionStepParser.parseClaude(lines: [l1]))
    XCTAssertEqual(plan1.completedCount, 1)
    XCTAssertEqual(plan1.totalCount, 3)
    XCTAssertEqual(plan1.summaryText, "1/3 · 写界面")

    let clearLine = #"{"type":"user","message":{"content":"/clear"}}"#
    XCTAssertNil(SessionStepParser.parseClaude(lines: [l1, clearLine]))

    let l2 = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t2","name":"TodoWrite","input":{"todos":[{"content":"新任务","status":"in_progress"}]}}]}}"#
    let plan2 = try XCTUnwrap(SessionStepParser.parseClaude(lines: [l1, clearLine, l2]))
    XCTAssertEqual(plan2.totalCount, 1)
    XCTAssertEqual(plan2.completedCount, 0)
    XCTAssertEqual(plan2.summaryText, "0/1 · 新任务")
  }

  func testClaudeTaskCreateAndTaskUpdate() throws {
    let lines = [
      #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c1","name":"TaskCreate","input":{"subject":"读代码"}},{"type":"tool_use","id":"c2","name":"TaskCreate","input":{"subject":"改界面"}},{"type":"tool_use","id":"c3","name":"TaskCreate","input":{"subject":"废弃步骤"}}]}}"#,
      #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"u1","name":"TaskUpdate","input":{"taskId":"1","status":"completed"}},{"type":"tool_use","id":"u2","name":"TaskUpdate","input":{"taskId":"2","status":"in_progress","subject":"改会话列表与右栏"}},{"type":"tool_use","id":"u3","name":"TaskUpdate","input":{"taskId":"3","status":"deleted"}}]}}"#,
    ]
    let plan = try XCTUnwrap(SessionStepParser.parseClaude(lines: lines))
    XCTAssertEqual(plan.totalCount, 2)
    XCTAssertEqual(plan.completedCount, 1)
    XCTAssertEqual(plan.steps[0], AgentStep(title: "读代码", status: .done))
    XCTAssertEqual(plan.steps[1], AgentStep(title: "改会话列表与右栏", status: .inProgress))
    XCTAssertEqual(plan.summaryText, "1/2 · 改会话列表与右栏")
  }

  // MARK: - 3. Codex update_plan / plan_update

  func testCodexFunctionCallUpdatePlan() throws {
    let args = #"{"explanation":"开始实现","plan":[{"step":"设计模型","status":"completed"},{"step":"接入界面","status":"in_progress"},{"step":"跑测试","status":"pending"}]}"#
    let escaped = args.replacingOccurrences(of: "\"", with: "\\\"")
    let line = #"{"type":"response_item","payload":{"type":"function_call","name":"update_plan","arguments":"\#(escaped)"}}"#

    let plan = try XCTUnwrap(SessionStepParser.parseCodex(lines: [line]))
    XCTAssertEqual(plan.completedCount, 1)
    XCTAssertEqual(plan.totalCount, 3)
    XCTAssertEqual(plan.summaryText, "1/3 · 接入界面")
  }

  func testCodexEventMsgPlanUpdateOverridesEarlier() throws {
    let l1 = #"{"type":"response_item","payload":{"type":"function_call","name":"update_plan","arguments":{"plan":[{"step":"旧计划","status":"in_progress"}]}}}"#
    let l2 = #"{"type":"event_msg","payload":{"type":"plan_update","plan":[{"step":"旧计划","status":"completed"},{"step":"新步骤","status":"in_progress"}]}}"#

    let plan = try XCTUnwrap(SessionStepParser.parseCodex(lines: [l1, l2]))
    XCTAssertEqual(plan.totalCount, 2)
    XCTAssertEqual(plan.completedCount, 1)
    XCTAssertEqual(plan.activeStepTitle, "新步骤")
  }

  // MARK: - 4. 空清单与文件缓存刷新

  func testNoStepsReturnsNilAndCacheUpdatesOnAppend() throws {
    let path = try writeJSONL("agy-transcript.jsonl", lines: [
      #"{"step_index":0,"type":"USER_INPUT","status":"DONE","content":"你好"}"#,
      #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"收到"}"#,
    ])

    // 没有步骤清单：返回 nil（并缓存）
    XCTAssertNil(SessionStepParser.plan(tool: .agy, file: path))
    XCTAssertNil(SessionStepParser.plan(tool: .agy, file: path))

    // 文件追加 update_steps 后文件大小变化，缓存自动失效并读到最新清单
    let steps = #"[{"status":"done","title":"步骤一"},{"status":"in_progress","title":"步骤二"}]"#
    let escaped = steps.replacingOccurrences(of: "\"", with: "\\\"")
    try appendJSONL(path, lines: [
      #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"update_steps","args":{"steps":"\#(escaped)"}}]}"#,
    ])

    let plan = try XCTUnwrap(SessionStepParser.plan(tool: .agy, file: path))
    XCTAssertEqual(plan.completedCount, 1)
    XCTAssertEqual(plan.totalCount, 2)
    XCTAssertEqual(plan.summaryText, "1/2 · 步骤二")
  }
}
