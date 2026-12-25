import Foundation
import XCTest
@testable import HaiyinCore

final class HookTests: XCTestCase {
  private var tempDir: URL!

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("desk-hook-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
  }

  // MARK: - 1. 三家输入字段统一 + 截断 + 分屏 UUID 提取

  func testClaudeInputNormalizationAndTruncation() throws {
    let longPrompt = String(repeating: "你", count: 260)
    let longReply = String(repeating: "好", count: 550)
    let env = ["ITERM_SESSION_ID": "w0t1p0:11111111-2222-3333-4444-555555555555"]
    let now = Date(timeIntervalSince1970: 1_765_000_000)

    let submitJSON: [String: Any] = [
      "hook_event_name": "UserPromptSubmit",
      "session_id": "claude-s1",
      "transcript_path": "/tmp/claude-s1.jsonl",
      "cwd": "/Users/test/repo",
      "prompt": longPrompt
    ]
    let submitData = try JSONSerialization.data(withJSONObject: submitJSON)
    let r1 = try XCTUnwrap(HookParser.parse(tool: .claude, data: submitData, env: env, now: now))
    XCTAssertEqual(r1.tool, .claude)
    XCTAssertEqual(r1.sessionId, "claude-s1")
    XCTAssertEqual(r1.transcriptPath, "/tmp/claude-s1.jsonl")
    XCTAssertEqual(r1.cwd, "/Users/test/repo")
    XCTAssertEqual(r1.paneId, "11111111-2222-3333-4444-555555555555")
    XCTAssertEqual(r1.state, .working)
    XCTAssertEqual(r1.lastPrompt?.count, 201) // 200 字 + "…"
    XCTAssertTrue(r1.lastPrompt?.hasSuffix("…") == true)

    let stopJSON: [String: Any] = [
      "hook_event_name": "Stop",
      "session_id": "claude-s1",
      "transcript_path": "/tmp/claude-s1.jsonl",
      "cwd": "/Users/test/repo",
      "last_assistant_message": longReply
    ]
    let stopData = try JSONSerialization.data(withJSONObject: stopJSON)
    let r2 = try XCTUnwrap(HookParser.parse(tool: .claude, data: stopData, env: env, now: now.addingTimeInterval(5)))
    XCTAssertEqual(r2.state, .done)
    XCTAssertEqual(r2.lastReply?.count, 501) // 500 字 + "…"
    XCTAssertTrue(r2.lastReply?.hasSuffix("…") == true)
  }

