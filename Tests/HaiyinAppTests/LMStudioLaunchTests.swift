import AccountCore
import XCTest
@testable import HaiyinApp

final class LMStudioLaunchTests: XCTestCase {
  func testOpenCodeLMStudioPromptLaunchCommand() {
    let cfg = LMStudioConfig(enabled: true, baseURL: "http://127.0.0.1:1234", defaultModel: "qwen/qwen4-35b-a3b")
    let cmd = Clix.promptLaunchCommand(
      tool: "opencode",
      account: nil,
      prompt: "写一个单测",
      preset: nil,
      directory: nil,
      model: "lmstudio:qwen/qwen4-35b-a3b",
      lmContext: 65536,
      lmStudioConfig: cfg
    )
    XCTAssertTrue(cmd.contains("account model lmstudio 'qwen/qwen4-35b-a3b' 65536"))
    XCTAssertTrue(cmd.contains("--prompt='写一个单测'"))
  }

  func testOpenCodeLMStudioFallbackPreferredContext() {
    let cfg = LMStudioConfig(enabled: true, baseURL: "http://127.0.0.1:1235", defaultModel: "qwen/qwen4-35b-a3b", preferredContextLength: 32768)
    let cmd = Clix.launchCommand(
      tool: "opencode",
      account: nil,
      role: .worker,
      preset: nil,
      extraPrompt: nil,
      useDefaultRulesWhenNoPreset: false,
      overrideCodexYolo: false,
      directory: nil,
      model: "lmstudio:qwen/qwen4-35b-a3b",
      lmContext: nil,
      lmStudioConfig: cfg
    )
    XCTAssertTrue(cmd.contains("account model lmstudio 'qwen/qwen4-35b-a3b' 32768"))
  }

  func testOpenCodeAPILaunchCommand() {
    let cmd = Clix.promptLaunchCommand(
      tool: "opencode",
      account: nil,
      prompt: "帮我看下日志",
      preset: nil,
      directory: nil,
      model: "deepseek/deepseek-v4-pro"
    )
    XCTAssertTrue(cmd.contains("account model api 'deepseek/deepseek-v4-pro'"))
    XCTAssertTrue(cmd.contains("--prompt='帮我看下日志'"))
  }

  func testCodexKeepsStandardCloudLaunch() {
    let cmd = Clix.promptLaunchCommand(
      tool: "codex",
      account: nil,
      prompt: "你好",
      preset: nil,
      directory: nil,
      model: nil
    )
    XCTAssertFalse(cmd.contains("--oss"))
    XCTAssertFalse(cmd.contains("--local-provider"))
  }
}
