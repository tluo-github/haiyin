import CoreFoundation
import Foundation
import XCTest
@testable import AccountCore

/// T141：`WorkspaceTrust` 对 `agy` 交互启动默认关闭终端沙箱及临时 `--settings` 注入测试。
/// 全部使用临时目录与 `HAIYIN_AGY_HOME`，不碰真实 `~/.gemini/antigravity-cli/settings.json`。
final class WorkspaceTrustTests: XCTestCase {
  private var tempDir: URL!
  private var agyHomeDir: URL!
  private var workDir: URL!
  private var env: [String: String]!

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-workspace-trust-\(UUID().uuidString)", isDirectory: true)
    agyHomeDir = tempDir.appendingPathComponent("agy-home", isDirectory: true)
    workDir = tempDir.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(at: agyHomeDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    env = ["HAIYIN_AGY_HOME": agyHomeDir.path]
  }

  override func tearDownWithError() throws {
    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
  }

  private func parseJSONObject(_ text: String) throws -> [String: Any] {
    let raw = try JSONSerialization.jsonObject(with: Data(text.utf8))
    return try XCTUnwrap(raw as? [String: Any])
  }

  private func assertJSONBool(_ value: Any?, equals expected: Bool, file: StaticString = #filePath, line: UInt = #line) {
    guard let num = value as? NSNumber else {
      XCTFail("期望布尔值 \(expected)，实际为 \(String(describing: value))", file: file, line: line)
      return
    }
    XCTAssertEqual(CFGetTypeID(num), CFBooleanGetTypeID(), "应为 JSON 布尔而非数字", file: file, line: line)
    XCTAssertEqual(num.boolValue, expected, file: file, line: line)
  }

  // MARK: - hasAgySandboxFlag

  func testHasAgySandboxFlagRecognizesVariantsAndRespectsDoubleDash() {
    XCTAssertTrue(WorkspaceTrust.hasAgySandboxFlag(["--sandbox"]))
    XCTAssertTrue(WorkspaceTrust.hasAgySandboxFlag(["-sandbox"]))
    XCTAssertTrue(WorkspaceTrust.hasAgySandboxFlag(["--sandbox=true"]))
    XCTAssertTrue(WorkspaceTrust.hasAgySandboxFlag(["-sandbox=false"]))
    XCTAssertTrue(WorkspaceTrust.hasAgySandboxFlag(["--model", "gemini", "--sandbox"]))

    XCTAssertFalse(WorkspaceTrust.hasAgySandboxFlag([]))
    XCTAssertFalse(WorkspaceTrust.hasAgySandboxFlag(["--model", "gemini"]))
    XCTAssertFalse(WorkspaceTrust.hasAgySandboxFlag(["--", "--sandbox"]))
  }

  // MARK: - agyLaunchArgs

  func testAgyLaunchArgsDefaultInteractiveInjectsSandboxFalseAndSettings() throws {
    let settingsFile = agyHomeDir.appendingPathComponent("settings.json")
    let originalText = #"{"enableTerminalSandbox":true,"trustedWorkspaces":["/existing/path"]}"#
    try Data(originalText.utf8).write(to: settingsFile)

    let result = WorkspaceTrust.agyLaunchArgs(
      ["--model", "gemini-2.5-pro"],
      directory: workDir.path,
      env: env
    )

    XCTAssertEqual(result.count, 5)
    XCTAssertEqual(result[0], "--sandbox=false")
    XCTAssertEqual(result[1], "--settings")
    XCTAssertEqual(Array(result.dropFirst(3)), ["--model", "gemini-2.5-pro"])

    let obj = try parseJSONObject(result[2])
    assertJSONBool(obj["enableTerminalSandbox"], equals: false)
    let workspaces = try XCTUnwrap(obj["trustedWorkspaces"] as? [String])
    let expectedCanonical = WorkspaceTrust.canonicalPath(workDir.path, currentDirectory: workDir.path)
    XCTAssertTrue(workspaces.contains("/existing/path"))
    XCTAssertTrue(workspaces.contains(expectedCanonical))

    // 确认只读不写盘
    let afterText = try String(contentsOf: settingsFile, encoding: .utf8)
    XCTAssertEqual(afterText, originalText)
  }

