import XCTest
@testable import HaiyinCore

/// T51：`haiyin start --model` 照传给各家 CLI（Claude / agy 用 --model，Codex 用 -m），不给就不传。
final class WorkerLaunchTests: XCTestCase {
  private let cli = "/Users/x/.haiyin/bin/haiyin"

  // MARK: - Claude Code

  func testClaudeWithoutModel() {
    let cmd = WorkerLaunch.startCommand(executable: cli, tool: .claude, account: nil, gitDir: nil, openingTask: "做 T9")
    XCTAssertEqual(cmd, "CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1 '\(cli)' claude 'default' --permission-mode auto '做 T9'")
    XCTAssertFalse(cmd.contains("--model"))
  }

  func testClaudeWithModel() {
    let cmd = WorkerLaunch.startCommand(
      executable: cli, tool: .claude, account: "a@b.com", model: "claude-opus-5-5", gitDir: nil, openingTask: "做 T9"
    )
    XCTAssertEqual(cmd, "CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1 '\(cli)' claude 'a@b.com' --permission-mode auto --model 'claude-opus-5-5' '做 T9'")
  }

  /// T181：成员 ID 以环境变量交给 Claude，其他工具不带
  func testMemberIdOnlyForClaude() {
    let cmd = WorkerLaunch.startCommand(executable: cli, tool: .claude, account: nil, gitDir: nil, openingTask: "做 T9", memberId: "claude-t9")
    XCTAssertEqual(cmd, "CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1 HAIYIN_MEMBER_ID='claude-t9' '\(cli)' claude 'default' --permission-mode auto '做 T9'")
    let codex = WorkerLaunch.startCommand(executable: cli, tool: .codex, account: nil, gitDir: nil, openingTask: "做 T9", memberId: "codex-t9")
    XCTAssertFalse(codex.contains("HAIYIN_MEMBER_ID"))
  }

  // MARK: - Codex

  func testCodexWithoutModel() {
    let cmd = WorkerLaunch.startCommand(
      executable: cli, tool: .codex, account: nil, gitDir: "/r/.git", openingTask: "-开头的任务"
    )
    XCTAssertEqual(cmd, "'\(cli)' codex 'default' --approve-for-me -c 'tui.terminal_title=[]' --add-dir '/r/.git' -- '-开头的任务'")
    XCTAssertFalse(cmd.contains(" -m "))
  }

  func testCodexWithModel() {
    let cmd = WorkerLaunch.startCommand(
      executable: cli, tool: .codex, account: nil, model: "gpt-5.5", gitDir: "/r/.git", openingTask: "做 T9"
    )
    XCTAssertEqual(cmd, "'\(cli)' codex 'default' --approve-for-me -c 'tui.terminal_title=[]' --add-dir '/r/.git' -m 'gpt-5.5' '做 T9'")
  }

  // MARK: - agy

  func testAgyWithoutModel() {
    let cmd = WorkerLaunch.startCommand(executable: cli, tool: .agy, account: nil, gitDir: nil, openingTask: "测试")
    // T90：agy 不再通过命令行 -i 传开场白（避免早于实验开关刷新导致 hooks 被剥离）
    XCTAssertEqual(cmd, "'\(cli)' agy --dangerously-skip-permissions")
    XCTAssertFalse(cmd.contains("--model"))
    XCTAssertFalse(cmd.contains(" -i "))
  }

  func testAgyWithModel() {
    let cmd = WorkerLaunch.startCommand(
      executable: cli, tool: .agy, account: "work", model: "claude-opus-5-5-high", gitDir: nil, openingTask: "测试"
    )
    XCTAssertEqual(cmd, "'\(cli)' agy 'work' --dangerously-skip-permissions --model 'claude-opus-5-5-high'")
    XCTAssertFalse(cmd.contains(" -i "))
  }

  // MARK: - 边界

  func testBlankModelIsIgnored() {
    let cmd = WorkerLaunch.startCommand(executable: cli, tool: .agy, account: nil, model: "   ", gitDir: nil, openingTask: "")
    XCTAssertEqual(cmd, "'\(cli)' agy --dangerously-skip-permissions")
  }

  func testModelIsSingleQuoted() {
    // 含空格、单引号、全角符号的值也要整段单引号转义，不能被 shell 拆开或注入
    let cmd = WorkerLaunch.startCommand(
      executable: cli, tool: .claude, account: nil, model: "it's 模型（测试）  x", gitDir: nil, openingTask: ""
    )
    XCTAssertEqual(cmd, "CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1 '\(cli)' claude 'default' --permission-mode auto --model 'it'\\''s 模型（测试）  x'")
  }

  func testOpenCodeWithLMStudioModelPrefix() {
    let cmd = WorkerLaunch.startCommand(
      executable: cli,
      tool: .opencode,
      account: nil,
      model: "lmstudio:qwen/qwen4-35b-a3b",
      gitDir: nil,
      openingTask: "修一下单测",
      lmContext: 65536
    )
    XCTAssertEqual(
      cmd,
      "'\(cli)' account model lmstudio 'qwen/qwen4-35b-a3b' 65536 --prompt='修一下单测'"
    )
  }

  func testOpenCodeWithAPIModel() {
    let cmd = WorkerLaunch.startCommand(
      executable: cli,
      tool: .opencode,
      account: nil,
      model: "deepseek/deepseek-v4-pro",
      gitDir: nil,
      openingTask: "写个脚本"
    )
    XCTAssertEqual(
      cmd,
      "'\(cli)' account model api 'deepseek/deepseek-v4-pro' --prompt='写个脚本'"
    )
  }

  func testMemberRecordDecodesWithoutModel() throws {
    // 老的 members.json 没有 model / task 字段，照样能读
    let json = #"{"id":"a","name":"a","tool":"claude","path":"/x","role":"worker","updatedAt":"2026-12-13T00:00:00Z"}"#
    let rec = try JSONDecoder().decode(MemberRecord.self, from: Data(json.utf8))
    XCTAssertNil(rec.model)
    XCTAssertNil(rec.task)
    var withFields = rec
    withFields.model = "claude-opus-5-5-high"
    withFields.task = "T73"
    let round = try JSONDecoder().decode(MemberRecord.self, from: JSONEncoder().encode(withFields))
    XCTAssertEqual(round.model, "claude-opus-5-5-high")
    XCTAssertEqual(round.task, "T73")
  }

