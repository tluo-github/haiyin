import AccountCore
import HaiyinCore
import XCTest
@testable import HaiyinApp

final class AppLaunchSessionTests: XCTestCase {

  private func makeBrainPreset() -> LaunchPreset {
    LaunchPreset(
      id: "brain",
      name: "调度大脑",
      summary: "测试用大脑预设",
      enabled: true,
      role: .brain,
      prompt: "按调度规范协调任务",
      ruleFiles: ["BRAIN.md"],
      tools: ["agy", "claude", "codex"],
      codexYolo: false,
      isDefaultForRole: true
    )
  }

  // MARK: - Clix.launchPlan / promptLaunchPlan

  func testAgyLaunchPlanDefersPromptWithoutMinusI() {
    let preset = makeBrainPreset()
    let plan = Clix.launchPlan(
      tool: "agy",
      account: nil,
      role: .brain,
      preset: preset,
      extraPrompt: "请按 BRAIN.md 开场",
      useDefaultRulesWhenNoPreset: false,
      directory: "/tmp/haiyin-demo"
    )

    XCTAssertTrue(plan.command.contains("--dangerously-skip-permissions"), "agy 启动命令应带 --dangerously-skip-permissions：\(plan.command)")
    XCTAssertFalse(plan.command.contains(" -i "), "agy 启动命令不应再拼 -i：\(plan.command)")
    XCTAssertEqual(
      plan.command,
      Clix.launchCommand(
        tool: "agy",
        account: nil,
        role: .brain,
        preset: preset,
        extraPrompt: "请按 BRAIN.md 开场",
        useDefaultRulesWhenNoPreset: false,
        directory: "/tmp/haiyin-demo"
      )
    )
    let deferred = try? XCTUnwrap(plan.deferredAgyPrompt)
    XCTAssertNotNil(deferred)
    XCTAssertTrue(deferred?.contains("BRAIN.md") == true)
    XCTAssertTrue(deferred?.contains("按调度规范协调任务") == true)
    XCTAssertTrue(deferred?.contains("请按 BRAIN.md 开场") == true)
  }

  func testAgyBlankLaunchHasNoDeferredPrompt() {
    let plan = Clix.launchPlan(
      tool: "agy",
      account: nil,
      role: AgentRole.none,
      preset: nil,
      extraPrompt: nil,
      useDefaultRulesWhenNoPreset: false,
      directory: "/tmp/haiyin-demo"
    )
    XCTAssertTrue(plan.command.contains("--dangerously-skip-permissions"), "agy 自由对话启动命令应带 --dangerously-skip-permissions：\(plan.command)")
    XCTAssertFalse(plan.command.contains(" -i "))
    XCTAssertNil(plan.deferredAgyPrompt)
  }

  func testAgyPromptLaunchPlanDefersCardPromptWithoutMinusI() {
    let preset = makeBrainPreset()
    let plan = Clix.promptLaunchPlan(
      tool: "agy",
      account: nil,
      prompt: "整理今天会议纪要",
      preset: preset,
      directory: "/tmp/haiyin-demo"
    )

    XCTAssertTrue(plan.command.contains("--dangerously-skip-permissions"), "卡片启动 agy 应带 --dangerously-skip-permissions：\(plan.command)")
    XCTAssertFalse(plan.command.contains(" -i "), "卡片启动 agy 不应再拼 -i：\(plan.command)")
    XCTAssertEqual(
      plan.command,
      Clix.promptLaunchCommand(
        tool: "agy",
        account: nil,
        prompt: "整理今天会议纪要",
        preset: preset,
        directory: "/tmp/haiyin-demo"
      )
    )
    let deferred = plan.deferredAgyPrompt ?? ""
    XCTAssertTrue(deferred.contains("BRAIN.md"))
    XCTAssertTrue(deferred.contains("按调度规范协调任务"))
    XCTAssertTrue(deferred.contains("整理今天会议纪要"))
  }

