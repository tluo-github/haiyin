import AppKit
import HaiyinCore
import XCTest
@testable import HaiyinApp

final class HostedPtyAppTests: XCTestCase {

  // MARK: - 1. 外部终端目标选择与无损附着命令

  func testExternalTerminalTargetPrefersITermAndFallsBackToTerminalApp() {
    XCTAssertEqual(Terminal.externalTerminalTarget(itermInstalled: true), .iterm)
    XCTAssertEqual(Terminal.externalTerminalTarget(itermInstalled: false), .terminalApp)
  }

  func testTerminalAttachCommandQuotesBinaryAndSessionIdSafely() {
    let basic = Terminal.attachCommand(
      sessionId: "pty-a1b2c3d4",
      binaryPath: "/Users/demo/.haiyin/bin/haiyin"
    )
    XCTAssertEqual(basic, "'/Users/demo/.haiyin/bin/haiyin' host attach 'pty-a1b2c3d4'")

    // 含空格与单引号的路径与会话 ID 必须被 shq 安全转义，不能发生命令注入
    let tricky = Terminal.attachCommand(
      sessionId: "pty-id'$(rm -rf /)",
      binaryPath: "/Applications/Haiyin App/Contents/MacOS/haiyin"
    )
    XCTAssertEqual(
      tricky,
      "'/Applications/Haiyin App/Contents/MacOS/haiyin' host attach 'pty-id'\\''$(rm -rf /)'"
    )
  }

  // MARK: - 2. AgentRow.isHostedPty 判定

  private func makeRow(
    id: String = "claude-1",
    tool: String = "claude",
    role: String? = nil,
    paneSessionId: String? = nil,
    state: AgentState = .idle,
    hasSession: Bool = false,
    unrecognized: Bool = false,
    waitingDetail: String? = nil,
    errorDetail: String? = nil
  ) -> AgentRow {
    let conf: AgentConf? = role.map {
      AgentConf(id: id, tool: tool, role: $0, path: "/tmp/demo", project: "demo")
    }
    let pane: ITermPane? = paneSessionId.map {
      ITermPane(
        window: 0,
        tab: 0,
        pane: 0,
        sessionId: $0,
        tty: "/dev/ttys010",
        path: "/tmp/demo",
        name: id
      )
    }
    let session: SessionRef? = hasSession
      ? SessionRef(tool: tool, id: "conv-123", file: "/tmp/demo/session.jsonl")
      : nil
    return AgentRow(
      id: id,
      conf: conf,
      pane: pane,
      session: session,
      tool: tool,
      path: "/tmp/demo",
      project: "demo",
      state: state,
      unrecognized: unrecognized,
      waitingDetail: waitingDetail,
      errorDetail: errorDetail
    )
  }

  func testAgentRowIsHostedPtyMatchesPtyPrefixOnly() {
    let ptyRow = makeRow(paneSessionId: "pty-a1b2c3d4", state: .idle)
    XCTAssertTrue(ptyRow.isHostedPty)

    let itermRow = makeRow(paneSessionId: "w0t1p0:ABCDEF-1234", state: .idle)
    XCTAssertFalse(itermRow.isHostedPty)

    let emptySuffixRow = makeRow(paneSessionId: "pty-", state: .idle)
    XCTAssertFalse(emptySuffixRow.isHostedPty)

    let offlineRow = makeRow(paneSessionId: nil, state: .missing)
    XCTAssertFalse(offlineRow.isHostedPty)
  }

  // MARK: - 3. StatusFooterBar 离线可恢复判定