  // MARK: - T71：三家恢复原会话命令组装

  func testClaudeResumeCommand() {
    let cid = "11111111-1111-1111-1111-111111111111"
    let cmd = WorkerLaunch.startCommand(
      executable: cli, tool: .claude, account: "main", model: "claude-opus-4-6",
      gitDir: nil, openingTask: "有新材料", resumeID: cid
    )
    XCTAssertEqual(
      cmd,
      "CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1 '\(cli)' claude 'main' --permission-mode auto --model 'claude-opus-4-6' --resume '\(cid)' '有新材料'"
    )
  }

  func testCodexResumeCommandOrder() {
    let cid = "22222222-2222-2222-2222-222222222222"
    let cmd = WorkerLaunch.startCommand(
      executable: cli, tool: .codex, account: "dev", model: "gpt-5.4",
      gitDir: "/r/.git", openingTask: "-新增消息", resumeID: cid
    )
    // codex resume 是子命令，必须排在 --approve-for-me / -c / --add-dir / -m 前面
    XCTAssertEqual(
      cmd,
      "'\(cli)' codex 'dev' resume --approve-for-me -c 'tui.terminal_title=[]' --add-dir '/r/.git' -m 'gpt-5.4' '\(cid)' -- '-新增消息'"
    )
  }

  func testAgyResumeCommand() {
    let cid = "33333333-3333-3333-3333-333333333333"
    let cmd = WorkerLaunch.startCommand(
      executable: cli, tool: .agy, account: "work", model: nil,
      gitDir: nil, openingTask: "增量投递", resumeID: cid
    )
    XCTAssertEqual(
      cmd,
      "'\(cli)' agy 'work' --dangerously-skip-permissions --conversation '\(cid)'"
    )
  }

  // MARK: - 假 agy 日志辅助

