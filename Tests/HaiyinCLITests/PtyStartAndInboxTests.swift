import Foundation
import HaiyinCore
import XCTest
@testable import haiyin

/// T221：验证 `haiyin start` 默认后台 PTY / `--iterm` 参数与帮助文案、`haiyin tab list` / `focus` 后台 PTY 展示，
/// 以及 `InboxCommand` 在隔离 `HAIYIN_BASE_DIR` 下去 iTerm2 强依赖与 `PtyHostProtocol.isPtySessionId` 分支判定。
final class PtyStartAndInboxTests: XCTestCase {
  private var tempRoot: URL!
  private var shutdownSockets: [String] = []

  override func setUpWithError() throws {
    tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("hy-t221-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    for sock in shutdownSockets {
      _ = try? PtyHostClient.shutdown(socketPath: sock, timeout: 3.0)
    }
    shutdownSockets.removeAll()
    if let tempRoot {
      try? FileManager.default.removeItem(at: tempRoot)
    }
  }

  private struct RunResult {
    let status: Int32
    let stdout: String
    let stderr: String
  }

  private func cliBinaryURL() throws -> URL {
    let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let candidate = productsDir.appendingPathComponent("haiyin")
    if FileManager.default.isExecutableFile(atPath: candidate.path) {
      return candidate
    }
    throw XCTSkip("未在测试产物目录找到 haiyin 可执行文件：\(candidate.path)")
  }

  private func runCLI(_ args: [String], baseDir: URL? = nil) throws -> RunResult {
    let exe = try cliBinaryURL()
    let isolatedHome = tempRoot!
    let base = baseDir ?? isolatedHome.appendingPathComponent(".haiyin", isDirectory: true)
    let proc = Process()
    proc.executableURL = exe
    proc.arguments = args
    proc.environment = [
      "HOME": isolatedHome.path,
      "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
      "HAIYIN_BASE_DIR": base.path,
      "HAIYIN_DOCS_DIR": isolatedHome.appendingPathComponent("Documents/海印").path,
      "HAIYIN_WORKTREES_ROOT": isolatedHome.appendingPathComponent("Documents/海印/worktrees").path,
    ]
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    try proc.run()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    return RunResult(
      status: proc.terminationStatus,
      stdout: String(decoding: outData, as: UTF8.self),
      stderr: String(decoding: errData, as: UTF8.self)
    )
  }

  // MARK: - 1. start --dry-run 默认后台 PTY / --iterm 参数解析与帮助文案

  func testStartHelpMentionsITermFlagAndDefaultPty() throws {
    let detail = try XCTUnwrap(HaiyinHelp.detail(for: "start"))
    XCTAssertTrue(detail.contains("--iterm"), "start 帮助应包含 --iterm 选项")
    XCTAssertTrue(detail.contains("后台 PTY"), "start 帮助应说明默认走后台 PTY 托管")
    XCTAssertTrue(detail.contains("iTerm2"), "start 帮助应说明 --iterm 在 iTerm2 新标签启动")

    let res = try runCLI(["start", "-h"])
    XCTAssertEqual(res.status, 0)
    XCTAssertTrue(res.stdout.contains("--iterm"))
    XCTAssertTrue(res.stdout.contains("后台 PTY"))
  }

