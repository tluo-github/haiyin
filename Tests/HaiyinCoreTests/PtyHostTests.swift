import Darwin
import Foundation
import XCTest
@testable import HaiyinCore

final class PtyHostTests: XCTestCase {
  private var tempDir: URL!
  private var createdSocketPaths: [String] = []
  private var activeSessions: [PtySession] = []
  private var activeServers: [PtyHostServer] = []

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("hy-pty-t-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    for session in activeSessions {
      session.stop(graceSeconds: 1.0)
    }
    activeSessions.removeAll()

    for server in activeServers {
      server.stop()
    }
    activeServers.removeAll()

    for sock in createdSocketPaths {
      _ = unlink(sock)
    }
    createdSocketPaths.removeAll()

    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
  }

  // MARK: - 1. 协议标识、ANSI 清理与超长 Socket 路径缩短

  func testProtocolSessionIdPrefixAndGeneration() {
    XCTAssertTrue(PtyHostProtocol.isPtySessionId("pty-1234abcd"))
    XCTAssertTrue(PtyHostProtocol.isPtySessionId("pty-a"))
    XCTAssertFalse(PtyHostProtocol.isPtySessionId("pty-"))
    XCTAssertFalse(PtyHostProtocol.isPtySessionId(""))
    XCTAssertFalse(PtyHostProtocol.isPtySessionId("40A30EF6-1234-5678-9ABC-DEF012345678"))

    let generated = PtyHostProtocol.makeSessionId()
    XCTAssertTrue(PtyHostProtocol.isPtySessionId(generated))
    XCTAssertEqual(generated.count, 12, "应为 pty- + 8 位小写十六进制")
    let hexPart = String(generated.dropFirst(4))
    XCTAssertTrue(hexPart.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) })

    let ptyPane = ITermPane(window: 0, tab: 0, pane: 0, sessionId: generated, tty: "/dev/ttys001", path: "/tmp", name: "demo")
    let itermPane = ITermPane(window: 1, tab: 1, pane: 1, sessionId: "40A30EF6-1111", tty: "/dev/ttys002", path: "/tmp", name: "demo")
    XCTAssertTrue(ptyPane.isHostedPty)
    XCTAssertFalse(itermPane.isHostedPty)
  }

  func testStripANSIAndOSCSequences() {
    let raw = "\u{1B}[32mHello\u{1B}[0m \u{1B}]1;Tab Title\u{07}World\u{1B}]0;Win\u{1B}\\!\r\n\u{1B}[?2004hLine2\tOK\u{07}\u{1B}[1;31mEnd\u{1B}[0m"
    let cleaned = PtyHostProtocol.stripANSI(raw)
    XCTAssertEqual(cleaned, "Hello World!\nLine2\tOKEnd")

    // 验证跨 chunk 流式拼接不会漏出半截 CSI / OSC
    let part1 = PtyHostProtocol.stripANSIWithRemainder("abc\u{1B}[3")
    XCTAssertEqual(part1.cleaned, "abc")
    XCTAssertEqual(part1.remainder, "\u{1B}[3")
    let part2 = PtyHostProtocol.stripANSIWithRemainder(part1.remainder + "1mRED\u{1B}[0m")
    XCTAssertEqual(part2.cleaned, "RED")
    XCTAssertEqual(part2.remainder, "")
  }

  func testHostSocketPathShortensLongBaseDir() {
    let shortBase = "/tmp/hy-short"
    let shortSock = HaiyinPaths.hostSocketPath(forBase: shortBase)
    XCTAssertEqual(shortSock, "/tmp/hy-short/state/host.sock")
    XCTAssertLessThanOrEqual(shortSock.utf8.count, 96)

    let longBase = "/tmp/" + String(repeating: "very-long-directory-segment-", count: 5) + "base"
    let sock1 = HaiyinPaths.hostSocketPath(forBase: longBase)
    let sock2 = HaiyinPaths.hostSocketPath(forBase: longBase)
    let sockOther = HaiyinPaths.hostSocketPath(forBase: longBase + "-other")

    XCTAssertEqual(sock1, sock2, "相同 base 应得到稳定哈希路径")
    XCTAssertNotEqual(sock1, sockOther, "不同 base 应得到不同哈希路径")
    XCTAssertTrue(sock1.hasPrefix("/tmp/hy-host-"))
    XCTAssertTrue(sock1.hasSuffix(".sock"))
    XCTAssertLessThanOrEqual(sock1.utf8.count, 96)
    let hashPart = sock1.dropFirst("/tmp/hy-host-".count).dropLast(".sock".count)
    XCTAssertEqual(hashPart.count, 8)
    XCTAssertTrue(hashPart.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) })
  }

  // MARK: - 2. 环境变量识别优先 HAIYIN_PANE_ID

  func testEnvSessionIdPrefersHaiyinPaneIdOverITerm() {
    let both = [
      "ITERM_SESSION_ID": "w0t1p0:ITERM-UUID-1234",
      "HAIYIN_PANE_ID": "pty-deadbeef",
    ]
    XCTAssertEqual(ITermBridge.currentSessionIdFromEnv(both), "pty-deadbeef")

    // ProcessScanner.itermSessionId(fromEnv:) 即使 ITERM_SESSION_ID 排在前，也必须优先 HAIYIN_PANE_ID
    let envArray = [
      "PATH=/usr/bin:/bin",
      "ITERM_SESSION_ID=w0t1p0:ITERM-UUID-1234",
      "HAIYIN_PANE_ID=pty-deadbeef",
    ]
    XCTAssertEqual(ProcessScanner.itermSessionId(fromEnv: envArray), "pty-deadbeef")

    // 无 HAIYIN_PANE_ID 时正常回退解析 ITERM_SESSION_ID
    let itermOnly = ["ITERM_SESSION_ID=w0t2p1:ABCD-9999"]
    XCTAssertEqual(ProcessScanner.itermSessionId(fromEnv: itermOnly), "ABCD-9999")
    XCTAssertEqual(ITermBridge.currentSessionIdFromEnv(["ITERM_SESSION_ID": "w0t2p1:ABCD-9999"]), "ABCD-9999")
  }

  // MARK: - 3. 真实 POSIX PtySession 生命周期、环境隔离、IO 与整组回收

  func testPtySessionRealShellLifecycleAndProcessGroupCleanup() throws {
    let sid = PtyHostProtocol.makeSessionId()
    var baseEnv = ProcessInfo.processInfo.environment
    baseEnv["ITERM_SESSION_ID"] = "w0t0p0:SHOULD-BE-REMOVED"

    let session = try PtySession(
      sessionId: sid,
      command: "/bin/sh",
      directory: tempDir.path,
      title: "测试分屏",
      baseEnvironment: baseEnv
    )
    activeSessions.append(session)

    XCTAssertTrue(session.isAlive)
    XCTAssertTrue(session.tty.hasPrefix("/dev/tty"))
    XCTAssertEqual(session.pgid, session.pid)

    // 验证 HAIYIN_PANE_ID 注入且 ITERM_SESSION_ID 已清除
    try session.sendLine("printf 'PANE=%s|ITERM=%s\\n' \"$HAIYIN_PANE_ID\" \"${ITERM_SESSION_ID:-NONE}\"")
    XCTAssertTrue(
      waitUntil(timeout: 5.0) { session.recentOutput().contains("PANE=\(sid)|ITERM=NONE") },
      "输出未包含预期环境变量，实际：\(session.recentOutput())"
    )

    // 验证 pasteText 写入与输出捕获
    try session.pasteText("echo PASTE_OK_TOKEN")
    XCTAssertTrue(
      waitUntil(timeout: 5.0) { session.recentOutput().contains("PASTE_OK_TOKEN") },
      "pasteText 输出未捕获，实际：\(session.recentOutput())"
    )

    // 验证 pressEscape 与 pressEnter 不报错
    try session.pressEscape()
    try session.pressEnter()

    // 拉起一个后台长命子进程，验证 stop() 会整组回收整个进程树
    let pidFile = tempDir.appendingPathComponent("child.pid")
    try session.sendLine("sleep 60 & echo $! > \(HaiyinPaths.shellQuote(pidFile.path))")
    XCTAssertTrue(
      waitUntil(timeout: 5.0) { FileManager.default.fileExists(atPath: pidFile.path) },
      "未写入子进程 PID 文件"
    )
    let rawChildPid = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    let childPid = try XCTUnwrap(Int32(rawChildPid))
    XCTAssertTrue(ProcessScanner.isProcessAlive(childPid), "后台 sleep 子进程应正在运行")

    session.stop(graceSeconds: 2.0)

    XCTAssertFalse(session.isAlive, "stop() 后会话必须标记为非活跃")
    XCTAssertTrue(
      waitUntil(timeout: 3.0) { !ProcessScanner.isProcessAlive(session.pid) && !ProcessScanner.isProcessAlive(childPid) },
      "stop() 必须彻底回收主进程与子进程树"
    )
  }

  func testPtySessionExitsNaturallyWithoutLeavingIdleShell() throws {
    let session = try PtySession(
      command: "echo NATURAL_EXIT_42",
      directory: tempDir.path,
      title: "短命命令"
    )
    activeSessions.append(session)

    XCTAssertTrue(
      waitUntil(timeout: 5.0) { !session.isAlive },
      "命令结束后应自然退出，绝不残留空闲 shell"
    )
    XCTAssertTrue(
      session.recentOutput().contains("NATURAL_EXIT_42"),
      "短命命令输出应被完整捕获，实际：\(session.recentOutput())"
    )
  }

  // MARK: - 4. PtyHostServer + PtyHostClient 端到端 Unix Socket RPC

  func testServerAndClientEndToEndUnixSocketRPC() throws {
    let sockPath = tempDir.appendingPathComponent("host.sock").path
    let pidPath = tempDir.appendingPathComponent("host.pid").path
    createdSocketPaths.append(sockPath)

    // 未运行时 listIfRunning 返回空且 ping 返回 nil，不报错、不触发自启
    XCTAssertNil(PtyHostClient.ping(socketPath: sockPath, timeout: 0.5))
    XCTAssertEqual(PtyHostClient.listIfRunning(socketPath: sockPath, timeout: 0.5), [])

    let server = PtyHostServer(socketPath: sockPath, pidPath: pidPath)
    activeServers.append(server)
    try server.start()

    // 验证 socket 权限为 0600
    let attrs = try FileManager.default.attributesOfItem(atPath: sockPath)
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
    XCTAssertEqual(perms, 0o600, "Unix Socket 权限应为 0600")

    // ping
    let daemonPid = PtyHostClient.ping(socketPath: sockPath, timeout: 2.0)
    XCTAssertEqual(daemonPid, getpid())

    // start
    let info = try PtyHostClient.start(
      command: "/bin/sh",
      directory: tempDir.path,
      title: "初始标题",
      socketPath: sockPath,
      autoStart: false
    )
    XCTAssertTrue(PtyHostProtocol.isPtySessionId(info.sessionId))
    XCTAssertEqual(info.title, "初始标题")
    XCTAssertTrue(info.alive)

    // list
    let listed1 = PtyHostClient.listIfRunning(socketPath: sockPath)
    XCTAssertEqual(listed1.count, 1)
    XCTAssertEqual(listed1.first?.sessionId, info.sessionId)

    // sendLine + tail
    try PtyHostClient.sendLine(
      sessionId: info.sessionId,
      text: "echo RPC_MARKER_99",
      socketPath: sockPath,
      autoStart: false
    )
    XCTAssertTrue(
      waitUntil(timeout: 5.0) {
        (try? PtyHostClient.tail(sessionId: info.sessionId, socketPath: sockPath, autoStart: false))?.contains("RPC_MARKER_99") == true
      },
      "tail 未读取到 sendLine 的执行输出"
    )

    // rename
    try PtyHostClient.rename(
      sessionId: info.sessionId,
      title: "新标题-T220",
      socketPath: sockPath,
      autoStart: false
    )
    let listed2 = PtyHostClient.listIfRunning(socketPath: sockPath)
    XCTAssertEqual(listed2.first?.title, "新标题-T220")

    // stop
    try PtyHostClient.stop(sessionId: info.sessionId, socketPath: sockPath, autoStart: false)
    XCTAssertEqual(PtyHostClient.listIfRunning(socketPath: sockPath), [])

    // shutdown
    let didShutdown = try PtyHostClient.shutdown(socketPath: sockPath, timeout: 3.0)
    XCTAssertTrue(didShutdown)
    XCTAssertTrue(
      waitUntil(timeout: 3.0) {
        PtyHostClient.ping(socketPath: sockPath, timeout: 0.2) == nil
          && !FileManager.default.fileExists(atPath: sockPath)
          && !FileManager.default.fileExists(atPath: pidPath)
      },
      "shutdown 后守护进程应退出并清理 socket 与 pid 文件"
    )
  }

  // MARK: - 辅助轮询

  private func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      Thread.sleep(forTimeInterval: 0.05)
    }
    return condition()
  }
}
