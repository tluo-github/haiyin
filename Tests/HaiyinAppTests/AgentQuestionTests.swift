import XCTest
@testable import HaiyinApp

final class AgentQuestionTests: XCTestCase {
  private var tempURLs: [URL] = []

  override func tearDownWithError() throws {
    for u in tempURLs { try? FileManager.default.removeItem(at: u) }
    tempURLs = []
  }

  private func makeTempFile(_ content: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("agent-question-\(UUID().uuidString).jsonl")
    tempURLs.append(url)
    try Data(content.utf8).write(to: url)
    return url
  }

  // MARK: - 1. (Recommended) 大小写不敏感识别

  func testStripRecommendedPrefixCaseInsensitive() {
    let a = AgentQuestionParser.stripRecommendedPrefix("(Recommended) 方案 B：先取消再回传")
    XCTAssertTrue(a.isRecommended)
    XCTAssertEqual(a.text, "方案 B：先取消再回传")

    let b = AgentQuestionParser.stripRecommendedPrefix("  (recommended)  默认启用 ")
    XCTAssertTrue(b.isRecommended)
    XCTAssertEqual(b.text, "默认启用")

    let c = AgentQuestionParser.stripRecommendedPrefix("(RECOMMENDED)Keep existing")
    XCTAssertTrue(c.isRecommended)
    XCTAssertEqual(c.text, "Keep existing")

    let d = AgentQuestionParser.stripRecommendedPrefix("普通选项（无前缀）")
    XCTAssertFalse(d.isRecommended)
    XCTAssertEqual(d.text, "普通选项（无前缀）")
  }

  // MARK: - 2. agy ask_question 解析、隔离普通工具与已答/取消回填

  func testAgyAskQuestionParsingAndResolution() throws {
    let jsonl = [
      #"{"type":"USER_INPUT","created_at":"2026-12-24T04:00:00Z","content":"帮我规划新方案"}"#,
      #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-24T04:00:02Z","content":"有几个问题需要确认：","tool_calls":[{"name":"read_file","args":{"Path":"/repo/README.md"}},{"id":"call_q1","name":"ask_question","args":{"questions":[{"question":"采用哪套交互方案？","options":["(Recommended) 方案 B（海印卡片内作答）","方案 A（仅展示）"],"is_multi_select":false},{"question":"需要兼容哪些工具？","options":["agy","Claude Code","Codex"],"is_multi_select":true}]}}]}"#,
      #"{"type":"GENERIC","status":"DONE","created_at":"2026-12-24T04:00:03Z","content":"Showing lines 1-20"}"#,
      #"{"type":"GENERIC","status":"DONE","created_at":"2026-12-24T04:00:20Z","content":"{\"answers\":[{\"question\":\"采用哪套交互方案？\",\"answer\":\"方案 B（海印卡片内作答）\"},{\"question\":\"需要兼容哪些工具？\",\"answer\":[\"agy\",\"Claude Code\"]}]}"}"#,
      // 第二次询问仍处于待答态（无 GENERIC）
      #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-24T04:01:00Z","content":"","tool_calls":[{"id":"call_q2","name":"ask_question","args":{"questions":[{"question":"是否顺便补双主题截图？","options":["(recommended) 是，浅色暗夜各一张","否，只跑单测"],"is_multi_select":false}]}}]}"#
    ].joined(separator: "\n") + "\n"

    let url = try makeTempFile(jsonl)
    let session = SessionRef(tool: "agy", id: "agy-q", file: url.path)
    let page = try SessionReader.page(session, baseDir: "/repo")

    // 时间线顺序：user -> reply -> tools(read_file) -> question(已答) -> question(待答)
    XCTAssertEqual(page.items.map(\.role), [.user, .reply, .tools, .question, .question])

    // 普通工具条里不含 ask_question，且 read_file 正确对回 DONE
    let tools = page.items[2].tools
    XCTAssertEqual(tools.count, 1)
    XCTAssertEqual(tools[0].name, "read_file")
    XCTAssertEqual(tools[0].status, .ok)

    // 第一张询问卡片：已答态
    let q1 = try XCTUnwrap(page.items[3].questionPrompt)
    XCTAssertEqual(q1.toolName, "ask_question")
    XCTAssertEqual(q1.callId, "call_q1")
    XCTAssertTrue(q1.isResolved)
    XCTAssertEqual(q1.questions.count, 2)
    XCTAssertEqual(q1.questions[0].options, ["方案 B（海印卡片内作答）", "方案 A（仅展示）"])
    XCTAssertEqual(q1.questions[0].recommendedIndex, 0)
    XCTAssertFalse(q1.questions[0].isMultiSelect)
    XCTAssertTrue(q1.questions[1].isMultiSelect)
    XCTAssertNil(q1.questions[1].recommendedIndex)
    XCTAssertTrue(q1.answerSummary?.contains("方案 B") == true)
    XCTAssertTrue(q1.answerSummary?.contains("agy、Claude Code") == true)

    // 第二张询问卡片：待答态
    let q2 = try XCTUnwrap(page.items[4].questionPrompt)
    XCTAssertFalse(q2.isResolved)
    XCTAssertNil(q2.answerSummary)
    XCTAssertEqual(q2.questions[0].options, ["是，浅色暗夜各一张", "否，只跑单测"])
    XCTAssertEqual(q2.questions[0].recommendedIndex, 0)

    // 增量追加 GENERIC（用户取消/跳过）后，updates 正确回填为已答 + 取消摘要
    let cancelLine = #"{"type":"GENERIC","status":"DONE","created_at":"2026-12-24T04:01:15Z","content":"User cancelled the question prompt"}"# + "\n"
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(cancelLine.utf8))
    try handle.close()

