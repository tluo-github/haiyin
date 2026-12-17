import XCTest
@testable import HaiyinApp

final class MemberVisualTests: XCTestCase {
  func testQARoleLabelAndRemovedAssistantRoleFallsBackToNone() {
    let qaConf = AgentConf(id: "qa", tool: "codex", role: "qa", path: "/test")
    let qaRow = AgentRow(id: "qa", conf: qaConf, tool: qaConf.tool, path: qaConf.path, project: "测试", state: .idle)
    XCTAssertFalse(qaRow.isCodexWorker)
    XCTAssertEqual(qaRow.role.rawValue, "qa")
    let role = MemberVisual.collabRole(for: qaRow, multiCollab: true)
    XCTAssertEqual(MemberVisual.roleLabel(role), "验收员")
    XCTAssertEqual(MemberVisual.forAgentRow(qaRow, multiCollab: true).badge, MemberVisual.toolSymbol("codex"))
    XCTAssertEqual(MemberVisual.collabRole(for: qaRow, multiCollab: false), .none)
    XCTAssertNil(MemberVisual.forAgentRow(qaRow, multiCollab: false).badge)

    // 历史成员如果还标着已撤除的 assistant，界面自动按普通会话（none）处理，不露出旧标签
    let legacyConf = AgentConf(id: "assistant", tool: "codex", role: "assistant", path: "/test")
    let legacyRow = AgentRow(id: "assistant", conf: legacyConf, tool: legacyConf.tool, path: legacyConf.path, project: "测试", state: .idle)
    XCTAssertEqual(legacyRow.role, .none)
    XCTAssertEqual(MemberVisual.collabRole(for: legacyRow, multiCollab: true), .none)
    XCTAssertNil(MemberVisual.roleLabel(.none))
  }

  @MainActor
  func testWorkerExcludesReviewersAndLegacyAssistants() {
    let collab = Collab()
    collab.rows = ["qa", "assistant", "brain", "worker"].map { role in
      let conf = AgentConf(id: role, tool: "codex", role: role, path: "/test")
      return AgentRow(id: role, conf: conf, tool: conf.tool, path: conf.path, project: "测试", task: "T55", state: .working)
    }
    XCTAssertEqual(collab.worker(forTask: "T55", project: "测试")?.id, "worker")
    collab.rows[3].task = nil
    collab.data.events = ["worker", "qa", "assistant"].map {
      HaiyinEvent(ts: "", kind: "dispatch", project: "测试", task: "T55", agent: $0)
    }
    XCTAssertEqual(collab.worker(forTask: "T55", project: "测试")?.id, "worker")
    collab.rows.removeLast()
    XCTAssertNil(collab.worker(forTask: "T55", project: "测试"))
  }
}
