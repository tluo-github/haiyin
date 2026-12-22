import XCTest
@testable import HaiyinCore

/// T165：`haiyin start` 自动起名不能抢走在线成员（如大脑）的 ID
final class StartMemberIdTests: XCTestCase {
  private func member(_ id: String, role: CollabRole = .none, path: String = "/repo", session: String? = nil) -> MemberRecord {
    var m = MemberRecord(id: id, name: id, tool: .claude, path: path, role: role)
    m.sessionId = session
    return m
  }

  private func pick(_ existing: [MemberRecord], live: Set<String>?, own: String? = nil, role: CollabRole = .none) -> String {
    MemberStore.startMemberId(
      base: "claude-haiyin", tool: .claude, role: role, path: "/repo",
      existing: existing, ownSession: own, livePanes: live
    )
  }

  func testOnlineSameToolRolePathIsNotReused() {
    // 前两个在别的目录 / 角色占用；在线大脑登记成 claude-haiyin-3（无角色、同目录），投产员同目录同角色 → 不能复用 -3
    let existing = [
      member("claude-haiyin", role: .worker),
      member("claude-haiyin-2", path: "/other"),
      member("claude-haiyin-3", session: "PANE-BRAIN"),
    ]
    XCTAssertEqual(pick(existing, live: ["PANE-BRAIN"]), "claude-haiyin-4")
  }

  func testAllOnlineGetsNewSuffix() {
    let existing = [
      member("claude-haiyin", session: "P1"),
      member("claude-haiyin-2", session: "P2"),
    ]
    XCTAssertEqual(pick(existing, live: ["P1", "P2"]), "claude-haiyin-3")
  }

  func testOfflineSameToolRolePathIsReused() {
    let existing = [member("claude-haiyin", session: "OLD-PANE")]
    XCTAssertEqual(pick(existing, live: ["OTHER"]), "claude-haiyin")
  }

  func testRecordWithoutSessionIsReused() {
    XCTAssertEqual(pick([member("claude-haiyin")], live: []), "claude-haiyin")
  }

  func testOwnNewSessionIsReused() {
    // App 已经给新分屏自动登记了同名记录：本次分屏自己的登记可以沿用
    let existing = [member("claude-haiyin", session: "NEW")]
    XCTAssertEqual(pick(existing, live: ["NEW"], own: "NEW"), "claude-haiyin")
  }

  func testUnknownLivePanesTreatsSessionAsOnline() {
    let existing = [member("claude-haiyin", session: "P1")]
    XCTAssertEqual(pick(existing, live: nil), "claude-haiyin-2")
  }

  func testDifferentRoleOrPathNeverReused() {
    let existing = [
      member("claude-haiyin", role: .brain),
      member("claude-haiyin-2", path: "/other"),
    ]
    XCTAssertEqual(pick(existing, live: []), "claude-haiyin-3")
  }
}
