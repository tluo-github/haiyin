import Foundation
import XCTest
@testable import HaiyinCore

final class QuickPresenceSnapshotTests: XCTestCase {
  func testQuickPresenceMergesMembersHooksAndLiveProcesses() {
    let now = Date()
    let members = [
      MemberRecord(
        id: "claude-brain",
        name: "海印大脑",
        tool: .claude,
        sessionId: "PANE-ONLINE-1",
        sessionFile: "/tmp/fake/brain.jsonl",
        conversationId: "conv-brain",
        path: "/tmp/proj/haiyin",
        project: "haiyin",
        role: .brain
      ),
      MemberRecord(
        id: "codex-offline",
        name: "离线工人",
        tool: .codex,
        sessionId: "PANE-OLD-9",
        sessionFile: "/tmp/fake/offline.jsonl",
        conversationId: "conv-off",
        path: "/tmp/proj/haiyin",
        project: "haiyin",
        role: .worker
      ),
      MemberRecord(
        id: "agy-auto-dead",
        name: "agy-auto-dead",
        tool: .agy,
        sessionId: "PANE-AUTO-DEAD",
        path: "/tmp/proj/haiyin",
        project: "haiyin",
        role: .none,
        autoNamed: true
      ),
    ]

    let hooks = [
      HookStateRecord(
        tool: .claude,
        sessionId: "conv-brain-new",
        transcriptPath: "/tmp/fake/brain-new.jsonl",
        paneId: "PANE-ONLINE-1",
        event: "PreToolUse",
        state: .working,
        detail: "正在编辑代码",
        updatedAt: HaiyinTime.nowISO(),
        updatedAtEpoch: now.timeIntervalSince1970
      ),
      HookStateRecord(
        tool: .agy,
        sessionId: "conv-unreg",
        transcriptPath: "/tmp/fake/unreg.jsonl",
        paneId: "PANE-UNREG-2",
        event: "Notification",
        state: .waiting,
        waitingDetail: "等待确认",
        updatedAt: HaiyinTime.nowISO(),
        updatedAtEpoch: now.timeIntervalSince1970
      ),
    ]

    let liveProcs: [String: RunningProcess] = [
      "PANE-ONLINE-1": RunningProcess(
        pid: 999_001,
        ppid: 1,
        ttyDev: 1,
        executablePath: "/usr/local/bin/claude",
        commandLine: "claude",
        cwd: "/tmp/proj/haiyin",
        tool: .claude,
        itermSessionId: "PANE-ONLINE-1"
      ),
      "PANE-UNREG-2": RunningProcess(
        pid: 999_002,
        ppid: 1,
        ttyDev: 2,
        executablePath: "/usr/local/bin/agy",
        commandLine: "agy",
        cwd: "/tmp/proj/other",
        tool: .agy,
        itermSessionId: "PANE-UNREG-2"
      ),
    ]

    let presences = HaiyinCoordinator.quickPresenceSnapshot(
      includeOfflineMembers: true,
      members: members,
      hookRecords: hooks,
      liveProcesses: liveProcs
    )

    // 已下线的自动登记成员不应作为离线项冒出
    XCTAssertNil(presences.first { $0.id == "agy-auto-dead" })

    // 在线登记成员应合并 hook 最新状态与会话文件
    let brain = presences.first { $0.id == "claude-brain" }
    XCTAssertNotNil(brain)
    XCTAssertEqual(brain?.state, SessionState.working)
    XCTAssertEqual(brain?.sessionFile, "/tmp/fake/brain-new.jsonl")
    XCTAssertEqual(brain?.waitingDetail, "正在编辑代码")
    XCTAssertEqual(brain?.pid, 999_001)
    XCTAssertNil(brain?.pane)

    // 离线手工登记成员保留离线态和旧会话文件
    let offline = presences.first { $0.id == "codex-offline" }
    XCTAssertNotNil(offline)
    XCTAssertEqual(offline?.state, SessionState.off)
    XCTAssertEqual(offline?.sessionFile, "/tmp/fake/offline.jsonl")

    // 未登记在线 AI 进程也能在首屏直接显示并带 hook 状态
    let unreg = presences.first { $0.id == "pane-pane-unr" }
    XCTAssertNotNil(unreg)
    XCTAssertEqual(unreg?.state, SessionState.waiting)
    XCTAssertEqual(unreg?.waitingDetail, "等待确认")
    XCTAssertEqual(unreg?.tool, AITool.agy)
  }

  func testResolveMainRepoUsesCommondirFileWithoutGitSubprocess() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("haiyin-wt-test-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }

    let mainRepo = root.appendingPathComponent("demo-repo")
    let wtGitDir = mainRepo.appendingPathComponent(".git/worktrees/T91-agy")
    let linkedWt = root.appendingPathComponent("worktrees/demo-repo/T91-agy")

    try fm.createDirectory(at: wtGitDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: linkedWt, withIntermediateDirectories: true)

    try "../..\n".write(to: wtGitDir.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
    try "ref: refs/heads/agy/T91\n".write(to: wtGitDir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
    try "gitdir: \(wtGitDir.path)\n".write(to: linkedWt.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

    let loc = WorktreeManager.resolveMainRepo(for: linkedWt.path)
    XCTAssertNotNil(loc)
    XCTAssertEqual(loc?.isLinkedWorktree, true)
    XCTAssertEqual(WorktreeManager.normalize(loc?.mainRoot ?? ""), WorktreeManager.normalize(mainRepo.path))
    XCTAssertEqual(loc?.project, "demo-repo")
    XCTAssertEqual(loc?.branch, "agy/T91")
    XCTAssertEqual(loc?.task, "T91")
  }
}