    var updatedPage = page
    let delta = try SessionReader.updates(session, baseDir: "/repo", after: updatedPage.end, last: updatedPage.items.last)
    updatedPage.append(delta)
    let resolvedQ2 = try XCTUnwrap(updatedPage.items.last?.questionPrompt)
    XCTAssertTrue(resolvedQ2.isResolved)
    XCTAssertEqual(resolvedQ2.answerSummary, "已在终端取消或跳过")
  }

  // MARK: - 3. Claude Code AskUserQuestion 解析（对象数组与字符串数组选项 + tool_result 回填）

  func testClaudeAskUserQuestionParsingAndResolution() throws {
    let jsonl = [
      #"{"type":"assistant","timestamp":"2026-12-24T05:00:00Z","message":{"content":[{"type":"tool_use","id":"tu_ask_1","name":"AskUserQuestion","input":{"questions":[{"question":"选择数据存储方式？","multiSelect":false,"options":[{"label":"(Recommended) 本地 SQLite","description":"零依赖、性能稳定"},{"label":"JSON 文件","description":"易读易改"}]},{"question":"需要导出哪些格式？","multiSelect":true,"options":["Markdown","CSV"]}]}}]}}"#,
      #"{"type":"user","timestamp":"2026-12-24T05:00:10Z","message":{"content":[{"type":"tool_result","tool_use_id":"tu_ask_1","is_error":false,"content":"User has answered your questions: \"选择数据存储方式？\"=\"本地 SQLite\""}]}}"#,
      #"{"type":"assistant","timestamp":"2026-12-24T05:01:00Z","message":{"content":[{"type":"tool_use","id":"tu_ask_2","name":"AskUserQuestion","input":{"questions":[{"question":"是否立刻重构？","multiSelect":false,"options":[{"label":"是"},{"label":"暂缓"}]}]}}]}}"#,
      #"{"type":"user","timestamp":"2026-12-24T05:01:05Z","message":{"content":[{"type":"tool_result","tool_use_id":"tu_ask_2","is_error":true,"content":"User declined to answer"}]}}"#
    ].joined(separator: "\n") + "\n"

    let url = try makeTempFile(jsonl)
    let session = SessionRef(tool: "claude", id: "claude-q", file: url.path)
    let page = try SessionReader.page(session, baseDir: "/repo")

    XCTAssertEqual(page.items.map(\.role), [.question, .question])

    let q1 = try XCTUnwrap(page.items[0].questionPrompt)
    XCTAssertEqual(q1.toolName, "AskUserQuestion")
    XCTAssertEqual(q1.callId, "tu_ask_1")
    XCTAssertTrue(q1.isResolved)
    XCTAssertEqual(q1.questions.count, 2)
    XCTAssertEqual(q1.questions[0].options, ["本地 SQLite", "JSON 文件"])
    XCTAssertEqual(q1.questions[0].optionDescriptions, ["零依赖、性能稳定", "易读易改"])
    XCTAssertEqual(q1.questions[0].recommendedIndex, 0)
    XCTAssertFalse(q1.questions[0].isMultiSelect)
    XCTAssertEqual(q1.questions[1].options, ["Markdown", "CSV"])
    XCTAssertTrue(q1.questions[1].isMultiSelect)
    XCTAssertEqual(q1.answerSummary, "\"选择数据存储方式？\"=\"本地 SQLite\"")

    let q2 = try XCTUnwrap(page.items[1].questionPrompt)
    XCTAssertTrue(q2.isResolved)
    XCTAssertEqual(q2.answerSummary, "已在终端取消或跳过")
  }

  // MARK: - 4. workingActivity 不把询问工具当成运行中命令

  func testWorkingActivityIgnoresQuestionTools() {
    let now = Date(timeIntervalSince1970: 1_765_300_000)
    let items: [TimelineItem] = [
      TimelineItem(id: 0, role: .user, text: "帮我确认下方案", date: now),
      TimelineItem(id: 1, role: .tools, text: "其他 1", date: now, tools: [
        ToolStep(id: 0, name: "ask_question", detail: "方案选择", kind: .other, status: .pending, startedAt: now)
      ]),
      TimelineItem(id: 2, role: .question, text: "方案选择", date: now, questionPrompt: AgentQuestionPrompt(
        toolName: "ask_question",
        questions: [AgentQuestionItem(question: "方案选择", options: ["A", "B"])],
        isResolved: false
      ))
    ]
    let activity = ToolStep.workingActivity(from: items)
    XCTAssertNil(activity.toolLabel)
    XCTAssertNil(activity.command)
    XCTAssertEqual(activity.roundStartedAt, now)
  }

  // MARK: - 5. AgentQuestionFormatter 格式化（单选 / 多选 / 自定义 / 空选）

  func testAgentQuestionFormatterSingleMultiAndCustom() {
    let prompt = AgentQuestionPrompt(
      toolName: "ask_question",
      questions: [
        AgentQuestionItem(question: "采用哪种模式？", options: ["本地模式", "混合模式"], isMultiSelect: false, recommendedIndex: 0),
        AgentQuestionItem(question: "开启哪些功能？", options: ["浅色主题", "暗夜主题", "快捷键"], isMultiSelect: true),
        AgentQuestionItem(question: "还有额外要求吗？", options: ["无"], isMultiSelect: false)
      ]
    )

    // 全空返回空串
    XCTAssertEqual(AgentQuestionFormatter.format(prompt: prompt, selections: [:], customTexts: [:]), "")
    XCTAssertEqual(AgentQuestionFormatter.format(prompt: prompt, selections: [0: []], customTexts: [0: "   \n "]), "")

    // 混合：第 1 题单选 + 补充；第 2 题多选（顺序按选项索引）；第 3 题仅自定义文本
    let formatted = AgentQuestionFormatter.format(
      prompt: prompt,
      selections: [0: [0], 1: [2, 0]],
      customTexts: [0: "优先保持简洁", 2: "请补充单测"]
    )

    let expected = """
    回答上述询问：

    1. **采用哪种模式？**
    - 选择：本地模式
    - 补充：优先保持简洁

    2. **开启哪些功能？**
    - 选择：浅色主题；快捷键

    3. **还有额外要求吗？**
    - 补充：请补充单测
    """
    XCTAssertEqual(formatted, expected)
  }

  // MARK: - 6. DirectSendRunner.arguments 支持 --cancel-prompt

  func testDirectSendRunnerArgumentsWithCancelPrompt() {
    XCTAssertEqual(
      DirectSendRunner.arguments(memberId: "agy-t211", force: false, dropQueuedSeq: nil, cancelPrompt: true),
      ["send", "agy-t211", "-", "--json", "--cancel-prompt"]
    )
    XCTAssertEqual(
      DirectSendRunner.arguments(memberId: "agy-t211", force: false, dropQueuedSeq: nil),
      ["send", "agy-t211", "-", "--json"]
    )
    XCTAssertEqual(
      DirectSendRunner.arguments(memberId: "agy-t211", force: true, dropQueuedSeq: 42, cancelPrompt: false),
      ["send", "agy-t211", "-", "--json", "--now", "--drop-queued", "42"]
    )
  }
}