  func testStatusFooterBarCanComposeOnlineAndOfflineResumable() {
    // 在线且有活跃分屏（含 PTY 和 iTerm2）、非 shell -> 可发
    XCTAssertTrue(StatusFooterBar.canCompose(row: makeRow(tool: "claude", paneSessionId: "pty-1234abcd", state: .idle)))
    XCTAssertTrue(StatusFooterBar.canCompose(row: makeRow(tool: "agy", paneSessionId: "ITerm-1", state: .working)))
    XCTAssertTrue(StatusFooterBar.canCompose(row: makeRow(tool: "codex", role: "worker", paneSessionId: "pty-9999", state: .idle)))

    // 在线但无分屏、或普通 shell -> 不可发
    XCTAssertFalse(StatusFooterBar.canCompose(row: makeRow(tool: "claude", paneSessionId: nil, state: .idle)))
    XCTAssertFalse(StatusFooterBar.canCompose(row: makeRow(tool: "shell", paneSessionId: "pty-shell1", state: .idle)))

    // 离线 + 有历史会话文件 + 非 Codex 工人 -> 可直接输入发送（自动后台恢复）
    XCTAssertTrue(StatusFooterBar.canCompose(row: makeRow(tool: "claude", role: "brain", paneSessionId: nil, state: .missing, hasSession: true)))
    XCTAssertTrue(StatusFooterBar.canCompose(row: makeRow(tool: "agy", role: "worker", paneSessionId: nil, state: .missing, hasSession: true)))
    XCTAssertTrue(StatusFooterBar.canCompose(row: makeRow(tool: "codex", role: "none", paneSessionId: nil, state: .missing, hasSession: true)))
    XCTAssertTrue(StatusFooterBar.canCompose(row: makeRow(tool: "opencode", paneSessionId: nil, state: .missing, hasSession: true)))

    // 离线 + 无历史会话文件 -> 不可发
    XCTAssertFalse(StatusFooterBar.canCompose(row: makeRow(tool: "claude", paneSessionId: nil, state: .missing, hasSession: false)))

    // 离线 + Codex 工人（不走 resume）-> 不可直接离线续发
    XCTAssertFalse(StatusFooterBar.canCompose(row: makeRow(tool: "codex", role: "worker", paneSessionId: nil, state: .missing, hasSession: true)))

    // 离线 + shell -> 不可发
    XCTAssertFalse(StatusFooterBar.canCompose(row: makeRow(tool: "shell", paneSessionId: nil, state: .missing, hasSession: true)))
  }

  // MARK: - 4. PermissionModel.shouldShowAttention 不受 iTerm2 自动化影响

  func testPermissionAttentionExcludesITermAutomation() {
    // 必需权限均正常时返回 false（不因未装/未授 iTerm2 自动化而亮红点）
    XCTAssertFalse(
      PermissionModel.shouldShowAttention(
        recording: .granted,
        notifications: .granted,
        cliLinkNeedsAttention: false,
        activeToolNeedsAttention: false,
        hooksDisabledWithTools: false
      )
    )
    XCTAssertFalse(
      PermissionModel.shouldShowAttention(
        recording: .checking,
        notifications: .unavailable,
        cliLinkNeedsAttention: false,
        activeToolNeedsAttention: false,
        hooksDisabledWithTools: false
      )
    )

    // 任一必选权限或工具接入异常时仍正常亮红点
    XCTAssertTrue(
      PermissionModel.shouldShowAttention(
        recording: .denied,
        notifications: .granted,
        cliLinkNeedsAttention: false,
        activeToolNeedsAttention: false,
        hooksDisabledWithTools: false
      )
    )
    XCTAssertTrue(
      PermissionModel.shouldShowAttention(
        recording: .granted,
        notifications: .request,
        cliLinkNeedsAttention: false,
        activeToolNeedsAttention: false,
        hooksDisabledWithTools: false
      )
    )
    XCTAssertTrue(
      PermissionModel.shouldShowAttention(
        recording: .granted,
        notifications: .granted,
        cliLinkNeedsAttention: true,
        activeToolNeedsAttention: false,
        hooksDisabledWithTools: false
      )
    )
    XCTAssertTrue(
      PermissionModel.shouldShowAttention(
        recording: .granted,
        notifications: .granted,
        cliLinkNeedsAttention: false,
        activeToolNeedsAttention: true,
        hooksDisabledWithTools: false
      )
    )
    XCTAssertTrue(
      PermissionModel.shouldShowAttention(
        recording: .granted,
        notifications: .granted,
        cliLinkNeedsAttention: false,
        activeToolNeedsAttention: false,
        hooksDisabledWithTools: true
      )
    )
  }

  // MARK: - 5. 后台 PTY 恢复时成员记录重绑定

