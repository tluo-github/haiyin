import AccountCore
import HaiyinCore
import XCTest
@testable import HaiyinApp

final class CLIModelSelectionTests: XCTestCase {

  // MARK: - Clix.launchPlan / promptLaunchPlan 透传 --model 与 --effort

  func testClixLaunchPlanAndPromptLaunchPlanPassModelAndEffortBeforePositionalPrompt() {
    // Claude：--model 与 --effort 均透传，且位于用户开场词之前
    let claudeLaunch = Clix.launchPlan(
      tool: "claude",
      account: nil,
      role: AgentRole.none,
      preset: nil,
      extraPrompt: "总结今天的改动",
      useDefaultRulesWhenNoPreset: false,
      directory: "/tmp/haiyin-demo",
      model: "opus",
      effort: "max"
    )
    XCTAssertTrue(claudeLaunch.command.contains("--model 'opus'"), claudeLaunch.command)
    XCTAssertTrue(claudeLaunch.command.contains("--effort 'max'"), claudeLaunch.command)
    let claudeModelIdx = claudeLaunch.command.range(of: "--model 'opus'")?.lowerBound
    let claudeEffortIdx = claudeLaunch.command.range(of: "--effort 'max'")?.lowerBound
    let claudePromptIdx = claudeLaunch.command.range(of: "'总结今天的改动'")?.lowerBound
    XCTAssertNotNil(claudeModelIdx)
    XCTAssertNotNil(claudeEffortIdx)
    XCTAssertNotNil(claudePromptIdx)
    if let m = claudeModelIdx, let e = claudeEffortIdx, let p = claudePromptIdx {
      XCTAssertLessThan(m, p)
      XCTAssertLessThan(e, p)
    }

    let claudeCard = Clix.promptLaunchPlan(
      tool: "claude",
      account: nil,
      prompt: "整理周报",
      preset: nil,
      directory: "/tmp/haiyin-demo",
      model: "sonnet",
      effort: "high"
    )
    XCTAssertTrue(claudeCard.command.contains("--model 'sonnet'"), claudeCard.command)
    XCTAssertTrue(claudeCard.command.contains("--effort 'high'"), claudeCard.command)
    if let e = claudeCard.command.range(of: "--effort 'high'")?.lowerBound,
       let p = claudeCard.command.range(of: "'整理周报'")?.lowerBound {
      XCTAssertLessThan(e, p)
    }

    // agy 带强度后缀的模型只传 --model，不重复追加 --effort
    let agySuffix = Clix.launchPlan(
      tool: "agy",
      account: nil,
      role: AgentRole.none,
      preset: nil,
      extraPrompt: "开始评审",
      useDefaultRulesWhenNoPreset: false,
      directory: "/tmp/haiyin-demo",
      model: "gemini-4-neon-high",
      effort: "high"
    )
    XCTAssertTrue(agySuffix.command.contains("--dangerously-skip-permissions"))
    XCTAssertTrue(agySuffix.command.contains("--model 'gemini-4-neon-high'"), agySuffix.command)
    XCTAssertFalse(agySuffix.command.contains("--effort"), agySuffix.command)
    XCTAssertEqual(agySuffix.deferredAgyPrompt, "开始评审")

    // agy 不带强度后缀的模型允许附加 --effort
    let agyCardNoSuffix = Clix.promptLaunchPlan(
      tool: "agy",
      account: nil,
      prompt: "生成发布说明",
      preset: nil,
      directory: "/tmp/haiyin-demo",
      model: "gemini-pro-orchestrator-neon",
      effort: "medium"
    )
    XCTAssertTrue(agyCardNoSuffix.command.contains("--model 'gemini-pro-orchestrator-neon'"))
    XCTAssertTrue(agyCardNoSuffix.command.contains("--effort 'medium'"))

    // Codex 用 -m，不加 --effort，且在开场消息之前
    let codex = Clix.launchPlan(
      tool: "codex",
      account: nil,
      role: AgentRole.none,
      preset: nil,
      extraPrompt: "跑一下单测",
      useDefaultRulesWhenNoPreset: false,
      directory: "/tmp/haiyin-demo",
      model: "gpt-5.3-codex",
      effort: "high"
    )
    XCTAssertTrue(codex.command.contains("-m 'gpt-5.3-codex'"), codex.command)
    XCTAssertFalse(codex.command.contains("--effort"), codex.command)
    if let m = codex.command.range(of: "-m 'gpt-5.3-codex'")?.lowerBound,
       let p = codex.command.range(of: "'跑一下单测'")?.lowerBound {
      XCTAssertLessThan(m, p)
    }

    // 选「默认」时不拼任何模型或强度开关
    let defaultPlan = Clix.launchPlan(
      tool: "claude",
      account: nil,
      role: AgentRole.none,
      preset: nil,
      extraPrompt: nil,
      useDefaultRulesWhenNoPreset: false,
      directory: "/tmp/haiyin-demo",
      model: nil,
      effort: nil
    )
    XCTAssertFalse(defaultPlan.command.contains("--model"))
    XCTAssertFalse(defaultPlan.command.contains("--effort"))
  }

  // MARK: - AILaunchPrefs 按工具记住与清空恢复

