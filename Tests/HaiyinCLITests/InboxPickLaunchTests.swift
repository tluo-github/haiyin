import Foundation
import HaiyinCore
import XCTest
@testable import haiyin

/// T158：收件面板选本地模型时，`_inbox-pick` 的 `--model` 一路传到 `HaiyinCLI.launch`（dryRun，不开 iTerm）。
final class InboxPickLaunchTests: XCTestCase {
  func testOpenCodeModelReachesLaunchCommand() throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("haiyin-t158-\(UUID().uuidString)")
    let workspace = tempHome.appendingPathComponent("材料")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    let savedBase = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    setenv("HAIYIN_BASE_DIR", tempHome.appendingPathComponent(".haiyin").path, 1)
    defer {
      if let savedBase { setenv("HAIYIN_BASE_DIR", savedBase, 1) } else { unsetenv("HAIYIN_BASE_DIR") }
      try? FileManager.default.removeItem(at: tempHome)
    }

    let pick = try InboxPickArgs([UUID().uuidString, "", "--agent", "opencode", "--model", "lmstudio:qwen3-8b"])
    let tool = try XCTUnwrap(pick.agent.flatMap(AITool.init(rawValue:)))
    XCTAssertEqual(tool, .opencode)
    let values = InboxPickArgs.launchValues(member: "opencode-inbox-test", title: "微信·测试群", account: pick.account, model: pick.model)
    let result = try HaiyinCLI.launch(tool: tool, projectArg: workspace.path, role: .none, values: values,
                                      openingTask: "处理材料", dryRun: true, inboxTimeout: { 10 })
    XCTAssertEqual(result.tool, "opencode")
    XCTAssertEqual(result.model, "lmstudio:qwen3-8b")
    XCTAssertEqual(result.id, "opencode-inbox-test")
    // 本地模型由 `haiyin opencode` 的 `model lmstudio <id>` 子命令承载
    XCTAssertTrue(result.command.contains("model lmstudio 'qwen3-8b'"), result.command)

    // API 模型由 `model api <供应商/模型>` 承载
    let api = try InboxPickArgs([UUID().uuidString, "", "--agent", "opencode", "--model", "openai/gpt-test"])
    let apiResult = try HaiyinCLI.launch(
      tool: .opencode, projectArg: workspace.path, role: .none,
      values: InboxPickArgs.launchValues(member: "opencode-inbox-api", title: "微信·测试群", account: api.account, model: api.model),
      openingTask: "处理材料", dryRun: true, inboxTimeout: { 10 })
    XCTAssertEqual(apiResult.model, "openai/gpt-test")
    XCTAssertTrue(apiResult.command.contains("model api 'openai/gpt-test'"), apiResult.command)
  }
}