  func testStartDryRunDefaultPtyAndITermFlag() throws {
    let projectDir = tempRoot.appendingPathComponent("demo-proj", isDirectory: true)
    try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

    // 默认模式：不传 --iterm → 走后台 PTY（hostMode = "pty"），文本不打印 iTerm 启动脚本
    let defaultRes = try runCLI([
      "start", "claude", "--project", projectDir.path, "--id", "worker-pty", "--dry-run", "执行检查",
    ])
    XCTAssertEqual(defaultRes.status, 0, "stderr: \(defaultRes.stderr)")
    XCTAssertTrue(defaultRes.stdout.contains("没开后台 PTY"), defaultRes.stdout)
    XCTAssertTrue(defaultRes.stdout.contains("后台 PTY 托管"), defaultRes.stdout)
    XCTAssertFalse(defaultRes.stdout.contains("启动脚本："), defaultRes.stdout)

    // 默认模式 JSON：hostMode == "pty"
    let defaultJSONRes = try runCLI([
      "start", "claude", "--project", projectDir.path, "--id", "worker-pty", "--dry-run", "--json", "执行检查",
    ])
    XCTAssertEqual(defaultJSONRes.status, 0, "stderr: \(defaultJSONRes.stderr)")
    let defaultObj = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: Data(defaultJSONRes.stdout.utf8)) as? [String: Any]
    )
    XCTAssertEqual(defaultObj["hostMode"] as? String, "pty")
    XCTAssertEqual(defaultObj["dryRun"] as? Bool, true)
    XCTAssertEqual(defaultObj["id"] as? String, "worker-pty")

    // 显式 --iterm 模式：hostMode == "iterm"，文本打印 iTerm 启动脚本
    let itermRes = try runCLI([
      "start", "claude", "--project", projectDir.path, "--id", "worker-iterm", "--iterm", "--dry-run", "执行检查",
    ])
    XCTAssertEqual(itermRes.status, 0, "stderr: \(itermRes.stderr)")
    XCTAssertTrue(itermRes.stdout.contains("iTerm2 新标签（--iterm）"), itermRes.stdout)
    XCTAssertTrue(itermRes.stdout.contains("启动脚本："), itermRes.stdout)

    let itermJSONRes = try runCLI([
      "start", "claude", "--project", projectDir.path, "--id", "worker-iterm", "--iterm", "--dry-run", "--json", "执行检查",
    ])
    XCTAssertEqual(itermJSONRes.status, 0, "stderr: \(itermJSONRes.stderr)")
    let itermObj = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: Data(itermJSONRes.stdout.utf8)) as? [String: Any]
    )
    XCTAssertEqual(itermObj["hostMode"] as? String, "iterm")
    XCTAssertEqual(itermObj["dryRun"] as? Bool, true)
  }

  func testStartSummaryDistinguishesHostedPtyAndITerm() {
    let ptyResult = HaiyinCLI.StartResult(
      id: "claude-demo", name: "claude-demo", tool: "claude", role: "worker",
      project: "demo", task: nil, model: nil, path: "/tmp/demo", branch: nil,
      worktreeAction: nil, worktreeSummary: nil, sessionId: "pty-deadbeef",
      hostMode: "pty", command: "haiyin claude", dryRun: false
    )
    let ptyLines = HaiyinCLI.formatStartSummaryLines(ptyResult).joined(separator: "\n")
    XCTAssertTrue(ptyLines.contains("后台托管：pty-deadbeef"), ptyLines)
    XCTAssertFalse(ptyLines.contains("分屏：pty-deadbeef"), ptyLines)

    let itermResult = HaiyinCLI.StartResult(
      id: "claude-demo", name: "claude-demo", tool: "claude", role: "worker",
      project: "demo", task: nil, model: nil, path: "/tmp/demo", branch: nil,
      worktreeAction: nil, worktreeSummary: nil, sessionId: "w0t0p0:1111-2222",
      hostMode: "iterm", command: "haiyin claude", dryRun: false
    )
    let itermLines = HaiyinCLI.formatStartSummaryLines(itermResult).joined(separator: "\n")
    XCTAssertTrue(itermLines.contains("分屏：w0t0p0:1111-2222"), itermLines)
    XCTAssertFalse(itermLines.contains("后台托管："), itermLines)
  }

  // MARK: - 2. tab list 后台 PTY 坐标显示 pty & focus 后台 PTY 友好提示

  func testTabListAndFocusWithIsolatedPtyDaemon() throws {
    let baseDir = tempRoot.appendingPathComponent("base", isDirectory: true)
    try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    let socketPath = HaiyinPaths.hostSocketPath(forBase: baseDir.path)
    shutdownSockets.append(socketPath)

    // 用隔离 socket 启动独立后台 PTY 守护进程，避免碰真实 ~/.haiyin
    let server = PtyHostServer(socketPath: socketPath, pidPath: nil)
    try server.start()
    defer {
      _ = try? PtyHostClient.shutdown(socketPath: socketPath, timeout: 3.0)
      server.stop()
    }

    // 轮询等待守护进程就绪
    let readyDeadline = Date().addingTimeInterval(3.0)
    while PtyHostClient.ping(socketPath: socketPath, timeout: 0.3) == nil && Date() < readyDeadline {
      Thread.sleep(forTimeInterval: 0.05)
    }
    XCTAssertNotNil(PtyHostClient.ping(socketPath: socketPath, timeout: 1.0), "隔离守护进程应就绪")

    let session = try PtyHostClient.start(
      command: "/bin/sleep 30",
      directory: tempRoot.path,
      title: "demo-pty-worker",
      socketPath: socketPath,
      autoStart: false,
      timeout: 5.0
    )
    XCTAssertTrue(PtyHostProtocol.isPtySessionId(session.sessionId))

    // 验证 haiyin tab list 对后台 PTY 坐标显示为 pty（绝非 0.0.0 或 窗口 0（无标签））
    let tabRes = try runCLI(["tab", "list"], baseDir: baseDir)
    XCTAssertEqual(tabRes.status, 0, "stderr: \(tabRes.stderr)")
    let ptyLine = tabRes.stdout
      .split(separator: "\n")
      .map(String.init)
      .first { $0.contains(session.sessionId) }
    let matchedLine = try XCTUnwrap(ptyLine, "tab list 应列出后台 PTY 会话，实际输出：\n\(tabRes.stdout)")
    XCTAssertTrue(matchedLine.hasPrefix("pty  \(session.sessionId)  demo-pty-worker  "), matchedLine)
    XCTAssertFalse(matchedLine.hasPrefix("0.0.0"), matchedLine)

    // 验证 haiyin focus 命中后台 PTY 时给出清晰提示并返回 0（不报 iTerm 错误）
    let focusRes = try runCLI(["focus", session.sessionId], baseDir: baseDir)
    XCTAssertEqual(focusRes.status, 0, "focus 后台 PTY 应返回 0，stderr: \(focusRes.stderr)")
    XCTAssertTrue(focusRes.stdout.contains("该会话在后台 PTY 运行"), focusRes.stdout)
    XCTAssertTrue(focusRes.stdout.contains("请在海印单会话页查看或点『在终端打开』"), focusRes.stdout)
  }

  // MARK: - 3. InboxCommand 去 iTerm2 强依赖与 PtyHostProtocol.isPtySessionId 分支判定

  func testInboxFocusBranchSkipsHostedPty() {
    XCTAssertFalse(InboxCommand.shouldFocusPane("pty-1234abcd"), "后台 PTY 会话应跳过 ITermBridge.focus")
    XCTAssertFalse(InboxCommand.shouldFocusPane("pty-a"), "任意合法 pty- 前缀均跳过 focus")
    XCTAssertTrue(InboxCommand.shouldFocusPane("40A30EF6-1234-5678-9ABC-DEF012345678"), "iTerm2 分屏保持 focus")
    XCTAssertTrue(InboxCommand.shouldFocusPane("pty-"), "空后缀不视为合法 PTY ID")
  }

  func testInboxReceiveDoesNotRequireITermInIsolatedBaseDir() throws {
    let baseDir = tempRoot.appendingPathComponent("inbox-base", isDirectory: true)
    let docsDir = tempRoot.appendingPathComponent("inbox-docs", isDirectory: true)
    try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

    let sampleFile = tempRoot.appendingPathComponent("note.txt")
    try Data("测试收件材料\n".utf8).write(to: sampleFile)

    let savedBase = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    let savedDocs = ProcessInfo.processInfo.environment["HAIYIN_DOCS_DIR"]
    setenv("HAIYIN_BASE_DIR", baseDir.path, 1)
    setenv("HAIYIN_DOCS_DIR", docsDir.path, 1)
    defer {
      if let savedBase { setenv("HAIYIN_BASE_DIR", savedBase, 1) } else { unsetenv("HAIYIN_BASE_DIR") }
      if let savedDocs { setenv("HAIYIN_DOCS_DIR", savedDocs, 1) } else { unsetenv("HAIYIN_DOCS_DIR") }
    }

    var handedOffManifest: InboxManifest?
    let code = InboxCommand.run(
      ["--source", "wechatflow", "--chat", "测试群", "--json", "--", sampleFile.path],
      resume: false,
      handoffHandler: { manifest, _, _ in
        handedOffManifest = manifest
      }
    )

    XCTAssertEqual(code, 0, "不依赖 iTerm2 时收件应成功返回 0（而非 itermNotRunning 退出码 4）")
    let manifest = try XCTUnwrap(handedOffManifest)
    XCTAssertEqual(manifest.source, "wechatflow")
    XCTAssertEqual(manifest.chat, "测试群")
    XCTAssertTrue(manifest.directory.path.hasPrefix(docsDir.path), "收件材料应落在隔离的 HAIYIN_DOCS_DIR 内：\(manifest.directory.path)")
    XCTAssertTrue(FileManager.default.fileExists(atPath: manifest.directory.appendingPathComponent("note.txt").path))
  }

  func testInboxResumeDoesNotFailWithITermNotRunning() throws {
    let baseDir = tempRoot.appendingPathComponent("resume-base", isDirectory: true)
    try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

    let savedBase = ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"]
    setenv("HAIYIN_BASE_DIR", baseDir.path, 1)
    defer {
      if let savedBase { setenv("HAIYIN_BASE_DIR", savedBase, 1) } else { unsetenv("HAIYIN_BASE_DIR") }
    }

    // 构造一个已受理请求，故意指定无法识别的工具名，确认在移除 ensureITerm 后直接进入 process 参数校验，
    // 绝不因 iTerm2 未运行返回退出码 4。
    let store = InboxStore(base: baseDir.path)
    let sampleFile = tempRoot.appendingPathComponent("resume-note.txt")
    try Data("恢复测试材料\n".utf8).write(to: sampleFile)
    let options = try InboxOptions(["--source", "wechatflow", "--chat", "恢复测试群", "--", sampleFile.path])
    let manifest = try store.receive(options)
    let request = InboxRequest(
      manifest: manifest,
      expires: Date().addingTimeInterval(30),
      automatic: false,
      automaticMember: nil
    )
    try request.save(in: store)
    try request.move(.waiting, to: .accepted, in: store)

    let code = InboxCommand.run([request.id.uuidString, "", "--agent", "invalidtool"], resume: true)
    XCTAssertNotEqual(code, 4, "_inbox-pick 移除 ensureITerm 后绝不应返回 itermNotRunning（退出码 4）")
    XCTAssertEqual(code, 1, "应因无法识别收件工具返回普通错误退出码 1")
  }
}
