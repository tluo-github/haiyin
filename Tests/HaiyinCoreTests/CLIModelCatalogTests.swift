import Foundation
import XCTest
@testable import HaiyinCore

final class CLIModelCatalogTests: XCTestCase {

  func testParseAgyModelsOutputStripsSpinnerAndGroupsVariantsInEffortOrder() {
    let raw = """
    \u{001B}[?25l⠋ Fetching models...\r⠙ Fetching models...\r\u{001B}[2K
    ID                             NAME
    ------------------------------ ------------------------------
    gemini-4-neon-xhigh            Gemini Neon (XHigh)
    \r⠹ Loading...\rgemini-4-neon-low              Gemini Neon (Low)
    gemini-4-neon-high             Gemini Neon (High)
    gemini-4-neon-medium           Gemini Neon (Medium)
    gemini-pro-orchestrator-neon   Orchestrator (Neon)
    gemini-pro-orchestrator-carbon Orchestrator (Carbon)
    claude-opus-5-5-high           Claude Opus 5.5 (High)
    claude-opus-5-5-low            Claude Opus 5.5 (Low)
    claude-opus-5-5-medium         Claude Opus 5.5 (Medium)
    claude-opus-5-5-medium         Claude Opus 5.5 (Medium)
    """

    let groups = CLIModelCatalog.parseAgyModelsOutput(raw)
    XCTAssertEqual(groups.map(\.title), [
      "Gemini Neon",
      "Orchestrator (Neon)",
      "Orchestrator (Carbon)",
      "Claude Opus 5.5",
    ])

    let neon = groups[0]
    XCTAssertEqual(neon.provider, .gemini)
    XCTAssertTrue(neon.hasMultipleEfforts)
    XCTAssertEqual(neon.variants.map(\.effort), [.low, .medium, .high, .xhigh])
    XCTAssertEqual(neon.variants.map(\.modelID), [
      "gemini-4-neon-low",
      "gemini-4-neon-medium",
      "gemini-4-neon-high",
      "gemini-4-neon-xhigh",
    ])
    XCTAssertEqual(neon.defaultVariant?.effort, .high)

    // 不带强度括号的模型保留为无二级菜单的单选模型项
    let orchNeon = groups[1]
    XCTAssertEqual(orchNeon.provider, .orchestrator)
    XCTAssertFalse(orchNeon.hasMultipleEfforts)
    XCTAssertEqual(orchNeon.variants.count, 1)
    XCTAssertNil(orchNeon.variants[0].effort)
    XCTAssertEqual(orchNeon.variants[0].modelID, "gemini-pro-orchestrator-neon")

    let orchCarbon = groups[2]
    XCTAssertEqual(orchCarbon.provider, .orchestrator)
    XCTAssertFalse(orchCarbon.hasMultipleEfforts)
    XCTAssertEqual(orchCarbon.variants[0].modelID, "gemini-pro-orchestrator-carbon")

    // 重复行自动去重且按 Low -> Medium -> High 排序
    let opus = groups[3]
    XCTAssertEqual(opus.provider, .claude)
    XCTAssertEqual(opus.variants.map(\.effort), [.low, .medium, .high])
    XCTAssertEqual(opus.variants.count, 3)
  }

  func testDefaultCatalogsAndDisplayLabels() {
    XCTAssertEqual(CLIModelCatalog.defaultAgyGroups.map(\.title), [
      "Gemini Neon",
      "Gemini Carbon",
      "Gemini Helium",
      "Gemini Hydrogen",
      "Orchestrator (Neon)",
      "Orchestrator (Carbon)",
      "Claude Opus 5.5",
      "Claude Sonnet 5.5",
    ])
    XCTAssertEqual(CLIModelCatalog.defaultClaudeGroups.map(\.title), [
      "Opus",
      "Sonnet",
      "Haiku",
    ])
    XCTAssertEqual(
      CLIModelCatalog.defaultClaudeGroups[0].variants.map(\.effort),
      [.low, .medium, .high, .xhigh, .max]
    )
    XCTAssertEqual(
      CLIModelCatalog.defaultClaudeGroups[2].variants.map(\.effort),
      [nil, .low, .medium, .high]
    )

    XCTAssertEqual(
      CLIModelCatalog.displayLabel(tool: "agy", modelID: nil, effort: nil),
      "默认模型"
    )
    XCTAssertEqual(
      CLIModelCatalog.displayLabel(tool: "agy", modelID: "gemini-4-neon-high", effort: "high", groups: CLIModelCatalog.defaultAgyGroups),
      "Gemini Neon · High"
    )
    XCTAssertEqual(
      CLIModelCatalog.displayLabel(tool: "agy", modelID: "gemini-pro-orchestrator-neon", effort: nil, groups: CLIModelCatalog.defaultAgyGroups),
      "Orchestrator (Neon)"
    )
    XCTAssertEqual(
      CLIModelCatalog.displayLabel(tool: "claude", modelID: "opus", effort: "xhigh", groups: CLIModelCatalog.defaultClaudeGroups),
      "Opus · XHigh"
    )
    XCTAssertEqual(
      CLIModelCatalog.displayLabel(tool: "claude", modelID: "haiku", effort: nil, groups: CLIModelCatalog.defaultClaudeGroups),
      "Haiku"
    )
  }