  func testOtherToolsKeepOriginalCommandAssembly() {
    let preset = makeBrainPreset()

    let claude = Clix.launchPlan(
      tool: "claude",
      account: nil,
      role: .brain,
      preset: preset,
      extraPrompt: "开始巡检",
      useDefaultRulesWhenNoPreset: false,
      directory: "/tmp/haiyin-demo"
    )
    XCTAssertNil(claude.deferredAgyPrompt)
    XCTAssertFalse(claude.command.contains("--dangerously-skip-permissions"))
    XCTAssertTrue(claude.command.contains("--append-system-prompt"))
    XCTAssertTrue(claude.command.contains("'开始巡检'"))

    let codex = Clix.launchPlan(
      tool: "codex",
      account: nil,
      role: .worker,
      preset: nil,
      extraPrompt: "修一个 bug",
      useDefaultRulesWhenNoPreset: false,
      overrideCodexYolo: true,
      directory: "/tmp/haiyin-demo"
    )
    XCTAssertNil(codex.deferredAgyPrompt)
    XCTAssertFalse(codex.command.contains("--dangerously-skip-permissions"))
    XCTAssertTrue(codex.command.contains("--dangerously-bypass-approvals-and-sandbox"))
    XCTAssertTrue(codex.command.contains("'修一个 bug'"))

    let opencode = Clix.promptLaunchPlan(
      tool: "opencode",
      account: nil,
      prompt: "检查日志",
      preset: nil,
      directory: "/tmp/haiyin-demo",
      model: "deepseek/deepseek-v4-pro"
    )
    XCTAssertNil(opencode.deferredAgyPrompt)
    XCTAssertFalse(opencode.command.contains("--dangerously-skip-permissions"))
    XCTAssertTrue(opencode.command.contains("--prompt='检查日志'"))
  }

  func testResumeCommandIncludesDangerouslySkipPermissionsForAgyOnly() {
    let agyDefault = Clix.resumeCommand(
      tool: "agy",
      sessionId: "conv-123",
      account: nil,
      directory: "/tmp/haiyin-demo"
    )
    XCTAssertTrue(agyDefault.contains("--dangerously-skip-permissions -r conv-123"), "agy 恢复命令应带 --dangerously-skip-permissions 与 -r：\(agyDefault)")

    let agyWithAccount = Clix.resumeCommand(
      tool: "agy",
      sessionId: "conv-456",
      account: "work@example.com",
      directory: "/tmp/haiyin-demo"
    )
    XCTAssertTrue(agyWithAccount.contains("--dangerously-skip-permissions -r conv-456"), "agy 指定账号恢复命令应带 --dangerously-skip-permissions 与 -r：\(agyWithAccount)")

    let claude = Clix.resumeCommand(
      tool: "claude",
      sessionId: "claude-123",
      account: nil,
      directory: "/tmp/haiyin-demo"
    )
    XCTAssertTrue(claude.hasSuffix(" -r claude-123"), "claude 恢复命令应保持 -r：\(claude)")
    XCTAssertFalse(claude.contains("--dangerously-skip-permissions"))

    let codex = Clix.resumeCommand(
      tool: "codex",
      sessionId: "codex-123",
      account: nil,
      directory: "/tmp/haiyin-demo"
    )
    XCTAssertTrue(codex.hasSuffix(" resume codex-123"), "codex 恢复命令应保持 resume：\(codex)")
    XCTAssertFalse(codex.contains("--dangerously-skip-permissions"))
  }

  // MARK: - AgentStore 绑定与防覆写保护

