import XCTest
@testable import HaiyinCore

final class MessageSenderTests: XCTestCase {
  private func worker(_ id: String, path: String = "/tmp/project", session: String? = nil,
                      online: Bool = true) -> AgentPresence {
    let pane = ITermPane(window: 1, tab: 2, pane: 1, sessionId: id, tty: "", path: path, name: "")
    return AgentPresence(id: id, name: "工人 \(id)", tool: .codex, role: .worker,
                         path: path, pane: online ? pane : nil, state: online ? .working : .off,
                         conversationId: session)
  }

  private func sender(_ members: [AgentPresence], _ env: [String: String],
                      cwd: String = "/tmp/project", from: String? = nil) throws -> String {
    try HaiyinCoordinator.messageSender(explicitFrom: from, presences: members,
                                      environment: env, cwd: cwd).name
  }

  func testReportFromShotsDirectoryWithoutPane() throws {
    let member = worker("T62e", session: "thread")
    XCTAssertEqual(try sender([member], ["CODEX_THREAD_ID": "thread"], cwd: "/tmp/shots/T62"), member.name)
  }

  func testMainDirectoryWithoutWorktreeOrPane() throws {
    let root = "/tmp/deployment-skill-\(UUID().uuidString)"
    let fm = FileManager.default
    try fm.createDirectory(atPath: root + "/.git", withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: root) }
    let member = worker("T64", path: "/private" + root)
    let members = [member, worker("old", path: root, online: false)]
    XCTAssertEqual(try sender(members, ["CODEX_SESSION_ID": "new"], cwd: root), member.name)
    XCTAssertEqual(try sender(members, ["CODEX_SESSION_ID": "new"], cwd: root + "/.git"), member.name)
  }

  func testSessionOverridesInheritedPaneAndSharedDirectory() throws {
    let members = [worker("old", session: "a"), worker("new", session: "b")]
    let env = ["ITERM_SESSION_ID": "w0t1p0:old", "CODEX_SESSION_ID": "b"]
    XCTAssertEqual(try sender(members, env), "工人 new")
    XCTAssertEqual(try sender(members, env, from: "old"), "工人 old")
  }

  func testAmbiguousOrMissingCodexRefusesToWriteAsUser() {
    let env = ["CODEX_THREAD_ID": "new"]
    XCTAssertThrowsError(try sender([worker("a"), worker("b")], env))
    XCTAssertThrowsError(try sender([], env))
    XCTAssertThrowsError(try sender([worker("other", session: "different")], env))
  }

  func testPaneAndHumanWithoutCodexVariables() throws {
    let members = [worker("a"), worker("b")]
    XCTAssertEqual(try sender(members, ["ITERM_SESSION_ID": "w0t7p0:b"]), "工人 b")
    XCTAssertEqual(try sender(members, [:]), "user")
  }
}
