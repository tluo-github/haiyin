import AccountCore
import XCTest
@testable import HaiyinApp

/// T160：「设置 → 权限」停用 AI 工具后，统一入口不再给出该工具；旧 config 没有字段也能解码。
final class DisabledToolsTests: XCTestCase {
  func testAvailableToolsDropsDisabled() {
    let all: Set<String> = ["claude", "codex", "agy"]
    XCTAssertEqual(LaunchPreset.availableTools(installed: all, disabled: []).map(\.id), ["claude", "agy", "codex"])
    XCTAssertEqual(LaunchPreset.availableTools(installed: all, disabled: ["codex"]).map(\.id), ["claude", "agy"])
    XCTAssertEqual(LaunchPreset.availableTools(installed: all, disabled: ["opencode"]).map(\.id), ["claude", "agy", "codex"])
  }

  func testFallbackWhenNothingInstalledStillHonorsDisabled() {
    XCTAssertEqual(LaunchPreset.availableTools(installed: [], disabled: ["codex"]).map(\.id), ["claude", "agy"])
    XCTAssertTrue(LaunchPreset.availableTools(installed: ["claude"], disabled: ["claude"]).isEmpty,
                  "装了的都停用时为空，不能兜底把停用的工具又放回来")
  }

  func testInboxListSkipsDisabledTools() {
    let all: Set<AccountTool> = [.claude, .agy, .codex]
    XCTAssertEqual(InboxAgentRow.listedTools(installed: all, disabled: []), [.claude, .agy, .codex])
    XCTAssertEqual(InboxAgentRow.listedTools(installed: all, disabled: ["codex"]), [.claude, .agy])
    XCTAssertEqual(InboxAgentRow.listedTools(installed: [.codex, .claude], disabled: ["claude"]), [.codex])
  }

  func testOpenCodeDisabledHidesLocalAndAPISources() {
    XCTAssertEqual(ModelSource.available(disabledTools: []), [.cli, .local, .api])
    XCTAssertEqual(ModelSource.available(disabledTools: ["codex"]), [.cli, .local, .api])
    XCTAssertEqual(ModelSource.available(disabledTools: ["opencode"]), [.cli])
  }

  func testOldConfigWithoutFieldDecodes() throws {
    let json = #"{"defaultTool":"codex","multiAgentCollab":true,"workspaces":[]}"#
    let config = try JSONDecoder().decode(HaiyinConfig.self, from: Data(json.utf8))
    XCTAssertEqual(config.disabledTools, [])
    XCTAssertEqual(config.defaultTool, "codex")
    XCTAssertTrue(config.multiAgentCollab)
  }

  func testRoundTripAndToggle() throws {
    var config = HaiyinConfig()
    config.setTool("codex", disabled: true)
    config.setTool("codex", disabled: true)
    config.setTool("agy", disabled: true)
    XCTAssertEqual(config.disabledTools, ["agy", "codex"])
    XCTAssertTrue(config.isToolDisabled("codex"))

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(HaiyinConfig.self, from: data)
    XCTAssertEqual(decoded.disabledTools, ["agy", "codex"])

    config.setTool("codex", disabled: false)
    XCTAssertEqual(config.disabledTools, ["agy"])
    XCTAssertFalse(config.isToolDisabled("codex"))
  }
}