  func testBindNeverOverwritesOfflineHistoryWithSessionOrConversation() {
    let dir = "/tmp/haiyin-project"
    let offlineWithSessionId = MemberRecord(
      id: "agy",
      name: "旧调度大脑",
      tool: .agy,
      sessionId: "OLD-PANE-1",
      sessionFile: nil,
      conversationId: "conv-old-1",
      path: dir,
      project: "haiyin",
      role: .brain,
      account: "old@example.com",
      autoNamed: nil
    )
    let offlineWithConvOnly = MemberRecord(
      id: "agy2",
      name: "历史调度大脑",
      tool: .agy,
      sessionId: nil,
      sessionFile: nil,
      conversationId: "conv-old-2",
      path: dir,
      project: "haiyin",
      role: .brain,
      account: "hist@example.com",
      autoNamed: nil
    )
    var list = [offlineWithSessionId, offlineWithConvOnly]

    let bound = AgentStore.bindLaunchedSessionRecord(
      sessionId: "NEW-PANE-9",
      tool: "agy",
      role: .brain,
      path: dir,
      project: "haiyin",
      task: "T210",
      label: "调度大脑",
      account: "new@example.com",
      model: "gemini-3",
      port: 3001,
      register: true,
      in: &list
    )

    XCTAssertEqual(list.count, 3)
    // 原有两条历史记录一字未改
    XCTAssertEqual(list[0].id, "agy")
    XCTAssertEqual(list[0].sessionId, "OLD-PANE-1")
    XCTAssertEqual(list[0].conversationId, "conv-old-1")
    XCTAssertEqual(list[0].account, "old@example.com")
    XCTAssertEqual(list[1].id, "agy2")
    XCTAssertNil(list[1].sessionId)
    XCTAssertEqual(list[1].conversationId, "conv-old-2")
    XCTAssertEqual(list[1].account, "hist@example.com")

    // 新建唯一 ID 记录并直接绑到新分屏
    XCTAssertEqual(bound?.id, "agy3")
    XCTAssertEqual(bound?.sessionId, "NEW-PANE-9")
    XCTAssertEqual(bound?.role, .brain)
    XCTAssertEqual(bound?.name, "调度大脑")
    XCTAssertEqual(bound?.account, "new@example.com")
    XCTAssertEqual(bound?.model, "gemini-3")
    XCTAssertEqual(bound?.project, "haiyin")
    XCTAssertEqual(bound?.task, "T210")
    XCTAssertEqual(bound?.port, 3001)
    XCTAssertNil(bound?.autoNamed)
  }

  func testUpsertAlsoNeverOverwritesRecordedOrBoundMember() {
    let dir = "/tmp/haiyin-project"
    let existing = MemberRecord(
      id: "agy",
      name: "在线大脑",
      tool: .agy,
      sessionId: "ONLINE-PANE",
      sessionFile: "/tmp/session.jsonl",
      conversationId: "conv-live",
      path: dir,
      project: "haiyin",
      role: .brain,
      account: "live@example.com",
      autoNamed: nil
    )
    var list = [existing]

    let created = AgentStore.upsertRecord(
      tool: "agy",
      role: .brain,
      path: dir,
      project: "haiyin",
      label: "新大脑",
      account: "second@example.com",
      port: nil,
      in: &list
    )

    XCTAssertEqual(list.count, 2)
    XCTAssertEqual(list[0].account, "live@example.com")
    XCTAssertEqual(list[0].sessionId, "ONLINE-PANE")
    XCTAssertEqual(created.id, "agy2")
    XCTAssertEqual(created.account, "second@example.com")
    XCTAssertNil(created.sessionId)
  }

  func testBindReusesFreshEmptySlotWhenAvailable() {
    let dir = "/tmp/haiyin-project"
    let emptySlot = MemberRecord(
      id: "agy-slot",
      name: "待绑大脑",
      tool: .agy,
      sessionId: nil,
      sessionFile: nil,
      conversationId: nil,
      path: dir,
      project: "haiyin",
      role: .brain,
      account: nil,
      autoNamed: nil
    )
    var list = [emptySlot]

    let bound = AgentStore.bindLaunchedSessionRecord(
      sessionId: "PANE-FRESH",
      tool: "agy",
      role: .brain,
      path: dir,
      project: "haiyin",
      label: "调度大脑",
      account: "user@example.com",
      register: true,
      in: &list
    )

    XCTAssertEqual(list.count, 1)
    XCTAssertEqual(bound?.id, "agy-slot")
    XCTAssertEqual(bound?.sessionId, "PANE-FRESH")
    XCTAssertEqual(bound?.account, "user@example.com")
    XCTAssertEqual(bound?.name, "调度大脑")
    XCTAssertNil(bound?.autoNamed)
  }

