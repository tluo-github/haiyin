import XCTest
@testable import HaiyinCore

final class InboxRoutingTests: XCTestCase {
  private let brain = AgentPresence(id: "brain", name: "大脑", tool: .claude, role: .brain, path: "/", state: .idle)

  func testWatchMatchesOnlyItsRecipient() {
    let args = ["/Applications/海印.app/Contents/MacOS/haiyin", "watch", "--interval", "45",
                "--agents", "worker", "--inbox", "brain", "--json"]
    let other = AgentPresence(id: "brain2", name: "另一个大脑", tool: .claude, role: .brain, path: "/", state: .idle)
    let active = Set([args].compactMap(ProcessScanner.watchedInbox))
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([brain, other], typeToBrain: false) { active }, ["大脑"])
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([brain], typeToBrain: false) { ["大脑"] }, ["大脑"])
  }

  func testMissingOrUnrelatedWatchUsesTyping() {
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([brain], typeToBrain: false) { [] }, [])
    let commands = [
      ["haiyin", "watch", "--agents", "brain"],
      ["haiyin", "watch", "--inbox", "brain2"],
      ["haiyin", "say", "watch", "--inbox", "brain"],
      ["haiyin", "watch", "--", "--inbox", "brain"],
      ["haiyin", "watch", "--inbox"],
    ]
    let active = Set(commands.compactMap(ProcessScanner.watchedInbox))
    XCTAssertEqual(active, ["brain2"])
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([brain], typeToBrain: false) { active }, [])
  }

  /// T181：工人挂着监听（ID 或显示名）也只写 MQ；大脑专用的 role: / brain: 目标不带上工人
  func testWatchingWorkerUsesInbox() {
    let worker = AgentPresence(id: "claude-t1", name: "工人一", tool: .claude, role: .worker, project: "haiyin", path: "/", state: .idle)
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([worker], typeToBrain: false) { ["claude-t1"] }, ["工人一"])
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([worker], typeToBrain: false) { ["工人一"] }, ["工人一"])
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([brain, worker], typeToBrain: false) { ["claude-t1"] }, ["工人一"])
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([worker], typeToBrain: false) { [] }, [])
    XCTAssertEqual(
      HaiyinCoordinator.inboxTargets([worker], typeToBrain: false) { ["claude-t2", "role:brain", "role:worker", "brain:haiyin"] }, []
    )
  }

  func testForcedTypingAndNoTargetsSkipScan() {
    var worker = brain
    worker.role = .worker
    func unexpectedScan() -> Set<String> {
      XCTFail("强制打字和没有收件人时都不需要查进程")
      return ["brain"]
    }
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([brain], typeToBrain: true, watched: unexpectedScan), [])
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([worker], typeToBrain: true, watched: unexpectedScan), [])
    XCTAssertEqual(HaiyinCoordinator.inboxTargets([], typeToBrain: false, watched: unexpectedScan), [])
  }
}
