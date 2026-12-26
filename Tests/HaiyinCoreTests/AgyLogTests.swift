import XCTest
@testable import HaiyinCore

/// T132：`AgyLog` 纯函数单测（按 pid 找日志、就绪判断、`%q` 反转义、前 60 字匹配）。
final class AgyLogTests: XCTestCase {
  private func makeTempDir(_ label: String) throws -> String {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("agy-log-test-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.path
  }

  @discardableResult
  private func writeFile(
    dir: String,
    name: String,
    content: String,
    mtime: Date
  ) throws -> String {
    let path = (dir as NSString).appendingPathComponent(name)
    try Data(content.utf8).write(to: URL(fileURLWithPath: path))
    try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: path)
    return path
  }

  // MARK: - findLog

  func testFindLogPicksMatchingPidAmongMultipleLogsAndSkipsTooOld() throws {
    let dir = try makeTempDir("find")
    defer { try? FileManager.default.removeItem(atPath: dir) }

    let startDate = Date(timeIntervalSince1970: 1_800_000_000)

    // 1. 修改时间太早（早于 startDate - 2s），即便 pid 一样也应跳过
    try writeFile(
      dir: dir,
      name: "cli-20261216_120000.log",
      content: "I1216 12:00:00.100 100 main.go:10] Starting language server process with pid 5555\n",
      mtime: startDate.addingTimeInterval(-10)
    )

    // 2. pid 前缀重合（55551 != 5555），不得误命中
    try writeFile(
      dir: dir,
      name: "cli-20261216_130001.log",
      content: "I1216 13:00:01.100 101 main.go:10] Starting language server process with pid 55551\n",
      mtime: startDate.addingTimeInterval(1)
    )

    // 3. 另一个进程（pid 6666）
    try writeFile(
      dir: dir,
      name: "cli-20261216_130002.log",
      content: "I1216 13:00:02.100 102 main.go:10] Starting language server process with pid 6666\n",
      mtime: startDate.addingTimeInterval(2)
    )

    // 4. 非 cli-*.log 文件，忽略
    try writeFile(
      dir: dir,
      name: "other-20261216_130003.log",
      content: "I1216 13:00:03.100 103 main.go:10] Starting language server process with pid 5555\n",
      mtime: startDate.addingTimeInterval(3)
    )

    // 5. 真正匹配的那份（mtime 在 startDate - 1s，处于 2 秒容差内）
    let expected = try writeFile(
      dir: dir,
      name: "cli-20261216_130000.log",
      content: """
      Log file created at: 2026/12/16 13:00:00
      I1216 13:00:00.100 200 ls.go:42] Starting language server process with pid 5555
      I1216 13:00:01.200 200 experiment_manager.go:93] Experiments refreshed after login
      """,
      mtime: startDate.addingTimeInterval(-1)
    )

    let found = AgyLog.findLog(pid: 5555, startDate: startDate, dir: dir)
    XCTAssertEqual(found, expected)

    // 找不存在的 pid 返回 nil
    XCTAssertNil(AgyLog.findLog(pid: 9999, startDate: startDate, dir: dir))
  }

  func testFindLogOnlyScansFirst40Lines() throws {
    let dir = try makeTempDir("40lines")
    defer { try? FileManager.default.removeItem(atPath: dir) }

    let startDate = Date(timeIntervalSince1970: 1_800_000_000)
    let padding = (1...45).map { "I1216 13:00:00.000 1 line \($0)" }.joined(separator: "\n")
    let body = padding + "\nI1216 13:00:01.000 1 ls.go:42] Starting language server process with pid 7777\n"
    try writeFile(dir: dir, name: "cli-20261216_130010.log", content: body, mtime: startDate)

    XCTAssertNil(AgyLog.findLog(pid: 7777, startDate: startDate, dir: dir))
  }

  // MARK: - isReady

  func testIsReadyDetectsExperimentRefreshLine() {
    let beforeReady = """
    I1216 13:00:00.100 200 ls.go:42] Starting language server process with pid 5555
    I1216 13:00:02.000 200 auth.go:50] Refreshing access token
    """
    XCTAssertFalse(AgyLog.isReady(logText: beforeReady))

    let afterReady = beforeReady + "\nI1216 13:00:11.300 200 experiment_manager.go:93] Experiments refreshed after login\n"
    XCTAssertTrue(AgyLog.isReady(logText: afterReady))

    // 用户输入日志里碰巧出现这段文字不应误判为就绪
    let onlyInUserInput = """
    I1216 13:00:00.100 200 ls.go:42] Starting language server process with pid 5555
    I1216 13:00:03.000 200 input_loop.go:145] HandleUserInput called with text: "请检查 Experiments refreshed after login"
    """
    XCTAssertFalse(AgyLog.isReady(logText: onlyInUserInput))
  }