  func testAILaunchPrefsRemembersAndClearsCLIModelPerTool() {
    let defaults = UserDefaults.standard
    let scopeA = "t240-test-a-\(UUID().uuidString)"
    let scopeB = "t240-test-b-\(UUID().uuidString)"
    let tools = ["agy", "claude"]

    // 备份全局键，测完恢复，不污染本机偏好
    var savedGlobals: [String: Any?] = [:]
    for t in tools {
      for k in ["aiLaunch.lastCLIModel.\(t)", "aiLaunch.lastCLIEffort.\(t)"] {
        savedGlobals[k] = defaults.object(forKey: k)
      }
    }
    defer {
      for (k, v) in savedGlobals {
        if let v { defaults.set(v, forKey: k) } else { defaults.removeObject(forKey: k) }
      }
      for sc in [scopeA, scopeB] {
        for t in tools {
          defaults.removeObject(forKey: "aiLaunch.cliModel.\(sc).\(t)")
          defaults.removeObject(forKey: "aiLaunch.cliEffort.\(sc).\(t)")
        }
      }
    }

    AILaunchPrefs.saveCLIModel(scope: scopeA, tool: "agy", model: "gemini-4-neon-xhigh", effort: "xhigh")
    AILaunchPrefs.saveCLIModel(scope: scopeA, tool: "claude", model: "opus", effort: "max")

    XCTAssertEqual(AILaunchPrefs.preferredCLIModel(scope: scopeA, tool: "agy"), "gemini-4-neon-xhigh")
    XCTAssertEqual(AILaunchPrefs.preferredCLIEffort(scope: scopeA, tool: "agy"), "xhigh")
    XCTAssertEqual(AILaunchPrefs.preferredCLIModel(scope: scopeA, tool: "claude"), "opus")
    XCTAssertEqual(AILaunchPrefs.preferredCLIEffort(scope: scopeA, tool: "claude"), "max")

    // 新 scope 未设置时回退同工具全局偏好
    XCTAssertEqual(AILaunchPrefs.preferredCLIModel(scope: scopeB, tool: "agy"), "gemini-4-neon-xhigh")
    XCTAssertEqual(AILaunchPrefs.preferredCLIEffort(scope: scopeB, tool: "agy"), "xhigh")

    // 选「默认」清空 scopeA 的 agy 偏好：必须覆盖为空串，不能被旧值挡住
    AILaunchPrefs.saveCLIModel(scope: scopeA, tool: "agy", model: "", effort: "")
    XCTAssertEqual(AILaunchPrefs.preferredCLIModel(scope: scopeA, tool: "agy"), "")
    XCTAssertEqual(AILaunchPrefs.preferredCLIEffort(scope: scopeA, tool: "agy"), "")
    // claude 不受影响
    XCTAssertEqual(AILaunchPrefs.preferredCLIModel(scope: scopeA, tool: "claude"), "opus")
    XCTAssertEqual(AILaunchPrefs.preferredCLIEffort(scope: scopeA, tool: "claude"), "max")
  }

  // MARK: - AIModelChooserState 切换工具恢复模型与强度

  @MainActor
  func testChooserStateRestoresCLIModelOnToolAndSourceSwitch() {
    let defaults = UserDefaults.standard
    let scope = "t240-chooser-\(UUID().uuidString)"
    let tools = ["agy", "claude"]

    var savedGlobals: [String: Any?] = [:]
    for t in tools {
      for k in ["aiLaunch.lastCLIModel.\(t)", "aiLaunch.lastCLIEffort.\(t)"] {
        savedGlobals[k] = defaults.object(forKey: k)
      }
    }
    defer {
      for (k, v) in savedGlobals {
        if let v { defaults.set(v, forKey: k) } else { defaults.removeObject(forKey: k) }
      }
      for t in tools {
        defaults.removeObject(forKey: "aiLaunch.cliModel.\(scope).\(t)")
        defaults.removeObject(forKey: "aiLaunch.cliEffort.\(scope).\(t)")
      }
    }

    AILaunchPrefs.saveCLIModel(scope: scope, tool: "agy", model: "gemini-4-neon-high", effort: "high")
    AILaunchPrefs.saveCLIModel(scope: scope, tool: "claude", model: "sonnet", effort: "medium")

    let state = AIModelChooserState()
    state.lmConfig = LMStudioConfig(enabled: false)
    state.openCodeInstalled = false
    state.scope = scope
    state.source = .cli

    // 切到 agy -> 恢复 Gemini Neon · High
    state.selectTool("agy")
    XCTAssertTrue(state.supportsCLIModelPicker)
    XCTAssertEqual(state.selectedModel, "gemini-4-neon-high")
    XCTAssertEqual(state.selectedEffort, "high")
    XCTAssertEqual(state.cliModelDisplayLabel, "Gemini Neon · High")

    // 切到 claude -> 恢复 Sonnet · Medium
    state.selectTool("claude")
    XCTAssertTrue(state.supportsCLIModelPicker)
    XCTAssertEqual(state.selectedModel, "sonnet")
    XCTAssertEqual(state.selectedEffort, "medium")
    XCTAssertEqual(state.cliModelDisplayLabel, "Sonnet · Medium")

    // 切到 codex -> 无二级选择器，不透传旧模型
    state.selectTool("codex")
    XCTAssertFalse(state.supportsCLIModelPicker)
    XCTAssertNil(state.selectedModel)
    XCTAssertNil(state.selectedEffort)

    // 切回 agy 后切到 .local 再切回 .cli -> 离开前的模型和强度完整还原
    state.selectTool("agy")
    state.selectCLIModel(modelID: "gemini-pro-orchestrator-neon", effort: nil)
    XCTAssertEqual(state.selectedModel, "gemini-pro-orchestrator-neon")
    XCTAssertNil(state.selectedEffort)

    state.selectSource(.local)
    XCTAssertNil(state.selectedEffort)
    state.selectSource(.cli)
    XCTAssertEqual(state.tool, "agy")
    XCTAssertEqual(state.selectedModel, "gemini-pro-orchestrator-neon")
    XCTAssertNil(state.selectedEffort)

    // 清空回默认
    state.clearCLIModel()
    XCTAssertNil(state.selectedModel)
    XCTAssertNil(state.selectedEffort)
    XCTAssertEqual(state.cliModelDisplayLabel, "默认模型")
  }
}
