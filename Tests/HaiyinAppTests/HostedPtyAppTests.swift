import HaiyinCore
import XCTest
@testable import HaiyinApp

final class HostedPtyAppTests: XCTestCase {

  // MARK: - 1. 外部终端目标选择

  func testExternalTerminalTargetPrefersITermAndFallsBackToTerminalApp() {
    XCTAssertEqual(Terminal.externalTerminalTarget(itermInstalled: true), .iterm)
    XCTAssertEqual(Terminal.externalTerminalTarget(itermInstalled: false), .terminalApp)
  }

  // MARK: - 2. AgentRow.isHostedPty 判定

  private func makeRow(
    id: String = "claude-1",
    tool: String = "claude",
    role: String? = nil,
    paneSessionId: String? = nil,
    state: AgentState = .idle,
    hasSession: Bool = false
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
      state: state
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
}