  func testBindResumedSessionUpdatesOriginalMemberAndDeduplicatesRacedAutoRecord() {
    let original = MemberRecord(
      id: "agy2",
      name: "调度大脑",
      tool: .agy,
      sessionId: "OLD-ITERM-ID",
      sessionFile: "/tmp/demo/transcript.jsonl",
      conversationId: "conv-brain-1",
      path: "/tmp/demo",
      project: "demo",
      role: .brain,
      account: "brain@example.com",
      autoNamed: nil
    )
    let racedTemp = MemberRecord(
      id: "agy-demo",
      name: "agy-demo",
      tool: .agy,
      sessionId: "pty-deadbeef",
      path: "/tmp/demo",
      project: "demo",
      role: .none,
      autoNamed: true
    )
    var list = [original, racedTemp]

    let rebound = AgentStore.bindResumedSessionRecord(
      sessionId: "pty-deadbeef",
      memberId: "agy2",
      tool: "agy",
      path: "/tmp/demo",
      project: "demo",
      label: "调度大脑",
      account: "brain@example.com",
      sessionFile: "/tmp/demo/transcript.jsonl",
      conversationId: "conv-brain-1",
      in: &list
    )

    XCTAssertEqual(list.count, 1)
    XCTAssertEqual(rebound?.id, "agy2")
    XCTAssertEqual(rebound?.sessionId, "pty-deadbeef")
    XCTAssertEqual(rebound?.role, .brain)
    XCTAssertEqual(rebound?.account, "brain@example.com")
    XCTAssertNil(rebound?.autoNamed)
  }

  // MARK: - 6. EscapeInterruptPolicy 按 Esc 打断策略边界

  func testEscapeInterruptAllowsWorkingPtyAndITermWithoutModifiers() {
    let ptyWorking = makeRow(tool: "claude", paneSessionId: "pty-a1b2c3d4", state: .working)
    let itermWorking = makeRow(tool: "agy", paneSessionId: "w0t1p0:ABCDEF-1234", state: .working)
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    XCTAssertTrue(EscapeInterruptPolicy.shouldInterrupt(row: ptyWorking, now: now))
    XCTAssertTrue(EscapeInterruptPolicy.shouldInterrupt(row: itermWorking, now: now))
    // 大写锁定不应阻断单按 Esc
    XCTAssertTrue(
      EscapeInterruptPolicy.shouldInterrupt(
        row: ptyWorking,
        modifiers: [.capsLock],
        now: now
      )
    )
  }

  func testEscapeInterruptRejectsNonWorkingStatesShellAndMissingPane() {
    let nonWorkingStates: [AgentState] = [.done, .idle, .waiting, .missing, .error, .unknown]
    for state in nonWorkingStates {
      let row = makeRow(tool: "claude", paneSessionId: "pty-1234", state: state)
      XCTAssertFalse(
        EscapeInterruptPolicy.shouldInterrupt(row: row),
        "状态 \(state) 不应允许 Esc 打断"
      )
    }

    // 普通终端 shell 不允许打断
    let shellRow = makeRow(tool: "shell", paneSessionId: "pty-shell1", state: .working)
    XCTAssertFalse(EscapeInterruptPolicy.shouldInterrupt(row: shellRow))

    // 无分屏或空分屏 ID 不允许打断
    let noPaneRow = makeRow(tool: "claude", paneSessionId: nil, state: .working)
    XCTAssertFalse(EscapeInterruptPolicy.shouldInterrupt(row: noPaneRow))

    let emptyPaneRow = makeRow(tool: "claude", paneSessionId: "", state: .working)
    XCTAssertFalse(EscapeInterruptPolicy.shouldInterrupt(row: emptyPaneRow))
  }

  func testEscapeInterruptRejectsMarkedTextOverlaysAndPreviewPane() {
    let working = makeRow(tool: "codex", paneSessionId: "pty-9999", state: .working)

    // 输入法组字期间拒绝
    XCTAssertFalse(EscapeInterruptPolicy.shouldInterrupt(row: working, hasMarkedText: true))
    // 弹窗 / sheet / 查看器 / 确认框打开时拒绝
    XCTAssertFalse(EscapeInterruptPolicy.shouldInterrupt(row: working, hasModalOverlay: true))
    // 文件预览栏打开时拒绝（优先关闭预览栏）
    XCTAssertFalse(EscapeInterruptPolicy.shouldInterrupt(row: working, hasPreviewPane: true))
  }