  func testCacheRoundTripAndRefreshPreservesOldCacheOnFailure() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("CLIModelCatalogTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let cachePath = dir.appendingPathComponent("cli-models-cache.json").path
    XCTAssertNil(CLIModelCatalog.loadCache(from: cachePath))
    XCTAssertEqual(CLIModelCatalog.groups(for: "agy", cachePath: cachePath), CLIModelCatalog.defaultAgyGroups)
    XCTAssertEqual(CLIModelCatalog.groups(for: "claude", cachePath: cachePath), CLIModelCatalog.defaultClaudeGroups)
    XCTAssertTrue(CLIModelCatalog.groups(for: "codex", cachePath: cachePath).isEmpty)

    let customGroups = CLIModelCatalog.parseAgyModelsOutput("""
    gemini-5-nova-medium   Gemini Nova (Medium)
    gemini-5-nova-high     Gemini Nova (High)
    """)
    try CLIModelCatalog.saveCache(
      CLIModelCatalog.CacheRecord(agy: customGroups, updatedAt: Date(timeIntervalSince1970: 1_750_000_000)),
      to: cachePath
    )
    let loaded = try XCTUnwrap(CLIModelCatalog.loadCache(from: cachePath))
    XCTAssertEqual(loaded.agy, customGroups)
    XCTAssertEqual(CLIModelCatalog.groups(for: "agy", cachePath: cachePath), customGroups)

    // 模拟本机 CLI 脚本成功刷新
    let okScript = dir.appendingPathComponent("fake-agy-ok.sh")
    try """
    #!/bin/sh
    printf '⠋ Loading...\\rgemini-4-neon-high   Gemini Neon (High)\\n'
    printf 'gemini-pro-orchestrator-neon   Orchestrator (Neon)\\n'
    """.write(to: okScript, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: okScript.path)

    let refreshed = try CLIModelCatalog.refreshAgyModels(
      binary: okScript.path,
      cachePath: cachePath,
      timeout: 5
    )
    XCTAssertEqual(refreshed.map(\.title), ["Gemini Neon", "Orchestrator (Neon)"])
    XCTAssertEqual(CLIModelCatalog.loadCache(from: cachePath)?.agy, refreshed)

    // 模拟本机 CLI 脚本失败：应抛错并保留旧缓存
    let failScript = dir.appendingPathComponent("fake-agy-fail.sh")
    try """
    #!/bin/sh
    echo "network timeout" >&2
    exit 1
    """.write(to: failScript, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failScript.path)

    XCTAssertThrowsError(
      try CLIModelCatalog.refreshAgyModels(binary: failScript.path, cachePath: cachePath, timeout: 5)
    )
    XCTAssertEqual(CLIModelCatalog.loadCache(from: cachePath)?.agy, refreshed)
  }

  func testWorkerLaunchStartCommandEffortAndConflictPrevention() {
    let cli = "/Users/tester/.haiyin/bin/haiyin"

    // Claude Code 同时透传 --model 与 --effort
    let claude = WorkerLaunch.startCommand(
      executable: cli,
      tool: .claude,
      account: "work",
      model: "opus",
      effort: "xhigh",
      gitDir: nil,
      openingTask: "执行巡检"
    )
    XCTAssertTrue(claude.contains("--model 'opus'"))
    XCTAssertTrue(claude.contains("--effort 'xhigh'"))
    let modelPos = try? XCTUnwrap(claude.range(of: "--model 'opus'")?.lowerBound)
    let effortPos = try? XCTUnwrap(claude.range(of: "--effort 'xhigh'")?.lowerBound)
    let taskPos = try? XCTUnwrap(claude.range(of: "'执行巡检'")?.lowerBound)
    XCTAssertNotNil(modelPos)
    XCTAssertNotNil(effortPos)
    XCTAssertNotNil(taskPos)
    if let m = modelPos, let e = effortPos, let t = taskPos {
      XCTAssertLessThan(m, t)
      XCTAssertLessThan(e, t)
    }

    // agy 带强度后缀的模型 ID 不重复加 --effort，避免冲突
    let agyWithSuffix = WorkerLaunch.startCommand(
      executable: cli,
      tool: .agy,
      account: nil,
      model: "gemini-4-neon-high",
      effort: "high",
      gitDir: nil,
      openingTask: ""
    )
    XCTAssertTrue(agyWithSuffix.contains("--model 'gemini-4-neon-high'"))
    XCTAssertFalse(agyWithSuffix.contains("--effort"))

    // agy 不带强度后缀的模型或未传模型时允许透传 --effort
    let agyWithoutSuffix = WorkerLaunch.startCommand(
      executable: cli,
      tool: .agy,
      account: nil,
      model: "gemini-pro-orchestrator-neon",
      effort: "medium",
      gitDir: nil,
      openingTask: ""
    )
    XCTAssertTrue(agyWithoutSuffix.contains("--model 'gemini-pro-orchestrator-neon'"))
    XCTAssertTrue(agyWithoutSuffix.contains("--effort 'medium'"))

    let agyEffortOnly = WorkerLaunch.startCommand(
      executable: cli,
      tool: .agy,
      account: nil,
      model: nil,
      effort: "low",
      gitDir: nil,
      openingTask: ""
    )
    XCTAssertFalse(agyEffortOnly.contains("--model"))
    XCTAssertTrue(agyEffortOnly.contains("--effort 'low'"))

    // Codex 保持 -m 且不拼 --effort
    let codex = WorkerLaunch.startCommand(
      executable: cli,
      tool: .codex,
      account: nil,
      model: "o3",
      effort: "high",
      gitDir: nil,
      openingTask: "修 bug"
    )
    XCTAssertTrue(codex.contains("-m 'o3'"))
    XCTAssertFalse(codex.contains("--effort"))
  }
}
