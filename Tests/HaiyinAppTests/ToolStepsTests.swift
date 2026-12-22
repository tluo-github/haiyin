import XCTest
@testable import HaiyinApp

final class ToolStepsTests: XCTestCase {
  private var tempURLs: [URL] = []

  override func tearDownWithError() throws {
    for u in tempURLs { try? FileManager.default.removeItem(at: u) }
    tempURLs = []
  }

  private func makeTempFile(_ content: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("toolsteps-\(UUID().uuidString).jsonl")
    tempURLs.append(url)
    try Data(content.utf8).write(to: url)
    return url
  }

  // MARK: - 1. 三家工具名映射

  func testClassifyThreeProviders() {
    // Claude Code
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "Read"), .read)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "Edit"), .edit)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "MultiEdit"), .edit)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "Write"), .create)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "Bash"), .run)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "Grep"), .search)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "Glob"), .search)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "ToolSearch"), .search)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "TodoWrite"), .steps)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "TaskCreate"), .steps)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "TaskUpdate"), .steps)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "WebSearch"), .web)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "WebFetch"), .web)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "SendMessage"), .other)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "AskUserQuestion"), .other)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "Agent"), .other)
    XCTAssertEqual(ToolKind.classify(tool: "claude", name: "mcp__claude_ai_Gmail__search_threads"), .search)

    // Codex
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "read_file"), .read)
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "apply_patch"), .edit)
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "write_file"), .create)
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "exec"), .run)
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "exec_command"), .run)
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "local_shell_call"), .run)
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "js"), .run)
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "write_stdin"), .run)
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "grep_files"), .search)
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "update_plan"), .steps)
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "web_search_call"), .web)
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "wait"), .other)
    XCTAssertEqual(ToolKind.classify(tool: "codex", name: "spawn_agent"), .other)

    // agy
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "read_file"), .read)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "view_file"), .read)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "edit_file"), .edit)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "replace_file_content"), .edit)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "write_file"), .create)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "run_command"), .run)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "grep_search"), .search)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "find_by_name"), .search)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "update_steps"), .steps)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "search_web"), .web)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "mcp_chrome_devtools_list_pages"), .web)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "manage_task"), .other)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "invoke_subagent"), .other)
    XCTAssertEqual(ToolKind.classify(tool: "agy", name: "unknown_custom_tool"), .other)
  }

  // MARK: - 2. 相对路径

  func testRelativePath() {
    let base = "/Users/test/Documents/海印/worktrees/haiyin/T135-agy"
    XCTAssertEqual(
      ToolStep.relativePath("\(base)/Sources/HaiyinApp/ChatView.swift", base: base),
      "Sources/HaiyinApp/ChatView.swift"
    )
    XCTAssertEqual(
      ToolStep.relativePath("\(base)/TODO.md", base: base + "/"),
      "TODO.md"
    )
    XCTAssertEqual(
      ToolStep.relativePath(base, base: base),
      "."
    )
    // 已经是相对路径直接保留
    XCTAssertEqual(
      ToolStep.relativePath("Sources/HaiyinApp/SessionLogs.swift", base: base),
      "Sources/HaiyinApp/SessionLogs.swift"
    )
    // 工作目录之外在 HOME 下用 ~ 缩写
    let home = NSHomeDirectory()
    XCTAssertEqual(
      ToolStep.relativePath("\(home)/Code/haiyin/docs/tasks/T135.md", base: base),
      "~/Code/haiyin/docs/tasks/T135.md"
    )
    // 多基准目录：优先最长前缀（worktree 副本根优先于父目录）
    XCTAssertEqual(
      ToolStep.relativePath(
        "\(base)/Sources/HaiyinApp/ToolStepsView.swift",
        bases: ["/Users/test/Documents/海印", base]
      ),
      "Sources/HaiyinApp/ToolStepsView.swift"
    )
  }

  // MARK: - 3. 三家 Diff 统计与 40 行上限

  func testDiffStatClaudeEditMultiEditWrite() {
    let editArgs: [String: Any] = [
      "file_path": "/repo/A.swift",
      "old_string": "let a = 1\nlet b = 2\nlet c = 3",
      "new_string": "let a = 1\nlet b = 20\nlet c = 3\nlet d = 4"
    ]
    let editDiff = DiffStat.from(tool: "claude", name: "Edit", rawArgs: editArgs)
    XCTAssertEqual(editDiff?.added, 2)
    XCTAssertEqual(editDiff?.removed, 1)
    XCTAssertEqual(editDiff?.overflow, 0)
    XCTAssertTrue(editDiff?.lines.contains(where: { $0.kind == .removed && $0.text == "let b = 2" }) == true)
    XCTAssertTrue(editDiff?.lines.contains(where: { $0.kind == .added && $0.text == "let d = 4" }) == true)

    let multiArgs: [String: Any] = [
      "file_path": "/repo/B.swift",
      "edits": [
        ["old_string": "x = 1", "new_string": "x = 2"],
        ["old_string": "y = 1\ny = 2", "new_string": "y = 9"]
      ]
    ]
    let multiDiff = DiffStat.from(tool: "claude", name: "MultiEdit", rawArgs: multiArgs)
    XCTAssertEqual(multiDiff?.added, 2)
    XCTAssertEqual(multiDiff?.removed, 3)

    // Write 超过 40 行，截断为 40 行并记录 overflow
    let longContent = (1...55).map { "line \($0)" }.joined(separator: "\n")
    let writeDiff = DiffStat.from(tool: "claude", name: "Write", rawArgs: ["file_path": "/repo/New.swift", "content": longContent])
    XCTAssertEqual(writeDiff?.added, 55)
    XCTAssertEqual(writeDiff?.removed, 0)
    XCTAssertEqual(writeDiff?.lines.count, 40)
    XCTAssertEqual(writeDiff?.overflow, 15)
  }

  func testDiffStatCodexApplyPatch() {
    let patch = """
    *** Begin Patch
    *** Update File: Sources/HaiyinApp/SessionLogs.swift
    @@ -10,4 +10,5 @@
     struct Foo {
    -  var old = 1
    +  var fresh = 2
    +  var extra = 3
     }
    *** End Patch
    """
    XCTAssertEqual(DiffStat.extractApplyPatchPath(patch), "Sources/HaiyinApp/SessionLogs.swift")
    let stat = DiffStat.from(tool: "codex", name: "apply_patch", rawArgs: patch)
    XCTAssertEqual(stat?.added, 2)
    XCTAssertEqual(stat?.removed, 1)
    XCTAssertEqual(stat?.overflow, 0)
    XCTAssertTrue(stat?.lines.contains(where: { $0.kind == .added && $0.text == "  var extra = 3" }) == true)
    XCTAssertTrue(stat?.lines.contains(where: { $0.kind == .removed && $0.text == "  var old = 1" }) == true)
  }

  func testDiffStatAgyEditAndWrite() {
    let singleArgs: [String: Any] = [
      "Path": "/repo/C.swift",
      "Target": "oldA\noldB",
      "Replacement": "newA\nnewB\nnewC"
    ]
    let single = DiffStat.from(tool: "agy", name: "edit_file", rawArgs: singleArgs)
    XCTAssertEqual(single?.added, 3)
    XCTAssertEqual(single?.removed, 2)

    let multiArgs: [String: Any] = [
      "Path": "/repo/D.swift",
      "Edits": [
        ["Target": "foo", "Replacement": "bar\nbaz"],
        ["Target": "del1\ndel2", "Replacement": ""]
      ]
    ]
    let multi = DiffStat.from(tool: "agy", name: "edit_file", rawArgs: multiArgs)
    XCTAssertEqual(multi?.added, 2)
    XCTAssertEqual(multi?.removed, 3)

    let writeArgs: [String: Any] = [
      "Path": "/repo/E.swift",
      "Content": "a\nb\nc\n"
    ]
    let write = DiffStat.from(tool: "agy", name: "write_file", rawArgs: writeArgs)
    XCTAssertEqual(write?.added, 3)
    XCTAssertEqual(write?.removed, 0)
  }

  // MARK: - 4. 三家工具结果对回调用（成功 / 失败 / 退出码 / 无结果）

  func testClaudeToolResultMatching() throws {
    let jsonl = [
      #"{"type":"assistant","timestamp":"2026-12-16T06:00:00Z","message":{"content":[{"type":"tool_use","id":"tu_1","name":"Bash","input":{"command":"swift test"}},{"type":"tool_use","id":"tu_2","name":"Bash","input":{"command":"false"}},{"type":"tool_use","id":"tu_3","name":"Read","input":{"file_path":"/repo/missing.swift"}},{"type":"tool_use","id":"tu_4","name":"Bash","input":{"command":"sleep 10"}}]}}"#,
      #"{"type":"user","timestamp":"2026-12-16T06:00:01Z","message":{"content":[{"type":"tool_result","tool_use_id":"tu_1","is_error":false,"content":"ok"},{"type":"tool_result","tool_use_id":"tu_2","is_error":true,"content":"Exit code 2\nfailed"},{"type":"tool_result","tool_use_id":"tu_3","is_error":true,"content":"File does not exist"}]}}"#
    ].joined(separator: "\n") + "\n"

    let url = try makeTempFile(jsonl)
    let session = SessionRef(tool: "claude", id: "c1", file: url.path)
    let page = try SessionReader.page(session, baseDir: "/repo")
    XCTAssertEqual(page.items.count, 1)
    let tools = page.items[0].tools
    XCTAssertEqual(tools.count, 4)
    XCTAssertEqual(tools[0].status, .ok)
    XCTAssertEqual(tools[1].status, .failed(exitCode: 2))
    XCTAssertEqual(tools[2].status, .failed(exitCode: nil))
    XCTAssertEqual(tools[3].status, .pending)
    XCTAssertEqual(page.items[0].text, "读 1 · 运行 3 · 失败 2")
    XCTAssertTrue(page.items[0].isLatestTools)
  }

  func testCodexToolResultMatching() throws {
    let jsonl = [
      #"{"type":"response_item","timestamp":"2026-12-16T06:00:00Z","payload":{"type":"function_call","name":"exec_command","call_id":"c1","arguments":"{\"cmd\":\"echo hi\"}"}}"#,
      #"{"type":"response_item","timestamp":"2026-12-16T06:00:01Z","payload":{"type":"function_call_output","call_id":"c1","output":"Chunk ID: 1\nProcess exited with code 0\nOutput:\nhi"}}"#,
      #"{"type":"response_item","timestamp":"2026-12-16T06:00:02Z","payload":{"type":"custom_tool_call","name":"exec","call_id":"c2","input":"text(await tools.exec_command({cmd:\"swift build\"}))"}}"#,
      #"{"type":"response_item","timestamp":"2026-12-16T06:00:03Z","payload":{"type":"custom_tool_call_output","call_id":"c2","output":[{"type":"input_text","text":"Script completed"},{"type":"input_text","text":"{\"exit_code\":1,\"output\":\"compile error\"}"}]}}"#,
      #"{"type":"response_item","timestamp":"2026-12-16T06:00:04Z","payload":{"type":"custom_tool_call","name":"apply_patch","call_id":"c3","input":"*** Begin Patch\n*** Update File: Sources/A.swift\n@@\n-a\n+b\n*** End Patch"}}"#,
      #"{"type":"response_item","timestamp":"2026-12-16T06:00:05Z","payload":{"type":"function_call","name":"exec_command","call_id":"c4","arguments":"{\"cmd\":\"still running\"}"}}"#
    ].joined(separator: "\n") + "\n"

    let url = try makeTempFile(jsonl)
    let session = SessionRef(tool: "codex", id: "x1", file: url.path)
    let page = try SessionReader.page(session, baseDir: "/repo")
    XCTAssertEqual(page.items.count, 1)
    let tools = page.items[0].tools
    XCTAssertEqual(tools.count, 4)
    XCTAssertEqual(tools[0].kind, .run)
    XCTAssertEqual(tools[0].target, "echo hi")
    XCTAssertEqual(tools[0].status, .ok)

    XCTAssertEqual(tools[1].kind, .run)
    XCTAssertEqual(tools[1].target, "swift build")
    XCTAssertEqual(tools[1].status, .failed(exitCode: 1))

    XCTAssertEqual(tools[2].kind, .edit)
    XCTAssertEqual(tools[2].target, "Sources/A.swift")
    XCTAssertEqual(tools[2].added, 1)
    XCTAssertEqual(tools[2].removed, 1)
    XCTAssertEqual(tools[2].status, .pending)

    XCTAssertEqual(tools[3].status, .pending)
  }

  func testAgyToolResultMatching() throws {
    let jsonl = [
      // 孤立的 GENERIC（前面没有 tool_calls），应安全忽略
      #"{"type":"GENERIC","status":"DONE","created_at":"2026-12-16T06:00:00Z","content":"orphan"}"#,
      #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-16T06:00:01Z","content":"","tool_calls":[{"name":"read_file","args":{"Path":"/repo/A.swift"}},{"name":"run_command","args":{"CommandLine":"swift test"}},{"name":"read_file","args":{"Path":"/repo/missing.swift"}},{"name":"run_command","args":{"CommandLine":"long_task"}},{"name":"edit_file","args":{"Path":"/repo/B.swift","Target":"old","Replacement":"new"}}]}"#,
      #"{"type":"GENERIC","status":"DONE","created_at":"2026-12-16T06:00:02Z","content":"Showing lines 1-10 of 10"}"#,
      #"{"type":"GENERIC","status":"DONE","created_at":"2026-12-16T06:00:03Z","content":"Command exited with code 1.\nerror"}"#,
      #"{"type":"GENERIC","status":"ERROR","created_at":"2026-12-16T06:00:04Z","content":"file does not exist"}"#,
      #"{"type":"GENERIC","status":"RUNNING","created_at":"2026-12-16T06:00:05Z","content":"Tool is running as a background task"}"#
      // 第 5 个 edit_file 没有对应 GENERIC -> 保持 pending
    ].joined(separator: "\n") + "\n"

    let url = try makeTempFile(jsonl)
    let session = SessionRef(tool: "agy", id: "a1", file: url.path)
    let page = try SessionReader.page(session, baseDir: "/repo")
    XCTAssertEqual(page.items.count, 1)
    let tools = page.items[0].tools
    XCTAssertEqual(tools.count, 5)
    XCTAssertEqual(tools[0].status, .ok)
    XCTAssertEqual(tools[1].status, .failed(exitCode: 1))
    XCTAssertEqual(tools[2].status, .failed(exitCode: nil))
    XCTAssertEqual(tools[3].status, .pending)
    XCTAssertEqual(tools[4].status, .pending)
    XCTAssertEqual(tools[4].added, 1)
    XCTAssertEqual(tools[4].removed, 1)
  }

  // MARK: - 5. 连续同类合并 & 摘要行

  func testGroupConsecutiveAndSummary() {
    let steps: [ToolStep] = [
      ToolStep(id: 0, name: "Read", kind: .read, target: "/repo/A.swift", status: .ok),
      ToolStep(id: 1, name: "Read", kind: .read, target: "/repo/B.swift", status: .ok),
      ToolStep(id: 2, name: "Read", kind: .read, target: "/repo/C.swift", status: .ok),
      ToolStep(id: 3, name: "Edit", kind: .edit, target: "/repo/A.swift", added: 2, removed: 1, status: .ok),
      ToolStep(id: 4, name: "Edit", kind: .edit, target: "/repo/B.swift", added: 1, removed: 0, status: .ok),
      ToolStep(id: 5, name: "Grep", kind: .search, target: "ToolStep", status: .ok),
      ToolStep(id: 6, name: "Glob", kind: .search, target: "*.swift", status: .ok),
      ToolStep(id: 7, name: "Bash", kind: .run, target: "swift test", status: .failed(exitCode: 1)),
      ToolStep(id: 8, name: "Bash", kind: .run, target: "swift build", status: .ok),
      ToolStep(id: 9, name: "Read", kind: .read, target: "/repo/D.swift", status: .ok)
    ]

    let rows = ToolStep.groupConsecutive(steps)
    // 期望：[group(read x3), single(edit), single(edit), group(search x2), single(run), single(run), single(read x1)]
    XCTAssertEqual(rows.count, 7)

    if case .group(_, let kind, let grouped) = rows[0] {
      XCTAssertEqual(kind, .read)
      XCTAssertEqual(grouped.count, 3)
    } else {
      XCTFail("前 3 次读取应合并为一行")
    }

    if case .single(let s) = rows[1] { XCTAssertEqual(s.kind, .edit) } else { XCTFail("修改不合并") }
    if case .single(let s) = rows[2] { XCTAssertEqual(s.kind, .edit) } else { XCTFail("修改不合并") }

    if case .group(_, let kind, let grouped) = rows[3] {
      XCTAssertEqual(kind, .search)
      XCTAssertEqual(grouped.count, 2)
    } else {
      XCTFail("连续 2 次搜索应合并为一行")
    }

    if case .single(let s) = rows[4] { XCTAssertEqual(s.kind, .run) } else { XCTFail("运行不合并") }
    if case .single(let s) = rows[5] { XCTAssertEqual(s.kind, .run) } else { XCTFail("运行不合并") }
    if case .single(let s) = rows[6] { XCTAssertEqual(s.kind, .read) } else { XCTFail("单次读取不合并") }

    XCTAssertEqual(ToolStep.summaryText(steps), "读 4 · 改 2 · 运行 2 · 搜索 2 · 失败 1")
  }

  func testExpandedViewDisplaysAllRowsWhenExceedingFive() throws {
    let calls = (1...8).map { i in
      #"{"type":"tool_use","id":"tu_\#(i)","name":"Bash","input":{"command":"echo step \#(i)"}}"#
    }.joined(separator: ",")
    let results = (1...7).map { i in
      #"{"type":"tool_result","tool_use_id":"tu_\#(i)","is_error":false,"content":"ok"}"#
    }.joined(separator: ",")
    let jsonl = [
      #"{"type":"assistant","timestamp":"2026-12-16T06:00:00Z","message":{"content":[\#(calls)]}}"#,
      #"{"type":"user","timestamp":"2026-12-16T06:00:01Z","message":{"content":[\#(results)]}}"#
    ].joined(separator: "\n") + "\n"

    let url = try makeTempFile(jsonl)
    let session = SessionRef(tool: "claude", id: "live-all", file: url.path)
    let page = try SessionReader.page(session, baseDir: "/repo")
    XCTAssertEqual(page.items.count, 1)

    let liveView = ToolStepsView(item: page.items[0], baseDirs: ["/repo"], isLive: true)
    XCTAssertEqual(liveView.displayRows.count, 8)
    if case .single(let first) = liveView.displayRows.first,
       case .single(let last) = liveView.displayRows.last {
      XCTAssertEqual(first.target, "echo step 1")
      XCTAssertEqual(last.target, "echo step 8")
      XCTAssertEqual(last.status, .pending)
    } else {
      XCTFail("应保留全部 8 条不截断")
    }
  }

  // MARK: - 6. 1 万行大会话分页读取性能基准

  func testBenchmark10kLines() throws {
    var lines: [String] = []
    lines.reserveCapacity(10_000)
    let bigOut = String(repeating: "x", count: 600)
    for i in 0..<2500 {
      let id = "toolu_\(i)"
      if i % 3 == 0 {
        lines.append(#"{"type":"assistant","timestamp":"2026-12-16T06:00:00Z","message":{"content":[{"type":"tool_use","id":"\#(id)","name":"Read","input":{"file_path":"/Users/test/Code/haiyin/Sources/HaiyinApp/File\#(i).swift"}}]}}"#)
        lines.append(#"{"type":"user","timestamp":"2026-12-16T06:00:01Z","message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)","is_error":false,"content":"\#(bigOut)"}]}}"#)
      } else if i % 3 == 1 {
        lines.append(#"{"type":"assistant","timestamp":"2026-12-16T06:00:00Z","message":{"content":[{"type":"tool_use","id":"\#(id)","name":"Edit","input":{"file_path":"/Users/test/Code/haiyin/Sources/HaiyinApp/File\#(i).swift","old_string":"let a = 1\nlet b = 2","new_string":"let a = 10\nlet b = 2\nlet c = 3"}}]}}"#)
        lines.append(#"{"type":"user","timestamp":"2026-12-16T06:00:01Z","message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)","is_error":false,"content":"ok"}]}}"#)
      } else {
        lines.append(#"{"type":"assistant","timestamp":"2026-12-16T06:00:00Z","message":{"content":[{"type":"tool_use","id":"\#(id)","name":"Bash","input":{"command":"swift test --filter Test\#(i)"}}]}}"#)
        lines.append(#"{"type":"user","timestamp":"2026-12-16T06:00:01Z","message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)","is_error":\#(i % 15 == 2 ? "true" : "false"),"content":"Exit code \#(i % 15 == 2 ? 1 : 0)\n\#(bigOut)"}]}}"#)
      }
      lines.append(#"{"type":"assistant","timestamp":"2026-12-16T06:00:02Z","message":{"content":[{"type":"text","text":"第 \#(i) 轮回复说明"}]}}"#)
      lines.append(#"{"type":"user","timestamp":"2026-12-16T06:00:03Z","message":{"content":"第 \#(i) 轮用户消息"}}"#)
    }
    XCTAssertEqual(lines.count, 10_000)
    let url = try makeTempFile(lines.joined(separator: "\n") + "\n")
    let session = SessionRef(tool: "claude", id: "bench", file: url.path)

    // 预热
    _ = try SessionReader.page(session, baseDir: "/Users/test/Code/haiyin")

    var firstTimes: [Double] = []
    for _ in 0..<5 {
      let t0 = CFAbsoluteTimeGetCurrent()
      let p = try SessionReader.page(session, baseDir: "/Users/test/Code/haiyin")
      firstTimes.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
      XCTAssertFalse(p.items.isEmpty)
    }
    firstTimes.sort()

    var fullTimes: [Double] = []
    var totalItems = 0
    for _ in 0..<3 {
      let t0 = CFAbsoluteTimeGetCurrent()
      var p = try SessionReader.page(session, baseDir: "/Users/test/Code/haiyin")
      while p.start > 0 {
        let earlier = try SessionReader.page(session, baseDir: "/Users/test/Code/haiyin", before: p.start)
        p.prepend(earlier)
      }
      fullTimes.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
      totalItems = p.items.count
    }
    fullTimes.sort()
    print(String(format: "[BENCH] 10k lines: firstPage=%.2f ms, fullScan=%.2f ms, items=%d", firstTimes[2], fullTimes[1], totalItems))
  }

  // MARK: - 7. T192：「正在」条命令、步骤计时、本轮输出 token 与 1m 2s 格式

  private func parseISO(_ raw: String) -> Date {
    ISO8601DateFormatter().date(from: raw)!
  }

  func testWorkingActivityBashCommandAndStepStartedAt() throws {
    let jsonl = [
      #"{"type":"user","timestamp":"2026-12-22T07:00:00Z","message":{"content":"演示长命令"}}"#,
      #"{"type":"assistant","timestamp":"2026-12-22T07:00:10Z","message":{"content":[{"type":"tool_use","id":"tu_1","name":"Bash","input":{"command":"git status","description":"看仓库状态"}}]}}"#,
      #"{"type":"user","timestamp":"2026-12-22T07:00:11Z","message":{"content":[{"type":"tool_result","tool_use_id":"tu_1","is_error":false,"content":"ok"}]}}"#,
      #"{"type":"assistant","timestamp":"2026-12-22T07:00:25Z","message":{"content":[{"type":"tool_use","id":"tu_2","name":"Bash","input":{"command":"cd ~/Code/haiyin && for i in 1 2 3; do echo $i; done","description":"模拟长命令：等待 60 秒"}}]}}"#
    ].joined(separator: "\n") + "\n"

    let url = try makeTempFile(jsonl)
    let session = SessionRef(tool: "claude", id: "t192-bash", file: url.path)
    let page = try SessionReader.page(session, baseDir: "/repo")
    let act = ToolStep.workingActivity(from: page.items)

    XCTAssertEqual(act.toolLabel, "模拟长命令：等待 60 秒")
    XCTAssertEqual(act.command, "$ cd ~/Code/haiyin && for i in 1 2 3; do echo $i; done")
    XCTAssertEqual(act.stepStartedAt, parseISO("2026-12-22T07:00:25Z"))
    XCTAssertEqual(act.roundStartedAt, parseISO("2026-12-22T07:00:00Z"))

    // 读、改文件类不加 $ 前缀，直接取目标路径
    let tRead = parseISO("2026-12-22T07:01:00Z")
    let readItems: [TimelineItem] = [
      TimelineItem(id: 0, role: .user, text: "读文件", date: parseISO("2026-12-22T07:00:50Z")),
      TimelineItem(id: 1, role: .tools, text: "读 1", date: tRead, tools: [
        ToolStep(id: 0, name: "Read", kind: .read, target: "/repo/Sources/HaiyinApp/ChatView.swift", status: .pending, startedAt: tRead)
      ])
    ]
    let readAct = ToolStep.workingActivity(from: readItems)
    XCTAssertEqual(readAct.toolLabel, "Read")
    XCTAssertEqual(readAct.command, "/repo/Sources/HaiyinApp/ChatView.swift")
    XCTAssertEqual(readAct.stepStartedAt, tRead)

    // 没有命令或目标的进行中工具不返回 command
    let emptyItems: [TimelineItem] = [
      TimelineItem(id: 0, role: .user, text: "等一下", date: tRead),
      TimelineItem(id: 1, role: .tools, text: "其他 1", date: tRead, tools: [
        ToolStep(id: 0, name: "wait", kind: .other, status: .pending, startedAt: tRead)
      ])
    ]
    let emptyAct = ToolStep.workingActivity(from: emptyItems)
    XCTAssertNil(emptyAct.command)
    XCTAssertEqual(emptyAct.stepStartedAt, tRead)
  }

  func testWorkingActivityClaudeRoundOutputTokens() throws {
    let round1 = [
      #"{"type":"user","timestamp":"2026-12-22T07:00:00Z","message":{"content":"第一轮问题"}}"#,
      #"{"type":"assistant","timestamp":"2026-12-22T07:00:05Z","message":{"usage":{"input_tokens":100,"output_tokens":500},"content":[{"type":"text","text":"第一轮回复"}]}}"#
    ]
    let round2Part1 = [
      #"{"type":"user","timestamp":"2026-12-22T07:05:00Z","message":{"content":"第二轮问题"}}"#,
      #"{"type":"assistant","timestamp":"2026-12-22T07:05:02Z","message":{"usage":{"input_tokens":120,"output_tokens":40},"content":[{"type":"thinking","thinking":"先想一下"}]}}"#,
      #"{"type":"assistant","timestamp":"2026-12-22T07:05:04Z","message":{"usage":{"input_tokens":130,"output_tokens":120},"content":[{"type":"text","text":"我先跑个命令"},{"type":"tool_use","id":"tu_a","name":"Bash","input":{"command":"ls"}}]}}"#,
      #"{"type":"user","timestamp":"2026-12-22T07:05:05Z","message":{"content":[{"type":"tool_result","tool_use_id":"tu_a","is_error":false,"content":"ok"}]}}"#
    ]
    let initial = (round1 + round2Part1).joined(separator: "\n") + "\n"
    let url = try makeTempFile(initial)
    let session = SessionRef(tool: "claude", id: "t192-tok", file: url.path)

    var page = try SessionReader.page(session, baseDir: "/repo")
    let act1 = ToolStep.workingActivity(from: page.items)
    // 只计第二轮（40 + 120 = 160），不计第一轮的 500
    XCTAssertEqual(act1.roundOutputTokens, 160)
    XCTAssertEqual(act1.roundStartedAt, parseISO("2026-12-22T07:05:00Z"))

    // 增量追加一条纯 tool_use 的 assistant（output_tokens: 122）
    let extraLine = #"{"type":"assistant","timestamp":"2026-12-22T07:05:10Z","message":{"usage":{"input_tokens":140,"output_tokens":122},"content":[{"type":"tool_use","id":"tu_b","name":"Bash","input":{"command":"swift test","description":"跑单测"}}]}}"# + "\n"
    try Data((initial + extraLine).utf8).write(to: url)
    let delta = try SessionReader.updates(session, baseDir: "/repo", after: page.end, last: page.items.last)
    page.append(delta)

    let act2 = ToolStep.workingActivity(from: page.items)
    XCTAssertEqual(act2.roundOutputTokens, 282)
    XCTAssertEqual(act2.toolLabel, "跑单测")
    XCTAssertEqual(act2.command, "$ swift test")
    XCTAssertEqual(act2.stepStartedAt, parseISO("2026-12-22T07:05:10Z"))
  }

  func testWorkingActivityAgyCommandAndRoundOutputTokens() throws {
    let initialLines = [
      #"{"type":"USER_INPUT","created_at":"2026-12-22T07:10:00Z","content":"<USER_REQUEST>第一轮</USER_REQUEST>"}"#,
      #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-22T07:10:05Z","content":"旧回复","output_tokens":300}"#,
      #"{"type":"USER_INPUT","created_at":"2026-12-22T07:11:00Z","content":"<USER_REQUEST>第二轮</USER_REQUEST>"}"#,
      #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-22T07:11:02Z","output_tokens":88,"tool_calls":[{"name":"read_file","args":{"Path":"/repo/Sources/HaiyinApp/ChatView.swift"}}]}"#,
      #"{"type":"GENERIC","status":"DONE","created_at":"2026-12-22T07:11:03Z","content":"ok"}"#,
      #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-22T07:11:06Z","content":"开始跑测试","output_tokens":62,"tool_calls":[{"name":"run_command","args":{"CommandLine":"swift test --filter ToolStepsTests","toolSummary":"Run tests"}}]}"#
    ]
    let initial = initialLines.joined(separator: "\n") + "\n"
    let agyURL = try makeTempFile(initial)
    let session = SessionRef(tool: "agy", id: "t192-agy", file: agyURL.path)

    var page = try SessionReader.page(session, baseDir: "/repo")
    let act1 = ToolStep.workingActivity(from: page.items)
    // 只统计第二轮（88 + 62 = 150），不计第一轮的 300
    XCTAssertEqual(act1.roundOutputTokens, 150)
    XCTAssertEqual(act1.roundStartedAt, parseISO("2026-12-22T07:11:00Z"))
    XCTAssertEqual(act1.toolLabel, "run_command")
    XCTAssertEqual(act1.command, "$ swift test --filter ToolStepsTests")
    XCTAssertEqual(act1.stepStartedAt, parseISO("2026-12-22T07:11:06Z"))

    // 增量追加：前一个 run_command 结束，再起一个新 run_command（output_tokens: 132）
    let extraLines = [
      #"{"type":"GENERIC","status":"DONE","created_at":"2026-12-22T07:11:10Z","content":"Command exited with code 0"}"#,
      #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-22T07:11:15Z","output_tokens":132,"tool_calls":[{"name":"run_command","args":{"CommandLine":"git status -s"}}]}"#
    ].joined(separator: "\n") + "\n"
    try Data((initial + extraLines).utf8).write(to: agyURL)
    let delta = try SessionReader.updates(session, baseDir: "/repo", after: page.end, last: page.items.last)
    page.append(delta)

    let act2 = ToolStep.workingActivity(from: page.items)
    XCTAssertEqual(act2.roundOutputTokens, 282)
    XCTAssertEqual(act2.command, "$ git status -s")
    XCTAssertEqual(act2.stepStartedAt, parseISO("2026-12-22T07:11:15Z"))
  }

  func testFormatElapsedUnitsStyle() {
    XCTAssertEqual(ToolStep.formatElapsed(-5, style: .units), "0s")
    XCTAssertEqual(ToolStep.formatElapsed(0, style: .units), "0s")
    XCTAssertEqual(ToolStep.formatElapsed(59, style: .units), "59s")
    XCTAssertEqual(ToolStep.formatElapsed(60, style: .units), "1m 0s")
    XCTAssertEqual(ToolStep.formatElapsed(62, style: .units), "1m 2s")
    XCTAssertEqual(ToolStep.formatElapsed(3600, style: .units), "60m 0s")
    // 默认仍为 m:ss
    XCTAssertEqual(ToolStep.formatElapsed(62), "1:02")
  }
}