  func testEscapeInterruptRejectsModifiersAndNonEscapeKeys() {
    let working = makeRow(tool: "claude", paneSessionId: "pty-1234", state: .working)

    // ⌘ / ⌃ / ⌥ / ⇧ 及组合修饰键 + Esc 全部拒绝
    let disallowed: [NSEvent.ModifierFlags] = [
      .command,
      .control,
      .option,
      .shift,
      [.command, .shift],
      [.control, .option],
    ]
    for mods in disallowed {
      XCTAssertFalse(
        EscapeInterruptPolicy.shouldInterrupt(row: working, modifiers: mods),
        "修饰键 \(mods) + Esc 应拒绝"
      )
    }

    // 非 Esc 键码（例如回车 36、字母 A 0）拒绝
    XCTAssertFalse(EscapeInterruptPolicy.shouldInterrupt(row: working, keyCode: 36))
    XCTAssertFalse(EscapeInterruptPolicy.shouldInterrupt(row: working, keyCode: 0))
  }

  func testEscapeInterruptDebouncesWithin300ms() {
    let working = makeRow(tool: "agy", paneSessionId: "pty-abcd", state: .working)
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    // 首次无历史记录 -> 放行
    XCTAssertTrue(EscapeInterruptPolicy.shouldInterrupt(row: working, lastTriggeredAt: nil, now: t0))

    // 300ms 内连按 -> 拒绝
    XCTAssertFalse(EscapeInterruptPolicy.shouldInterrupt(row: working, lastTriggeredAt: t0, now: t0))
    XCTAssertFalse(
      EscapeInterruptPolicy.shouldInterrupt(
        row: working,
        lastTriggeredAt: t0,
        now: t0.addingTimeInterval(0.15)
      )
    )
    XCTAssertFalse(
      EscapeInterruptPolicy.shouldInterrupt(
        row: working,
        lastTriggeredAt: t0,
        now: t0.addingTimeInterval(0.299)
      )
    )

    // 满 300ms 及超过 300ms -> 放行
    XCTAssertTrue(
      EscapeInterruptPolicy.shouldInterrupt(
        row: working,
        lastTriggeredAt: t0,
        now: t0.addingTimeInterval(0.300)
      )
    )
    XCTAssertTrue(
      EscapeInterruptPolicy.shouldInterrupt(
        row: working,
        lastTriggeredAt: t0,
        now: t0.addingTimeInterval(0.45)
      )
    )
  }

  @MainActor
  func testComposerNSTextViewCancelOperationHonorsMarkedTextAndCallback() {
    let tv = ComposerNSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
    var escapeCount = 0
    tv.onEscape = {
      escapeCount += 1
      return true
    }

    // 无组字时触发 onEscape 回调
    XCTAssertFalse(tv.hasMarkedText())
    tv.cancelOperation(nil)
    XCTAssertEqual(escapeCount, 1)

    // 模拟输入法组字中：不触发 onEscape，交还 super 处理
    tv.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    XCTAssertTrue(tv.hasMarkedText())
    tv.cancelOperation(nil)
    XCTAssertEqual(escapeCount, 1)
  }

  // MARK: - 7. T231：AttachLaunchCoalescer 防连点与已有 iTerm2 附着分屏聚焦复用

  func testAttachLaunchCoalescerConcurrencyCooldownAndSessionIsolation() {
    var coalescer = Terminal.AttachLaunchCoalescer(launchCooldown: 2.0)

    // 空白 sessionId 拒绝
    XCTAssertFalse(coalescer.begin(sessionId: "   ", now: 10.0))

    // 1. 并发拦截（in-flight 期间同 sessionId 均被挡掉）
    XCTAssertTrue(coalescer.begin(sessionId: "pty-aaa", now: 10.0))
    XCTAssertFalse(coalescer.begin(sessionId: "pty-aaa", now: 10.05))
    XCTAssertFalse(coalescer.begin(sessionId: "pty-aaa", now: 10.20))

    // 不同 sessionId 互不干扰
    XCTAssertTrue(coalescer.begin(sessionId: "pty-bbb", now: 10.10))
    XCTAssertFalse(coalescer.begin(sessionId: "pty-bbb", now: 10.12))

    // 2. 新建标签后进入 2.0 秒冷却期，冷却期内拦截，满冷却期放行
    coalescer.finish(sessionId: "pty-aaa", outcome: .openedNewTab, now: 10.5)
    XCTAssertFalse(coalescer.begin(sessionId: "pty-aaa", now: 10.5))
    XCTAssertFalse(coalescer.begin(sessionId: "pty-aaa", now: 11.8))
    XCTAssertFalse(coalescer.begin(sessionId: "pty-aaa", now: 12.499))
    XCTAssertTrue(coalescer.begin(sessionId: "pty-aaa", now: 12.5))

    // 3. 命中已有标签页并聚焦不加冷却，用户切回海印再点可立刻再次聚焦
    coalescer.finish(sessionId: "pty-aaa", outcome: .focusedExisting, now: 13.0)
    XCTAssertTrue(coalescer.begin(sessionId: "pty-aaa", now: 13.0))
    coalescer.finish(sessionId: "pty-aaa", outcome: .focusedExisting, now: 13.05)
    XCTAssertTrue(coalescer.begin(sessionId: "pty-aaa", now: 13.06))
    coalescer.finish(sessionId: "pty-aaa", outcome: .focusedExisting, now: 13.10)

    // 4. 失败时不加冷却，允许用户立即重试
    coalescer.finish(sessionId: "pty-bbb", outcome: .failed, now: 10.30)
    XCTAssertTrue(coalescer.begin(sessionId: "pty-bbb", now: 10.30))
    coalescer.finish(sessionId: "pty-bbb", outcome: .openedNewTab, now: 10.40)
    XCTAssertFalse(coalescer.begin(sessionId: "pty-bbb", now: 11.0))
    XCTAssertTrue(coalescer.begin(sessionId: "pty-bbb", now: 12.40))
  }

