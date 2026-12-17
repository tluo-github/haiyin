import Foundation
import HaiyinCore
import XCTest

/// T102 CLI 端到端单测（临时 HOME）：验证 read 默认全局群与筛选、归档只读、group pause/resume/close 移除。
final class GlobalChatCLITests: XCTestCase {
  private var tempHome: URL!

  override func setUpWithError() throws {
    tempHome = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-t102-cli-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let tempHome { try? FileManager.default.removeItem(at: tempHome) }
  }

  private func cliBinaryURL() throws -> URL {
    let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let candidate = productsDir.appendingPathComponent("haiyin")
    if FileManager.default.isExecutableFile(atPath: candidate.path) {
      return candidate
    }
    throw XCTSkip("未找到 haiyin 可执行文件：\(candidate.path)")
  }

  private func runCLI(_ args: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
    let exe = try cliBinaryURL()
    let proc = Process()
    proc.executableURL = exe
    proc.arguments = args
    proc.environment = [
      "HOME": tempHome.path,
      "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
      "HAIYIN_BASE_DIR": tempHome.appendingPathComponent(".haiyin").path,
      "HAIYIN_DOCS_DIR": tempHome.appendingPathComponent("Documents/海印").path,
      "HAIYIN_WORKTREES_ROOT": tempHome.appendingPathComponent("Documents/海印/worktrees").path,
    ]
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    try proc.run()
    let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    proc.waitUntilExit()
    return (proc.terminationStatus, out, err)
  }

  func testReadGlobalGroupFilteringAndRemovedPauseCloseCommands() throws {
    let savedBase = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    let savedDocs = ProcessInfo.processInfo.environment["HAIYIN_DOCS_DIR"]
    setenv("HAIYIN_BASE_DIR", tempHome.appendingPathComponent(".haiyin").path, 1)
    setenv("HAIYIN_DOCS_DIR", tempHome.appendingPathComponent("Documents/海印").path, 1)
    defer {
      if let savedBase { setenv("HAIYIN_BASE_DIR", savedBase, 1) } else { unsetenv("HAIYIN_BASE_DIR") }
      if let savedDocs { setenv("HAIYIN_DOCS_DIR", savedDocs, 1) } else { unsetenv("HAIYIN_DOCS_DIR") }
    }

    try HaiyinPaths.ensureDir(HaiyinPaths.base)
    try Data(#"{"workspaces":[{"name":"haiyin"},{"name":"zhiyue"}]}"#.utf8)
      .write(to: URL(fileURLWithPath: HaiyinPaths.configFile))

    _ = try ChatStore.ensureGlobalRoom()
    _ = try ChatStore.appendMessage(room: "ai", kind: .group, from: "agy-t102", to: ["claude-haiyin"], body: "海印改造完成", delivered: true, project: "haiyin", mentions: ["claude-haiyin"])
    _ = try ChatStore.appendMessage(room: "ai", kind: .group, from: "codex-zy", to: ["claude-haiyin"], body: "知月同步完成", delivered: true, project: "zhiyue", mentions: ["claude-haiyin"])

    // 旧归档群
    _ = try ChatStore.ensureProjectRoom(project: "haiyin")
    _ = try ChatStore.appendMessage(room: "haiyin", kind: .group, from: "old-bot", to: [], body: "旧群历史发言", delivered: true)

    // 1. haiyin read 不写群名默认读全局 AI 群
    let readAll = try runCLI(["read"])
    XCTAssertEqual(readAll.status, 0, readAll.stderr)
    XCTAssertTrue(readAll.stdout.contains("[AI 群]"))
    XCTAssertTrue(readAll.stdout.contains("[haiyin] agy-t102"))
    XCTAssertTrue(readAll.stdout.contains("[zhiyue] codex-zy"))

    // 2. haiyin read --project zhiyue 只看知月消息
    let readProj = try runCLI(["read", "--project", "zhiyue"])
    XCTAssertEqual(readProj.status, 0, readProj.stderr)
    XCTAssertTrue(readProj.stdout.contains("知月同步完成"))
    XCTAssertFalse(readProj.stdout.contains("海印改造完成"))

    // 3. haiyin read --archive haiyin 查看旧归档群
    let readArch = try runCLI(["read", "--archive", "haiyin"])
    XCTAssertEqual(readArch.status, 0, readArch.stderr)
    XCTAssertTrue(readArch.stdout.contains("旧群历史发言"))

    // 4. group pause / resume / close 已移除
    for sub in ["pause", "resume", "close"] {
      let res = try runCLI(["group", sub, "ai"])
      XCTAssertNotEqual(res.status, 0)
      XCTAssertTrue(res.stderr.contains("取消暂停/结束"), res.stderr)
    }
  }
}