  func testBindCleansUpAutoNamedTempRecordCreatedByScanRace() {
    let dir = "/tmp/haiyin-project"
    let history = MemberRecord(
      id: "agy",
      name: "旧大脑",
      tool: .agy,
      sessionId: "OLD-PANE",
      conversationId: "conv-old",
      path: dir,
      project: "haiyin",
      role: .brain,
      account: "old@example.com",
      autoNamed: nil
    )
    // 定时刷新抢先为新分屏创建了 autoNamed 临时记录
    let racedTemp = MemberRecord(
      id: "agy-haiyin-project",
      name: "agy-haiyin-project",
      tool: .agy,
      sessionId: "NEW-PANE-RACE",
      sessionFile: "/tmp/raced.jsonl",
      conversationId: "conv-raced",
      path: dir,
      project: "haiyin",
      role: AgentRole.none,
      account: nil,
      autoNamed: true
    )
    var list = [history, racedTemp]

    let bound = AgentStore.bindLaunchedSessionRecord(
      sessionId: "NEW-PANE-RACE",
      tool: "agy",
      role: .brain,
      path: dir,
      project: "haiyin",
      label: "调度大脑",
      account: "user@example.com",
      register: true,
      in: &list
    )

    // 抢先临时记录被合并清理，不产生重复条目，也不覆写旧历史
    XCTAssertEqual(list.count, 2)
    XCTAssertEqual(list.filter { $0.sessionId == "NEW-PANE-RACE" }.count, 1)
    XCTAssertEqual(list[0].id, "agy")
    XCTAssertEqual(list[0].account, "old@example.com")

    XCTAssertEqual(bound?.id, "agy2")
    XCTAssertEqual(bound?.sessionId, "NEW-PANE-RACE")
    XCTAssertEqual(bound?.role, .brain)
    XCTAssertEqual(bound?.name, "调度大脑")
    XCTAssertEqual(bound?.account, "user@example.com")
    XCTAssertNil(bound?.autoNamed)
    XCTAssertEqual(bound?.sessionFile, "/tmp/raced.jsonl")
    XCTAssertEqual(bound?.conversationId, "conv-raced")
  }

  func testFreeChatWithAccountOrModelBindsDirectlyToSessionId() {
    let dir = "/tmp/haiyin-project"
    let racedTemp = MemberRecord(
      id: "agy-haiyin-project",
      name: "agy-haiyin-project",
      tool: .agy,
      sessionId: "FREE-PANE-1",
      path: dir,
      project: "haiyin",
      role: AgentRole.none,
      account: nil,
      autoNamed: true
    )
    var list = [racedTemp]

    let bound = AgentStore.bindLaunchedSessionRecord(
      sessionId: "FREE-PANE-1",
      tool: "agy",
      role: AgentRole.none,
      path: dir,
      project: "haiyin",
      account: "user@example.com",
      model: "gemini-3",
      register: false,
      in: &list
    )

    XCTAssertEqual(list.count, 1)
    XCTAssertEqual(bound?.sessionId, "FREE-PANE-1")
    XCTAssertEqual(bound?.role, CollabRole.none)
    XCTAssertEqual(bound?.autoNamed, true)
    XCTAssertEqual(bound?.account, "user@example.com")
    XCTAssertEqual(bound?.model, "gemini-3")

    // 无登记且无账号/模型时，不写入多余记录
    var emptyList: [MemberRecord] = []
    let skipped = AgentStore.bindLaunchedSessionRecord(
      sessionId: "FREE-PANE-2",
      tool: "agy",
      role: AgentRole.none,
      path: dir,
      project: "haiyin",
      account: nil,
      model: nil,
      register: false,
      in: &emptyList
    )
    XCTAssertNil(skipped)
    XCTAssertTrue(emptyList.isEmpty)
  }