  func testCodexInputNormalization() throws {
    let env = ["ITERM_SESSION_ID": "w1t0p1:AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"]
    let json: [String: Any] = [
      "hook_event_name": "PreToolUse",
      "session_id": "codex-thread-99",
      "transcript_path": "/Users/test/.codex/sessions/rollout.jsonl",
      "cwd": "/Users/test/proj",
      "tool_name": "shell_command",
      "tool_input": ["command": "swift test"]
    ]
    let data = try JSONSerialization.data(withJSONObject: json)
    let rec = try XCTUnwrap(HookParser.parse(tool: .codex, data: data, env: env))
    XCTAssertEqual(rec.tool, .codex)
    XCTAssertEqual(rec.sessionId, "codex-thread-99")
    XCTAssertEqual(rec.paneId, "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
    XCTAssertEqual(rec.state, .working)
    XCTAssertTrue(rec.detail?.contains("swift test") == true)
  }

  func testAgyCamelCaseNormalization() throws {
    let env = ["ITERM_SESSION_ID": "w0t2p0:AGY-PANE-UUID"]
    let json: [String: Any] = [
      "hookEventName": "PreToolUse",
      "conversationId": "ec33ebf9-0cba-4100-8142-c61503f6c587",
      "transcriptPath": "/Users/test/.gemini/antigravity-cli/brain/ec33/transcript.jsonl",
      "workspacePaths": ["/Users/test/workspace"],
      "lastUserInput": "修一下单测",
      "toolCall": [
        "id": "toolu_01",
        "name": "run_command",
        "args": ["CommandLine": "swift build"]
      ]
    ]
    let data = try JSONSerialization.data(withJSONObject: json)
    let rec = try XCTUnwrap(HookParser.parse(tool: .agy, data: data, env: env))
    XCTAssertEqual(rec.tool, .agy)
    XCTAssertEqual(rec.sessionId, "ec33ebf9-0cba-4100-8142-c61503f6c587")
    XCTAssertEqual(rec.transcriptPath, "/Users/test/.gemini/antigravity-cli/brain/ec33/transcript.jsonl")
    XCTAssertEqual(rec.cwd, "/Users/test/workspace")
    XCTAssertEqual(rec.paneId, "AGY-PANE-UUID")
    XCTAssertEqual(rec.state, .working)
    XCTAssertEqual(rec.lastPrompt, "修一下单测")
    XCTAssertTrue(rec.detail?.contains("swift build") == true)
  }

  // MARK: - 2. 事件 → 状态映射全覆盖

  func testClaudeAndCodexEventStateMapping() throws {
    let cases: [(AITool, [String: Any], SessionState?)] = [
      (.claude, ["hook_event_name": "SessionStart", "session_id": "s1"], .idle),
      (.claude, ["hook_event_name": "UserPromptSubmit", "session_id": "s1", "prompt": "干活"], .working),
      (.claude, ["hook_event_name": "PreToolUse", "session_id": "s1", "tool_name": "Bash"], .working),
      (.claude, ["hook_event_name": "PostToolUse", "session_id": "s1", "tool_name": "Bash"], .working),
      (.claude, ["hook_event_name": "PermissionRequest", "session_id": "s1", "tool_name": "Bash", "tool_input": ["command": "rm -rf /tmp/x"]], .waiting),
      (.claude, ["hook_event_name": "Notification", "session_id": "s1", "notification_type": "permission_prompt", "message": "需要允许执行命令"], .waiting),
      (.claude, ["hook_event_name": "Notification", "session_id": "s1", "notification_type": "idle_prompt", "message": "等待输入"], nil),
      (.claude, ["hook_event_name": "Stop", "session_id": "s1", "last_assistant_message": "做好了"], .done),
      (.claude, ["hook_event_name": "StopFailure", "session_id": "s1", "error": "rate limit exceeded"], .error),
      (.claude, ["hook_event_name": "SessionEnd", "session_id": "s1", "reason": "exit"], .off),
      (.codex, ["hook_event_name": "SessionStart", "session_id": "c1"], .idle),
      (.codex, ["hook_event_name": "UserPromptSubmit", "session_id": "c1", "prompt": "hi"], .working),
      (.codex, ["hook_event_name": "PreToolUse", "session_id": "c1", "tool_name": "exec"], .working),
      (.codex, ["hook_event_name": "PostToolUse", "session_id": "c1", "tool_name": "exec"], .working),
      (.codex, ["hook_event_name": "PermissionRequest", "session_id": "c1", "message": "approve shell"], .working),
      (.codex, ["hook_event_name": "Stop", "session_id": "c1", "last_assistant_message": "完成"], .done),
      (.codex, ["hook_event_name": "SessionEnd", "session_id": "c1"], .off),
    ]

    for (tool, obj, expected) in cases {
      let data = try JSONSerialization.data(withJSONObject: obj)
      let rec = HookParser.parse(tool: tool, data: data, env: [:])
      XCTAssertEqual(rec?.state, expected, "工具 \(tool.rawValue) 事件 \(obj["hook_event_name"] ?? "") 映射不符")
    }
  }

  func testPermissionRequestUsesCurrentCodexReviewer() throws {
    let file = tempDir.appendingPathComponent("rollout.jsonl")
    let event: [String: Any] = ["hook_event_name": "PermissionRequest", "session_id": "s",
      "turn_id": "t", "permission_mode": "default", "transcript_path": file.path,
      "tool_name": "Bash", "tool_input": ["command": "printf t84"]]
    let data = try JSONSerialization.data(withJSONObject: event)
    func parse(_ turn: String, _ reviewer: String) throws -> HookStateRecord {
      let row = ["type": "turn_context", "payload": ["turn_id": turn, "approvals_reviewer": reviewer]] as [String: Any]
      var log = try JSONSerialization.data(withJSONObject: row)
      log.append(Data(("\n" + String(repeating: "x", count: 131050) + "\n").utf8))
      try log.write(to: file)
      return try XCTUnwrap(HookParser.parse(tool: .codex, data: data, env: [:]))
    }
    for reviewer in ["auto_review", "guardian_subagent"] {
      let record = try parse("t", reviewer)
      XCTAssertEqual(record.state, .working)
      XCTAssertEqual(record.detail, "自动审核中：printf t84")
      XCTAssertNil(record.waitingDetail)
    }
    let manual = try parse("t", "user")
    XCTAssertEqual(manual.state, .waiting)
    XCTAssertEqual(manual.waitingDetail, "Bash: printf t84")
    XCTAssertEqual(try parse("上轮", "user").state, .working)
    let claude = try JSONSerialization.data(withJSONObject: event.merging(["permission_mode": "auto"]) { _, new in new })
    XCTAssertEqual(HookParser.parse(tool: .claude, data: claude, env: [:])?.state, .waiting)
  }

  func testWatchReportsOnlyManualCodexApproval() throws {
    let dir = tempDir.appendingPathComponent("hooks").path
    let watcher = HookEventWatcher(hooksDir: dir, membersProvider: { [] })
    let file = tempDir.appendingPathComponent("rollout.jsonl")
    func send(_ name: String, reviewer: String) throws {
      let context = #"{"type":"turn_context","payload":{"turn_id":"t","approvals_reviewer":"\#(reviewer)"}}"#
      try Data(context.utf8).write(to: file)
      let data = try JSONSerialization.data(withJSONObject: ["hook_event_name": name,
        "session_id": "codex", "turn_id": "t", "transcript_path": file.path, "tool_name": "Bash"])
      XCTAssertNotNil(HookStore.ingest(tool: .codex, stdinData: data, env: [:], hooksDir: dir))
    }
    for name in ["PreToolUse", "PermissionRequest", "PostToolUse"] {
      try send(name, reviewer: "auto_review")
    }
    var changes: [StatusChange] = []
    try watcher.poll { changes.append($0) }
    XCTAssertEqual(changes.map(\.state), [.working])
    try send("PermissionRequest", reviewer: "user")
    try watcher.poll { changes.append($0) }
    XCTAssertEqual(changes.map(\.state), [.working, .waiting])
    XCTAssertEqual(changes.last?.waitingDetail, "Bash")
  }

  func testAgyEventStateMapping() throws {
    let cases: [([String: Any], SessionState)] = [
      (["hookEventName": "SessionStart", "conversationId": "a1"], .idle),
      (["hookEventName": "PreInvocation", "conversationId": "a1"], .working),
      (["hookEventName": "PreToolUse", "conversationId": "a1"], .working),
      (["hookEventName": "PostToolUse", "conversationId": "a1"], .working),
      (["hookEventName": "PostInvocation", "conversationId": "a1"], .working),
      (["hookEventName": "Stop", "conversationId": "a1", "terminationReason": "NO_TOOL_CALL"], .done),
      (["hookEventName": "Stop", "conversationId": "a1"], .done),
      (["hookEventName": "Stop", "conversationId": "a1", "terminationReason": "USER_CANCELED"], .idle),
      (["hookEventName": "Stop", "conversationId": "a1", "terminationReason": "ERROR", "error": "quota exceeded"], .error),
    ]

    for (obj, expected) in cases {
      let data = try JSONSerialization.data(withJSONObject: obj)
      let rec = try XCTUnwrap(HookParser.parse(tool: .agy, data: data, env: [:]))
      XCTAssertEqual(rec.state, expected)
    }
  }

  // MARK: - 3. HookStore 落盘、合并、缓存与分屏匹配规则

  func testHookStoreIngestMergeAndMatchRules() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks").path
    let env = ["ITERM_SESSION_ID": "w0t0p0:PANE-123"]
    let t0 = Date(timeIntervalSince1970: 1_765_001_000)

    let submit = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "UserPromptSubmit",
      "session_id": "s-merge",
      "transcript_path": "/tmp/s-merge.jsonl",
      "cwd": "/tmp/repo",
      "prompt": "帮我加单测"
    ])
    _ = HookStore.ingest(tool: .claude, stdinData: submit, env: env, now: t0, hooksDir: hooksDir)

    // 后续 Stop 事件缺少 cwd / transcript_path，应自动沿用前序快照
    let stop = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "Stop",
      "session_id": "s-merge",
      "last_assistant_message": "单测已完成"
    ])
    let saved = try XCTUnwrap(HookStore.ingest(tool: .claude, stdinData: stop, env: env, now: t0.addingTimeInterval(10), hooksDir: hooksDir))
    XCTAssertEqual(saved.state, .done)
    XCTAssertEqual(saved.lastPrompt, "帮我加单测")
    XCTAssertEqual(saved.lastReply, "单测已完成")
    XCTAssertEqual(saved.cwd, "/tmp/repo")
    XCTAssertEqual(saved.transcriptPath, "/tmp/s-merge.jsonl")

    // 验证 state 文件与 events-*.jsonl 都写入成功
    let stateFile = HookStore.stateFilePath(tool: .claude, sessionId: "s-merge", hooksDir: hooksDir)
    XCTAssertTrue(FileManager.default.fileExists(atPath: stateFile))
    let eventsFile = HookStore.eventsFilePath(date: t0, hooksDir: hooksDir)
    let eventLines = try String(contentsOfFile: eventsFile, encoding: .utf8).split(separator: "\n")
    XCTAssertEqual(eventLines.count, 2)

    // 验证 HookStore 加载与分屏匹配规则
    let store = HookStore()
    let loaded = store.loadStates(hooksDir: hooksDir)
    XCTAssertEqual(loaded.count, 1)

    // 正常匹配（进程启动早于 hook 记录）
    let hit = HookStore.matchRecord(paneId: "PANE-123", tool: .claude, processStartDate: t0.addingTimeInterval(-5), in: loaded)
    XCTAssertEqual(hit?.sessionId, "s-merge")
    XCTAssertEqual(hit?.state, .done)

    // hook 记录比进程启动还早 → 当没有
    let stale = HookStore.matchRecord(paneId: "PANE-123", tool: .claude, processStartDate: t0.addingTimeInterval(30), in: loaded)
    XCTAssertNil(stale)

    // 工具不匹配 → 当没有
    let wrongTool = HookStore.matchRecord(paneId: "PANE-123", tool: .codex, processStartDate: t0.addingTimeInterval(-5), in: loaded)
    XCTAssertNil(wrongTool)
  }

  func testLegacyBackgroundDecodesAsDone() throws {
    let data = Data(#""background""#.utf8)
    let decoded = try JSONDecoder().decode(SessionState.self, from: data)
    XCTAssertEqual(decoded, .done)
  }

  // MARK: - 4. 安装 / 重复安装 / 卸载（不动知量和 iTerm2 条目，自动备份）

  func testClaudeInstallIdempotentAndUninstallPreservesQuotletAndITerm() throws {
    let settingsPath = tempDir.appendingPathComponent("claude-settings.json").path
    let initial: [String: Any] = [
      "model": "opus",
      "statusLine": ["type": "command", "command": "'/Applications/Quotlet.app/Contents/MacOS/Quotlet' --statusline   # quotlet-statusline"],
      "hooks": [
        "Stop": [
          ["matcher": "", "hooks": [["type": "command", "command": "'/Applications/Quotlet.app/Contents/MacOS/Quotlet' --hook   # quotlet-hook"]]],
          ["hooks": [["type": "command", "command": "\"/Users/test/.config/iterm2/it2\" handle-agent-hook"]]]
        ],
        "PreToolUse": [
          ["hooks": [["type": "command", "command": "\"/Users/test/.config/iterm2/it2\" handle-agent-hook"]]]
        ]
      ]
    ]
    let initialData = try JSONSerialization.data(withJSONObject: initial, options: [.prettyPrinted, .sortedKeys])
    try initialData.write(to: URL(fileURLWithPath: settingsPath))

    let cli = "/Users/test/.haiyin/bin/haiyin"

    // 首次安装：写入全部事件 + 产生备份 + 保留知量和 iTerm 顺序在前
    let r1 = try HookInstaller.installClaudeOrCodexFile(at: settingsPath, tool: .claude, cliPath: cli)
    XCTAssertEqual(r1.action, "installed")
    XCTAssertTrue(r1.backedUp)
    XCTAssertTrue(FileManager.default.fileExists(atPath: settingsPath + HookInstaller.backupSuffix))
    XCTAssertTrue(HookInstaller.isInstalledInClaudeOrCodex(at: settingsPath, tool: .claude))

    let afterInstall = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: settingsPath))) as? [String: Any])
    XCTAssertEqual(afterInstall["model"] as? String, "opus")
    let stopGroups = try XCTUnwrap((afterInstall["hooks"] as? [String: Any])?["Stop"] as? [[String: Any]])
    XCTAssertEqual(stopGroups.count, 3)
    XCTAssertTrue(((stopGroups[0]["hooks"] as? [[String: Any]])?.first?["command"] as? String)?.contains("# quotlet-hook") == true)
    XCTAssertTrue(((stopGroups[1]["hooks"] as? [[String: Any]])?.first?["command"] as? String)?.contains("handle-agent-hook") == true)
    XCTAssertTrue(((stopGroups[2]["hooks"] as? [[String: Any]])?.first?["command"] as? String)?.contains("# haiyin-hook") == true)

    // 重复安装：幂等，不重复追加，不重写备份
    let r2 = try HookInstaller.installClaudeOrCodexFile(at: settingsPath, tool: .claude, cliPath: cli)
    XCTAssertEqual(r2.action, "unchanged")
    XCTAssertFalse(r2.backedUp)
    let afterSecond = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: settingsPath))) as? [String: Any])
    let stopGroups2 = try XCTUnwrap((afterSecond["hooks"] as? [String: Any])?["Stop"] as? [[String: Any]])
    XCTAssertEqual(stopGroups2.count, 3)

    // 卸载：只删带 # haiyin-hook 的条目，知量、iTerm 和顶层配置一字不动
    let r3 = try HookInstaller.uninstallClaudeOrCodexFile(at: settingsPath, tool: .claude)
    XCTAssertEqual(r3.action, "removed")
    XCTAssertFalse(HookInstaller.isInstalledInClaudeOrCodex(at: settingsPath, tool: .claude))

    let afterUninstall = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: settingsPath))) as? [String: Any])
    XCTAssertEqual(afterUninstall["model"] as? String, "opus")
    let hooksAfter = try XCTUnwrap(afterUninstall["hooks"] as? [String: Any])
    let stopAfter = try XCTUnwrap(hooksAfter["Stop"] as? [[String: Any]])
    XCTAssertEqual(stopAfter.count, 2)
    XCTAssertTrue(((stopAfter[0]["hooks"] as? [[String: Any]])?.first?["command"] as? String)?.contains("# quotlet-hook") == true)
    XCTAssertTrue(((stopAfter[1]["hooks"] as? [[String: Any]])?.first?["command"] as? String)?.contains("handle-agent-hook") == true)
    XCTAssertNil(hooksAfter["SessionStart"]) // 原本没有的事件卸载后清理干净
  }

  func testCodexInstallPreservesQuotletIndexZeroAndTrustDetection() throws {
    let codexDir = tempDir.appendingPathComponent(".codex", isDirectory: true)
    try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
    let hooksPath = codexDir.appendingPathComponent("hooks.json").path
    let configPath = codexDir.appendingPathComponent("config.toml").path

    let initial: [String: Any] = [
      "hooks": [
        "Stop": [
          ["hooks": [["type": "command", "command": "'/Applications/Quotlet.app/Contents/MacOS/Quotlet' --hook   # quotlet-hook"]]]
        ]
      ]
    ]
    try JSONSerialization.data(withJSONObject: initial, options: [.prettyPrinted]).write(to: URL(fileURLWithPath: hooksPath))
    let canonical = URL(fileURLWithPath: hooksPath).resolvingSymlinksInPath().standardizedFileURL.path
    try """
    [hooks.state."\(canonical):stop:0:0"]
    trusted_hash = "sha256:existing-quotlet"
    """.write(toFile: configPath, atomically: true, encoding: .utf8)

    let res = try HookInstaller.installClaudeOrCodexFile(at: hooksPath, tool: .codex, cliPath: "/tmp/haiyin")
    XCTAssertEqual(res.action, "installed")
    XCTAssertTrue(HookInstaller.isInstalledInClaudeOrCodex(at: hooksPath, tool: .codex))
    // 刚装完未确认信任，应检出 needsTrustConfirmation == true
    XCTAssertTrue(HookInstaller.codexNeedsTrustConfirmation(hooksFilePath: hooksPath))

    // 验证知量仍在索引 0，海印追加在索引 1
    let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: hooksPath))) as? [String: Any])
    let stopGroups = try XCTUnwrap((obj["hooks"] as? [String: Any])?["Stop"] as? [[String: Any]])
    XCTAssertEqual(stopGroups.count, 2)
    XCTAssertTrue(((stopGroups[0]["hooks"] as? [[String: Any]])?.first?["command"] as? String)?.contains("# quotlet-hook") == true)
    XCTAssertTrue(((stopGroups[1]["hooks"] as? [[String: Any]])?.first?["command"] as? String)?.contains("# haiyin-hook") == true)
  }

  func testAgyInstallIdempotentAndUninstallPreservesOtherNamedHooks() throws {
    let agyHooks = tempDir.appendingPathComponent("hooks.json").path
    let initial: [String: Any] = [
      "my-linter": [
        "PostToolUse": [
          ["matcher": "run_command", "hooks": [["type": "command", "command": "./lint.sh"]]]
        ]
      ]
    ]
    try JSONSerialization.data(withJSONObject: initial, options: [.prettyPrinted]).write(to: URL(fileURLWithPath: agyHooks))

    let r1 = try HookInstaller.installAgyFile(at: agyHooks, cliPath: "/tmp/haiyin")
    XCTAssertEqual(r1.action, "installed")
    XCTAssertTrue(r1.backedUp)
    XCTAssertTrue(HookInstaller.isInstalledInAgy(at: agyHooks))

    // 重复安装幂等
    let r2 = try HookInstaller.installAgyFile(at: agyHooks, cliPath: "/tmp/haiyin")
    XCTAssertEqual(r2.action, "unchanged")

    // 验证他人 hook 完整保留，且 haiyin 的 PreToolUse 为分组格式、Stop 为扁平格式
    let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: agyHooks))) as? [String: Any])
    XCTAssertNotNil(obj["my-linter"])
    let spec = try XCTUnwrap(obj[HookInstaller.agyHookKey] as? [String: Any])
    let preTool = try XCTUnwrap(spec["PreToolUse"] as? [[String: Any]])
    XCTAssertEqual(preTool.first?["matcher"] as? String, "")
    XCTAssertNotNil(preTool.first?["hooks"])
    let stop = try XCTUnwrap(spec["Stop"] as? [[String: Any]])
    XCTAssertTrue((stop.first?["command"] as? String)?.contains("# haiyin-hook") == true)

    // 卸载只删 haiyin，保留 my-linter
    let r3 = try HookInstaller.uninstallAgyFile(at: agyHooks)
    XCTAssertEqual(r3.action, "removed")
    XCTAssertFalse(HookInstaller.isInstalledInAgy(at: agyHooks))
    let after = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: agyHooks))) as? [String: Any])
    XCTAssertNil(after[HookInstaller.agyHookKey])
    XCTAssertNotNil(after["my-linter"])
  }

  func testMultiAccountDiscoverySkipsSymlinkAndInstallsIndependentClixProfile() throws {
    let fakeHome = tempDir.appendingPathComponent("home", isDirectory: true)
    let fakeBase = fakeHome.appendingPathComponent(".haiyin", isDirectory: true)
    let mainClaude = fakeHome.appendingPathComponent(".claude", isDirectory: true)
    let sharedAcc = fakeBase.appendingPathComponent("accounts/claude/shared", isDirectory: true)
    let clixAcc = fakeHome.appendingPathComponent(".config/clix/claude/work", isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: mainClaude, withIntermediateDirectories: true)
    try fm.createDirectory(at: sharedAcc, withIntermediateDirectories: true)
    try fm.createDirectory(at: clixAcc, withIntermediateDirectories: true)

    let mainSettings = mainClaude.appendingPathComponent("settings.json").path
    try Data("{}".utf8).write(to: URL(fileURLWithPath: mainSettings))
    // accounts/claude/shared/settings.json 是指向主账号的软链接
    let sharedSettings = sharedAcc.appendingPathComponent("settings.json").path
    try fm.createSymbolicLink(atPath: sharedSettings, withDestinationPath: mainSettings)
    // ~/.config/clix/claude/work/settings.json 是独立文件
    let clixSettings = clixAcc.appendingPathComponent("settings.json").path
    try Data(#"{"model":"sonnet"}"#.utf8).write(to: URL(fileURLWithPath: clixSettings))

    let ops = try HookInstaller.install(
      tools: [.claude],
      cliPath: "/tmp/haiyin",
      homeDir: fakeHome.path,
      haiyinBaseDir: fakeBase.path
    )
    XCTAssertEqual(ops.first(where: { $0.path == mainSettings })?.action, "installed")
    XCTAssertEqual(ops.first(where: { $0.path == sharedSettings })?.action, "skipped")
    XCTAssertEqual(ops.first(where: { $0.path == clixSettings })?.action, "installed")

    // 确认软链接完好未被破坏
    let attrs = try fm.attributesOfItem(atPath: sharedSettings)
    XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeSymbolicLink)
    XCTAssertTrue(HookInstaller.isInstalledInClaudeOrCodex(at: clixSettings, tool: .claude))
  }

  func testDirectSymlinkInstallWritesAndBacksUpRealFileWithoutBreakingSymlink() throws {
    let fm = FileManager.default
    let realDir = tempDir.appendingPathComponent("real-dotfiles", isDirectory: true)
    let linkDir = tempDir.appendingPathComponent("link-clix", isDirectory: true)
    try fm.createDirectory(at: realDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: linkDir, withIntermediateDirectories: true)

    let realFile = realDir.appendingPathComponent("settings.json").path
    let symlinkFile = linkDir.appendingPathComponent("settings.json").path
    try Data(#"{"model":"opus"}"#.utf8).write(to: URL(fileURLWithPath: realFile))
    try fm.createSymbolicLink(atPath: symlinkFile, withDestinationPath: realFile)

    let res = try HookInstaller.installClaudeOrCodexFile(at: symlinkFile, tool: .claude, cliPath: "/tmp/haiyin")
    XCTAssertEqual(res.action, "installed")
    XCTAssertTrue(res.backedUp)
    // 返回路径为真实文件路径，备份也在真实文件旁边，不在软链旁边
    let expectedReal = URL(fileURLWithPath: realFile).resolvingSymlinksInPath().standardizedFileURL.path
    XCTAssertEqual(res.path, expectedReal)
    XCTAssertTrue(fm.fileExists(atPath: expectedReal + HookInstaller.backupSuffix))
    XCTAssertFalse(fm.fileExists(atPath: symlinkFile + HookInstaller.backupSuffix))
    // 软链接本身完好无损，没有被原子替换成普通文件
    let attrs = try fm.attributesOfItem(atPath: symlinkFile)
    XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeSymbolicLink)
    XCTAssertTrue(HookInstaller.isInstalledInClaudeOrCodex(at: realFile, tool: .claude))

    // 卸载同样写回真实文件且不破坏软链接
    let rmRes = try HookInstaller.uninstallClaudeOrCodexFile(at: symlinkFile, tool: .claude)
    XCTAssertEqual(rmRes.action, "removed")
    let attrsAfter = try fm.attributesOfItem(atPath: symlinkFile)
    XCTAssertEqual(attrsAfter[.type] as? FileAttributeType, .typeSymbolicLink)
    XCTAssertFalse(HookInstaller.isInstalledInClaudeOrCodex(at: realFile, tool: .claude))
  }

  // MARK: - 5. HaiyinCoordinator.inspectionFromHook 与 haiyin hook 零输出验证

  func testInspectionFromHookPrefersHookStateAndFallbacksReplyFromTranscript() throws {
    // 构造一个看起来像 working（末尾是 USER_INPUT）的 agy 会话文件，验证 hook 的 done 状态绝对优先，
    // 同时 agy Stop 不带 lastAssistantMessage 时能从会话文件补出上一句回复与已交付标志
    let transcript = tempDir.appendingPathComponent("transcript.jsonl").path
    let lines = [
      #"{"type":"USER_INPUT","content":"做完 T79"}"#,
      #"{"type":"PLANNER_RESPONSE","status":"DONE","content":"分支是 agy/T79，已提交到分支。","tool_calls":[]}"#,
      #"{"type":"USER_INPUT","content":"继续检查"}"#
    ]
    try (lines.joined(separator: "\n") + "\n").write(toFile: transcript, atomically: true, encoding: .utf8)

    let now = Date()
    let hook = HookStateRecord(
      tool: .agy,
      sessionId: "agy-conv-1",
      transcriptPath: transcript,
      cwd: tempDir.path,
      paneId: "PANE-AGY",
      event: "Stop",
      state: .done,
      lastReply: nil,
      lastPrompt: "做完 T79",
      updatedAt: HaiyinTime.iso(now),
      updatedAtEpoch: now.timeIntervalSince1970
    )

    let inspection = HaiyinCoordinator.inspectionFromHook(hook)
    XCTAssertEqual(inspection.state, .done)
    XCTAssertEqual(inspection.conversationId, "agy-conv-1")
    XCTAssertEqual(inspection.sessionFile, transcript)
    XCTAssertFalse(inspection.unrecognized)
    XCTAssertEqual(inspection.lastReply, "分支是 agy/T79，已提交到分支。")
    XCTAssertTrue(inspection.delivered)
  }

  func testInspectionFromHookDetectsCodexStopTailQuotaError() throws {
    let rollout = tempDir.appendingPathComponent("codex-rollout.jsonl").path
    let lines = [
      #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}"#,
      #"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","error":{"codex_error_info":"usage_limit_exceeded","message":"You've hit your usage limit. Try again at 9:45 PM."}}}"#
    ]
    try (lines.joined(separator: "\n") + "\n").write(toFile: rollout, atomically: true, encoding: .utf8)

    let now = Date()
    let hook = HookStateRecord(
      tool: .codex,
      sessionId: "codex-c1",
      transcriptPath: rollout,
      cwd: tempDir.path,
      paneId: "PANE-CODEX",
      event: "Stop",
      state: .done,
      updatedAt: HaiyinTime.iso(now),
      updatedAtEpoch: now.timeIntervalSince1970
    )
    let inspection = HaiyinCoordinator.inspectionFromHook(hook)
    XCTAssertEqual(inspection.state, .error)
    XCTAssertEqual(inspection.errorDetail, "额度已用完（9:45 PM 恢复）")
  }

  func testDeliveryProbeMatchesThreeToolsViaHookEvents() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-delivery", isDirectory: true).path
    let now = Date()
    let deliveryLine = "【项目群·haiyin｜第 99 条｜claude @了你】请检查 T80 改动"
    let fp = DeliveryProbe.fingerprint(of: deliveryLine)

    // 1. Claude: 先有其他分屏提交（不匹配）→ 本分屏 PreToolUse（changed）→ 本分屏 UserPromptSubmit（found）
    var claudeProbe = DeliveryProbe(paneId: "PANE-CLAUDE", tool: .claude, hooksDir: hooksDir, now: now)
    XCTAssertEqual(claudeProbe.check(fingerprint: fp, now: now), .unchanged)

    let otherPane = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "UserPromptSubmit", "session_id": "other", "prompt": deliveryLine
    ])
    _ = HookStore.ingest(tool: .claude, stdinData: otherPane, env: ["ITERM_SESSION_ID": "w0t0p0:PANE-OTHER"], now: now, hooksDir: hooksDir)
    XCTAssertEqual(claudeProbe.check(fingerprint: fp, now: now), .unchanged)

    let preTool = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "PreToolUse", "session_id": "c1", "tool_name": "Bash", "tool_input": ["command": "ls"]
    ])
    _ = HookStore.ingest(tool: .claude, stdinData: preTool, env: ["ITERM_SESSION_ID": "w0t0p0:PANE-CLAUDE"], now: now, hooksDir: hooksDir)
    XCTAssertEqual(claudeProbe.check(fingerprint: fp, now: now), .changed)

    let submit = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "UserPromptSubmit", "session_id": "c1", "prompt": deliveryLine
    ])
    _ = HookStore.ingest(tool: .claude, stdinData: submit, env: ["ITERM_SESSION_ID": "w0t0p0:PANE-CLAUDE"], now: now, hooksDir: hooksDir)
    XCTAssertEqual(claudeProbe.check(fingerprint: fp, now: now), .found)

    // 2. Codex: UserPromptSubmit
    var codexProbe = DeliveryProbe(paneId: "PANE-CODEX", tool: .codex, hooksDir: hooksDir, now: now)
    let codexSubmit = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "UserPromptSubmit", "session_id": "x1", "prompt": deliveryLine
    ])
    _ = HookStore.ingest(tool: .codex, stdinData: codexSubmit, env: ["ITERM_SESSION_ID": "w0t0p0:PANE-CODEX"], now: now, hooksDir: hooksDir)
    XCTAssertEqual(codexProbe.check(fingerprint: fp, now: now), .found)

    // 3. agy: PreInvocation 带 lastUserInput
    var agyProbe = DeliveryProbe(paneId: "PANE-AGY", tool: .agy, hooksDir: hooksDir, now: now)
    let agyPre = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "PreInvocation", "conversationId": "a1", "lastUserInput": deliveryLine
    ])
    _ = HookStore.ingest(tool: .agy, stdinData: agyPre, env: ["ITERM_SESSION_ID": "w0t0p0:PANE-AGY"], now: now, hooksDir: hooksDir)
    XCTAssertEqual(agyProbe.check(fingerprint: fp, now: now), .found)
  }

  func testIsSlashCommandClassification() {
    // 合法斜杠命令（含前后空白、尾随换行、带参数、带命名空间冒号）
    XCTAssertTrue(DeliveryProbe.isSlashCommand("/clear"))
    XCTAssertTrue(DeliveryProbe.isSlashCommand("  /clear  "))
    XCTAssertTrue(DeliveryProbe.isSlashCommand("  /compact\n"))
    XCTAssertTrue(DeliveryProbe.isSlashCommand("/compact 保留关键决定"))
    XCTAssertTrue(DeliveryProbe.isSlashCommand("/model sonnet"))
    XCTAssertTrue(DeliveryProbe.isSlashCommand("/plugin:review"))
    XCTAssertTrue(DeliveryProbe.isSlashCommand("/add-dir /tmp/work"))
    XCTAssertEqual(DeliveryProbe.slashCommandName("  /CLEAR  "), "clear")

    // 非斜杠命令：多行、带附件、单发文件路径、普通文本含 /、空白与单独斜杠
    XCTAssertFalse(DeliveryProbe.isSlashCommand(""))
    XCTAssertFalse(DeliveryProbe.isSlashCommand("   "))
    XCTAssertFalse(DeliveryProbe.isSlashCommand("/"))
    XCTAssertFalse(DeliveryProbe.isSlashCommand("/   "))
    XCTAssertFalse(DeliveryProbe.isSlashCommand("/ clear"))
    XCTAssertFalse(DeliveryProbe.isSlashCommand("// 注释"))
    XCTAssertFalse(DeliveryProbe.isSlashCommand("/clear\n第二行"))
    XCTAssertFalse(DeliveryProbe.isSlashCommand("/clear\n\n/Users/test/1.png"))
    XCTAssertFalse(DeliveryProbe.isSlashCommand("/Users/test/1.png"))
    XCTAssertFalse(DeliveryProbe.isSlashCommand("请帮我执行 /clear"))
    XCTAssertFalse(DeliveryProbe.isSlashCommand("看看 a/b 文件"))
  }

  func testDeliveryProbeSlashCommandsAndNormalFallback() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-slash", isDirectory: true).path
    let now = Date()
    let env = ["ITERM_SESSION_ID": "w0t0p0:PANE-SLASH"]
    let otherEnv = ["ITERM_SESSION_ID": "w0t0p0:PANE-OTHER"]

    func ingest(_ tool: AITool, _ obj: [String: Any], env: [String: String] = env) throws {
      let data = try JSONSerialization.data(withJSONObject: obj)
      _ = HookStore.ingest(tool: tool, stdinData: data, env: env, now: now, hooksDir: hooksDir)
    }

    // 1. /clear：其他分屏事件不算；同分屏 SessionEnd / SessionStart(startup) 返 .changed；SessionStart(clear) 返 .found
    var clearProbe = DeliveryProbe(paneId: "PANE-SLASH", tool: .claude, hooksDir: hooksDir, now: now)
    XCTAssertEqual(clearProbe.checkSlash(command: "/clear", now: now), .unchanged)

    try ingest(.claude, ["hook_event_name": "SessionStart", "session_id": "other-s", "source": "clear"], env: otherEnv)
    XCTAssertEqual(clearProbe.checkSlash(command: "/clear", now: now), .unchanged)

    try ingest(.claude, ["hook_event_name": "SessionEnd", "session_id": "s1", "reason": "clear"])
    XCTAssertEqual(clearProbe.checkSlash(command: "/clear", now: now), .changed)

    try ingest(.claude, ["hook_event_name": "SessionStart", "session_id": "s2", "source": "startup"])
    XCTAssertEqual(clearProbe.checkSlash(command: "/clear", now: now), .changed)

    try ingest(.claude, ["hook_event_name": "SessionStart", "session_id": "s3", "source": "clear"])
    XCTAssertEqual(clearProbe.checkSlash(command: "/clear", now: now), .found)

    // 2. /new 与 /reset：未记录 source 的 SessionStart 也返 .found
    let codexEnv = ["ITERM_SESSION_ID": "w0t0p0:PANE-CODEX-SLASH"]
    var newProbe = DeliveryProbe(paneId: "PANE-CODEX-SLASH", tool: .codex, hooksDir: hooksDir, now: now)
    try ingest(.codex, ["hook_event_name": "SessionStart", "session_id": "c-new"], env: codexEnv)
    XCTAssertEqual(newProbe.checkSlash(command: "/new", now: now), .found)

    var resetProbe = DeliveryProbe(paneId: "PANE-SLASH", tool: .claude, hooksDir: hooksDir, now: now)
    try ingest(.claude, ["hook_event_name": "SessionStart", "session_id": "s-reset"])
    XCTAssertEqual(resetProbe.checkSlash(command: "/reset", now: now), .found)

    // 3. /compact：收到同分屏任意新 hook 事件即返 .found
    var compactProbe = DeliveryProbe(paneId: "PANE-SLASH", tool: .claude, hooksDir: hooksDir, now: now)
    XCTAssertEqual(compactProbe.checkSlash(command: "/compact", now: now), .unchanged)
    try ingest(.claude, ["hook_event_name": "Stop", "session_id": "s-reset", "last_assistant_message": "已压缩"])
    XCTAssertEqual(compactProbe.checkSlash(command: "/compact", now: now), .found)

    // 4. 普通消息：收到别的事件（SessionStart / PreToolUse）仍返 .changed
    var normalProbe = DeliveryProbe(paneId: "PANE-SLASH", tool: .claude, hooksDir: hooksDir, now: now)
    let fp = DeliveryProbe.fingerprint(of: "继续修单测")
    try ingest(.claude, ["hook_event_name": "SessionStart", "session_id": "s4", "source": "clear"])
    XCTAssertEqual(normalProbe.check(fingerprint: fp, now: now), .changed)
    try ingest(.claude, ["hook_event_name": "PreToolUse", "session_id": "s4", "tool_name": "Bash"])
    XCTAssertEqual(normalProbe.check(fingerprint: fp, now: now), .changed)
  }

  func testConfirmDeliverySlashCommandSucceedsAndFallsBackWithoutError() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-confirm-slash", isDirectory: true).path
    let now = Date()
    let env = ["ITERM_SESSION_ID": "w0t0p0:PANE-CONFIRM"]
    let target = AgentPresence(
      id: "claude-brain",
      name: "claude-brain",
      tool: .claude,
      role: .brain,
      path: tempDir.path,
      state: .idle,
      stateSource: "hook"
    )

    // 1. /clear 收到 SessionStart(clear) → 已投递且无错误、无未核对提示
    var clearProbe = DeliveryProbe(paneId: "PANE-CONFIRM", tool: .claude, hooksDir: hooksDir, now: now)
    let clearEvent = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "SessionStart", "session_id": "s-clear", "source": "clear"
    ])
    _ = HookStore.ingest(tool: .claude, stdinData: clearEvent, env: env, now: now, hooksDir: hooksDir)
    let clearReport = HaiyinCoordinator.confirmDelivery(
      target: target,
      sessionId: "PANE-CONFIRM",
      line: "/clear",
      probe: &clearProbe,
      state: .idle,
      allowEnterRetry: true,
      deadline: Date().addingTimeInterval(5)
    )
    XCTAssertTrue(clearReport.delivered)
    XCTAssertNil(clearReport.error)
    XCTAssertNil(clearReport.note)

    // 2. /model 无任何 hook 事件、到达时限 → 仍报已投递并附未核对说明，不报失败
    var silentProbe = DeliveryProbe(paneId: "PANE-CONFIRM", tool: .claude, hooksDir: hooksDir, now: now)
    let silentReport = HaiyinCoordinator.confirmDelivery(
      target: target,
      sessionId: "PANE-CONFIRM",
      line: "/model sonnet",
      probe: &silentProbe,
      state: .idle,
      allowEnterRetry: true,
      deadline: Date().addingTimeInterval(0.05)
    )
    XCTAssertTrue(silentReport.delivered)
    XCTAssertNil(silentReport.error)
    XCTAssertEqual(silentReport.note, "斜杠命令不触发提交事件，已按回车，未核对")
  }

  func testHookEventWatcherStreamsChangesAndPersistsCursor() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-watch", isDirectory: true).path
    let cursorFile = tempDir.appendingPathComponent("watch-cursor.json").path
    let now = Date()
    let worker = MemberRecord(
      id: "agy-t80",
      name: "agy-t80",
      tool: .agy,
      sessionId: "PANE-W1",
      path: tempDir.path,
      role: .worker
    )

    let watcher = HookEventWatcher(
      hooksDir: hooksDir,
      cursorFile: cursorFile,
      fromNow: true,
      now: now,
      membersProvider: { [worker] }
    )

    // 连续两次 PreInvocation / PreToolUse（都是 working）只出一次 off -> working
    let e1 = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "PreInvocation", "conversationId": "a-w1", "lastUserInput": "开始"
    ])
    let e2 = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "PreToolUse", "conversationId": "a-w1", "toolCall": ["name": "run_command", "args": ["CommandLine": "swift test"]]
    ])
    let e3 = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "Stop", "conversationId": "a-w1", "terminationReason": "ERROR",
      "error": "transport error (ResourceExhausted, HTTP 429): Individual quota reached. Resets in 2h15m0s."
    ])
    let env = ["ITERM_SESSION_ID": "w0t0p0:PANE-W1"]
    _ = HookStore.ingest(tool: .agy, stdinData: e1, env: env, now: now, hooksDir: hooksDir)
    _ = HookStore.ingest(tool: .agy, stdinData: e2, env: env, now: now.addingTimeInterval(1), hooksDir: hooksDir)
    _ = HookStore.ingest(tool: .agy, stdinData: e3, env: env, now: now.addingTimeInterval(2), hooksDir: hooksDir)

    var changes: [StatusChange] = []
    try watcher.poll(now: now.addingTimeInterval(2)) { changes.append($0) }
    XCTAssertEqual(changes.count, 2)
    XCTAssertEqual(changes[0].id, "agy-t80")
    XCTAssertEqual(changes[0].from, .off)
    XCTAssertEqual(changes[0].state, .working)
    XCTAssertEqual(changes[1].from, .working)
    XCTAssertEqual(changes[1].state, .error)
    XCTAssertEqual(changes[1].errorDetail, "额度已用完（约 2 小时 15 分后恢复）")

    // 重启 watcher（fromNow: false）接着游标读：新增 Stop(done) 只报这 1 条，不重复报旧的
    let e4 = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "Stop", "conversationId": "a-w1", "terminationReason": "NO_TOOL_CALL",
      "lastAssistantMessage": "分支是 agy/T80，已提交到分支。"
    ])
    _ = HookStore.ingest(tool: .agy, stdinData: e4, env: env, now: now.addingTimeInterval(5), hooksDir: hooksDir)

    let restarted = HookEventWatcher(
      hooksDir: hooksDir,
      cursorFile: cursorFile,
      fromNow: false,
      now: now.addingTimeInterval(5),
      membersProvider: { [worker] }
    )
    var resumedChanges: [StatusChange] = []
    try restarted.poll(now: now.addingTimeInterval(5)) { resumedChanges.append($0) }
    XCTAssertEqual(resumedChanges.count, 1)
    XCTAssertEqual(resumedChanges[0].from, .error)
    XCTAssertEqual(resumedChanges[0].state, .done)
    XCTAssertTrue(resumedChanges[0].delivered)

    // 进程退出兜底：分屏不在 livePaneIds 时补报 done -> off
    var dropChanges: [StatusChange] = []
    try restarted.checkOfflineDrops(livePaneIds: [], liveProcessesByPane: [:], now: now.addingTimeInterval(10)) {
      dropChanges.append($0)
    }
    XCTAssertEqual(dropChanges.count, 1)
    XCTAssertEqual(dropChanges[0].from, .done)
    XCTAssertEqual(dropChanges[0].state, .off)
  }

  func testHaiyinCLIHookProducesZeroOutputAndExitsZero() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let candidates = [
      repoRoot.appendingPathComponent(".build/debug/haiyin").path,
      repoRoot.appendingPathComponent(".build/release/haiyin").path
    ]
    guard let cli = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
      throw XCTSkip("未找到编译好的 haiyin 可执行文件")
    }

    let isolatedBase = tempDir.appendingPathComponent("desk-base", isDirectory: true).path
    let payloads: [(String, Data)] = [
      ("claude", Data(#"{"hook_event_name":"PreToolUse","session_id":"cli-c1","tool_name":"Bash","tool_input":{"command":"ls"}}"#.utf8)),
      ("codex", Data(#"{"hook_event_name":"Stop","session_id":"cli-x1","last_assistant_message":"ok"}"#.utf8)),
      ("agy", Data(#"{"hookEventName":"Stop","conversationId":"cli-a1","terminationReason":"NO_TOOL_CALL"}"#.utf8)),
      ("claude", Data("not-valid-json{{{".utf8)),
      ("agy", Data())
    ]

    for (tool, input) in payloads {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: cli)
      proc.arguments = ["hook", tool]
      var env = ProcessInfo.processInfo.environment
      env.removeValue(forKey: "HAIYIN_PANE_ID")
      env["HAIYIN_BASE_DIR"] = isolatedBase
      env["ITERM_SESSION_ID"] = "w0t0p0:TEST-PANE-UUID"
      proc.environment = env

      let stdinPipe = Pipe()
      let stdoutPipe = Pipe()
      let stderrPipe = Pipe()
      proc.standardInput = stdinPipe
      proc.standardOutput = stdoutPipe
      proc.standardError = stderrPipe

      try proc.run()
      stdinPipe.fileHandleForWriting.write(input)
      try stdinPipe.fileHandleForWriting.close()
      proc.waitUntilExit()

      let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
      let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
      XCTAssertEqual(proc.terminationStatus, 0, "hook \(tool) 无论如何都必须 exit 0")
      XCTAssertTrue(outData.isEmpty, "hook \(tool) 不能往 stdout 输出任何字，实际：\(String(decoding: outData, as: UTF8.self))")
      XCTAssertTrue(errData.isEmpty, "hook \(tool) 不能往 stderr 输出任何字，实际：\(String(decoding: errData, as: UTF8.self))")
    }

    // 验证 3 条合法输入确实落盘到了 state/
    let loaded = HookStore().loadStates(hooksDir: isolatedBase + "/hooks")
    XCTAssertEqual(loaded.count, 3)
    XCTAssertEqual(loaded.first(where: { $0.sessionId == "cli-c1" })?.paneId, "TEST-PANE-UUID")
    XCTAssertEqual(loaded.first(where: { $0.sessionId == "cli-x1" })?.state, .done)
    XCTAssertEqual(loaded.first(where: { $0.sessionId == "cli-a1" })?.state, .done)
  }

  // MARK: - 5. T90：同分屏套开会话隔离、/clear 与恢复会话正常换绑

  func testNestedSameToolSessionIgnoredInHookStoreAndWatcher() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-nested-same", isDirectory: true).path
    let env = ["ITERM_SESSION_ID": "w0t0p0:PANE-NESTED-1"]
    let t0 = Date(timeIntervalSince1970: 1_765_100_000)

    let outer = MemberRecord(
      id: "claude-t90",
      name: "claude-t90",
      tool: .claude,
      sessionId: "PANE-NESTED-1",
      path: tempDir.path,
      role: .worker
    )
    let watcher = HookEventWatcher(hooksDir: hooksDir, fromNow: true, now: t0, membersProvider: { [outer] })

    func emit(_ obj: [String: Any], at offset: TimeInterval) throws -> HookStateRecord {
      let data = try JSONSerialization.data(withJSONObject: obj)
      return try XCTUnwrap(HookStore.ingest(tool: .claude, stdinData: data, env: env, now: t0.addingTimeInterval(offset), hooksDir: hooksDir))
    }

    // 1. 外层 S1 启动并进入 working（执行测试命令）
    let s1Start = try emit(["hook_event_name": "SessionStart", "session_id": "S1", "source": "startup"], at: 0)
    let s1Work = try emit(["hook_event_name": "PreToolUse", "session_id": "S1", "tool_name": "Bash", "tool_input": ["command": "claude -p hi"]], at: 1)
    XCTAssertNil(s1Start.nested)
    XCTAssertNil(s1Work.nested)

    // 2. 外层 working 期间，同分屏套开内层 S2（SessionStart → PreToolUse → Stop → SessionEnd）
    let s2Start = try emit(["hook_event_name": "SessionStart", "session_id": "S2", "source": "startup"], at: 2)
    let s2Work = try emit(["hook_event_name": "PreToolUse", "session_id": "S2", "tool_name": "Read"], at: 3)
    let s2Stop = try emit(["hook_event_name": "Stop", "session_id": "S2", "last_assistant_message": "内层完了"], at: 4)
    let s2End = try emit(["hook_event_name": "SessionEnd", "session_id": "S2", "reason": "exit"], at: 5)
    XCTAssertEqual(s2Start.nested, true)
    XCTAssertEqual(s2Work.nested, true)
    XCTAssertEqual(s2Stop.nested, true)
    XCTAssertEqual(s2End.nested, true)

    // HookStore.matchRecord 必须继续命中外层 S1（working），不被 S2 盖成 done/off
    let states = HookStore().loadStates(hooksDir: hooksDir)
    let matched = HookStore.matchRecord(paneId: "PANE-NESTED-1", tool: .claude, processStartDate: t0.addingTimeInterval(-1), boundSessionId: "S1", in: states)
    XCTAssertEqual(matched?.sessionId, "S1")
    XCTAssertEqual(matched?.state, .working)

    // 3. 外层 S1 干完活停下（done）后，若后台内层 S2 滞后发来 Stop/SessionEnd，仍应被黑名单拦截
    let s1Done = try emit(["hook_event_name": "Stop", "session_id": "S1", "last_assistant_message": "外层完成了"], at: 6)
    XCTAssertNil(s1Done.nested)
    let s2LateEnd = try emit(["hook_event_name": "SessionEnd", "session_id": "S2", "reason": "exit"], at: 7)
    XCTAssertEqual(s2LateEnd.nested, true)

    var changes: [StatusChange] = []
    try watcher.poll(now: t0.addingTimeInterval(8)) { changes.append($0) }
    // 只看到外层 S1 的 idle → working → done，完全不被 S2 打断或改成 off
    XCTAssertEqual(changes.map(\.state), [.idle, .working, .done])
    XCTAssertEqual(changes.last?.lastReply, "外层完成了")
  }

  func testNestedDifferentToolSessionIgnoredForRegisteredMember() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-nested-diff", isDirectory: true).path
    let env = ["ITERM_SESSION_ID": "w0t0p0:PANE-AGY-OUTER"]
    let t0 = Date(timeIntervalSince1970: 1_765_101_000)

    let outer = MemberRecord(
      id: "agy-t90",
      name: "agy-t90",
      tool: .agy,
      sessionId: "PANE-AGY-OUTER",
      path: tempDir.path,
      role: .worker
    )
    let watcher = HookEventWatcher(hooksDir: hooksDir, fromNow: true, now: t0, membersProvider: { [outer] })

    // 外层 agy 进入 working
    let agyWork = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "PreToolUse", "conversationId": "agy-s1",
      "toolCall": ["name": "run_command", "args": ["CommandLine": "codex exec hi"]]
    ])
    _ = HookStore.ingest(tool: .agy, stdinData: agyWork, env: env, now: t0, hooksDir: hooksDir)

    // 内层套开 codex（全流程）
    for (idx, ev) in [
      ["hook_event_name": "SessionStart", "session_id": "codex-inner", "source": "startup"],
      ["hook_event_name": "PreToolUse", "session_id": "codex-inner", "tool_name": "exec"],
      ["hook_event_name": "Stop", "session_id": "codex-inner", "last_assistant_message": "codex done"],
      ["hook_event_name": "SessionEnd", "session_id": "codex-inner", "reason": "exit"]
    ].enumerated() {
      let d = try JSONSerialization.data(withJSONObject: ev)
      let rec = HookStore.ingest(tool: .codex, stdinData: d, env: env, now: t0.addingTimeInterval(Double(idx + 1)), hooksDir: hooksDir)
      XCTAssertEqual(rec?.nested, true)
    }

    // 外层 agy 完成工作变 done 后，即使同分屏又收到一条未标 nested 的 codex 事件，已登记 agy-t90 也不受影响
    let agyStop = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "Stop", "conversationId": "agy-s1", "terminationReason": "NO_TOOL_CALL",
      "lastAssistantMessage": "agy 已完成"
    ])
    _ = HookStore.ingest(tool: .agy, stdinData: agyStop, env: env, now: t0.addingTimeInterval(10), hooksDir: hooksDir)

    let codexLater = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "SessionStart", "session_id": "codex-inner-2", "source": "startup"
    ])
    _ = HookStore.ingest(tool: .codex, stdinData: codexLater, env: env, now: t0.addingTimeInterval(12), hooksDir: hooksDir)

    var changes: [StatusChange] = []
    try watcher.poll(now: t0.addingTimeInterval(13)) { changes.append($0) }
    XCTAssertEqual(changes.map(\.id), ["agy-t90", "agy-t90"])
    XCTAssertEqual(changes.map(\.state), [.working, .done])
  }

  func testOuterClearAndResumeRebindNormally() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-rebind", isDirectory: true).path
    let env = ["ITERM_SESSION_ID": "w0t0p0:PANE-REBIND"]
    let t0 = Date(timeIntervalSince1970: 1_765_102_000)

    let member = MemberRecord(
      id: "claude-main",
      name: "claude-main",
      tool: .claude,
      sessionId: "PANE-REBIND",
      path: tempDir.path,
      role: .brain
    )
    let watcher = HookEventWatcher(hooksDir: hooksDir, fromNow: true, now: t0, membersProvider: { [member] })

    func emit(_ obj: [String: Any], at offset: TimeInterval) throws -> HookStateRecord {
      let data = try JSONSerialization.data(withJSONObject: obj)
      return try XCTUnwrap(HookStore.ingest(tool: .claude, stdinData: data, env: env, now: t0.addingTimeInterval(offset), hooksDir: hooksDir))
    }

    // 1. S1 正常工作并完成
    _ = try emit(["hook_event_name": "SessionStart", "session_id": "S1", "source": "startup"], at: 0)
    _ = try emit(["hook_event_name": "UserPromptSubmit", "session_id": "S1", "prompt": "第一轮"], at: 1)
    _ = try emit(["hook_event_name": "Stop", "session_id": "S1", "last_assistant_message": "第一轮完"], at: 2)

    // 2. 执行 /clear：S1 结束 → S2 带 source=clear 启动并干活
    _ = try emit(["hook_event_name": "SessionEnd", "session_id": "S1", "reason": "clear"], at: 3)
    let s2Start = try emit(["hook_event_name": "SessionStart", "session_id": "S2", "source": "clear"], at: 4)
    let s2Work = try emit(["hook_event_name": "UserPromptSubmit", "session_id": "S2", "prompt": "清空后新任务"], at: 5)
    XCTAssertNil(s2Start.nested)
    XCTAssertNil(s2Work.nested)

    // 3. 即使 S2 尚未报 Stop，显式 /resume（source=resume）恢复 S3 也能正常换绑
    let s3Resume = try emit(["hook_event_name": "SessionStart", "session_id": "S3", "source": "resume"], at: 6)
    let s3Stop = try emit(["hook_event_name": "Stop", "session_id": "S3", "last_assistant_message": "恢复后完成"], at: 7)
    XCTAssertNil(s3Resume.nested)
    XCTAssertNil(s3Stop.nested)

    // 4. S3 处于 done 空闲态时，陌生 S9 直接发 Stop（非入口事件）不能抢绑或覆盖状态
    let strayStop = try emit(["hook_event_name": "Stop", "session_id": "S9", "last_assistant_message": "乱入"], at: 8)
    XCTAssertEqual(strayStop.nested, true)

    var changes: [StatusChange] = []
    try watcher.poll(now: t0.addingTimeInterval(9)) { changes.append($0) }
    XCTAssertEqual(changes.map(\.state), [.idle, .working, .done, .off, .idle, .working, .idle, .done])
    XCTAssertEqual(changes.last?.lastReply, "恢复后完成")

    // HookStore.matchRecord 应指向最新换绑的 S3
    let states = HookStore().loadStates(hooksDir: hooksDir)
    let hit = HookStore.matchRecord(paneId: "PANE-REBIND", tool: .claude, processStartDate: t0.addingTimeInterval(-1), in: states)
    XCTAssertEqual(hit?.sessionId, "S3")
    XCTAssertEqual(hit?.lastReply, "恢复后完成")
  }

  func testAgyClearRebindsOnNewPreInvocationWhenIdle() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-agy-clear", isDirectory: true).path
    let env = ["ITERM_SESSION_ID": "w0t0p0:PANE-AGY-CLEAR"]
    let t0 = Date(timeIntervalSince1970: 1_765_103_000)
    let member = MemberRecord(id: "agy-w", name: "agy-w", tool: .agy, sessionId: "PANE-AGY-CLEAR", path: tempDir.path, role: .worker)
    let watcher = HookEventWatcher(hooksDir: hooksDir, fromNow: true, now: t0, membersProvider: { [member] })

    func emit(_ obj: [String: Any], at offset: TimeInterval) throws -> HookStateRecord {
      let data = try JSONSerialization.data(withJSONObject: obj)
      return try XCTUnwrap(HookStore.ingest(tool: .agy, stdinData: data, env: env, now: t0.addingTimeInterval(offset), hooksDir: hooksDir))
    }

    _ = try emit(["hookEventName": "PreInvocation", "conversationId": "A1", "lastUserInput": "任务 1"], at: 0)
    _ = try emit(["hookEventName": "Stop", "conversationId": "A1", "terminationReason": "NO_TOOL_CALL"], at: 1)
    // agy 空闲后 /clear 或恢复会话，直接发新会话的 PreInvocation（未发 SessionEnd）→ 应正常换绑到 A2
    let a2Pre = try emit(["hookEventName": "PreInvocation", "conversationId": "A2", "lastUserInput": "任务 2"], at: 2)
    let a2Stop = try emit(["hookEventName": "Stop", "conversationId": "A2", "terminationReason": "NO_TOOL_CALL", "lastAssistantMessage": "A2 完成"], at: 3)
    XCTAssertNil(a2Pre.nested)
    XCTAssertNil(a2Stop.nested)

    var changes: [StatusChange] = []
    try watcher.poll(now: t0.addingTimeInterval(4)) { changes.append($0) }
    XCTAssertEqual(changes.map(\.state), [.working, .done, .working, .done])
    XCTAssertEqual(changes.last?.lastReply, "A2 完成")
  }

  // MARK: - 6. T90：ProcessScanner 漏扫 agy 修复与 pid==nil 近期 error 保留

  func testProcessScannerDetectsAgyWhenUnlinkedAndDoesNotDropPromptKeywords() {
    // 1. 二进制被自更新 unlink 后 proc_pidpath 为空，依靠 comm / argv[0] 仍能识别 agy
    XCTAssertEqual(ProcessScanner.detectTool(executablePath: "", args: [], comm: "agy"), .agy)
    XCTAssertEqual(ProcessScanner.detectTool(executablePath: "", args: ["/Users/x/.local/bin/agy", "--mode", "auto"], comm: ""), .agy)
    XCTAssertEqual(ProcessScanner.detectTool(executablePath: "/bin/zsh", args: ["/bin/zsh"], comm: "zsh"), .unknown)

    // 2. 开场白含 language_server / mcp / app-server 不得误杀 agy 主进程
    let agyArgs = [
      "agy", "--settings", #"{"trustedWorkspaces":["/repo"]}"#, "--mode", "auto",
      "-i", "上一任反编译了 language_server 和 mcp 以及 app-server"
    ]
    XCTAssertFalse(ProcessScanner.isAuxiliaryAIProcess(executablePath: "/Users/x/.local/bin/agy", args: agyArgs))
    XCTAssertEqual(ProcessScanner.detectTool(executablePath: "/opt/antigravity/bin/cli-v2", args: agyArgs), .agy)

    // 3. 真正的后端/子命令辅助进程仍被识别为辅助进程
    XCTAssertTrue(ProcessScanner.isAuxiliaryAIProcess(executablePath: "/opt/antigravity/language_server_macos_arm64", args: ["language_server_macos_arm64"]))
    XCTAssertTrue(ProcessScanner.isAuxiliaryAIProcess(executablePath: "/usr/local/bin/codex", args: ["codex", "app-server"]))
    XCTAssertTrue(ProcessScanner.isAuxiliaryAIProcess(executablePath: "/usr/local/bin/claude", args: ["claude", "mcp", "serve"]))

    // 4. pickPrimaryAIProcess 优先选主进程且优先同分屏 tty
    let mainProc = RunningProcess(
      pid: 200, ppid: 100, ttyDev: 10,
      executablePath: "/Users/x/.local/bin/agy",
      commandLine: agyArgs.joined(separator: " "),
      cwd: "/repo", tool: .agy, itermSessionId: "PANE-1"
    )
    let nestedChild = RunningProcess(
      pid: 300, ppid: 200, ttyDev: 11,
      executablePath: "/usr/local/bin/claude",
      commandLine: "claude -p hi",
      cwd: "/repo", tool: .claude, itermSessionId: "PANE-1"
    )
    let picked = ProcessScanner.pickPrimaryAIProcess([nestedChild, mainProc], preferredTTY: 10)
    XCTAssertEqual(picked?.pid, 200)
  }

  func testProcessScannerParseProcArgs2SkipsPaddingZerosBeforeEnv() {
    var buf: [UInt8] = []
    var argc: Int32 = 2
    withUnsafeBytes(of: &argc) { buf.append(contentsOf: $0) }
    buf.append(contentsOf: "/Users/x/.local/bin/agy".utf8)
    buf.append(contentsOf: [0, 0, 0, 0]) // exec_path 填充
    buf.append(contentsOf: "agy".utf8); buf.append(0)
    buf.append(contentsOf: "--mode".utf8); buf.append(0)
    buf.append(contentsOf: [0, 0]) // argv 与 env 之间意外前导 \0
    buf.append(contentsOf: "HOME=/Users/x".utf8); buf.append(0)
    buf.append(contentsOf: "ITERM_SESSION_ID=w0t1p0:PANE-XYZ".utf8); buf.append(0)
    buf.append(0)
    buf.append(contentsOf: "executable_path=/Users/x/.local/bin/agy".utf8); buf.append(0)

    let parsed = ProcessScanner.parseProcArgs2(buf, size: buf.count)
    XCTAssertEqual(parsed.args, ["agy", "--mode"])
    XCTAssertTrue(parsed.env.contains("ITERM_SESSION_ID=w0t1p0:PANE-XYZ"))
  }

  func testRecentErrorRecordPreservesFreshErrorAndIgnoresStaleOrNonError() {
    let now = Date(timeIntervalSince1970: 1_765_200_000)
    let freshErr = HookStateRecord(
      tool: .agy,
      sessionId: "agy-s1",
      paneId: "PANE-ERR",
      event: "Stop",
      state: .error,
      detail: "额度已用完（约 1 小时 18 分后恢复）",
      errorDetail: "额度已用完（约 1 小时 18 分后恢复）",
      updatedAt: HaiyinTime.iso(now.addingTimeInterval(-30)),
      updatedAtEpoch: now.addingTimeInterval(-30).timeIntervalSince1970
    )
    let staleErr = HookStateRecord(
      tool: .agy,
      sessionId: "agy-old",
      paneId: "PANE-STALE",
      event: "Stop",
      state: .error,
      errorDetail: "旧错误",
      updatedAt: HaiyinTime.iso(now.addingTimeInterval(-600)),
      updatedAtEpoch: now.addingTimeInterval(-600).timeIntervalSince1970
    )
    let doneRec = HookStateRecord(
      tool: .agy,
      sessionId: "agy-done",
      paneId: "PANE-DONE",
      event: "Stop",
      state: .done,
      updatedAt: HaiyinTime.iso(now.addingTimeInterval(-10)),
      updatedAtEpoch: now.addingTimeInterval(-10).timeIntervalSince1970
    )

    let records = [freshErr, staleErr, doneRec]
    let hit = HookStore.recentErrorRecord(paneId: "PANE-ERR", tool: .agy, in: records, now: now)
    XCTAssertEqual(hit?.sessionId, "agy-s1")
    XCTAssertEqual(hit?.errorDetail, "额度已用完（约 1 小时 18 分后恢复）")

    XCTAssertNil(HookStore.recentErrorRecord(paneId: "PANE-STALE", tool: .agy, in: records, now: now))
    XCTAssertNil(HookStore.recentErrorRecord(paneId: "PANE-DONE", tool: .agy, in: records, now: now))
  }

  func testCheckOfflineDropsSkipsTransientMissWhenReverifySeesLiveProcess() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-reverify", isDirectory: true).path
    let t0 = Date(timeIntervalSince1970: 1_765_201_000)
    let worker = MemberRecord(id: "agy-t90", name: "agy-t90", tool: .agy, sessionId: "PANE-LIVE", path: tempDir.path, role: .worker)
    let watcher = HookEventWatcher(hooksDir: hooksDir, fromNow: true, now: t0, membersProvider: { [worker] })

    let e1 = try JSONSerialization.data(withJSONObject: ["hookEventName": "PreInvocation", "conversationId": "a1", "lastUserInput": "干活"])
    _ = HookStore.ingest(tool: .agy, stdinData: e1, env: ["ITERM_SESSION_ID": "w0t0p0:PANE-LIVE"], now: t0, hooksDir: hooksDir)
    var initChanges: [StatusChange] = []
    try watcher.poll(now: t0.addingTimeInterval(1)) { initChanges.append($0) }
    XCTAssertEqual(initChanges.map(\.state), [.working])

    // 首次瞬时漏扫（liveProcessesByPane 为空），但二次复核发现进程仍活着 → 不误报 working -> off
    var falseDrops: [StatusChange] = []
    try watcher.checkOfflineDrops(
      livePaneIds: ["PANE-LIVE"],
      liveProcessesByPane: [:],
      now: t0.addingTimeInterval(5),
      reverifyProcessAlive: { $0 == "PANE-LIVE" }
    ) { falseDrops.append($0) }
    XCTAssertTrue(falseDrops.isEmpty)

    // 二次复核确认进程确实已退出 → 正常补报 working -> off
    var realDrops: [StatusChange] = []
    try watcher.checkOfflineDrops(
      livePaneIds: ["PANE-LIVE"],
      liveProcessesByPane: [:],
      now: t0.addingTimeInterval(10),
      reverifyProcessAlive: { _ in false }
    ) { realDrops.append($0) }
    XCTAssertEqual(realDrops.count, 1)
    XCTAssertEqual(realDrops.first?.from, .working)
    XCTAssertEqual(realDrops.first?.state, .off)
  }

  // MARK: - OpenCode hooks 解析与插件安装/卸载

  func testOpenCodePlaceholderSessionUpgradesToRealSession() {
    for event in ["tool.before", "session.status"] {
      let binding = HookPaneSessionPolicy.PaneBinding(
        tool: .opencode, sessionId: "opencode-55869", state: .idle, updatedAtEpoch: 1
      )
      let result = HookPaneSessionPolicy.evaluate(
        binding: binding, tool: .opencode, sessionId: "ses_xxx", event: event,
        state: .working, sessionSource: nil, updatedAtEpoch: 2
      )
      XCTAssertTrue(result.accepted, "占位 ID 应允许通过 \(event) 升级")
      XCTAssertEqual(result.updatedBinding?.sessionId, "ses_xxx")
      XCTAssertFalse(result.updatedBinding?.ignoredSessionIds.contains("ses_xxx") ?? true)
    }
  }

  func testOpenCodePlaceholderUpgradeClearsHistoricalIgnore() {
    let binding = HookPaneSessionPolicy.PaneBinding(
      tool: .opencode, sessionId: "opencode-55869", state: .working,
      updatedAtEpoch: 1, ignoredSessionIds: ["ses_xxx"]
    )
    let result = HookPaneSessionPolicy.evaluate(
      binding: binding, tool: .opencode, sessionId: "ses_xxx", event: "tool.after",
      state: .working, sessionSource: nil, updatedAtEpoch: 2
    )
    XCTAssertTrue(result.accepted)
    XCTAssertEqual(result.updatedBinding?.sessionId, "ses_xxx")
    XCTAssertFalse(result.updatedBinding?.ignoredSessionIds.contains("ses_xxx") ?? true)
  }

  func testOpenCodeIdleSessionCanRebindButWorkingSessionRejectsNestedSession() {
    for oldState: SessionState in [.done, .idle] {
      for event in ["session.created", "tool.before"] {
        let binding = HookPaneSessionPolicy.PaneBinding(
          tool: .opencode, sessionId: "ses_A", state: oldState, updatedAtEpoch: 1
        )
        let result = HookPaneSessionPolicy.evaluate(
          binding: binding, tool: .opencode, sessionId: "ses_B", event: event,
          state: .working, sessionSource: nil, updatedAtEpoch: 2
        )
        XCTAssertTrue(result.accepted, "\(oldState) 状态应允许通过 \(event) 切换会话")
        XCTAssertEqual(result.updatedBinding?.sessionId, "ses_B")
      }
    }

    let workingBinding = HookPaneSessionPolicy.PaneBinding(
      tool: .opencode, sessionId: "ses_A", state: .working, updatedAtEpoch: 1
    )
    let nested = HookPaneSessionPolicy.evaluate(
      binding: workingBinding, tool: .opencode, sessionId: "ses_sub", event: "tool.before",
      state: .working, sessionSource: nil, updatedAtEpoch: 2
    )
    XCTAssertFalse(nested.accepted)
    XCTAssertEqual(nested.updatedBinding?.sessionId, "ses_A")
    XCTAssertTrue(nested.updatedBinding?.ignoredSessionIds.contains("ses_sub") == true)
  }

  func testOpenCodeHookParsing() throws {
    let env = ["ITERM_SESSION_ID": "w0t3p0:OC-PANE-1"]
    let now = Date(timeIntervalSince1970: 1_765_300_000)

    let ready = try JSONSerialization.data(withJSONObject: [
      "event": "session.ready",
      "session_id": "opencode-20711",
      "cwd": "/Users/test/Code/haiyin"
    ])
    let rReady = try XCTUnwrap(HookParser.parse(tool: .opencode, data: ready, env: env, now: now))
    XCTAssertEqual(rReady.tool, .opencode)
    XCTAssertEqual(rReady.paneId, "OC-PANE-1")
    XCTAssertEqual(rReady.state, .idle)
    XCTAssertNotNil(rReady.startedAtEpoch)

    let busy = try JSONSerialization.data(withJSONObject: [
      "event": "session.status",
      "session_id": "ses_123",
      "cwd": "/Users/test/Code/haiyin",
      "data": ["sessionID": "ses_123", "status": ["type": "busy"]]
    ])
    let rBusy = try XCTUnwrap(HookParser.parse(tool: .opencode, data: busy, env: env, now: now))
    XCTAssertEqual(rBusy.state, .working)
    XCTAssertEqual(rBusy.sessionId, "ses_123")
    XCTAssertEqual(rBusy.transcriptPath, OpenCodeSessionStore.makeRef(sessionId: "ses_123"))

    let toolBefore = try JSONSerialization.data(withJSONObject: [
      "event": "tool.before",
      "session_id": "ses_123",
      "tool_name": "bash",
      "tool_input": ["command": "swift test"]
    ])
    let rTool = try XCTUnwrap(HookParser.parse(tool: .opencode, data: toolBefore, env: env, now: now))
    XCTAssertEqual(rTool.state, .working)
    XCTAssertTrue(rTool.detail?.contains("swift test") == true)

    let perm = try JSONSerialization.data(withJSONObject: [
      "event": "permission.asked",
      "session_id": "ses_123",
      "data": ["permission": "bash"]
    ])
    let rPerm = try XCTUnwrap(HookParser.parse(tool: .opencode, data: perm, env: env, now: now))
    XCTAssertEqual(rPerm.state, .waiting)
    XCTAssertEqual(rPerm.waitingDetail, "等待批准：bash")

    let idle = try JSONSerialization.data(withJSONObject: [
      "event": "session.idle",
      "session_id": "ses_123"
    ])
    let rIdle = try XCTUnwrap(HookParser.parse(tool: .opencode, data: idle, env: env, now: now))
    XCTAssertEqual(rIdle.state, .done)

    let err = try JSONSerialization.data(withJSONObject: [
      "event": "session.error",
      "session_id": "ses_123",
      "data": ["error": ["message": "429 rate limit exceeded"]]
    ])
    let rErr = try XCTUnwrap(HookParser.parse(tool: .opencode, data: err, env: env, now: now))
    XCTAssertEqual(rErr.state, .error)
    XCTAssertNotNil(rErr.errorDetail)
  }

  func testOpenCodePluginInstallAndUninstall() throws {
    let fm = FileManager.default
    let fakeHome = tempDir.appendingPathComponent("oc-home", isDirectory: true)
    let ocConfigDir = fakeHome.appendingPathComponent(".config/opencode", isDirectory: true)
    try fm.createDirectory(at: ocConfigDir, withIntermediateDirectories: true)
    let userConfig = ocConfigDir.appendingPathComponent("opencode.json").path
    try Data(#"{"theme":"dark"}"#.utf8).write(to: URL(fileURLWithPath: userConfig))

    let ops = try HookInstaller.install(
      tools: [.opencode],
      cliPath: "/tmp/haiyin",
      homeDir: fakeHome.path,
      haiyinBaseDir: tempDir.path
    )
    XCTAssertEqual(ops.count, 1)
    XCTAssertEqual(ops[0].action, "installed")
    let pluginFile = ocConfigDir.appendingPathComponent("plugins/haiyin-hook/server.js").path
    XCTAssertTrue(fm.fileExists(atPath: pluginFile))
    XCTAssertTrue(HookInstaller.isInstalledInOpenCode(at: pluginFile))

    // 幂等重装
    let ops2 = try HookInstaller.install(
      tools: [.opencode],
      cliPath: "/tmp/haiyin",
      homeDir: fakeHome.path,
      haiyinBaseDir: tempDir.path
    )
    XCTAssertEqual(ops2.first?.action, "unchanged")

    // 不改动用户 opencode.json
    XCTAssertEqual(try String(contentsOfFile: userConfig, encoding: .utf8), #"{"theme":"dark"}"#)

    // 卸载只删自己的插件目录
    let rm = try HookInstaller.uninstall(
      tools: [.opencode],
      homeDir: fakeHome.path,
      haiyinBaseDir: tempDir.path
    )
    XCTAssertEqual(rm.first?.action, "removed")
    XCTAssertFalse(fm.fileExists(atPath: pluginFile))
    XCTAssertFalse(fm.fileExists(atPath: ocConfigDir.appendingPathComponent("plugins/haiyin-hook").path))
    XCTAssertEqual(try String(contentsOfFile: userConfig, encoding: .utf8), #"{"theme":"dark"}"#)
  }

  func testOpenCodeSessionStoreReadsMetaAndMessagesFromSQLite() throws {
    let dbPath = tempDir.appendingPathComponent("opencode.db").path
    let sql = """
    CREATE TABLE session_v2 (
      id TEXT PRIMARY KEY, project_id TEXT, workspace_id TEXT, parent_id TEXT, fork_session_id TEXT,
      fork_boundary TEXT, slug TEXT, directory TEXT, path TEXT, title TEXT, version TEXT, share_url TEXT,
      summary_additions INT, summary_deletions INT, summary_files INT, summary_diffs TEXT, metadata TEXT,
      cost REAL DEFAULT 0, tokens_input INT DEFAULT 0, tokens_output INT DEFAULT 0, tokens_reasoning INT DEFAULT 0,
      tokens_cache_read INT DEFAULT 0, tokens_cache_write INT DEFAULT 0, revert TEXT, permission TEXT, agent TEXT,
      model TEXT, time_created INT, time_updated INT
    );
    CREATE TABLE session_message (
      id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INT, time_created INT, time_updated INT, data TEXT
    );
    CREATE TABLE session_part (
      message_id TEXT, session_id TEXT, ordinal INT, type TEXT, call_id TEXT, time_created INT, time_updated INT, data TEXT
    );
    INSERT INTO session_v2 (id, directory, title, model, cost, tokens_input, tokens_output, tokens_reasoning, tokens_cache_read, tokens_cache_write, time_created, time_updated)
      VALUES ('ses_abc', '/Users/test/Code/haiyin', '测试会话', '{"id":"qwen/qwen4-35b-a3b","providerID":"lmstudio"}', 0.0, 1200, 300, 50, 400, 0, 1797484700000, 1797484750000);
    INSERT INTO session_message VALUES ('m1', 'ses_abc', 'user', 1, 1797484701000, 1797484701000, '{"text":"你好"}');
    INSERT INTO session_message VALUES ('m2', 'ses_abc', 'assistant', 2, 1797484702000, 1797484705000, '{}');
    INSERT INTO session_part VALUES ('m2', 'ses_abc', 0, 'reasoning', NULL, 1797484702100, 1797484702100, '{"type":"reasoning","text":"thinking"}');
    INSERT INTO session_part VALUES ('m2', 'ses_abc', 1, 'tool', 'c1', 1797484703000, 1797484703000, '{"type":"tool","id":"c1","name":"shell","state":{"status":"completed","input":{"command":"ls"},"output":"ok"}}');
    INSERT INTO session_part VALUES ('m2', 'ses_abc', 2, 'text', NULL, 1797484704000, 1797484704000, '{"type":"text","text":"你好，已完成！"}');
    """
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    proc.arguments = [dbPath, sql]
    try proc.run()
    proc.waitUntilExit()
    XCTAssertEqual(proc.terminationStatus, 0)

    let ref = OpenCodeSessionStore.makeRef(dbPath: dbPath, sessionId: "ses_abc")
    XCTAssertTrue(OpenCodeSessionStore.exists(ref))
    let meta = try XCTUnwrap(OpenCodeSessionStore.readMeta(ref: ref))
    XCTAssertEqual(meta.title, "测试会话")
    XCTAssertEqual(meta.tokensInput, 1200)
    XCTAssertEqual(meta.tokensOutput, 300)
    XCTAssertEqual(meta.model, "lmstudio/qwen/qwen4-35b-a3b")

    let msgs = OpenCodeSessionStore.readMessages(ref: ref)
    XCTAssertEqual(msgs.count, 2)
    XCTAssertEqual(msgs[0].role, .user)
    XCTAssertEqual(msgs[0].text, "你好")
    XCTAssertEqual(msgs[1].role, .assistant)
    XCTAssertEqual(msgs[1].reasoning, "thinking")
    XCTAssertEqual(msgs[1].text, "你好，已完成！")
    XCTAssertEqual(msgs[1].tools.count, 1)
    XCTAssertEqual(msgs[1].tools[0].name, "shell")
    XCTAssertEqual(msgs[1].tools[0].status, "completed")
  }

  // MARK: - T211：ask_question / AskUserQuestion 识别为 waiting

  func testAgyAskQuestionPreToolUseSetsWaitingAndPostToolUseClearsIt() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-agy-ask").path
    let env = ["ITERM_SESSION_ID": "w0t1p0:PANE-AGY-ASK"]
    let t0 = Date(timeIntervalSince1970: 1_765_100_000)

    let preJSON: [String: Any] = [
      "hookEventName": "PreToolUse",
      "conversationId": "agy-ask-1",
      "toolCall": [
        "id": "call_q1",
        "name": "ask_question",
        "args": [
          "questions": [
            [
              "question": "采用哪种回传方案？\n请确认",
              "options": ["(Recommended) 方案 B", "方案 A"],
              "is_multi_select": false
            ],
            [
              "question": "第二题不会盖掉第一题",
              "options": ["甲", "乙"]
            ]
          ]
        ]
      ]
    ]
    let preData = try JSONSerialization.data(withJSONObject: preJSON)
    let waitingRec = try XCTUnwrap(HookStore.ingest(tool: .agy, stdinData: preData, env: env, now: t0, hooksDir: hooksDir))
    XCTAssertEqual(waitingRec.state, .waiting)
    XCTAssertEqual(waitingRec.waitingDetail, "采用哪种回传方案？ 请确认")
    XCTAssertEqual(waitingRec.detail, waitingRec.waitingDetail)

    // 缺少 questions 时用缺省提示，超长标题截断到 maxDetailLength
    let fallbackData = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "PreToolUse",
      "conversationId": "agy-ask-fallback",
      "toolCall": ["name": "ask_question", "args": [:]]
    ])
    let fallbackRec = try XCTUnwrap(HookParser.parse(tool: .agy, data: fallbackData, env: env, now: t0))
    XCTAssertEqual(fallbackRec.state, .waiting)
    XCTAssertEqual(fallbackRec.waitingDetail, "等待回答询问")
    XCTAssertEqual(fallbackRec.detail, "等待回答询问")

    let longTitle = String(repeating: "问", count: HookParser.maxDetailLength + 30)
    let longData = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "PreToolUse",
      "conversationId": "agy-ask-long",
      "toolCall": [
        "name": "ask_question",
        "args": ["questions": [["question": longTitle, "options": ["好"]]]]
      ]
    ])
    let longRec = try XCTUnwrap(HookParser.parse(tool: .agy, data: longData, env: env, now: t0))
    XCTAssertEqual(longRec.state, .waiting)
    XCTAssertEqual(longRec.waitingDetail?.count, HookParser.maxDetailLength + 1)
    XCTAssertTrue(longRec.waitingDetail?.hasSuffix("…") == true)

    // PostToolUse 切回 working 并自动清掉 waitingDetail
    let postData = try JSONSerialization.data(withJSONObject: [
      "hookEventName": "PostToolUse",
      "conversationId": "agy-ask-1",
      "toolCall": ["id": "call_q1", "name": "ask_question", "args": [:]]
    ])
    let workingRec = try XCTUnwrap(HookStore.ingest(tool: .agy, stdinData: postData, env: env, now: t0.addingTimeInterval(3), hooksDir: hooksDir))
    XCTAssertEqual(workingRec.state, .working)
    XCTAssertNil(workingRec.waitingDetail)
  }

  func testClaudeAskUserQuestionPreToolUseSetsWaitingAndPostToolUseClearsIt() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-claude-ask").path
    let env = ["ITERM_SESSION_ID": "w0t1p0:PANE-CLAUDE-ASK"]
    let t0 = Date(timeIntervalSince1970: 1_765_200_000)

    let preJSON: [String: Any] = [
      "hook_event_name": "PreToolUse",
      "session_id": "claude-ask-1",
      "tool_name": "AskUserQuestion",
      "tool_input": [
        "questions": [
          [
            "question": "默认启用哪套主题？",
            "options": [
              ["label": "(Recommended) 跟随系统", "description": "按 macOS 外观自动切换"],
              ["label": "固定暗夜", "description": "始终深色背景"]
            ],
            "multiSelect": false
          ]
        ]
      ]
    ]
    let preData = try JSONSerialization.data(withJSONObject: preJSON)
    let waitingRec = try XCTUnwrap(HookStore.ingest(tool: .claude, stdinData: preData, env: env, now: t0, hooksDir: hooksDir))
    XCTAssertEqual(waitingRec.state, .waiting)
    XCTAssertEqual(waitingRec.waitingDetail, "默认启用哪套主题？")
    XCTAssertEqual(waitingRec.detail, "默认启用哪套主题？")

    // 无题干时兜底
    let emptyData = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "PreToolUse",
      "session_id": "claude-ask-empty",
      "tool_name": "AskUserQuestion",
      "tool_input": [:]
    ])
    let emptyRec = try XCTUnwrap(HookParser.parse(tool: .claude, data: emptyData, env: env, now: t0))
    XCTAssertEqual(emptyRec.state, .waiting)
    XCTAssertEqual(emptyRec.waitingDetail, "等待回答询问")

    // PostToolUse 切回 working 且清掉 waitingDetail
    let postData = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "PostToolUse",
      "session_id": "claude-ask-1",
      "tool_name": "AskUserQuestion"
    ])
    let workingRec = try XCTUnwrap(HookStore.ingest(tool: .claude, stdinData: postData, env: env, now: t0.addingTimeInterval(2), hooksDir: hooksDir))
    XCTAssertEqual(workingRec.state, .working)
    XCTAssertNil(workingRec.waitingDetail)
  }

  // MARK: - T227：ClaudeInterruptProbe、HookStore.recordUserInterruptReset 与 ClaudeInterruptWatch

  func testClaudeInterruptProbeOutcomesAndEscapedQuoteProtection() throws {
    // 1. 不存在的文件返 .unknown
    let missingPath = tempDir.appendingPathComponent("missing-claude.jsonl").path
    XCTAssertEqual(ClaudeInterruptProbe(sessionFile: missingPath).check(), .unknown)

    // 2. 构造前文件里已存在的旧中断标记不应被误读
    let file = tempDir.appendingPathComponent("claude-session.jsonl")
    let initial = #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}"# + "\n"
    try Data(initial.utf8).write(to: file)

    let probe1 = ClaudeInterruptProbe(sessionFile: file.path)
    XCTAssertEqual(probe1.check(), .unknown, "无新增字节必须返回 .unknown")

    func appendLine(_ line: String) throws {
      let handle = try FileHandle(forWritingTo: file)
      defer { try? handle.close() }
      try handle.seekToEnd()
      try handle.write(contentsOf: Data((line + "\n").utf8))
    }

    // 3. 正文里引用转义引号与提示文本：绝不能误命中 .interrupted
    let quotedUserLine = #"{"type":"user","message":{"role":"user","content":"说明：正文里写了 \"text\":\"[Request interrupted by user] 和 [Request interrupted by user]"}}"#
    try appendLine(quotedUserLine)
    XCTAssertEqual(probe1.check(), .unknown, "正文里引用转义引号不应误判为 .interrupted")

    // 4. 收到 assistant 输出（正文同样引用转义中断串）→ .output
    let probe2 = ClaudeInterruptProbe(sessionFile: file.path)
    let assistantQuoted = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"解释一下 \"content\":\"[Request interrupted by user 的含义"}]}}"#
    try appendLine(assistantQuoted)
    XCTAssertEqual(probe2.check(), .output)

    // 5. 追加真正的 text 字段打断标记 → .interrupted
    let probe3 = ClaudeInterruptProbe(sessionFile: file.path)
    let textInterrupted = #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}"#
    try appendLine(textInterrupted)
    XCTAssertEqual(probe3.check(), .interrupted)

    // 6. 追加 content 字段打断标记 → .interrupted
    let probe4 = ClaudeInterruptProbe(sessionFile: file.path)
    let contentInterrupted = #"{"type":"user","message":{"role":"user","content":"[Request interrupted by user]"}}"#
    try appendLine(contentInterrupted)
    XCTAssertEqual(probe4.check(), .interrupted)
  }

  func testRecordUserInterruptResetOnlyResetsStaleWorkingHook() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-interrupt-reset").path
    let env = ["HAIYIN_PANE_ID": "pty-reset001"]
    let t0 = Date(timeIntervalSince1970: 1_765_300_000)

    // 初始写入 UserPromptSubmit -> working
    let submit = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "UserPromptSubmit",
      "session_id": "claude-reset-1",
      "transcript_path": "/tmp/claude-reset-1.jsonl",
      "cwd": "/Users/demo/repo",
      "prompt": "帮我检查日志"
    ])
    let working = try XCTUnwrap(HookStore.ingest(tool: .claude, stdinData: submit, env: env, now: t0, hooksDir: hooksDir))
    XCTAssertEqual(working.state, .working)

    // 当前仍为 working 且未超过基准时间戳 → 成功复位为 idle
    let reset = try XCTUnwrap(HookStore.recordUserInterruptReset(
      tool: .claude,
      paneId: "pty-reset001",
      sessionId: "claude-reset-1",
      cwd: "/Users/demo/repo",
      transcriptPath: "/tmp/claude-reset-1.jsonl",
      notAfterEpoch: working.updatedAtEpoch,
      hooksDir: hooksDir,
      now: t0.addingTimeInterval(2)
    ))
    XCTAssertEqual(reset.event, "UserInterruptReset")
    XCTAssertEqual(reset.state, .idle)
    XCTAssertEqual(reset.lastPrompt, "帮我检查日志")

    // 已是 idle 时再次调用 → 返回 nil，不覆写
    XCTAssertNil(HookStore.recordUserInterruptReset(
      tool: .claude,
      paneId: "pty-reset001",
      sessionId: "claude-reset-1",
      hooksDir: hooksDir,
      now: t0.addingTimeInterval(3)
    ))

    // 再次进入 working，但随后出现更新的 PreToolUse（时间戳 > 基准）→ 绝不覆盖更新的 working
    let submit2 = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "UserPromptSubmit",
      "session_id": "claude-reset-1",
      "prompt": "第二轮"
    ])
    let w2 = try XCTUnwrap(HookStore.ingest(tool: .claude, stdinData: submit2, env: env, now: t0.addingTimeInterval(10), hooksDir: hooksDir))
    let preTool = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "PreToolUse",
      "session_id": "claude-reset-1",
      "tool_name": "Bash",
      "tool_input": ["command": "ls"]
    ])
    _ = HookStore.ingest(tool: .claude, stdinData: preTool, env: env, now: t0.addingTimeInterval(12), hooksDir: hooksDir)

    let rejectedNewerWorking = HookStore.recordUserInterruptReset(
      tool: .claude,
      paneId: "pty-reset001",
      sessionId: "claude-reset-1",
      notAfterEpoch: w2.updatedAtEpoch,
      hooksDir: hooksDir,
      now: t0.addingTimeInterval(13)
    )
    XCTAssertNil(rejectedNewerWorking, "存在更新的合法 working hook 时绝不能覆盖")

    // 收到 Stop -> done 后同样绝不能被覆盖
    let stop = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "Stop",
      "session_id": "claude-reset-1",
      "last_assistant_message": "完成了"
    ])
    _ = HookStore.ingest(tool: .claude, stdinData: stop, env: env, now: t0.addingTimeInterval(15), hooksDir: hooksDir)
    let rejectedDone = HookStore.recordUserInterruptReset(
      tool: .claude,
      paneId: "pty-reset001",
      sessionId: "claude-reset-1",
      hooksDir: hooksDir,
      now: t0.addingTimeInterval(16)
    )
    XCTAssertNil(rejectedDone, "状态已为 done 时绝不能覆盖")

    let finalStates = HookStore().loadStates(hooksDir: hooksDir)
    let latest = HookStore.matchRecord(paneId: "pty-reset001", tool: .claude, processStartDate: nil, in: finalStates)
    XCTAssertEqual(latest?.state, .done)
    XCTAssertEqual(latest?.event, "Stop")
  }

  func testClaudeInterruptWatchCoversInterruptedOutputRetractedAndHookSuperseded() throws {
    let hooksDir = tempDir.appendingPathComponent("hooks-watch-int").path
    let clearDir = tempDir.appendingPathComponent("pending-clear").path
    let sessionFile = tempDir.appendingPathComponent("watch-session.jsonl")
    try Data("{}".utf8).write(to: sessionFile)

    func writeWorkingHook(paneId: String, sessionId: String, at date: Date) throws {
      let data = try JSONSerialization.data(withJSONObject: [
        "hook_event_name": "UserPromptSubmit",
        "session_id": sessionId,
        "transcript_path": sessionFile.path,
        "cwd": "/Users/demo/repo",
        "prompt": "跑任务"
      ])
      _ = HookStore.ingest(tool: .claude, stdinData: data, env: ["HAIYIN_PANE_ID": paneId], now: date, hooksDir: hooksDir)
    }

    func appendSessionLine(_ line: String) throws {
      let handle = try FileHandle(forWritingTo: sessionFile)
      defer { try? handle.close() }
      try handle.seekToEnd()
      try handle.write(contentsOf: Data(("\n" + line).utf8))
    }

    let t0 = Date(timeIntervalSince1970: 1_765_400_000)

    // 场景 1：命中 .interrupted → 立刻复位为 idle，且不写 pending-clear
    try writeWorkingHook(paneId: "pty-w1", sessionId: "s-w1", at: t0)
    let p1 = ClaudeInterruptWatch.prepare(paneId: "pty-w1", sessionFile: sessionFile.path, sessionId: "s-w1", cwd: "/Users/demo/repo", hooksDir: hooksDir, pendingClearDir: clearDir)
    try appendSessionLine(#"{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#)
    let r1 = ClaudeInterruptWatch.runSync(p1, windowDuration: 0.2, pollInterval: 0.01, sleep: { _ in }, now: { t0.addingTimeInterval(1) })
    XCTAssertEqual(r1, .interruptedReset)
    XCTAssertFalse(PendingLineClearStore.hasValidMark(paneId: "pty-w1", dir: clearDir, now: t0.addingTimeInterval(1)))
    let st1 = HookStore.matchRecord(paneId: "pty-w1", tool: .claude, processStartDate: nil, in: HookStore().loadStates(hooksDir: hooksDir))
    XCTAssertEqual(st1?.state, .idle)
    XCTAssertEqual(st1?.event, "UserInterruptReset")

    // 场景 2：命中 .output → 不动状态、不标清行
    try writeWorkingHook(paneId: "pty-w2", sessionId: "s-w2", at: t0)
    let p2 = ClaudeInterruptWatch.prepare(paneId: "pty-w2", sessionFile: sessionFile.path, sessionId: "s-w2", cwd: "/Users/demo/repo", hooksDir: hooksDir, pendingClearDir: clearDir)
    try appendSessionLine(#"{"type":"assistant","message":{"content":[{"type":"text","text":"开始回答"}]}}"#)
    let r2 = ClaudeInterruptWatch.runSync(p2, windowDuration: 0.2, pollInterval: 0.01, sleep: { _ in }, now: { t0.addingTimeInterval(1) })
    XCTAssertEqual(r2, .outputDetected)
    XCTAssertFalse(PendingLineClearStore.hasValidMark(paneId: "pty-w2", dir: clearDir, now: t0.addingTimeInterval(1)))
    let st2 = HookStore.matchRecord(paneId: "pty-w2", tool: .claude, processStartDate: nil, in: HookStore().loadStates(hooksDir: hooksDir))
    XCTAssertEqual(st2?.state, .working)

    // 场景 3：满 3 秒窗口仍 .unknown（未输出即撤回输入框）→ 复位为 idle 且写入 pending-clear 标记
    try writeWorkingHook(paneId: "pty-w3", sessionId: "s-w3", at: t0)
    let p3 = ClaudeInterruptWatch.prepare(paneId: "pty-w3", sessionFile: sessionFile.path, sessionId: "s-w3", cwd: "/Users/demo/repo", hooksDir: hooksDir, pendingClearDir: clearDir)
    var fakeClock = t0.addingTimeInterval(0.1)
    let r3 = ClaudeInterruptWatch.runSync(
      p3,
      windowDuration: 3.0,
      pollInterval: 0.25,
      sleep: { dt in fakeClock = fakeClock.addingTimeInterval(dt) },
      now: { fakeClock }
    )
    XCTAssertEqual(r3, .retractedResetAndMarkedClear)
    XCTAssertTrue(PendingLineClearStore.hasValidMark(paneId: "pty-w3", dir: clearDir, now: fakeClock))
    let st3 = HookStore.matchRecord(paneId: "pty-w3", tool: .claude, processStartDate: nil, in: HookStore().loadStates(hooksDir: hooksDir))
    XCTAssertEqual(st3?.state, .idle)

    // 场景 4：窗口内来了新的合法 Stop hook → 立刻停止探查、绝不覆写、不标清行
    try writeWorkingHook(paneId: "pty-w4", sessionId: "s-w4", at: t0)
    let p4 = ClaudeInterruptWatch.prepare(paneId: "pty-w4", sessionFile: sessionFile.path, sessionId: "s-w4", cwd: "/Users/demo/repo", hooksDir: hooksDir, pendingClearDir: clearDir)
    let stopData = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": "Stop",
      "session_id": "s-w4",
      "last_assistant_message": "正常结束"
    ])
    _ = HookStore.ingest(tool: .claude, stdinData: stopData, env: ["HAIYIN_PANE_ID": "pty-w4"], now: t0.addingTimeInterval(0.5), hooksDir: hooksDir)
    let r4 = ClaudeInterruptWatch.runSync(p4, windowDuration: 3.0, pollInterval: 0.25, sleep: { _ in }, now: { t0.addingTimeInterval(1) })
    XCTAssertEqual(r4, .supersededByHook)
    XCTAssertFalse(PendingLineClearStore.hasValidMark(paneId: "pty-w4", dir: clearDir, now: t0.addingTimeInterval(1)))
    let st4 = HookStore.matchRecord(paneId: "pty-w4", tool: .claude, processStartDate: nil, in: HookStore().loadStates(hooksDir: hooksDir))
    XCTAssertEqual(st4?.state, .done)
  }
}
