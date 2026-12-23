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
    SessionStepParser.claudeBytesReadObserver = nil
    SessionStepParser.claudeFallbackMaxBytes = 32 * 1024 * 1024
    SessionStepParser.clearCache()
    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
  }

  private func appendRawBytes(_ path: String, data: Data) throws {
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
  }

  private func fullParseClaude(_ path: String) throws -> AgentStepPlan? {
    let text = try String(contentsOfFile: path, encoding: .utf8)
    let lines = text.split(separator: "\n").map(String.init)
    return SessionStepParser.parseClaude(lines: lines)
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

  // MARK: - 5. Claude 增量解析（半行、跨多字节中文、只有 TaskUpdate、/clear、删除任务）

  func testClaudeIncrementalMatchesFullParseAcrossAppends() throws {
    let path = try writeJSONL("claude-inc.jsonl", lines: [
      #"{"type":"user","message":{"content":"开始工作"}}"#,
      #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c1","name":"TaskCreate","input":{"subject":"分析根因"}},{"type":"tool_use","id":"c2","name":"TaskCreate","input":{"subject":"写增量解析"}},{"type":"tool_use","id":"c3","name":"TaskCreate","input":{"subject":"待删步骤"}}]}}"#,
    ])

    let p1 = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(p1, try fullParseClaude(path))
    XCTAssertEqual(p1?.summaryText, "0/3 · 分析根因")
    XCTAssertTrue(SessionStepParser.hasIncrementalState(tool: .claude, file: path))

    // 1. 仅追加 TaskUpdate（修改状态 + 标题 + 删除第 3 项）
    try appendJSONL(path, lines: [
      #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"u1","name":"TaskUpdate","input":{"taskId":"1","status":"completed"}},{"type":"tool_use","id":"u2","name":"TaskUpdate","input":{"taskId":"2","status":"in_progress","subject":"实现增量读取"}},{"type":"tool_use","id":"u3","name":"TaskUpdate","input":{"taskId":"3","status":"deleted"}}]}}"#,
    ])
    let p2 = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(p2, try fullParseClaude(path))
    XCTAssertEqual(p2?.summaryText, "1/2 · 实现增量读取")

    // 2. 半行 + 跨多字节 UTF-8 中文字符拆成 3 次追加（“编” = E7 BC 96，故意在中间字节切开）
    let fullTodoLine = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"TodoWrite","input":{"todos":[{"content":"分析根因","status":"completed"},{"content":"编译验证中文标题","status":"in_progress"}]}}]}}"# + "\n"
    let fullBytes = Data(fullTodoLine.utf8)
    let splitTarget = Data("编译".utf8)
    let targetRange = try XCTUnwrap(fullBytes.range(of: splitTarget))
    // 切在“编”的第 2 个字节后（切断 3 字节 UTF-8）
    let cut1 = targetRange.lowerBound + 2
    let cut2 = fullBytes.count - 5

    try appendRawBytes(path, data: fullBytes[0..<cut1])
    // 半行不消费，结果保持上一次完整行状态
    let pHalf1 = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(pHalf1, p2)

    try appendRawBytes(path, data: fullBytes[cut1..<cut2])
    let pHalf2 = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(pHalf2, p2)

    // 补全最后几个字节与换行符：从上一个换行符后整行重读，多字节中文完整还原
    try appendRawBytes(path, data: fullBytes[cut2..<fullBytes.count])
    let p3 = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(p3, try fullParseClaude(path))
    XCTAssertEqual(p3?.summaryText, "1/2 · 编译验证中文标题")

    // 3. 追加 /clear：清空旧清单与 nextTaskNum
    try appendJSONL(path, lines: [
      #"{"type":"user","message":{"content":"/clear"}}"#,
    ])
    let pClear = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertNil(pClear)
    XCTAssertEqual(pClear, try fullParseClaude(path))

    // 4. /clear 后再 TaskCreate + TaskUpdate（验证 taskId 从 1 重新编号）
    try appendJSONL(path, lines: [
      #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c4","name":"TaskCreate","input":{"subject":"新回合任务"}}]}}"#,
      #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"u4","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}"#,
    ])
    let pAfterClear = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(pAfterClear, try fullParseClaude(path))
    XCTAssertEqual(pAfterClear?.summaryText, "0/1 · 新回合任务")
  }

  func testClaudeIncrementalOnlyReadsAppendedBytes() throws {
    // 构造超过 256KB 的初始文件，确保走首次深扫而不是快扫
    var initialLines = [
      #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c1","name":"TaskCreate","input":{"subject":"步骤一"}},{"type":"tool_use","id":"c2","name":"TaskCreate","input":{"subject":"步骤二"}}]}}"#,
    ]
    let filler = #"{"type":"assistant","message":{"content":[{"type":"text","text":"\#(String(repeating: "a", count: 1024))"}]}}"#
    for _ in 0..<300 {
      initialLines.append(filler)
    }
    let path = try writeJSONL("claude-bytes.jsonl", lines: initialLines)
    let initialSize = try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int ?? 0
    XCTAssertGreaterThan(initialSize, 256 * 1024)

    var bytesRead = 0
    SessionStepParser.claudeBytesReadObserver = { observedPath, count in
      if observedPath == path { bytesRead += count }
    }

    // 1. 首次深扫：读取全文件大小
    let p1 = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(p1?.summaryText, "0/2 · 步骤一")
    XCTAssertEqual(bytesRead, initialSize)

    // 2. 文件未变：命中缓存，零读盘
    bytesRead = 0
    let p1Cached = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(p1Cached, p1)
    XCTAssertEqual(bytesRead, 0)

    // 3. 追加一行普通文本：只读新增字节
    let plainLine = #"{"type":"assistant","message":{"content":[{"type":"text","text":"普通输出"}]}}"# + "\n"
    let plainBytes = Data(plainLine.utf8)
    try appendRawBytes(path, data: plainBytes)
    bytesRead = 0
    let pPlain = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(pPlain, p1)
    XCTAssertEqual(bytesRead, plainBytes.count)

    // 4. 仅追加一行 TaskUpdate：即使离前面 TaskCreate 超过 300KB，也只读新增这一行且结果正确
    let updateLine = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"u1","name":"TaskUpdate","input":{"taskId":"1","status":"completed"}},{"type":"tool_use","id":"u2","name":"TaskUpdate","input":{"taskId":"2","status":"in_progress"}}]}}"# + "\n"
    let updateBytes = Data(updateLine.utf8)
    try appendRawBytes(path, data: updateBytes)
    bytesRead = 0
    let p2 = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(p2?.summaryText, "1/2 · 步骤二")
    XCTAssertEqual(bytesRead, updateBytes.count)

    // 5. 半行追加再补全：两次均只从上一个换行符后读取，绝不重读前面 300KB
    let completeLine = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"u3","name":"TaskUpdate","input":{"taskId":"2","status":"completed"}}]}}"# + "\n"
    let completeBytes = Data(completeLine.utf8)
    let splitAt = 40
    try appendRawBytes(path, data: completeBytes[0..<splitAt])
    bytesRead = 0
    let pHalf = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(pHalf?.summaryText, "1/2 · 步骤二")
    XCTAssertEqual(bytesRead, splitAt)

    try appendRawBytes(path, data: completeBytes[splitAt..<completeBytes.count])
    bytesRead = 0
    let p3 = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(p3?.summaryText, "2/2 · 已完成")
    XCTAssertEqual(bytesRead, completeBytes.count)
  }

  func testClaudeIncrementalResetsOnTruncateReplaceAndOversizedAppend() throws {
    let path = try writeJSONL("claude-reset.jsonl", lines: [
      #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c1","name":"TaskCreate","input":{"subject":"旧任务一"}},{"type":"tool_use","id":"c2","name":"TaskCreate","input":{"subject":"旧任务二"}}]}}"#,
      #"{"type":"assistant","message":{"content":[{"type":"text","text":"\#(String(repeating: "x", count: 4096))"}]}}"#,
    ])
    let pInitial = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(pInitial?.summaryText, "0/2 · 旧任务一")

    // 1. 文件变短（原路径原地 truncate 重写）：丢掉旧状态重新完整扫
    let shorterText = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"TodoWrite","input":{"todos":[{"content":"截断后新步骤","status":"in_progress"}]}}]}}"# + "\n"
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: Data(shorterText.utf8))
    try handle.close()

    let pTruncated = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(pTruncated?.summaryText, "0/1 · 截断后新步骤")
    XCTAssertEqual(pTruncated, try fullParseClaude(path))

    // 2. 文件被替换（原子写换新 inode，故意比旧文件更长）：不能复用旧偏移，必须重算
    let replacedText = [
      #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t2","name":"TodoWrite","input":{"todos":[{"content":"替换文件步骤A","status":"completed"},{"content":"替换文件步骤B","status":"in_progress"}]}}]}}"#,
      #"{"type":"assistant","message":{"content":[{"type":"text","text":"\#(String(repeating: "y", count: 2048))"}]}}"#,
    ].joined(separator: "\n") + "\n"
    try replacedText.write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)

    let pReplaced = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(pReplaced?.summaryText, "1/2 · 替换文件步骤B")
    XCTAssertEqual(pReplaced, try fullParseClaude(path))

    // 3. 单次新增超过上限：按首次扫描末尾上限处理（用较小的测试上限避免写 33MB）
    SessionStepParser.claudeFallbackMaxBytes = 4096
    let bigPath = try writeJSONL("claude-oversize.jsonl", lines: [
      #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c1","name":"TaskCreate","input":{"subject":"早期任务"}}]}}"#,
    ])
    XCTAssertEqual(SessionStepParser.plan(tool: .claude, file: bigPath, deepScan: true)?.summaryText, "0/1 · 早期任务")

    // 一次追加 > 4096 字节，把早期任务挤出上限窗口，并在末尾放入新的 TodoWrite
    var burst: [String] = []
    for _ in 0..<6 {
      burst.append(#"{"type":"assistant","message":{"content":[{"type":"text","text":"\#(String(repeating: "z", count: 1024))"}]}}"#)
    }
    burst.append(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t3","name":"TodoWrite","input":{"todos":[{"content":"超限重扫步骤","status":"in_progress"}]}}]}}"#)
    try appendJSONL(bigPath, lines: burst)

    var readInBurst = 0
    SessionStepParser.claudeBytesReadObserver = { observedPath, count in
      if observedPath == bigPath { readInBurst += count }
    }
    let pBurst = SessionStepParser.plan(tool: .claude, file: bigPath, deepScan: true)
    XCTAssertEqual(pBurst?.summaryText, "0/1 · 超限重扫步骤")
    XCTAssertLessThanOrEqual(readInBurst, 4096)
  }

  func testClaudeIncrementalConcurrentAccess() throws {
    let path = try writeJSONL("claude-concurrent.jsonl", lines: [
      #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c1","name":"TaskCreate","input":{"subject":"并发步骤一"}},{"type":"tool_use","id":"c2","name":"TaskCreate","input":{"subject":"并发步骤二"}}]}}"#,
    ])

    let group = DispatchGroup()
    let writeQueue = DispatchQueue(label: "t207.writer")
    let readQueue = DispatchQueue(label: "t207.reader", attributes: .concurrent)

    // 模拟写入线程持续追加 + 多路读线程（会话页与左栏）并发调用 plan()
    group.enter()
    writeQueue.async {
      defer { group.leave() }
      for i in 1...20 {
        let line: String
        if i == 10 {
          line = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"u1","name":"TaskUpdate","input":{"taskId":"1","status":"completed"}}]}}"#
        } else if i == 20 {
          line = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"u2","name":"TaskUpdate","input":{"taskId":"2","status":"in_progress"}}]}}"#
        } else {
          line = #"{"type":"assistant","message":{"content":[{"type":"text","text":"并发日志 \#(i)"}]}}"#
        }
        try? self.appendJSONL(path, lines: [line])
        usleep(1000)
      }
    }

    for _ in 0..<4 {
      group.enter()
      readQueue.async {
        defer { group.leave() }
        for _ in 0..<25 {
          _ = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
          usleep(800)
        }
      }
    }

    XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
    let finalPlan = SessionStepParser.plan(tool: .claude, file: path, deepScan: true)
    XCTAssertEqual(finalPlan, try fullParseClaude(path))
    XCTAssertEqual(finalPlan?.summaryText, "1/2 · 并发步骤二")
  }
}