  // MARK: - receivedInputs & matches

  func testReceivedInputsUnquotesGoPercentQMultiLineQuotesAndBackslashes() {
    let original = """
    你是 T132 工人。

    ## 要求
    - 处理 "引号" 和 \\反斜杠\\ 路径 C:\\tmp\\demo
    - 保留中文与\t制表符
    """

    // 按 Go %q 编码写入日志
    let goQuoted = "你是 T132 工人。\\n\\n## 要求\\n- 处理 \\\"引号\\\" 和 \\\\反斜杠\\\\ 路径 C:\\\\tmp\\\\demo\\n- 保留中文与\\t制表符"
    let logText = """
    I1216 13:00:11.300 200 experiment_manager.go:93] Experiments refreshed after login
    I1216 13:00:12.000 200 input_loop.go:145] HandleUserInput called with text: "\(goQuoted)"
    I1216 13:00:15.000 200 input_loop.go:145] HandleUserInput called with text: "第二条\\x1b[0m\\u200b测试"
    """

    let inputs = AgyLog.receivedInputs(logText: logText)
    XCTAssertEqual(inputs.count, 2)
    XCTAssertEqual(inputs[0], original)
    XCTAssertTrue(AgyLog.matches(received: inputs[0], sent: original))
    XCTAssertEqual(inputs[1], "第二条\u{1B}[0m\u{200B}测试")
  }

  func testReceivedInputsUnclosedLongLineAndTrailingHalfEscapeStillMatches() {
    // 接近 4000 字的长输入在日志里被截断、没有闭合引号
    let head = "你是 T132 工人。\n## 任务\n请改写 AgyLog.swift 并保证超长输入截断后依然可以准确匹配前六十字符。"
    let fullSent = head + "\n" + String(repeating: "正文内容行\n", count: 600)
    // 日志只保留了前段（没写结尾引号），且分别测普通截断、末尾单 `\`、末尾半个 `\u` / `\x`
    let quotedPrefix = "你是 T132 工人。\\n## 任务\\n请改写 AgyLog.swift 并保证超长输入截断后依然可以准确匹配前六十字符。\\n" + String(repeating: "正文内容行\\n", count: 50)
    let logText = """
    I1216 13:00:12.000 200 input_loop.go:145] HandleUserInput called with text: "\(quotedPrefix)截断无引号
    I1216 13:00:13.000 200 input_loop.go:145] HandleUserInput called with text: "末尾半个反斜杠\\
    I1216 13:00:14.000 200 input_loop.go:145] HandleUserInput called with text: "末尾半个十六进制\\x1
    I1216 13:00:15.000 200 input_loop.go:145] HandleUserInput called with text: "末尾半个Unicode\\u20
    """

    let inputs = AgyLog.receivedInputs(logText: logText)
    XCTAssertEqual(inputs.count, 4)
    XCTAssertTrue(AgyLog.matches(received: inputs[0], sent: fullSent))
    XCTAssertEqual(inputs[1], "末尾半个反斜杠")
    XCTAssertEqual(inputs[2], "末尾半个十六进制")
    XCTAssertEqual(inputs[3], "末尾半个Unicode")
  }

  func testMatchesTrimsWhitespaceAndComparesFirst60Chars() {
    // 不足 60 字：去首尾空白后比全文
    XCTAssertTrue(AgyLog.matches(received: "  \n你好，T132\n ", sent: "你好，T132"))
    XCTAssertFalse(AgyLog.matches(received: "你好，T131", sent: "你好，T132"))

    // 超过 60 字：只比前 60 个字符
    let prefix60 = String(repeating: "海", count: 60)
    XCTAssertTrue(AgyLog.matches(received: prefix60 + "末尾A", sent: prefix60 + "末尾B"))
    XCTAssertFalse(AgyLog.matches(received: String(repeating: "海", count: 59) + "甲末尾", sent: prefix60 + "末尾"))

    // 空白串不匹配
    XCTAssertFalse(AgyLog.matches(received: "   \n", sent: "   "))
  }

  // MARK: - T241：fatalStartupError 与 pid -> logPath 缓存

