import XCTest
@testable import HaiyinApp

final class SessionOpeningTests: XCTestCase {
  func testBlankOpeningOnlyForCollaborationPresets() {
    let brain = LaunchPreset.defaults.first { $0.role == .brain }
    var worker = LaunchPreset.defaults.first { $0.role == .worker }
    XCTAssertEqual(SessionOpening.prompt("  \n", files: [], preset: brain), "请按 BRAIN.md 开场")
    XCTAssertEqual(SessionOpening.prompt("", files: [], preset: worker), "请按 WORKER.md 开场")
    XCTAssertNil(SessionOpening.prompt("", files: [], preset: nil))
    worker?.name = "会议纪要"
    XCTAssertNil(SessionOpening.prompt("", files: [], preset: worker))
  }

  func testTaskAndAttachmentsTakePrecedence() {
    for preset in LaunchPreset.defaults {
      XCTAssertEqual(SessionOpening.prompt(" 查一下 ", files: [], preset: preset), "查一下")
      XCTAssertEqual(SessionOpening.prompt("", files: ["a b"], preset: preset), "请处理以下文件：\na b")
      XCTAssertEqual(SessionOpening.prompt("检查", files: ["a"], preset: preset), "检查\n\n相关文件：\na")
    }
  }
}
