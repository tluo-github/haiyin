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

  // MARK: - 5. T225：PtyAttachFrame 二进制帧编解码往返与边界

  func testAttachFrameRoundTripAndEdgeCases() throws {
    // 5a. 空负载 data / detach / 无状态码 exit / 带状态码 exit / resize / 大负载（256KB）
    let largePayload = Data((0..<(256 * 1024)).map { UInt8($0 & 0xFF) })
    let frames: [PtyAttachFrame] = [
      .data(Data()),
      .data(Data("\u{1B}[32m你好，海印\u{1B}[0m\r\n".utf8)),
      .data(largePayload),
      .resize(columns: 160, rows: 48),
      .detach(),
      .exit(status: nil),
      .exit(status: 0),
      .exit(status: 256),
    ]

    var stream = Data()
    for frame in frames {
      stream.append(frame.encode())
    }

    var decoded: [PtyAttachFrame] = []
    var cursor = stream
    while let step = try PtyAttachFrame.decode(from: cursor) {
      decoded.append(step.frame)
      cursor.removeFirst(step.consumed)
    }
    XCTAssertTrue(cursor.isEmpty, "完整流解码后不应残留字节")
    XCTAssertEqual(decoded, frames)
    XCTAssertEqual(decoded[3].resizeDimensions?.columns, 160)
    XCTAssertEqual(decoded[3].resizeDimensions?.rows, 48)
    XCTAssertNil(decoded[5].exitStatus)
    XCTAssertEqual(decoded[6].exitStatus, 0)
    XCTAssertEqual(decoded[7].exitStatus, 256)

    // 5b. 半包（字节不足）返回 nil
    let encodedResize = PtyAttachFrame.resize(columns: 120, rows: 36).encode()
    XCTAssertEqual(encodedResize.count, 9)
    for prefixLen in 0..<encodedResize.count {
      XCTAssertNil(try PtyAttachFrame.decode(from: encodedResize.prefix(prefixLen)))
    }

    // 5c. 未知帧类型抛 unknownFrameType
    let badType = Data([0xFF, 0x00, 0x00, 0x00, 0x00])
    XCTAssertThrowsError(try PtyAttachFrame.decode(from: badType)) { err in
      XCTAssertEqual(err as? PtyAttachFrame.DecodeError, .unknownFrameType(0xFF))
    }

    // 5d. 超长负载抛 payloadTooLarge
    let tooLarge = Data([0x01, 0x02, 0x00, 0x00, 0x00]) // 32MB > 16MB
    XCTAssertThrowsError(try PtyAttachFrame.decode(from: tooLarge)) { err in
      XCTAssertEqual(err as? PtyAttachFrame.DecodeError, .payloadTooLarge(0x0200_0000))
    }

    // 5e. pipe 端到端读写与正常 EOF 返回 nil
    var fds: [Int32] = [-1, -1]
    XCTAssertEqual(pipe(&fds), 0)
    defer {
      if fds[0] >= 0 { close(fds[0]) }
      if fds[1] >= 0 { close(fds[1]) }
    }
    let sample = PtyAttachFrame.data(Data("PIPE_FRAME_OK".utf8))
    XCTAssertTrue(PtyAttachFrame.write(sample, to: fds[1]))
    XCTAssertTrue(PtyAttachFrame.write(.exit(status: 42), to: fds[1]))
    close(fds[1])
    fds[1] = -1

    XCTAssertEqual(try PtyAttachFrame.read(from: fds[0]), sample)
    XCTAssertEqual(try PtyAttachFrame.read(from: fds[0]), .exit(status: 42))
    XCTAssertNil(try PtyAttachFrame.read(from: fds[0]), "对端在帧边界关闭应返回 nil（EOF）")
  }

  // MARK: - 6. T225：PtySession 原始字节缓冲、订阅广播、writeRaw 与 resize（TIOCSWINSZ + SIGWINCH）

  func testPtySessionRawRingSubscriberWriteRawAndResize() throws {
    let session = try PtySession(
      command: "/bin/sh",
      directory: tempDir.path,
      title: "原始附着测试"
    )
    activeSessions.append(session)

    // 先输出带 ANSI 颜色序列的内容（拆分参数避免命中 shell 命令回显），验证 rawOutputRing 保留原始字节而 recentOutput 剥离 ANSI
    try session.sendLine("printf '\\033[32m%s_%s\\033[0m\\n' RAW COLOR_OK")
    XCTAssertTrue(
      waitUntil(timeout: 5.0) { session.recentOutput().contains("RAW_COLOR_OK") },
      "未收到预期输出：\(session.recentOutput())"
    )

    let receivedLock = NSLock()
    var receivedData = Data()
    let (subId, snapshot) = session.addAttachSubscriber { chunk in
      receivedLock.withLock { receivedData.append(chunk) }
    }
    let snapText = String(decoding: snapshot, as: UTF8.self)
    XCTAssertTrue(snapText.contains("\u{1B}[32mRAW_COLOR_OK\u{1B}[0m"), "128KB 原始环形缓冲应保留 ANSI 序列，实际：\(snapText)")

    // 调整窗口尺寸并通过子 shell 的 stty size 校验内核 TIOCSWINSZ 生效
    try session.resize(columns: 103, rows: 29)
    try session.writeRaw(Data("stty size; echo LIVE_ECHO_77\r".utf8))
    XCTAssertTrue(
      waitUntil(timeout: 5.0) {
        receivedLock.withLock {
          let text = String(decoding: receivedData, as: UTF8.self)
          return text.contains("29 103") && text.contains("LIVE_ECHO_77")
        }
      },
      "订阅者未收到 resize 后 stty size 与实时回显，实际：\(receivedLock.withLock { String(decoding: receivedData, as: UTF8.self) })"
    )

    // 移除订阅者后，会话继续存活且旧订阅者不再收到新字节
    session.removeAttachSubscriber(subId)
    let countAfterRemove = receivedLock.withLock { receivedData.count }
    try session.writeRaw(Data("echo AFTER_UNSUB_99\r".utf8))
    XCTAssertTrue(
      waitUntil(timeout: 5.0) { session.recentOutput().contains("AFTER_UNSUB_99") },
      "取消订阅后后台会话应照常运行"
    )
    XCTAssertEqual(receivedLock.withLock { receivedData.count }, countAfterRemove)
    XCTAssertTrue(session.isAlive)
  }

  // MARK: - 7. T225：真实 Server + Client 全双工 attach、脱附保活与二次附着

  func testServerAndClientAttachStreamingDetachKeepsSessionAliveAndReattachable() throws {
    let sockPath = tempDir.appendingPathComponent("attach.sock").path
    createdSocketPaths.append(sockPath)

    let server = PtyHostServer(socketPath: sockPath, pidPath: nil)
    activeServers.append(server)
    try server.start()

    let info = try PtyHostClient.start(
      command: "/bin/sh",
      directory: tempDir.path,
      title: "附着保活会话",
      socketPath: sockPath,
      autoStart: false
    )

    // 先写入一段历史输出，验证 attach 能立即回放历史原始缓冲
    try PtyHostClient.sendLine(
      sessionId: info.sessionId,
      text: "echo HISTORY_MARKER_101",
      socketPath: sockPath,
      autoStart: false
    )
    XCTAssertTrue(
      waitUntil(timeout: 5.0) {
        (try? PtyHostClient.tail(sessionId: info.sessionId, socketPath: sockPath, autoStart: false))?.contains("HISTORY_MARKER_101") == true
      },
      "历史标记未落入缓冲"
    )

    // 第一次 attach：收历史缓冲、发 writeRaw、发 resize、再主动 detach
    let client1 = try PtyHostClient.attach(
      sessionId: info.sessionId,
      columns: 111,
      rows: 33,
      socketPath: sockPath
    )
    XCTAssertEqual(client1.sessionInfo?.sessionId, info.sessionId)

    let buf1Lock = NSLock()
    var buf1 = Data()
    let reader1Done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
      while let frame = try? client1.readFrame() {
        if frame.kind == .data {
          buf1Lock.withLock { buf1.append(frame.payload) }
        }
      }
      reader1Done.signal()
    }

    XCTAssertTrue(
      waitUntil(timeout: 5.0) {
        buf1Lock.withLock { String(decoding: buf1, as: UTF8.self).contains("HISTORY_MARKER_101") }
      },
      "首次 attach 应立即收到历史缓冲快照"
    )

    try client1.sendResize(columns: 98, rows: 27)
    try client1.sendData(Data("stty size; echo ATTACH_ONE_ECHO\r".utf8))
    XCTAssertTrue(
      waitUntil(timeout: 5.0) {
        buf1Lock.withLock {
          let text = String(decoding: buf1, as: UTF8.self)
          return text.contains("27 98") && text.contains("ATTACH_ONE_ECHO")
        }
      },
      "首次 attach 应收到实时回显与 resize 生效结果，实际：\(buf1Lock.withLock { String(decoding: buf1, as: UTF8.self) })"
    )

    // 主动脱附（发 0x03 detach 帧）：绝不停止后台会话
    client1.detach()
    _ = reader1Done.wait(timeout: .now() + 2.0)

    Thread.sleep(forTimeInterval: 0.15)
    let aliveAfterDetach = PtyHostClient.listIfRunning(socketPath: sockPath)
    XCTAssertEqual(aliveAfterDetach.count, 1, "detach 后后台 PTY 会话必须继续存活")
    XCTAssertEqual(aliveAfterDetach.first?.sessionId, info.sessionId)
    XCTAssertEqual(aliveAfterDetach.first?.alive, true)

    // 第二次 attach：模拟用户直接关终端（强断 socket，不发 detach），后台会话仍存活
    let client2 = try PtyHostClient.attach(
      sessionId: info.sessionId,
      columns: 120,
      rows: 36,
      socketPath: sockPath
    )
    let buf2Lock = NSLock()
    var buf2 = Data()
    let reader2Done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
      while let frame = try? client2.readFrame() {
        if frame.kind == .data {
          buf2Lock.withLock { buf2.append(frame.payload) }
        }
      }
      reader2Done.signal()
    }

    try client2.sendData(Data("echo ATTACH_TWO_ALIVE\r".utf8))
    XCTAssertTrue(
      waitUntil(timeout: 5.0) {
        buf2Lock.withLock {
          let text = String(decoding: buf2, as: UTF8.self)
          return text.contains("ATTACH_ONE_ECHO") && text.contains("ATTACH_TWO_ALIVE")
        }
      },
      "二次 attach 应能看到之前输出并继续交互"
    )

    // 直接关闭 socket（不发 0x03），等同于 ⌘W 关掉终端标签
    client2.close()
    _ = reader2Done.wait(timeout: .now() + 2.0)

    Thread.sleep(forTimeInterval: 0.15)
    let aliveAfterHardClose = PtyHostClient.listIfRunning(socketPath: sockPath)
    XCTAssertEqual(aliveAfterHardClose.count, 1, "强断 socket 后后台 PTY 会话必须继续存活")

    // 第三次 attach：发 exit 0 让子 shell 自然退出，客户端应收到 0x04 exit 帧
    let client3 = try PtyHostClient.attach(sessionId: info.sessionId, socketPath: sockPath)
    let exitLock = NSLock()
    var gotExitFrame = false
    let reader3Done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
      while let frame = try? client3.readFrame() {
        if frame.kind == .exit {
          exitLock.withLock { gotExitFrame = true }
          break
        }
      }
      reader3Done.signal()
    }

    try client3.sendData(Data("exit 0\r".utf8))
    XCTAssertEqual(reader3Done.wait(timeout: .now() + 5.0), .success, "会话自然退出后 attach 应尽快结束")
    XCTAssertTrue(exitLock.withLock { gotExitFrame }, "会话自然退出应向在线附着客户端发送 0x04 exit 帧")
    client3.close()
  }

  func testAttachLegacyDaemonErrorDetection() {
    XCTAssertTrue(PtyHostClient.isLegacyUnsupportedAttachError("请求 JSON 解析失败：Cannot initialize PtyHostAction from invalid String value attach"))
    XCTAssertTrue(PtyHostClient.isLegacyUnsupportedAttachError("未知动作：attach"))
    XCTAssertFalse(PtyHostClient.isLegacyUnsupportedAttachError("找不到后台 PTY 会话：pty-1234"))
    XCTAssertFalse(PtyHostClient.isLegacyUnsupportedAttachError(nil))
  }

  // MARK: - 8. T226：过滤 haiyin host attach 外层分屏识别与历史回放查询序列清洗

  func testIsHostAttachProcessRecognition() {
    XCTAssertTrue(ProcessScanner.isHostAttachProcess(
      executablePath: "/Applications/海印.app/Contents/MacOS/haiyin",
      args: ["haiyin", "host", "attach", "pty-1234"]
    ))
    XCTAssertTrue(ProcessScanner.isHostAttachProcess(
      executablePath: "haiyin",
      args: ["haiyin", "host", "attach", "pty-abcd5678"]
    ))
    XCTAssertTrue(ProcessScanner.isHostAttachProcess(
      executablePath: "/usr/local/bin/haiyin",
      args: ["/usr/local/bin/haiyin", "host", "attach", "--socket", "/tmp/h.sock", "pty-1234"]
    ))

    // 非 attach 的 haiyin 子命令与其他进程均拒绝
    XCTAssertFalse(ProcessScanner.isHostAttachProcess(
      executablePath: "/Applications/海印.app/Contents/MacOS/haiyin",
      args: ["haiyin", "host", "daemon"]
    ))
    XCTAssertFalse(ProcessScanner.isHostAttachProcess(
      executablePath: "haiyin",
      args: ["haiyin", "host", "status"]
    ))
    XCTAssertFalse(ProcessScanner.isHostAttachProcess(
      executablePath: "haiyin",
      args: ["haiyin", "who"]
    ))
    XCTAssertFalse(ProcessScanner.isHostAttachProcess(
      executablePath: "/bin/zsh",
      args: ["zsh", "host", "attach", "pty-1234"]
    ))
    XCTAssertFalse(ProcessScanner.isHostAttachProcess(
      executablePath: "/usr/local/bin/claude",
      args: ["claude", "host", "attach"]
    ))

    // 外层 ITERM_SESSION_ID 解析不受 HAIYIN_PANE_ID 干扰
    let mixedEnv = [
      "HAIYIN_PANE_ID=pty-deadbeef",
      "ITERM_SESSION_ID=w0t2p0:ITERM-OUTER-UUID",
    ]
    XCTAssertEqual(ProcessScanner.rawITermSessionId(fromEnv: mixedEnv), "ITERM-OUTER-UUID")
    XCTAssertNil(ProcessScanner.rawITermSessionId(fromEnv: ["HAIYIN_PANE_ID=pty-deadbeef"]))
  }

  // MARK: - 9. T231：解析 haiyin host attach 目标 sessionId 与已有 iTerm2 附着分屏匹配

  func testHostAttachTargetSessionIdParsing() {
    XCTAssertEqual(
      ProcessScanner.hostAttachTargetSessionId(
        executablePath: "/Applications/海印.app/Contents/MacOS/haiyin",
        args: ["haiyin", "host", "attach", "pty-1234abcd"]
      ),
      "pty-1234abcd"
    )
    XCTAssertEqual(
      ProcessScanner.hostAttachTargetSessionId(
        executablePath: "haiyin",
        args: ["haiyin", "host", "attach", "--socket", "/tmp/hy.sock", "pty-5678ef01"]
      ),
      "pty-5678ef01"
    )
    XCTAssertEqual(
      ProcessScanner.hostAttachTargetSessionId(
        executablePath: "/usr/local/bin/haiyin",
        args: ["/usr/local/bin/haiyin", "host", "attach", "--socket=/tmp/hy.sock", "pty-9999aaaa"]
      ),
      "pty-9999aaaa"
    )
    XCTAssertEqual(
      ProcessScanner.hostAttachTargetSessionId(
        executablePath: "haiyin",
        args: ["haiyin", "host", "attach", "pty-pos1", "--socket", "/tmp/hy.sock"]
      ),
      "pty-pos1"
    )
    XCTAssertEqual(
      ProcessScanner.hostAttachTargetSessionId(
        executablePath: "haiyin",
        args: ["haiyin", "host", "attach", "--socket", "/tmp/hy.sock", "--", "pty-dashdash"]
      ),
      "pty-dashdash"
    )

    // 缺失目标参数、选项吞参数、空白参数均返回 nil
    XCTAssertNil(ProcessScanner.hostAttachTargetSessionId(
      executablePath: "haiyin",
      args: ["haiyin", "host", "attach"]
    ))
    XCTAssertNil(ProcessScanner.hostAttachTargetSessionId(
      executablePath: "haiyin",
      args: ["haiyin", "host", "attach", "--socket", "/tmp/hy.sock"]
    ))
    XCTAssertNil(ProcessScanner.hostAttachTargetSessionId(
      executablePath: "haiyin",
      args: ["haiyin", "host", "attach", "--socket", "pty-1234abcd"]
    ))
    XCTAssertNil(ProcessScanner.hostAttachTargetSessionId(
      executablePath: "haiyin",
      args: ["haiyin", "host", "attach", "-h"]
    ))
    XCTAssertNil(ProcessScanner.hostAttachTargetSessionId(
      executablePath: "haiyin",
      args: ["haiyin", "host", "attach", "   "]
    ))

    // 非 host attach 命令或其他进程均返回 nil
    XCTAssertNil(ProcessScanner.hostAttachTargetSessionId(
      executablePath: "haiyin",
      args: ["haiyin", "host", "daemon", "pty-1234abcd"]
    ))
    XCTAssertNil(ProcessScanner.hostAttachTargetSessionId(
      executablePath: "haiyin",
      args: ["haiyin", "who", "pty-1234abcd"]
    ))
    XCTAssertNil(ProcessScanner.hostAttachTargetSessionId(
      executablePath: "/bin/zsh",
      args: ["zsh", "host", "attach", "pty-1234abcd"]
    ))
  }

  func testMatchHostAttachITermPaneId() {
    let hostedPane = ITermPane(
      window: 0,
      tab: 0,
      pane: 0,
      sessionId: "pty-target11",
      tty: "/dev/ttys001",
      path: "/tmp/demo",
      name: "后台托管"
    )
    let externalPaneA = ITermPane(
      window: 1,
      tab: 1,
      pane: 1,
      sessionId: "ITERM-PANE-A",
      tty: "/dev/ttys010",
      path: "/tmp/demo",
      name: "附着 A"
    )
    let externalPaneB = ITermPane(
      window: 1,
      tab: 2,
      pane: 1,
      sessionId: "ITERM-PANE-B",
      tty: "/dev/ttys020",
      path: "/tmp/demo",
      name: "附着 B"
    )
    let ttyMap: [String: dev_t] = [
      "/dev/ttys001": 1001,
      "/dev/ttys010": 1010,
      "/dev/ttys020": 1020,
    ]
    let resolver: (String) -> dev_t? = { ttyMap[$0] }

    // 1. 命中进程环境变量中的外层 ITERM_SESSION_ID（不受 HAIYIN_PANE_ID 干扰）
    let envMatchedProc = ProcessScanner.HostAttachProcessSnapshot(
      pid: 2001,
      executablePath: "/usr/local/bin/haiyin",
      args: ["haiyin", "host", "attach", "pty-target11"],
      env: [
        "HAIYIN_PANE_ID=pty-target11",
        "ITERM_SESSION_ID=w0t1p0:ITERM-PANE-A",
      ],
      ttyDev: -1
    )
    XCTAssertEqual(
      ProcessScanner.matchHostAttachITermPaneId(
        for: "pty-target11",
        panes: [hostedPane, externalPaneA, externalPaneB],
        processes: [envMatchedProc],
        ttyDeviceResolver: resolver
      ),
      "ITERM-PANE-A"
    )

    // 2. 无 ITERM_SESSION_ID 时按 tty 设备号兜底命中活跃外部 iTerm2 分屏
    let ttyMatchedProc = ProcessScanner.HostAttachProcessSnapshot(
      pid: 2002,
      executablePath: "haiyin",
      args: ["haiyin", "host", "attach", "--socket", "/tmp/h.sock", "pty-target11"],
      env: ["PATH=/usr/bin:/bin"],
      ttyDev: 1020
    )
    XCTAssertEqual(
      ProcessScanner.matchHostAttachITermPaneId(
        for: "pty-target11",
        panes: [hostedPane, externalPaneA, externalPaneB],
        processes: [ttyMatchedProc],
        ttyDeviceResolver: resolver
      ),
      "ITERM-PANE-B"
    )

    // 3. 忽略附着到其他目标 sessionId 的进程
    let otherTargetProc = ProcessScanner.HostAttachProcessSnapshot(
      pid: 2003,
      executablePath: "haiyin",
      args: ["haiyin", "host", "attach", "pty-other999"],
      env: ["ITERM_SESSION_ID=w0t1p0:ITERM-PANE-A"],
      ttyDev: 1010
    )
    XCTAssertNil(
      ProcessScanner.matchHostAttachITermPaneId(
        for: "pty-target11",
        panes: [hostedPane, externalPaneA, externalPaneB],
        processes: [otherTargetProc],
        ttyDeviceResolver: resolver
      )
    )

    // 4. 忽略已关闭的旧分屏（env 指向旧分屏且 tty 不在活跃外部列表中）
    let stalePaneProc = ProcessScanner.HostAttachProcessSnapshot(
      pid: 2004,
      executablePath: "haiyin",
      args: ["haiyin", "host", "attach", "pty-target11"],
      env: ["ITERM_SESSION_ID=w0t9p0:CLOSED-OLD-PANE"],
      ttyDev: 9999
    )
    XCTAssertNil(
      ProcessScanner.matchHostAttachITermPaneId(
        for: "pty-target11",
        panes: [hostedPane, externalPaneA, externalPaneB],
        processes: [stalePaneProc],
        ttyDeviceResolver: resolver
      )
    )

    // 5. 绝不匹配后台 pty-* 分屏自身（仅匹配外部 iTerm2 分屏）
    let hostedOnlyProc = ProcessScanner.HostAttachProcessSnapshot(
      pid: 2005,
      executablePath: "haiyin",
      args: ["haiyin", "host", "attach", "pty-target11"],
      env: ["ITERM_SESSION_ID=w0t0p0:pty-target11"],
      ttyDev: 1001
    )
    XCTAssertNil(
      ProcessScanner.matchHostAttachITermPaneId(
        for: "pty-target11",
        panes: [hostedPane],
        processes: [hostedOnlyProc],
        ttyDeviceResolver: resolver
      )
    )

    // 6. 空目标返回 nil
    XCTAssertNil(
      ProcessScanner.matchHostAttachITermPaneId(
        for: "  ",
        panes: [externalPaneA],
        processes: [envMatchedProc],
        ttyDeviceResolver: resolver
      )
    )
  }

  func testAttachReplayStripsTerminalQueriesWhilePreservingNormalANSIAndUTF8() {
    let normalPrefix = "\u{1B}[?1049h\u{1B}[2J\u{1B}[10;20H\u{1B}[32m你好，海印\u{1B}[0m"
    let normalMiddle = "\u{1B}[2A\u{1B}[1B\u{1B}[3C\u{1B}[4D\u{1B}[K\u{1B}[u\u{1B}[?2004h\u{1B}]0;海印窗口\u{07}\u{1B}[22;0t"
    let normalSuffix = "\u{1B}[1;38;2;255;128;0m回放正文 UTF-8 完好\u{1B}[0m\u{1B}[?2004l\u{1B}[?1049l"

    let queries = [
      "\u{1B}[6n",                 // CPR 光标位置查询
      "\u{1B}[5n",                 // DSR 设备状态查询
      "\u{1B}[?6n",                // DECXCPR
      "\u{1B}[c",                  // 主 DA
      "\u{1B}[0c",                 // 主 DA 0
      "\u{1B}[>0c",                // 次 DA
      "\u{1B}[=c",                 // 三次 DA
      "\u{1B}[?c",                 // 私有 DA
      "\u{1B}[?2004$p",            // DECRQM 私有模式查询
      "\u{1B}[4$p",                // DECRQM 标准模式查询
      "\u{1B}[>q",                 // XTVERSION
      "\u{1B}[?u",                 // Kitty 键盘协议查询
      "\u{1B}[14t",                // XTWINOPS 像素大小查询
      "\u{1B}[16t",                // XTWINOPS 单元格像素大小查询
      "\u{1B}[18t",                // XTWINOPS 字符行列大小查询
      "\u{1B}[19t",                // XTWINOPS 屏幕字符大小查询
      "\u{1B}]10;?\u{07}",         // OSC 10 前景色查询（BEL 结束）
      "\u{1B}]11;?\u{1B}\\",       // OSC 11 背景色查询（ST 结束）
      "\u{1B}]12;?\u{07}",         // OSC 12 光标色查询
      "\u{1B}]4;0;?\u{07}",        // OSC 4 调色板查询
      "\u{1B}]10;?;?\u{07}",       // OSC 10 串联颜色查询
      "\u{1B}P$qm\u{1B}\\",        // DCS DECRQSS 查询
      "\u{1B}P+q544e\u{1B}\\",     // DCS XTGETTCAP 查询
    ]

    let mixed = normalPrefix
      + queries.prefix(11).joined()
      + normalMiddle
      + queries.dropFirst(11).joined()
      + normalSuffix

    let cleaned = PtyAttachReplay.stripTerminalQueries(Data(mixed.utf8))
    let expected = Data((normalPrefix + normalMiddle + normalSuffix).utf8)
    XCTAssertEqual(cleaned, expected)

    // 边界：空字节与未闭合 ESC 残片不崩溃且安全保留
    XCTAssertEqual(PtyAttachReplay.stripTerminalQueries(Data()), Data())
    let incomplete = Data("尾部\u{1B}[6".utf8)
    XCTAssertEqual(PtyAttachReplay.stripTerminalQueries(incomplete), incomplete)
  }

  func testServerAttachReplayStripsStoredQueriesAndPassesLiveQueriesThrough() throws {
    let sockPath = tempDir.appendingPathComponent("replay-clean.sock").path
    createdSocketPaths.append(sockPath)

    let server = PtyHostServer(socketPath: sockPath, pidPath: nil)
    activeServers.append(server)
    try server.start()

    let info = try PtyHostClient.start(
      command: "/bin/sh",
      directory: tempDir.path,
      title: "回放清洗端到端",
      socketPath: sockPath,
      autoStart: false
    )

    // 让子 shell 往历史缓冲输出含 ESC[6n、OSC 11;? 与正常 SGR 中文的内容
    try PtyHostClient.sendLine(
      sessionId: info.sessionId,
      text: "printf '\\033[32m%s_%s\\033[0m\\033[6n\\033]11;?\\007%s\\n' REPLAY CLEANED_中文 END_MARK_226",
      socketPath: sockPath,
      autoStart: false
    )
    XCTAssertTrue(
      waitUntil(timeout: 5.0) {
        (try? PtyHostClient.tail(sessionId: info.sessionId, socketPath: sockPath, autoStart: false))?.contains("END_MARK_226") == true
      },
      "历史缓冲未捕获到测试输出"
    )

    // 首次 attach 后马上脱附，再进行二次 attach，核对历史回放不包含 ESC[6n / OSC 11;?，但普通着色与中文完整保留
    let firstClient = try PtyHostClient.attach(sessionId: info.sessionId, socketPath: sockPath)
    firstClient.detach()

    let secondClient = try PtyHostClient.attach(sessionId: info.sessionId, socketPath: sockPath)
    let replayLock = NSLock()
    var replayBuf = Data()
    let readerDone = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
      while let frame = try? secondClient.readFrame() {
        if frame.kind == .data {
          replayLock.withLock { replayBuf.append(frame.payload) }
        } else if frame.kind == .exit {
          break
        }
      }
      readerDone.signal()
    }

    XCTAssertTrue(
      waitUntil(timeout: 5.0) {
        replayLock.withLock { String(decoding: replayBuf, as: UTF8.self).contains("END_MARK_226") }
      },
      "二次 attach 未收到历史回放，实际：\(replayLock.withLock { String(decoding: replayBuf, as: UTF8.self) })"
    )

    let snapshotText = replayLock.withLock { String(decoding: replayBuf, as: UTF8.self) }
    XCTAssertTrue(
      snapshotText.contains("\u{1B}[32mREPLAY_CLEANED_中文\u{1B}[0m"),
      "历史回放应完整保留 SGR 着色与中文输出，实际：\(snapshotText)"
    )
    XCTAssertFalse(
      snapshotText.contains("\u{1B}[6n"),
      "历史回放绝不应包含 ESC[6n 查询序列，实际：\(snapshotText)"
    )
    XCTAssertFalse(
      snapshotText.contains("\u{1B}]11;?\u{07}"),
      "历史回放绝不应包含 OSC 11;? 颜色查询序列，实际：\(snapshotText)"
    )

    // 实时后续输出中的查询序列保持原样透传（不影响活着的 CLI 正常握手）
    try secondClient.sendData(Data("printf 'LIVE_START\\033[6nLIVE_END\\n'\r".utf8))
    XCTAssertTrue(
      waitUntil(timeout: 5.0) {
        replayLock.withLock { String(decoding: replayBuf, as: UTF8.self).contains("LIVE_START\u{1B}[6nLIVE_END") }
      },
      "实时流应原样透传后续输出，实际：\(replayLock.withLock { String(decoding: replayBuf, as: UTF8.self) })"
    )

    secondClient.detach()
    _ = readerDone.wait(timeout: .now() + 2.0)
  }

  // MARK: - T227：PtySession.pressCtrlC 与 PtyHostClient.pressCtrlC 协议往返

  func testPtySessionAndHostClientPressCtrlCRoundTrip() throws {
    // 1. 直接验证 PtySession.pressCtrlC 精确写入单字节 0x03（不带换行）
    let directSession = try PtySession(
      command: "stty raw -echo; dd bs=1 count=1 2>/dev/null | od -An -tx1; echo CTRL_C_DIRECT_DONE",
      directory: tempDir.path,
      title: "CtrlC直测"
    )
    activeSessions.append(directSession)

    // 短等子进程进入 stty raw + dd 阻塞读
    Thread.sleep(forTimeInterval: 0.25)
    try directSession.pressCtrlC()

    XCTAssertTrue(
      waitUntil(timeout: 5.0) {
        let out = directSession.recentOutput()
        return out.contains("03") && out.contains("CTRL_C_DIRECT_DONE")
      },
      "PtySession.pressCtrlC 应精确写入单字节 0x03，实际输出：\(directSession.recentOutput())"
    )

    // 2. 验证 PtyHostClient.pressCtrlC → PtyHostServer → PtySession.pressCtrlC Unix Socket RPC 往返
    let sockPath = tempDir.appendingPathComponent("ctrlc-rpc.sock").path
    createdSocketPaths.append(sockPath)

    let server = PtyHostServer(socketPath: sockPath, pidPath: nil)
    activeServers.append(server)
    try server.start()

    let info = try PtyHostClient.start(
      command: "stty raw -echo; dd bs=1 count=1 2>/dev/null | od -An -tx1; echo CTRL_C_RPC_DONE; sleep 5",
      directory: tempDir.path,
      title: "CtrlC-RPC",
      socketPath: sockPath,
      autoStart: false
    )

    Thread.sleep(forTimeInterval: 0.25)
    try PtyHostClient.pressCtrlC(sessionId: info.sessionId, socketPath: sockPath, autoStart: false)

    XCTAssertTrue(
      waitUntil(timeout: 5.0) {
        guard let out = try? PtyHostClient.tail(sessionId: info.sessionId, socketPath: sockPath, autoStart: false) else {
          return false
        }
        return out.contains("03") && out.contains("CTRL_C_RPC_DONE")
      },
      "PtyHostClient.pressCtrlC RPC 往返未收到 0x03，实际输出：\((try? PtyHostClient.tail(sessionId: info.sessionId, socketPath: sockPath, autoStart: false)) ?? "")"
    )

    try PtyHostClient.stop(sessionId: info.sessionId, socketPath: sockPath, autoStart: false)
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