  func testFatalStartupErrorDetectsIneligibleAndEligibilityFailed() {
    let ineligibleLog = """
    I1226 17:48:54.100 646 ls.go:42] Starting language server process with pid 8888
    W1226 17:48:55.852531 646 server_oauth.go:259] Account ineligible: Your current account is not eligible for Antigravity, because it is not currently available in your location.
    I1226 17:48:56.010 646 experiment_manager.go:93] Experiments refreshed after login
    I1226 17:48:57.000 646 input_loop.go:145] HandleUserInput called with text: "开工"
    """
    XCTAssertEqual(
      AgyLog.fatalStartupError(logText: ineligibleLog),
      "账号不可用：Your current account is not eligible for Antigravity, because it is not currently available in your location."
    )

    let failedLog = """
    I1226 17:48:54.100 646 ls.go:42] Starting language server process with pid 8889
    W1226 17:48:55.900 646 server_oauth.go:265] Eligibility check failed: permission denied
    """
    XCTAssertEqual(
      AgyLog.fatalStartupError(logText: failedLog),
      "账号资格校验失败：permission denied"
    )
  }

  func testFatalStartupErrorIgnoresUserInputQuotes() {
    let log = """
    I1226 17:48:54.100 646 ls.go:42] Starting language server process with pid 8890
    I1226 17:48:55.000 646 experiment_manager.go:93] Experiments refreshed after login
    I1226 17:48:56.000 646 input_loop.go:145] HandleUserInput called with text: "请修复 Account ineligible: Your current account is not eligible 和 Eligibility check failed: x"
    """
    XCTAssertNil(AgyLog.fatalStartupError(logText: log))
  }

  func testFatalStartupErrorClearsAfterConversationCreatedOrStreaming() {
    let recoveredCreated = """
    W1226 17:48:55.852 646 server_oauth.go:259] Account ineligible: not eligible
    I1226 17:49:10.000 646 chat.go:88] Created conversation conv-12345 (backend=default)
    """
    XCTAssertNil(AgyLog.fatalStartupError(logText: recoveredCreated))

    let recoveredStreaming = """
    W1226 17:48:55.852 646 server_oauth.go:259] Eligibility check failed: geo blocked
    I1226 17:49:12.000 646 chat.go:95] Streaming conversation conv-67890
    """
    XCTAssertNil(AgyLog.fatalStartupError(logText: recoveredStreaming))

    // 恢复后再次报错仍能重新识别
    let failedAgain = recoveredCreated + "\nW1226 17:49:20.000 646 server_oauth.go:259] Account ineligible: revoked\n"
    XCTAssertEqual(AgyLog.fatalStartupError(logText: failedAgain), "账号不可用：revoked")
  }

  func testFatalStartupErrorByPidUsesLogPathCacheAndRevalidatesOnRemoval() throws {
    let dir = try makeTempDir("fatal-cache")
    defer {
      AgyLog.clearLogPathCache()
      try? FileManager.default.removeItem(atPath: dir)
    }
    AgyLog.clearLogPathCache()

    let startDate = Date(timeIntervalSince1970: 1_800_000_000)
    let pid: Int32 = 9123
    let logPath = try writeFile(
      dir: dir,
      name: "cli-20261226_174855.log",
      content: """
      I1226 17:48:54.100 9123 ls.go:42] Starting language server process with pid 9123
      I1226 17:48:55.000 9123 auth.go:10] Logging in
      """,
      mtime: startDate
    )

    // 首次扫描命中 pid 并写入缓存，但此时尚无报错
    XCTAssertNil(AgyLog.fatalStartupError(pid: pid, startDate: startDate, dir: dir))

    // 把文件 mtime 故意改早（超过 findLog 容差）并追加报错行：若命中缓存仍可直接读出报错
    let updated = """
    I1226 17:48:54.100 9123 ls.go:42] Starting language server process with pid 9123
    W1226 17:48:55.852 9123 server_oauth.go:259] Account ineligible: location restricted
    """
    try Data(updated.utf8).write(to: URL(fileURLWithPath: logPath))
    try FileManager.default.setAttributes(
      [.modificationDate: startDate.addingTimeInterval(-3600)],
      ofItemAtPath: logPath
    )
    XCTAssertEqual(
      AgyLog.fatalStartupError(pid: pid, startDate: startDate, dir: dir),
      "账号不可用：location restricted"
    )

    // 删除旧日志后缓存自动失效，重新 findLog 找到新文件
    try FileManager.default.removeItem(atPath: logPath)
    try writeFile(
      dir: dir,
      name: "cli-20261226_174900.log",
      content: """
      I1226 17:49:00.100 9123 ls.go:42] Starting language server process with pid 9123
      W1226 17:49:01.000 9123 server_oauth.go:259] Eligibility check failed: quota disabled
      """,
      mtime: startDate.addingTimeInterval(5)
    )
    XCTAssertEqual(
      AgyLog.fatalStartupError(pid: pid, startDate: startDate, dir: dir),
      "账号资格校验失败：quota disabled"
    )
  }
}