  // MARK: - Terminal.openTabAppleScript

  func testOpenTabAppleScriptReturnsUniqueSessionIdAndSetsTitle() {
    let silentScript = Terminal.openTabAppleScript(
      launchCommand: "/bin/zsh -l '/tmp/test.zsh'",
      title: "调度大脑"
    )
    XCTAssertFalse(silentScript.contains("activate"), "默认静默开标签不应调用 activate")
    XCTAssertTrue(silentScript.contains("if not wasRunning then delay 1"))
    XCTAssertTrue(silentScript.contains("set name of targetSession to \"调度大脑\""))
    XCTAssertTrue(silentScript.contains("return (unique ID of targetSession) as text"))

    let activeScript = Terminal.openTabAppleScript(
      launchCommand: "/bin/zsh -l '/tmp/test.zsh'",
      title: "调度大脑",
      activate: true
    )
    XCTAssertTrue(activeScript.contains("\n  activate\n"), "显式 activate: true 应生成 activate 指令")
    XCTAssertTrue(activeScript.contains("return (unique ID of targetSession) as text"))

    let untitled = Terminal.openTabAppleScript(
      launchCommand: "/bin/zsh -l '/tmp/test.zsh'",
      title: nil
    )
    XCTAssertFalse(untitled.contains("activate"))
    XCTAssertFalse(untitled.contains("set name of targetSession"))
    XCTAssertTrue(untitled.contains("return (unique ID of targetSession) as text"))

    let silentWriteText = Terminal.openTabWriteTextAppleScript(
      text: "cd '/Users/tester/Code/demo' && claude",
      title: "自由对话"
    )
    XCTAssertFalse(silentWriteText.contains("activate"))
    XCTAssertTrue(silentWriteText.contains("set name of targetSession to \"自由对话\""))

    let activeWriteText = Terminal.openTabWriteTextAppleScript(
      text: "cd '/Users/tester/Code/demo' && claude",
      title: nil,
      activate: true
    )
    XCTAssertTrue(activeWriteText.contains("\n  activate\n"))
  }

  // MARK: - Collab 新建会话定位与二次刷新同步

  private func makeRow(id: String, paneSessionId: String?, project: String = "demo") -> AgentRow {
    let pane = paneSessionId.map {
      ITermPane(
        window: 1,
        tab: 1,
        pane: 1,
        sessionId: $0,
        tty: "/dev/ttys001",
        path: "/Users/tester/Code/\(project)",
        name: id
      )
    }
    return AgentRow(
      id: id,
      pane: pane,
      tool: "claude",
      path: "/Users/tester/Code/\(project)",
      project: project,
      state: pane == nil ? .missing : .idle
    )
  }

  func testResolveLaunchedRowIdPrefersPaneSessionIdThenBoundMemberId() {
    let rows = [
      makeRow(id: "claude-old", paneSessionId: "PANE-OLD"),
      makeRow(id: "pane-new", paneSessionId: "PANE-NEW"),
    ]

    // 优先命中 paneSessionId 对应行，即使 boundMemberId 不同
    XCTAssertEqual(
      Collab.resolveLaunchedRowId(paneSessionId: "PANE-NEW", boundMemberId: "agy3", in: rows),
      "pane-new"
    )

    // 未在 rows 中命中 paneSessionId 时，回退到 boundMemberId
    XCTAssertEqual(
      Collab.resolveLaunchedRowId(paneSessionId: "PANE-PENDING", boundMemberId: "agy3", in: rows),
      "agy3"
    )

    // 既未命中也没有 boundMemberId（或为空串）时返回 nil
    XCTAssertNil(
      Collab.resolveLaunchedRowId(paneSessionId: "PANE-PENDING", boundMemberId: nil, in: rows)
    )
    XCTAssertNil(
      Collab.resolveLaunchedRowId(paneSessionId: "PANE-PENDING", boundMemberId: "", in: rows)
    )
  }

