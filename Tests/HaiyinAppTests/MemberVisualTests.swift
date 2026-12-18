import XCTest
@testable import HaiyinApp

final class MemberVisualTests: XCTestCase {
  func testRoleLabelsAndCustomDynamicRole() {
    let qaConf = AgentConf(id: "qa", tool: "codex", role: "qa", path: "/test")
    let qaRow = AgentRow(id: "qa", conf: qaConf, tool: qaConf.tool, path: qaConf.path, project: "测试", state: .idle)
    XCTAssertFalse(qaRow.isCodexWorker)
    XCTAssertEqual(qaRow.role.rawValue, "qa")
    let role = MemberVisual.collabRole(for: qaRow, multiCollab: true)
    XCTAssertEqual(MemberVisual.roleLabel(role), "验收员")
    XCTAssertEqual(MemberVisual.forAgentRow(qaRow, multiCollab: true).badge, MemberVisual.toolSymbol("codex"))
    XCTAssertEqual(MemberVisual.collabRole(for: qaRow, multiCollab: false), .none)
    XCTAssertNil(MemberVisual.forAgentRow(qaRow, multiCollab: false).badge)

    let customConf = AgentConf(id: "designer", tool: "codex", role: "designer", path: "/test")
    let customRow = AgentRow(id: "designer", conf: customConf, tool: customConf.tool, path: customConf.path, project: "测试", state: .idle)
    XCTAssertEqual(customRow.role.rawValue, "designer")
    XCTAssertEqual(MemberVisual.collabRole(for: customRow, multiCollab: true).rawValue, "designer")
    XCTAssertEqual(MemberVisual.collabRole(for: customRow, multiCollab: false), .none)

    let emptyConf = AgentConf(id: "empty", tool: "codex", role: "", path: "/test")
    let emptyRow = AgentRow(id: "empty", conf: emptyConf, tool: emptyConf.tool, path: emptyConf.path, project: "测试", state: .idle)
    XCTAssertEqual(MemberVisual.collabRole(for: emptyRow, multiCollab: true), .none)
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