  func testPerformAttachInExternalTerminalFocusesExistingAndPreventsDuplicateTabs() {
    var coalescer = Terminal.AttachLaunchCoalescer(launchCooldown: 2.0)
    var now: TimeInterval = 100.0
    var existingPaneId: String? = nil
    var focusResult: Terminal.FocusExistingResult = .focused
    var focusedIds: [String] = []
    var openedTabs: [(Terminal.ExternalTerminalKind, String, String, String?)] = []

    func invoke(
      sessionId: String = "pty-dup001",
      target: Terminal.ExternalTerminalKind = .iterm
    ) -> Terminal.AttachExecutionOutcome {
      Terminal.performAttachInExternalTerminal(
        sessionId: sessionId,
        title: "测试会话",
        in: "/tmp",
        target: target,
        begin: { coalescer.begin(sessionId: $0, now: now) },
        finish: { coalescer.finish(sessionId: $0, outcome: $1, now: now) },
        findExistingITermPane: { _ in existingPaneId },
        focusITermPane: { paneId in
          focusedIds.append(paneId)
          return focusResult
        },
        openNewTab: { kind, command, dir, title in
          openedTabs.append((kind, command, dir, title))
          return true
        }
      )
    }

    // 1. 首次未找到已有附着标签 -> 新建 1 个 iTerm2 标签页
    XCTAssertEqual(invoke(), .openedNewTab(.iterm))
    XCTAssertEqual(openedTabs.count, 1)
    XCTAssertEqual(openedTabs[0].0, .iterm)
    XCTAssertTrue(openedTabs[0].1.contains("host attach 'pty-dup001'"))
    XCTAssertTrue(focusedIds.isEmpty)

    // 2. 新建后冷却期内连点 2 次 -> 全部跳过，不重复新建标签页
    now = 100.4
    XCTAssertEqual(invoke(), .skipped)
    now = 101.2
    XCTAssertEqual(invoke(), .skipped)
    XCTAssertEqual(openedTabs.count, 1)

    // 3. 冷却期过后，新标签页里的 haiyin host attach 已就绪 -> 聚焦复用，不新建标签页
    now = 102.5
    existingPaneId = "ITERM-LIVE-001"
    XCTAssertEqual(invoke(), .focusedExisting("ITERM-LIVE-001"))
    XCTAssertEqual(focusedIds, ["ITERM-LIVE-001"])
    XCTAssertEqual(openedTabs.count, 1)

    // 4. 聚焦后不加冷却，用户切回海印马上再点仍能立刻聚焦同一个标签页
    now = 102.6
    XCTAssertEqual(invoke(), .focusedExisting("ITERM-LIVE-001"))
    XCTAssertEqual(focusedIds, ["ITERM-LIVE-001", "ITERM-LIVE-001"])
    XCTAssertEqual(openedTabs.count, 1)

    // 5. 竞态回退：查到旧分屏但聚焦瞬间它已被关闭（targetGone）-> 自动回退新建标签页
    now = 105.0
    focusResult = .targetGone
    XCTAssertEqual(invoke(), .openedNewTab(.iterm))
    XCTAssertEqual(openedTabs.count, 2)

    // 6. 聚焦遇到权限等非离线错误（failed）-> 不新建标签页，也不加冷却
    now = 108.0
    focusResult = .failed
    XCTAssertEqual(invoke(), .failed)
    XCTAssertEqual(openedTabs.count, 2)
    focusResult = .focused
    XCTAssertEqual(invoke(), .focusedExisting("ITERM-LIVE-001"))

    // 7. Terminal.app 降级路径 -> 不做 iTerm2 聚焦复用，直接走 Terminal.app 并受同会话冷却保护
    now = 110.0
    XCTAssertEqual(invoke(sessionId: "pty-termapp", target: .terminalApp), .openedNewTab(.terminalApp))
    XCTAssertEqual(openedTabs.last?.0, .terminalApp)
    now = 110.5
    XCTAssertEqual(invoke(sessionId: "pty-termapp", target: .terminalApp), .skipped)
  }