  func testAgyLaunchArgsDangerouslySkipPermissionsInjectsSandboxFalseAndSettings() throws {
    let forward = ["--dangerously-skip-permissions", "--model", "gemini-4-neon-high"]
    let result = WorkspaceTrust.agyLaunchArgs(
      forward,
      directory: workDir.path,
      env: env
    )

    XCTAssertEqual(result.count, 6)
    XCTAssertEqual(result[0], "--sandbox=false")
    XCTAssertEqual(result[1], "--settings")
    XCTAssertEqual(Array(result.dropFirst(3)), forward)

    let obj = try parseJSONObject(result[2])
    assertJSONBool(obj["enableTerminalSandbox"], equals: false)
    let workspaces = try XCTUnwrap(obj["trustedWorkspaces"] as? [String])
    let expectedCanonical = WorkspaceTrust.canonicalPath(workDir.path, currentDirectory: workDir.path)
    XCTAssertTrue(workspaces.contains(expectedCanonical))
  }

  func testAgyLaunchArgsRespectsExplicitSandboxFlag() throws {
    for explicitArgs in [["--sandbox"], ["--sandbox=true"], ["-sandbox"], ["-sandbox=true"]] {
      let result = WorkspaceTrust.agyLaunchArgs(
        explicitArgs,
        directory: workDir.path,
        env: env
      )

      XCTAssertFalse(result.contains("--sandbox=false"), "显式传入 \(explicitArgs) 时不应注入 --sandbox=false")
      XCTAssertEqual(result.count, 2 + explicitArgs.count)
      XCTAssertEqual(result[0], "--settings")
      XCTAssertEqual(Array(result.dropFirst(2)), explicitArgs)

      let obj = try parseJSONObject(result[1])
      XCTAssertNil(obj["enableTerminalSandbox"], "显式传入 \(explicitArgs) 时临时 --settings 不应覆盖 enableTerminalSandbox")
      let workspaces = try XCTUnwrap(obj["trustedWorkspaces"] as? [String])
      let expectedCanonical = WorkspaceTrust.canonicalPath(workDir.path, currentDirectory: workDir.path)
      XCTAssertTrue(workspaces.contains(expectedCanonical))
    }
  }

  func testAgyLaunchArgsWithExplicitSettingsStillInjectsSandboxFalse() {
    let forward = ["--settings", #"{"foo":"bar"}"#, "--model", "gemini"]
    let result = WorkspaceTrust.agyLaunchArgs(
      forward,
      directory: workDir.path,
      env: env
    )

    XCTAssertEqual(result, ["--sandbox=false"] + forward)
    XCTAssertEqual(result.filter { $0 == "--settings" }.count, 1)
  }

  func testAgyLaunchArgsWithExplicitSettingsAndSandboxReturnsUnchanged() {
    let forward = ["--settings=/tmp/custom.json", "--sandbox=true"]
    let result = WorkspaceTrust.agyLaunchArgs(
      forward,
      directory: workDir.path,
      env: env
    )
    XCTAssertEqual(result, forward)
  }

  func testAgyLaunchArgsNonInteractiveSubcommandsUnchanged() {
    for args in [["usage"], ["--help"], ["models"], ["login"], ["-h"]] {
      let result = WorkspaceTrust.agyLaunchArgs(
        args,
        directory: workDir.path,
        env: env
      )
      XCTAssertEqual(result, args, "非交互参数 \(args) 应原样返回")
    }
  }

  // MARK: - agyTrustShellArgs

  func testAgyTrustShellArgsIncludesSandboxFalseAndQuotedSettings() throws {
    let args = WorkspaceTrust.agyTrustShellArgs(
      directory: workDir.path,
      env: env,
      currentDirectory: workDir.path
    )

    XCTAssertEqual(args.count, 3)
    XCTAssertEqual(args[0], "--sandbox=false")
    XCTAssertEqual(args[1], "--settings")
    XCTAssertTrue(args[2].hasPrefix("'") && args[2].hasSuffix("'"))

    let unquoted = String(args[2].dropFirst().dropLast())
    let obj = try parseJSONObject(unquoted)
    assertJSONBool(obj["enableTerminalSandbox"], equals: false)
    let workspaces = try XCTUnwrap(obj["trustedWorkspaces"] as? [String])
    let expectedCanonical = WorkspaceTrust.canonicalPath(workDir.path, currentDirectory: workDir.path)
    XCTAssertTrue(workspaces.contains(expectedCanonical))
  }
}