  private func goQuote(_ text: String) -> String {
    var out = ""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\\": out += "\\\\"
      case "\"": out += "\\\""
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      default: out.unicodeScalars.append(scalar)
      }
    }
    return out
  }

  @discardableResult
  private func writeAgyLog(
    dir: String,
    name: String = "cli-20261216_130000.log",
    pid: Int32,
    mtime: Date,
    ready: Bool,
    inputs: [String] = []
  ) throws -> String {
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = (dir as NSString).appendingPathComponent(name)
    var lines = [
      "Log file created at: 2026/12/16 13:00:00",
      "I1216 13:00:00.100 \(pid) ls.go:42] \(AgyLog.pidMarkerPrefix)\(pid)"
    ]
    if ready {
      lines.append("I1216 13:00:05.000 \(pid) experiment_manager.go:93] \(AgyLog.readyMarker)")
    }
    for input in inputs {
      lines.append("I1216 13:00:10.000 \(pid) input_loop.go:145] \(AgyLog.userInputMarker)\(goQuote(input))\"")
    }
    let content = lines.joined(separator: "\n") + "\n"
    try Data(content.utf8).write(to: URL(fileURLWithPath: path))
    try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: path)
    return path
  }

  private func appendAgyLogLine(_ line: String, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    let existing = (try? Data(contentsOf: url)) ?? Data()
    var updated = existing
    updated.append(Data((line + "\n").utf8))
    try updated.write(to: url)
  }

  private func appendUserInput(_ text: String, pid: Int32, to path: String) throws {
    try appendAgyLogLine(
      "I1216 13:00:15.000 \(pid) input_loop.go:145] \(AgyLog.userInputMarker)\(goQuote(text))\"",
      to: path
    )
  }

  // MARK: - T132：读 agy 启动日志判就绪与送达

  func testAgyStartupDeliveryWaitsForLateReadyLogThenConfirmsInput() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-startup-ready-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock.addingTimeInterval(2.0) // 模拟前 2 秒在等切号锁
    let readyAt = procStart.addingTimeInterval(11.0) // 模拟令牌刷新到第 11 秒才就绪
    let pid: Int32 = 4242
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: false)
    var readyWritten = false
    var sentAt: Date?
    var sentText: String?

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in
        clock = clock.addingTimeInterval(dt)
        if !readyWritten, clock >= readyAt {
          readyWritten = true
          try? self.appendAgyLogLine(
            "I1216 13:00:13.000 \(pid) experiment_manager.go:93] \(AgyLog.readyMarker)",
            to: logPath
          )
        }
      },
      findAgyProcess: { _ in
        clock >= procStart ? (pid: pid, startDate: procStart) : nil
      },
      isProcessAlive: { _ in true },
      sendLine: { _, text, _ in
        sentAt = clock
        sentText = text
        try self.appendUserInput(text, pid: pid, to: logPath)
      },
      pressEnter: { _, _ in XCTFail("首次投递已由日志确认，不应补按回车") },
      pressEscape: { _, _ in },
      agyLogDir: logDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-AGY-T132",
      openingTask: "请做 T132 任务",
      deadline: clock.addingTimeInterval(40),
      config: .init(minTuiWarmup: 0.8, confirmTimeout: 8, enterRetryAfter: 2.5, pollInterval: 0.5),
      env: env
    )

    XCTAssertTrue(outcome.delivered)
    XCTAssertFalse(outcome.enterRetried)
    XCTAssertFalse(outcome.resent)
    XCTAssertNil(outcome.warning)
    XCTAssertEqual(sentText, "请做 T132 任务")
    // 必须等到第 11 秒就绪行出现后再投递
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(sentAt).timeIntervalSince(procStart), 11.0 - 0.001)
  }

  func testAgyStartupDeliveryFailsWithoutSendingWhenReadyLineNeverAppears() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-startup-notready-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 4243
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: false)
    var sendCalled = false
    var pasteCalled = false

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, _, _ in sendCalled = true },
      pasteText: { _, _, _ in pasteCalled = true },
      pressEnter: { _, _ in XCTFail("未就绪不应按回车") },
      pressEscape: { _, _ in XCTFail("未就绪不应按 Esc") },
      agyLogDir: logDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-NOTREADY",
      openingTask: "未就绪不投递",
      deadline: clock.addingTimeInterval(10),
      config: .init(minTuiWarmup: 0.5, confirmTimeout: 4.0, enterRetryAfter: 1.5, pollInterval: 0.5),
      env: env
    )

    XCTAssertFalse(outcome.delivered)
    XCTAssertFalse(sendCalled)
    XCTAssertFalse(pasteCalled)
    XCTAssertTrue(outcome.warning?.contains("就绪") == true)
    XCTAssertTrue(outcome.warning?.contains(logPath) == true)
  }

  func testAgyStartupDeliveryFailsWhenLogFileNeverFound() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-startup-nolog-\(UUID().uuidString)", isDirectory: true).path
    try FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    var sendCalled = false

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: 4299, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, _, _ in sendCalled = true },
      pressEnter: { _, _ in },
      pressEscape: { _, _ in },
      agyLogDir: logDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-NOLOG",
      openingTask: "无日志不投递",
      deadline: clock.addingTimeInterval(8),
      config: .init(confirmTimeout: 4.0, enterRetryAfter: 1.5, pollInterval: 0.5),
      env: env
    )

    XCTAssertFalse(outcome.delivered)
    XCTAssertFalse(sendCalled)
    XCTAssertTrue(outcome.warning?.contains("未找到") == true)
    XCTAssertTrue(outcome.warning?.contains(logDir) == true)
  }

  func testAgyStartupDeliveryRetriesUpTo3TimesAndFailsExplicitly() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-startup-fail3-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 4244
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: true)
    var keyOrder: [String] = []

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, _, _ in keyOrder.append("send") },
      pressEnter: { _, _ in keyOrder.append("enter") },
      pressEscape: { _, _ in keyOrder.append("esc") },
      agyLogDir: logDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-FAIL3",
      openingTask: "三次失败测试",
      deadline: clock.addingTimeInterval(30),
      config: .init(minTuiWarmup: 0.5, confirmTimeout: 4.0, enterRetryAfter: 1.5, pollInterval: 0.5),
      env: env
    )

    XCTAssertFalse(outcome.delivered)
    XCTAssertTrue(outcome.enterRetried)
    XCTAssertTrue(outcome.resent)
    XCTAssertTrue(outcome.warning?.contains("3 次") == true)
    XCTAssertTrue(outcome.warning?.contains(logPath) == true)
    XCTAssertEqual(keyOrder, [
      "esc", "send", "enter",
      "esc", "send", "enter",
      "esc", "send", "enter"
    ])
  }

  func testAgyStartupDeliverySucceedsOnThirdAttemptAfterEnterAndEscRetries() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-startup-3rd-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 4245
    // 预先放一条相同的旧输入，验证必须「新增」才算送达
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: true, inputs: ["第3次送达测试"])
    var sendCount = 0
    var keyOrder: [String] = []

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, text, _ in
        sendCount += 1
        keyOrder.append("send-\(sendCount)")
        if sendCount == 3 {
          try self.appendUserInput(text, pid: pid, to: logPath)
        }
      },
      pressEnter: { _, _ in keyOrder.append("enter") },
      pressEscape: { _, _ in keyOrder.append("esc") },
      agyLogDir: logDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-3RD",
      openingTask: "第3次送达测试",
      deadline: clock.addingTimeInterval(30),
      config: .init(confirmTimeout: 4.0, enterRetryAfter: 1.5, pollInterval: 0.5),
      env: env
    )

    XCTAssertTrue(outcome.delivered)
    XCTAssertTrue(outcome.enterRetried)
    XCTAssertTrue(outcome.resent)
    XCTAssertNil(outcome.warning)
    XCTAssertEqual(sendCount, 3)
    XCTAssertEqual(keyOrder, ["esc", "send-1", "enter", "esc", "send-2", "enter", "esc", "send-3"])
  }

  func testAgyStartupDeliveryConfirmsAfterEnterRetryWithoutResend() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-startup-enter-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 4246
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: true)
    var keyOrder: [String] = []

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, _, _ in keyOrder.append("send") },
      pressEnter: { _, _ in
        keyOrder.append("enter")
        try self.appendUserInput("补回车即送达", pid: pid, to: logPath)
      },
      pressEscape: { _, _ in keyOrder.append("esc") },
      agyLogDir: logDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-ENTER",
      openingTask: "补回车即送达",
      deadline: clock.addingTimeInterval(20),
      config: .init(confirmTimeout: 5.0, enterRetryAfter: 1.5, pollInterval: 0.5),
      env: env
    )

    XCTAssertTrue(outcome.delivered)
    XCTAssertTrue(outcome.enterRetried)
    XCTAssertFalse(outcome.resent)
    XCTAssertNil(outcome.warning)
    XCTAssertEqual(keyOrder, ["esc", "send", "enter"])
  }

  func testAgyStartupDeliveryWritesMultiLineAndLongOpeningToFileAndKeepsShortInline() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-openings-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let openingsDir = root.appendingPathComponent("openings").path

    // 1. 短单行：不落文件，直接打原文
    let shortLine = "做 T90，完成后汇报"
    let shortPrepared = try AgyStartupDelivery.prepareDelivery(
      openingTask: shortLine,
      memberId: "agy-t90",
      openingsDir: openingsDir
    )
    XCTAssertEqual(shortPrepared, .inline(shortLine))
    XCTAssertFalse(FileManager.default.fileExists(atPath: openingsDir))

    // 2. 300 字单行（不超过 500 字）：直接投递原文，不落盘
    let mediumSingleLine = String(repeating: "乙", count: 300)
    let mediumPrepared = try AgyStartupDelivery.prepareDelivery(
      openingTask: mediumSingleLine,
      memberId: "agy-medium",
      openingsDir: openingsDir
    )
    XCTAssertEqual(mediumPrepared, .inline(mediumSingleLine))
    XCTAssertFalse(FileManager.default.fileExists(atPath: openingsDir + "/agy-medium.md"))

    // 3. 501 字单行（501...4000 字）：T122 改走括号粘贴，不落盘
    let pastedSingleLine = String(repeating: "甲", count: 501)
    let pastedPrepared = try AgyStartupDelivery.prepareDelivery(
      openingTask: pastedSingleLine,
      memberId: "agy-paste",
      openingsDir: openingsDir
    )
    XCTAssertEqual(pastedPrepared, .paste(pastedSingleLine))
    XCTAssertFalse(FileManager.default.fileExists(atPath: openingsDir + "/agy-paste.md"))

    // 4. 超过 4000 字：直接落盘并返路径指引
    let longSingleLine = String(repeating: "丙", count: 4001)
    let longPrepared = try AgyStartupDelivery.prepareDelivery(
      openingTask: longSingleLine,
      memberId: "agy-long",
      openingsDir: openingsDir
    )
    guard case .file(let line, let longFile) = longPrepared else {
      return XCTFail("4001 字应走落盘模式，实际：\(longPrepared)")
    }
    XCTAssertEqual(longFile, openingsDir + "/agy-long.md")
    XCTAssertEqual(line, "开场任务全文在 \(longFile)，请先完整读它再开工。")
    XCTAssertEqual(try String(contentsOfFile: longFile, encoding: .utf8), longSingleLine)
  }

  // MARK: - T103：工人 iTerm2 标签标题显示任务名

  func testOpenTabAppleScriptSetsSessionNameWithoutFocusSteal() throws {
    let script = ITermBridge.openTabScript()
    XCTAssertTrue(script.contains("set launchCmd to item 1 of argv"))
    XCTAssertTrue(script.contains("set sessionTitle to item 2 of argv"))
    XCTAssertTrue(script.contains("set targetSession to current session of w"))
    XCTAssertTrue(script.contains("set targetSession to current session of t"))
    let clearRange = try XCTUnwrap(script.range(of: "set name of targetSession to \"\""))
    let setRange = try XCTUnwrap(script.range(of: "set name of targetSession to sessionTitle"))
    let returnRange = try XCTUnwrap(script.range(of: "return (unique ID of targetSession) as text"))
    XCTAssertLessThan(clearRange.lowerBound, setRange.lowerBound, "必须先置空再设新标题，避免 iTerm2 同名跳过刷新")
    XCTAssertLessThan(setRange.lowerBound, returnRange.lowerBound)
    XCTAssertFalse(script.contains("activate"), "openTab 不应抢前台焦点")
    XCTAssertFalse(script.contains("select "), "openTab 不应切换当前标签焦点")
  }

  func testRenameAppleScriptResetsBeforeSettingNewTitle() throws {
    let script = ITermBridge.renameScript()
    XCTAssertTrue(script.contains("set targetId to item 1 of argv"))
    XCTAssertTrue(script.contains("set newTitle to item 2 of argv"))
    let clearRange = try XCTUnwrap(script.range(of: "set name of s to \"\""))
    let setRange = try XCTUnwrap(script.range(of: "set name of s to newTitle"))
    XCTAssertLessThan(clearRange.lowerBound, setRange.lowerBound, "rename 必须先置空再设，保证可恢复被 OSC 覆盖的同名标题")
  }

  func testNormalizeTitleFlattensNewlinesAndTrims() {
    XCTAssertEqual(ITermBridge.normalizeTitle(nil), "")
    XCTAssertEqual(ITermBridge.normalizeTitle("   \n\t  "), "")
    XCTAssertEqual(ITermBridge.normalizeTitle("  T103\r\n标签标题\n "), "T103 标签标题")
  }

  func testLaunchScriptExportsDisableTitleVarsOnlyWhenTitleProvided() throws {
    let withoutTitle = ITermBridge.launchScriptBody(command: "haiyin claude 'default'", directory: "/tmp/proj", scriptRemovesItself: false)
    XCTAssertFalse(withoutTitle.contains("DISABLE_AUTO_TITLE"))
    XCTAssertFalse(withoutTitle.contains("CLAUDE_CODE_DISABLE_TERMINAL_TITLE"))

    let blankTitle = ITermBridge.launchScriptBody(command: "haiyin claude 'default'", directory: "/tmp/proj", title: "   ", scriptRemovesItself: false)
    XCTAssertFalse(blankTitle.contains("CLAUDE_CODE_DISABLE_TERMINAL_TITLE"))

    let withTitle = ITermBridge.launchScriptBody(command: "haiyin claude 'default'", directory: "/tmp/proj", title: "T103", scriptRemovesItself: false)
    XCTAssertTrue(withTitle.contains("export DISABLE_AUTO_TITLE=true"))
    XCTAssertTrue(withTitle.contains("export CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1"))
    let exportIdx = withTitle.range(of: "export CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1")!.lowerBound
    let cmdIdx = withTitle.range(of: "haiyin claude 'default'")!.lowerBound
    XCTAssertLessThan(exportIdx, cmdIdx, "禁用标题环境变量必须在启动 AI 命令之前导出")
    // T111：分屏自己发 OSC 1，iTerm2 才会让标签显示会话名
    let oscIdx = try XCTUnwrap(withTitle.range(of: "printf '\\033]1;%s\\007' 'T103'")).lowerBound
    XCTAssertLessThan(oscIdx, cmdIdx, "OSC 1 必须在启动 AI 命令之前发")
    XCTAssertFalse(withoutTitle.contains("\\033]1;"))
    XCTAssertFalse(blankTitle.contains("\\033]1;"))
  }

  // MARK: - T111：标签标题走 OSC 1

  func testRenameScriptReturnsTTYAfterSettingName() throws {
    let script = ITermBridge.renameScript()
    let setRange = try XCTUnwrap(script.range(of: "set name of s to newTitle"))
    let ttyRange = try XCTUnwrap(script.range(of: "return \"ok:\" & (tty of s)"))
    XCTAssertLessThan(setRange.lowerBound, ttyRange.lowerBound)
  }

  func testIconTitleSequenceStripsControlCharacters() {
    XCTAssertEqual(ITermBridge.iconTitleSequence("T111 标签"), "\u{1B}]1;T111 标签\u{07}")
    // ESC / BEL / C1 ST 等控制字符不得进入载荷，否则可提前结束序列或夹带其他转义
    XCTAssertEqual(ITermBridge.iconTitleSequence("a\u{1B}]0;x\u{07}b\u{9C}c\u{7F}"), "\u{1B}]1;a]0;xbc\u{07}")
    XCTAssertEqual(ITermBridge.iconTitleSequence(" T111\n返工 "), "\u{1B}]1;T111 返工\u{07}")
    XCTAssertNil(ITermBridge.iconTitleSequence("\u{1B}\u{07}  "))
  }

  func testLaunchScriptOSCTitleIsQuotedAndSanitized() {
    let body = ITermBridge.launchScriptBody(
      command: "haiyin agy", directory: "/tmp/proj", title: "it's\u{1B}标题", scriptRemovesItself: false
    )
    XCTAssertTrue(body.contains("printf '\\033]1;%s\\007' 'it'\\''s标题'"))
  }

  func testAgyStartupDeliveryReappliesSessionTitleBeforeAndAfterSend() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-t103-title-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock.addingTimeInterval(1.0)
    let pid: Int32 = 7001
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: true)
    var events: [String] = []

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in clock >= procStart ? (pid: pid, startDate: procStart) : nil },
      isProcessAlive: { _ in true },
      sendLine: { paneId, text, _ in
        events.append("send:\(paneId)")
        try self.appendUserInput(text, pid: pid, to: logPath)
      },
      pressEnter: { _, _ in XCTFail("不应补按回车") },
      pressEscape: { _, _ in },
      setSessionTitle: { paneId, title, _ in
        events.append("title:\(paneId):\(title)")
      },
      agyLogDir: logDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-T103",
      memberId: "agy-t103",
      sessionTitle: " T103\n任务名 ",
      openingTask: "请执行 T103",
      deadline: clock.addingTimeInterval(25),
      config: .init(minTuiWarmup: 0.4, confirmTimeout: 5.0, enterRetryAfter: 2.0, pollInterval: 0.2),
      env: env
    )

    XCTAssertTrue(outcome.delivered)
    XCTAssertEqual(events, [
      "title:PANE-T103:T103 任务名",
      "send:PANE-T103",
      "title:PANE-T103:T103 任务名"
    ])
  }

  func testAgyStartupDeliveryReappliesTitleEvenOnConfirmTimeout() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-t103-timeout-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 7002
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: true)
    var events: [String] = []

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { paneId, _, _ in events.append("send:\(paneId)") },
      pressEnter: { paneId, _ in events.append("enter:\(paneId)") },
      pressEscape: { paneId, _ in events.append("esc:\(paneId)") },
      setSessionTitle: { paneId, title, _ in events.append("title:\(paneId):\(title)") },
      agyLogDir: logDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-TIMEOUT",
      memberId: "agy-t103",
      sessionTitle: "agy-t103",
      openingTask: "超时测试",
      deadline: clock.addingTimeInterval(20),
      config: .init(minTuiWarmup: 0.2, confirmTimeout: 3.0, enterRetryAfter: 1.5, pollInterval: 0.5),
      env: env
    )

    XCTAssertFalse(outcome.delivered)
    XCTAssertTrue(outcome.resent)
    XCTAssertTrue(outcome.warning?.contains(logPath) == true)
    XCTAssertEqual(events, [
      "title:PANE-TIMEOUT:agy-t103",
      "esc:PANE-TIMEOUT",
      "send:PANE-TIMEOUT",
      "enter:PANE-TIMEOUT",
      "esc:PANE-TIMEOUT",
      "send:PANE-TIMEOUT",
      "enter:PANE-TIMEOUT",
      "esc:PANE-TIMEOUT",
      "send:PANE-TIMEOUT",
      "enter:PANE-TIMEOUT",
      "title:PANE-TIMEOUT:agy-t103"
    ])
  }

  func testAgyApplyTitleAfterStartupWaitsForWarmupThenRenames() throws {
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock.addingTimeInterval(1.0)
    var renamedAt: Date?
    var renamedTitle: String?

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in clock >= procStart ? (pid: 7003, startDate: procStart) : nil },
      isProcessAlive: { _ in true },
      setSessionTitle: { _, title, _ in
        renamedAt = clock
        renamedTitle = title
      }
    )

    AgyStartupDelivery.applyTitleAfterStartup(
      paneId: "PANE-NO-OPENING",
      sessionTitle: "T103 无开场白",
      deadline: clock.addingTimeInterval(6),
      config: .init(minTuiWarmup: 0.8, pollInterval: 0.2),
      env: env
    )

    XCTAssertEqual(renamedTitle, "T103 无开场白")
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(renamedAt).timeIntervalSince(procStart), 0.8 - 0.001)
  }

  // MARK: - T118：agy 开场投递先按 Esc、无 hook 重打一次、放宽直打字数

  func testPressEscapeScriptSendsAscii27WithoutNewline() {
    let script = ITermBridge.pressEscapeScript()
    XCTAssertTrue(script.contains("set targetId to item 1 of argv"))
    XCTAssertTrue(script.contains("tell s to write text (ASCII character 27) newline no"))
    XCTAssertTrue(script.contains("return \"ok\""))
    XCTAssertTrue(script.contains("return \"missing\""))
  }

  func testAgyStartupDeliveryPressesEscapeBeforeSendLine() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-t118-esc-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 8001
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: true)
    var keyOrder: [String] = []
    var escAt: Date?
    var sendAt: Date?

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, text, _ in
        keyOrder.append("send")
        sendAt = clock
        try self.appendUserInput(text, pid: pid, to: logPath)
      },
      pressEnter: { _, _ in keyOrder.append("enter") },
      pressEscape: { _, _ in
        keyOrder.append("esc")
        escAt = clock
      },
      agyLogDir: logDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-T118-ESC",
      openingTask: "先关提示框再开工",
      deadline: clock.addingTimeInterval(20),
      config: .init(minTuiWarmup: 0.2, confirmTimeout: 5.0, enterRetryAfter: 2.0, pollInterval: 0.2),
      env: env
    )

    XCTAssertTrue(outcome.delivered)
    XCTAssertFalse(outcome.resent)
    XCTAssertNil(outcome.warning)
    XCTAssertEqual(keyOrder, ["esc", "send"])
    let gap = try XCTUnwrap(sendAt).timeIntervalSince(try XCTUnwrap(escAt))
    XCTAssertEqual(gap, 0.3, accuracy: 0.001)
  }

  func testAgyStartupDeliveryResendsWhenFirstAttemptNotInLog() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-t118-resend-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 8002
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: true)
    var sendCount = 0
    var sentLines: [String] = []
    var keyOrder: [String] = []

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, text, _ in
        sendCount += 1
        sentLines.append(text)
        keyOrder.append("send-\(sendCount)")
        // 模拟第一轮被提示框吞掉，第二轮日志出现匹配的 HandleUserInput
        if sendCount == 2 {
          try self.appendUserInput(text, pid: pid, to: logPath)
        }
      },
      pressEnter: { _, _ in keyOrder.append("enter") },
      pressEscape: { _, _ in keyOrder.append("esc") },
      agyLogDir: logDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-T118-RESEND",
      openingTask: "重打一次送达测试",
      deadline: clock.addingTimeInterval(25),
      config: .init(minTuiWarmup: 0.2, confirmTimeout: 4.0, enterRetryAfter: 2.0, pollInterval: 0.5),
      env: env
    )

    XCTAssertTrue(outcome.delivered)
    XCTAssertTrue(outcome.resent)
    XCTAssertTrue(outcome.enterRetried)
    XCTAssertNil(outcome.warning)
    XCTAssertEqual(sendCount, 2)
    XCTAssertEqual(sentLines, ["重打一次送达测试", "重打一次送达测试"])
    XCTAssertEqual(keyOrder, ["esc", "send-1", "enter", "esc", "send-2"])
  }

  func testAgyStartupDeliveryDoesNotResendWhenProcessExitedOrDeadlineShort() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-t118-noretry-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    // 1. 进程在第一轮投递后已退出 -> 不重打，返回 delivered: false
    do {
      var clock = Date(timeIntervalSince1970: 1_800_000_000)
      let procStart = clock
      let pid: Int32 = 8004
      let logPath = try writeAgyLog(dir: logDir, name: "cli-dead.log", pid: pid, mtime: procStart, ready: true)
      var sendCount = 0
      var alive = true

      let env = AgyStartupDelivery.Environment(
        now: { clock },
        sleep: { dt in clock = clock.addingTimeInterval(dt) },
        findAgyProcess: { _ in (pid: pid, startDate: procStart) },
        isProcessAlive: { _ in alive },
        sendLine: { _, _, _ in
          sendCount += 1
          alive = false
        },
        pressEnter: { _, _ in },
        pressEscape: { _, _ in },
        agyLogDir: logDir
      )

      let outcome = AgyStartupDelivery.deliverOpeningTask(
        paneId: "PANE-T118-DEAD",
        openingTask: "进程退出不重打",
        deadline: clock.addingTimeInterval(25),
        config: .init(minTuiWarmup: 0.2, confirmTimeout: 3.0, enterRetryAfter: 1.5, pollInterval: 0.5),
        env: env
      )

      XCTAssertFalse(outcome.delivered)
      XCTAssertFalse(outcome.resent)
      XCTAssertTrue(outcome.warning?.contains(logPath) == true)
      XCTAssertEqual(sendCount, 1)
    }

    // 2. 总 deadline 余量不足 -> 不重打，返回 delivered: false
    do {
      var clock = Date(timeIntervalSince1970: 1_800_000_000)
      let procStart = clock
      let pid: Int32 = 8005
      let logPath = try writeAgyLog(dir: logDir, name: "cli-short.log", pid: pid, mtime: procStart, ready: true)
      var sendCount = 0

      let env = AgyStartupDelivery.Environment(
        now: { clock },
        sleep: { dt in clock = clock.addingTimeInterval(dt) },
        findAgyProcess: { _ in (pid: pid, startDate: procStart) },
        isProcessAlive: { _ in true },
        sendLine: { _, _, _ in sendCount += 1 },
        pressEnter: { _, _ in },
        pressEscape: { _, _ in },
        agyLogDir: logDir
      )

      let outcome = AgyStartupDelivery.deliverOpeningTask(
        paneId: "PANE-T118-SHORT",
        openingTask: "超时余量不足不重打",
        deadline: clock.addingTimeInterval(4.5),
        config: .init(minTuiWarmup: 0.2, confirmTimeout: 4.0, enterRetryAfter: 1.5, pollInterval: 0.5),
        env: env
      )

      XCTAssertFalse(outcome.delivered)
      XCTAssertFalse(outcome.resent)
      XCTAssertTrue(outcome.warning?.contains(logPath) == true)
      XCTAssertEqual(sendCount, 1)
    }
  }

  // MARK: - T122/T131：agy 多行/长开场白括号粘贴投递与重粘

  func testPasteTextScriptUsesBracketedPasteWithoutNewline() throws {
    let script = ITermBridge.pasteTextScript()
    XCTAssertTrue(script.contains("set targetId to item 1 of argv"))
    XCTAssertTrue(script.contains("set msgText to item 2 of argv"))
    XCTAssertTrue(script.contains("set waitMs to (item 3 of argv) as integer"))
    XCTAssertTrue(script.contains("[200~"))
    XCTAssertTrue(script.contains("[201~"))
    XCTAssertTrue(script.contains("newline no"))
    XCTAssertTrue(script.contains("tell s to write text ((ASCII character 27) & \"[200~\" & msgText & (ASCII character 27) & \"[201~\") newline no"))
    let pasteRange = try XCTUnwrap(script.range(of: "[201~"))
    let enterRange = try XCTUnwrap(script.range(of: "tell s to write text \"\""))
    XCTAssertLessThan(pasteRange.lowerBound, enterRange.lowerBound, "括号粘贴后必须再单独按回车")
    XCTAssertTrue(script.contains("return \"ok\""))
    XCTAssertTrue(script.contains("return \"missing\""))
  }

  func testAgyStartupDeliveryPastesMultiLineWithoutWritingFile() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-t122-paste-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let logDir = root.appendingPathComponent("agy-logs").path
    let openingsDir = root.appendingPathComponent("openings").path

    let multiLine = """
    你是 T122 的工人。

    ## 先读
    1. WORKER.md
    2. docs/tasks/T122.md
    """
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 9001
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: true)
    var pastedText: String?
    var sendLineCalled = false

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, _, _ in
        sendLineCalled = true
        XCTFail("多行且 ≤ 4000 字首轮应走 pasteText，不应调 sendLine")
      },
      pasteText: { _, text, _ in
        pastedText = text
        try self.appendUserInput(text, pid: pid, to: logPath)
      },
      pressEnter: { _, _ in XCTFail("首次粘贴已确认，不应补按回车") },
      pressEscape: { _, _ in },
      agyLogDir: logDir,
      openingsDir: openingsDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-T122-PASTE",
      memberId: "agy-t122",
      openingTask: multiLine,
      deadline: clock.addingTimeInterval(20),
      config: .init(minTuiWarmup: 0.2, confirmTimeout: 5.0, enterRetryAfter: 2.0, pollInterval: 0.2),
      env: env
    )

    XCTAssertTrue(outcome.delivered)
    XCTAssertFalse(outcome.resent)
    XCTAssertNil(outcome.warning)
    XCTAssertFalse(sendLineCalled)
    XCTAssertEqual(pastedText, multiLine)
    XCTAssertFalse(FileManager.default.fileExists(atPath: openingsDir), "括号粘贴成功不应落盘")
  }

  func testAgyStartupDeliveryWritesFileAndUsesSendLineOver4000Chars() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-t122-over4k-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let logDir = root.appendingPathComponent("agy-logs").path
    let openingsDir = root.appendingPathComponent("openings").path

    let hugeOpening = String(repeating: "正", count: 4001)
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 9002
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: true)
    var sentText: String?
    var pasteCalled = false

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, text, _ in
        sentText = text
        try self.appendUserInput(text, pid: pid, to: logPath)
      },
      pasteText: { _, _, _ in
        pasteCalled = true
        XCTFail("超过 4000 字应直接落盘走 sendLine，不应调 pasteText")
      },
      pressEnter: { _, _ in XCTFail("不应补按回车") },
      pressEscape: { _, _ in },
      agyLogDir: logDir,
      openingsDir: openingsDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-T122-4K",
      memberId: "agy-t122-4k",
      openingTask: hugeOpening,
      deadline: clock.addingTimeInterval(20),
      config: .init(minTuiWarmup: 0.2, confirmTimeout: 5.0, enterRetryAfter: 2.0, pollInterval: 0.2),
      env: env
    )

    let expectedFile = openingsDir + "/agy-t122-4k.md"
    XCTAssertTrue(outcome.delivered)
    XCTAssertFalse(pasteCalled)
    XCTAssertEqual(sentText, "开场任务全文在 \(expectedFile)，请先完整读它再开工。")
    XCTAssertEqual(try String(contentsOfFile: expectedFile, encoding: .utf8), hugeOpening)
  }

  func testAgyStartupDeliveryRepastesOnSecondAttempt() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-t131-repaste-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let logDir = root.appendingPathComponent("agy-logs").path
    let openingsDir = root.appendingPathComponent("openings").path

    let multiLine = """
    第一行任务说明
    ## 要做什么
    - 项 A
    - 项 B
    """
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 9003
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: true)
    var pastedTexts: [String] = []
    var sendCount = 0
    var keyOrder: [String] = []

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, _, _ in
        sendCount += 1
        keyOrder.append("send")
        XCTFail("paste 模式重投不应退回 sendLine 路径指引")
      },
      pasteText: { _, text, _ in
        pastedTexts.append(text)
        keyOrder.append("paste")
        // 第一轮模拟粘贴未在日志出现，第二轮出现匹配的 HandleUserInput
        if pastedTexts.count == 2 {
          try self.appendUserInput(text, pid: pid, to: logPath)
        }
      },
      pressEnter: { _, _ in keyOrder.append("enter") },
      pressEscape: { _, _ in keyOrder.append("esc") },
      agyLogDir: logDir,
      openingsDir: openingsDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-T131-REPASTE",
      memberId: "agy-t131",
      openingTask: multiLine,
      deadline: clock.addingTimeInterval(25),
      config: .init(minTuiWarmup: 0.2, confirmTimeout: 4.0, enterRetryAfter: 2.0, pollInterval: 0.5),
      env: env
    )

    XCTAssertTrue(outcome.delivered)
    XCTAssertTrue(outcome.resent)
    XCTAssertTrue(outcome.enterRetried)
    XCTAssertNil(outcome.warning)
    XCTAssertEqual(sendCount, 0)
    XCTAssertEqual(pastedTexts, [multiLine, multiLine])
    XCTAssertFalse(FileManager.default.fileExists(atPath: openingsDir), "重粘过程不得落盘写文件")
    XCTAssertEqual(keyOrder, ["esc", "paste", "enter", "esc", "paste"])
  }

  func testAgyStartupDeliveryRepasteStillUnconfirmedReturnsDeliveredFalseWithoutWritingFile() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-t131-repaste-timeout-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let logDir = root.appendingPathComponent("agy-logs").path
    let openingsDir = root.appendingPathComponent("openings").path

    let multiLine = "第一行\n第二行"
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 9004
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: true)
    var pastedTexts: [String] = []
    var keyOrder: [String] = []

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, _, _ in XCTFail("三次重粘未确认后也不得退回 sendLine") },
      pasteText: { _, text, _ in
        pastedTexts.append(text)
        keyOrder.append("paste")
      },
      pressEnter: { _, _ in keyOrder.append("enter") },
      pressEscape: { _, _ in keyOrder.append("esc") },
      agyLogDir: logDir,
      openingsDir: openingsDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-T131-TIMEOUT",
      memberId: "agy-t131-timeout",
      openingTask: multiLine,
      deadline: clock.addingTimeInterval(30),
      config: .init(minTuiWarmup: 0.2, confirmTimeout: 4.0, enterRetryAfter: 2.0, pollInterval: 0.5),
      env: env
    )

    XCTAssertFalse(outcome.delivered)
    XCTAssertTrue(outcome.resent)
    XCTAssertTrue(outcome.enterRetried)
    XCTAssertNotNil(outcome.warning)
    XCTAssertTrue(outcome.warning?.contains("3 次") == true)
    XCTAssertTrue(outcome.warning?.contains(logPath) == true)
    XCTAssertEqual(pastedTexts, [multiLine, multiLine, multiLine])
    XCTAssertFalse(FileManager.default.fileExists(atPath: openingsDir), "3 次失败也不得落盘写文件")
    XCTAssertEqual(keyOrder, [
      "esc", "paste", "enter",
      "esc", "paste", "enter",
      "esc", "paste", "enter"
    ])
  }

  // MARK: - T241：启动致命错误拦截（Account ineligible / Eligibility check failed）

  func testAgyStartupDeliveryAbortsImmediatelyOnAccountIneligibleEvenWhenReadyAndUserInputPresent() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-t241-ineligible-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 9241
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: false)
    try appendAgyLogLine(
      "W1226 17:48:55.852531 \(pid) server_oauth.go:259] Account ineligible: Your current account is not eligible for Antigravity, because it is not currently available in your location.",
      to: logPath
    )
    // 复现真实场景：即便紧接着出现了 Experiments refreshed after login 和 HandleUserInput，也不能误判就绪/送达
    try appendAgyLogLine(
      "I1226 17:48:56.000 \(pid) experiment_manager.go:93] \(AgyLog.readyMarker)",
      to: logPath
    )
    try appendUserInput("只读自测请忽略", pid: pid, to: logPath)
    try FileManager.default.setAttributes([.modificationDate: procStart], ofItemAtPath: logPath)

    var sendCalled = false
    var pasteCalled = false
    var titleApplied: String?

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, _, _ in sendCalled = true },
      pasteText: { _, _, _ in pasteCalled = true },
      pressEnter: { _, _ in XCTFail("致命错误时不得补按回车") },
      pressEscape: { _, _ in XCTFail("致命错误时不得按 Esc") },
      setSessionTitle: { _, title, _ in titleApplied = title },
      agyLogDir: logDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-T241-INELIGIBLE",
      memberId: "t241-repro",
      sessionTitle: "t241-repro",
      openingTask: "只读自测请忽略",
      deadline: clock.addingTimeInterval(60),
      config: .init(confirmTimeout: 8, enterRetryAfter: 2.5, pollInterval: 0.2),
      env: env
    )

    let expectedError = "账号不可用：Your current account is not eligible for Antigravity, because it is not currently available in your location."
    XCTAssertFalse(outcome.delivered)
    XCTAssertEqual(outcome.fatalError, expectedError)
    XCTAssertEqual(outcome.warning, expectedError)
    XCTAssertFalse(sendCalled)
    XCTAssertFalse(pasteCalled)
    XCTAssertEqual(titleApplied, "t241-repro")
    // 应立即中止，不消耗等待预算
    XCTAssertEqual(clock.timeIntervalSince(procStart), 0, accuracy: 0.001)
  }

  func testAgyStartupDeliveryAbortsDuringConfirmLoopWhenFatalErrorAppearsAlongWithHandleUserInput() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-t241-confirm-fatal-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 9242
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: true)
    var sendCount = 0

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in clock = clock.addingTimeInterval(dt) },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      sendLine: { _, text, _ in
        sendCount += 1
        // 投递后日志同时写入 HandleUserInput 与 Eligibility check failed
        try self.appendUserInput(text, pid: pid, to: logPath)
        try self.appendAgyLogLine(
          "W1226 17:49:02.000 \(pid) server_oauth.go:265] Eligibility check failed: region blocked",
          to: logPath
        )
      },
      pressEnter: { _, _ in XCTFail("出现致命错误后不应补按回车") },
      pressEscape: { _, _ in },
      agyLogDir: logDir
    )

    let outcome = AgyStartupDelivery.deliverOpeningTask(
      paneId: "PANE-T241-CONFIRM-FATAL",
      openingTask: "开工任务",
      deadline: clock.addingTimeInterval(30),
      config: .init(confirmTimeout: 8, enterRetryAfter: 2.5, pollInterval: 0.2),
      env: env
    )

    XCTAssertFalse(outcome.delivered)
    XCTAssertEqual(outcome.fatalError, "账号资格校验失败：region blocked")
    XCTAssertEqual(outcome.warning, "账号资格校验失败：region blocked")
    XCTAssertEqual(sendCount, 1)
    XCTAssertFalse(outcome.resent)
  }

  func testAgyApplyTitleAfterStartupDetectsFatalStartupError() throws {
    let logDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-t241-title-fatal-\(UUID().uuidString)", isDirectory: true).path
    defer { try? FileManager.default.removeItem(atPath: logDir) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let procStart = clock
    let pid: Int32 = 9243
    let logPath = try writeAgyLog(dir: logDir, pid: pid, mtime: procStart, ready: false)
    var fatalWritten = false
    var renamedTitle: String?

    let env = AgyStartupDelivery.Environment(
      now: { clock },
      sleep: { dt in
        clock = clock.addingTimeInterval(dt)
        if !fatalWritten, clock.timeIntervalSince(procStart) >= 1.2 {
          fatalWritten = true
          try? self.appendAgyLogLine(
            "W1226 17:48:56.000 \(pid) server_oauth.go:259] Account ineligible: region unavailable",
            to: logPath
          )
        }
      },
      findAgyProcess: { _ in (pid: pid, startDate: procStart) },
      isProcessAlive: { _ in true },
      setSessionTitle: { _, title, _ in renamedTitle = title },
      agyLogDir: logDir
    )

    let fatal = AgyStartupDelivery.applyTitleAfterStartup(
      paneId: "PANE-T241-BLANK",
      sessionTitle: "空白会话",
      deadline: clock.addingTimeInterval(6),
      config: .init(minTuiWarmup: 0.6, pollInterval: 0.2),
      env: env
    )

    XCTAssertEqual(fatal, "账号不可用：region unavailable")
    XCTAssertEqual(renamedTitle, "空白会话")
    XCTAssertLessThan(clock.timeIntervalSince(procStart), 2.0)
  }
}