  // MARK: - 8. T236：单会话页顶栏极简策略（SessionHeaderPolicy）

  func testSessionHeaderPolicyRolePillVisibility() {
    // 开启多智能体协作：仅大脑/工人等非普通角色显示胶囊，普通会话隐藏
    XCTAssertFalse(SessionHeaderPolicy.shouldShowRolePill(multiCollab: true, role: .none))
    XCTAssertTrue(SessionHeaderPolicy.shouldShowRolePill(multiCollab: true, role: .brain))
    XCTAssertTrue(SessionHeaderPolicy.shouldShowRolePill(multiCollab: true, role: .worker))
    XCTAssertTrue(SessionHeaderPolicy.shouldShowRolePill(multiCollab: true, role: CollabRole("reviewer")))

    // 关闭多智能体协作：一律隐藏角色胶囊
    XCTAssertFalse(SessionHeaderPolicy.shouldShowRolePill(multiCollab: false, role: .none))
    XCTAssertFalse(SessionHeaderPolicy.shouldShowRolePill(multiCollab: false, role: .brain))
    XCTAssertFalse(SessionHeaderPolicy.shouldShowRolePill(multiCollab: false, role: .worker))
  }

  func testSessionHeaderPolicyInterruptButtonAndWorkingRingVisibility() {
    let workingPty = makeRow(tool: "claude", paneSessionId: "pty-work1", state: .working)
    XCTAssertTrue(SessionHeaderPolicy.shouldShowInterruptButton(row: workingPty, interruptFeedbackActive: false))
    XCTAssertTrue(SessionHeaderPolicy.shouldShowWorkingRing(row: workingPty))

    // 空闲 / 完成 / 等待 / 报错 / 未知 / 离线均隐藏打断按钮与运行中小转圈
    let hiddenStates: [AgentState] = [.idle, .done, .waiting, .error, .unknown, .missing]
    for state in hiddenStates {
      let row = makeRow(tool: "agy", paneSessionId: state == .missing ? nil : "pty-1", state: state)
      XCTAssertFalse(
        SessionHeaderPolicy.shouldShowInterruptButton(row: row, interruptFeedbackActive: false),
        "状态 \(state) 不应显示打断按钮"
      )
      XCTAssertFalse(
        SessionHeaderPolicy.shouldShowWorkingRing(row: row),
        "状态 \(state) 不应显示运行中小转圈"
      )
    }

    // 刚发送打断的反馈态短暂保留打断按钮，即使状态已切换
    let doneRow = makeRow(tool: "claude", paneSessionId: "pty-done", state: .done)
    XCTAssertTrue(SessionHeaderPolicy.shouldShowInterruptButton(row: doneRow, interruptFeedbackActive: true))

    // 普通终端 shell 即使处于 working 也不显示打断按钮与小转圈
    let shellRow = makeRow(tool: "shell", paneSessionId: "pty-shell", state: .working)
    XCTAssertFalse(SessionHeaderPolicy.shouldShowInterruptButton(row: shellRow, interruptFeedbackActive: false))
    XCTAssertFalse(SessionHeaderPolicy.shouldShowWorkingRing(row: shellRow))

    // 无活跃分屏时不显示打断按钮
    let detachedWorking = makeRow(tool: "codex", paneSessionId: nil, state: .working)
    XCTAssertFalse(SessionHeaderPolicy.shouldShowInterruptButton(row: detachedWorking, interruptFeedbackActive: false))
  }

