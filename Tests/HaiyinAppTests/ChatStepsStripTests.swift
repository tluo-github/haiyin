import HaiyinCore
import XCTest
@testable import HaiyinApp

/// T168：会话页底栏上方步骤条的显示条件与当前步骤标题
final class ChatStepsStripTests: XCTestCase {
  private func plan(_ items: [(String, AgentStepStatus)]) -> AgentStepPlan {
    AgentStepPlan(steps: items.map { AgentStep(title: $0.0, status: $0.1) })
  }

  func testShouldShow() {
    XCTAssertFalse(ChatStepsStrip.shouldShow(nil))
    XCTAssertFalse(ChatStepsStrip.shouldShow(plan([])))
    XCTAssertTrue(ChatStepsStrip.shouldShow(plan([("a", .done), ("b", .inProgress), ("c", .pending)])))
    XCTAssertTrue(ChatStepsStrip.shouldShow(plan([("a", .pending)])))
    XCTAssertTrue(ChatStepsStrip.shouldShow(plan([("a", .done), ("b", .failed)])))
    XCTAssertFalse(ChatStepsStrip.shouldShow(plan([("a", .done), ("b", .done)])))
    // skipped 也计入已完成
    XCTAssertFalse(ChatStepsStrip.shouldShow(plan([("a", .done), ("b", .skipped)])))
  }

  func testHeadlinePrefersInProgress() {
    let p = plan([("a", .done), ("b", .pending), ("c", .inProgress), ("d", .inProgress)])
    XCTAssertEqual(ChatStepsStrip.headline(p), "c")
  }

  func testHeadlineFallsBackToFirstPending() {
    let p = plan([("a", .done), ("b", .skipped), ("c", .pending), ("d", .pending)])
    XCTAssertEqual(ChatStepsStrip.headline(p), "c")
  }

  func testHeadlineEmptyOrAllDone() {
    XCTAssertNil(ChatStepsStrip.headline(plan([])))
    XCTAssertNil(ChatStepsStrip.headline(plan([("a", .done)])))
  }
}