  func testShouldSyncSelectedAfterSecondaryRefreshRespectsUserSwitch() {
    // 自由对话临时 ID 升级为自动登记 ID，且用户停留在原初选中项 -> 同步
    XCTAssertTrue(
      Collab.shouldSyncSelectedAfterSecondaryRefresh(
        currentSelected: "pane-1234",
        initialSelected: "pane-1234",
        resolvedId: "claude-demo"
      )
    )

    // 首次刷新未命中（currentSelected == nil），二次刷新命中 -> 同步
    XCTAssertTrue(
      Collab.shouldSyncSelectedAfterSecondaryRefresh(
        currentSelected: nil,
        initialSelected: nil,
        resolvedId: "claude-demo"
      )
    )

    // 已经选中目标 ID -> 不重复切换
    XCTAssertFalse(
      Collab.shouldSyncSelectedAfterSecondaryRefresh(
        currentSelected: "claude-demo",
        initialSelected: "claude-demo",
        resolvedId: "claude-demo"
      )
    )

    // 用户已手动切到其他会话 -> 尊重用户选择，不强行抢回
    XCTAssertFalse(
      Collab.shouldSyncSelectedAfterSecondaryRefresh(
        currentSelected: "other-session",
        initialSelected: "pane-1234",
        resolvedId: "claude-demo"
      )
    )

    // resolvedId 为空或 nil -> 不切换
    XCTAssertFalse(
      Collab.shouldSyncSelectedAfterSecondaryRefresh(
        currentSelected: "pane-1234",
        initialSelected: "pane-1234",
        resolvedId: nil
      )
    )
    XCTAssertFalse(
      Collab.shouldSyncSelectedAfterSecondaryRefresh(
        currentSelected: "pane-1234",
        initialSelected: "pane-1234",
        resolvedId: ""
      )
    )
  }

  // MARK: - agy 投递失败提示判定

  func testAgyDeliveryFailureMessageDecision() {
    // 成功且无警告：不提示
    XCTAssertNil(Terminal.agyDeliveryFailureMessage(for: .init(delivered: true, warning: nil)))
    XCTAssertNil(Terminal.agyDeliveryFailureMessage(for: .init(delivered: true, warning: "  \n ")))

    // 成功但带警告：提示该警告
    XCTAssertEqual(
      Terminal.agyDeliveryFailureMessage(for: .init(delivered: true, warning: "  首次发送超时，已重投送达  ")),
      "首次发送超时，已重投送达"
    )

    // 失败带 warning：提示该 warning
    XCTAssertEqual(
      Terminal.agyDeliveryFailureMessage(for: .init(delivered: false, warning: "agy 等待启动日志超时")),
      "agy 等待启动日志超时"
    )

    // 失败无 warning：使用默认文案且不误导为自动化权限问题
    let fallbackFromNil = Terminal.agyDeliveryFailureMessage(for: .init(delivered: false, warning: nil))
    XCTAssertNotNil(fallbackFromNil)
    XCTAssertFalse(fallbackFromNil?.isEmpty ?? true)
    XCTAssertFalse(fallbackFromNil?.contains("自动化") ?? true)

    let fallbackFromBlank = Terminal.agyDeliveryFailureMessage(for: .init(delivered: false, warning: "   "))
    XCTAssertEqual(fallbackFromBlank, fallbackFromNil)

    // 致命错误优先于 warning 展示
    XCTAssertEqual(
      Terminal.agyDeliveryFailureMessage(for: .init(
        delivered: false,
        warning: "普通警告",
        fatalError: "账号不可用：location restricted"
      )),
      "账号不可用：location restricted"
    )
  }
}