  // MARK: - 9. T236：输入框下方底栏左侧极简策略（StatusFooterBar.leftStatus）

  func testStatusFooterBarLeftStatusHidesEngineeringStatesAndShowsWaitingOrError() {
    // idle（含未接入 hooks）、done、working、unknown、missing 全部静默返回 nil
    let silentRows: [AgentRow] = [
      makeRow(paneSessionId: "pty-1", state: .idle, unrecognized: false),
      makeRow(paneSessionId: "pty-1", state: .idle, unrecognized: true),
      makeRow(paneSessionId: "pty-1", state: .done),
      makeRow(paneSessionId: "pty-1", state: .working),
      makeRow(paneSessionId: "pty-1", state: .unknown),
      makeRow(paneSessionId: nil, state: .missing, hasSession: true),
    ]
    for row in silentRows {
      XCTAssertNil(
        StatusFooterBar.leftStatus(for: row, hasActiveQuestion: false),
        "状态 \(row.state)(unrecognized=\(row.unrecognized)) 底栏左侧应为空"
      )
    }

    // waiting（等你批准）
    let waitingApprove = makeRow(
      paneSessionId: "pty-wait",
      state: .waiting,
      waitingDetail: "请求执行 rm -rf build"
    )
    XCTAssertEqual(
      StatusFooterBar.leftStatus(for: waitingApprove, hasActiveQuestion: false),
      StatusFooterBar.FooterLeftStatus(
        kind: .waiting,
        label: "等你批准",
        detail: "请求执行 rm -rf build",
        showTerminalAction: true
      )
    )

    // waiting（等你回答 + 无分屏）
    let waitingQuestion = makeRow(paneSessionId: nil, state: .waiting, waitingDetail: "   ")
    XCTAssertEqual(
      StatusFooterBar.leftStatus(for: waitingQuestion, hasActiveQuestion: true),
      StatusFooterBar.FooterLeftStatus(
        kind: .waiting,
        label: "等你回答",
        detail: nil,
        showTerminalAction: false
      )
    )

    // error（带自定义 errorDetail + 在线分屏）
    let errorWithDetail = makeRow(
      paneSessionId: "pty-err",
      state: .error,
      errorDetail: "额度已耗尽"
    )
    XCTAssertEqual(
      StatusFooterBar.leftStatus(for: errorWithDetail, hasActiveQuestion: false),
      StatusFooterBar.FooterLeftStatus(
        kind: .error,
        label: "额度已耗尽",
        detail: nil,
        showTerminalAction: true
      )
    )

    // error（无 errorDetail + 无分屏：回退默认文案并给简短引导）
    let errorFallback = makeRow(paneSessionId: nil, state: .error, errorDetail: nil)
    XCTAssertEqual(
      StatusFooterBar.leftStatus(for: errorFallback, hasActiveQuestion: false),
      StatusFooterBar.FooterLeftStatus(
        kind: .error,
        label: "运行出错",
        detail: "切回终端查看报错，或重发消息恢复",
        showTerminalAction: false
      )
    )
  }

  // MARK: - 10. T236：对话区空态温和文案（ChatView.emptyStateText）

  func testChatViewEmptyStateTextUsesGentleCopyForOnlineAndMissingOnlyWhenOfflineWithoutFile() {
    // 在线新会话尚无记录文件 -> 温和引导
    let onlineNew = makeRow(paneSessionId: "pty-new", state: .idle, hasSession: false)
    XCTAssertEqual(ChatView.emptyStateText(for: onlineNew), "对话内容会显示在这里。")

    // 在线且已有记录文件（内容为空）-> 温和引导
    let onlineEmptyFile = makeRow(paneSessionId: "pty-open", state: .idle, hasSession: true)
    XCTAssertEqual(ChatView.emptyStateText(for: onlineEmptyFile), "对话内容会显示在这里。")

    // 离线但有记录文件 -> 温和引导
    let offlineWithFile = makeRow(paneSessionId: nil, state: .missing, hasSession: true)
    XCTAssertEqual(ChatView.emptyStateText(for: offlineWithFile), "对话内容会显示在这里。")

    // 离线且无记录文件 -> 明确提示找不到记录文件
    let offlineNoFile = makeRow(paneSessionId: nil, state: .missing, hasSession: false)
    XCTAssertEqual(ChatView.emptyStateText(for: offlineNoFile), "没找到这个会话的记录文件")
  }
}
