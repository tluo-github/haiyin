import XCTest
@testable import HaiyinApp
@testable import HaiyinCore

/// T73：会话行任务标签优先使用 members.json 里登记的任务号（member.task），
/// 不被会话提示词里的其他任务号（如 docs/T52-inbox.md）覆盖；未登记时再回退提取。
final class SessionTaskTagTests: XCTestCase {
  @MainActor
  func testRegisteredMemberTaskNotOverriddenBySessionPrompt() {
    let sessionFile = "/tmp/t73-agy-t71.jsonl"
    let now = Date()

    var data = CollabData()
    data.agents = [
      AgentConf(
        id: "agy-t71",
        tool: "agy",
        role: "worker",
        label: "agy · 接手",
        path: "/tmp/non-worktree-haiyin",
        project: "haiyin",
        task: "T71"
      )
    ]
    data.presences = [
      AgentPresence(
        id: "agy-t71",
        name: "agy · 接手",
        tool: .agy,
        role: .worker,
        project: "haiyin",
        task: "T71",
        path: "/tmp/non-worktree-haiyin",
        state: .working,
        sessionFile: sessionFile,
        lastPrompt: "请先读 docs/T52-inbox.md，然后把收件面板接续已有会话做完"
      )
    ]
    data.sessions[sessionFile] = SessionRef(
      tool: "agy",
      id: "conv-t71",
      file: sessionFile,
      prompt: "请先读 docs/T52-inbox.md，然后把收件面板接续已有会话做完",
      started: now,
      modified: now
    )

    let rows = Collab.buildRows(data, config: HaiyinConfig())
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows[0].task, "T71", "members.json 已登记 member.task 时，不得被会话文本里的 T52 覆盖")
  }

  @MainActor
  func testFallbackWhenMemberTaskUnregistered() {
    let now = Date()
    let session = SessionRef(
      tool: "agy",
      id: "conv-1",
      file: "/tmp/conv-1.jsonl",
      prompt: "请先读 docs/T52-inbox.md 再继续",
      started: now,
      modified: now
    )

    // 1) 未登记 member.task，但有登记标题里的任务号（旧版 members.json 兼容）→ 仍不被 T52 覆盖
    let fromTitle = Collab.resolveTask(
      registeredTask: nil,
      registeredTitle: "agy · T71 接手",
      paneTitle: nil,
      isBrain: false,
      isRegistered: true,
      agents: ["agy-t71", "agy · T71 接手"],
      session: session,
      worktreeTask: nil,
      events: []
    )
    XCTAssertEqual(fromTitle.task, "T71")

    // 2) 未登记 member.task 且标题不含任务号，有副本分支任务号 → 优先用副本任务号而非会话文本里的 T52
    let fromWorktree = Collab.resolveTask(
      registeredTask: nil,
      registeredTitle: "agy-t71",
      paneTitle: nil,
      isBrain: false,
      isRegistered: true,
      agents: ["agy-t71"],
      session: session,
      worktreeTask: "T71",
      events: []
    )
    XCTAssertEqual(fromWorktree.task, "T71")

    // 3) 没有任何登记/派活/标题/分支任务号时，回退从会话提示词提取
    let fromPrompt = Collab.resolveTask(
      registeredTask: nil,
      registeredTitle: nil,
      paneTitle: nil,
      isBrain: false,
      isRegistered: false,
      agents: ["pane-1"],
      session: session,
      worktreeTask: nil,
      events: []
    )
    XCTAssertEqual(fromPrompt.task, "T52")

    // 4) 大脑未登记 member.task 时，仍不从会话文本里提取别人的任务号
    let brain = Collab.resolveTask(
      registeredTask: nil,
      registeredTitle: "大脑 · agy",
      paneTitle: nil,
      isBrain: true,
      isRegistered: true,
      agents: ["agy-brain", "大脑 · agy"],
      session: session,
      worktreeTask: nil,
      events: []
    )
    XCTAssertNil(brain.task)
  }
}
