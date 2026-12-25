import Darwin
import Foundation
import HaiyinCore

/// macOS `<sys/ttycom.h>` 中 `TIOCGWINSZ = _IOR('t', 104, struct winsize)`
private let tiocgwinszRequest: UInt = 0x4008_7468
/// `Ctrl+]` 脱附快捷键字节（ASCII GS）
private let attachDetachControlByte: UInt8 = 0x1D

/// 仅供 `hostAttachSignalHandler`（async-signal-safe）写入信号通知字节的管道写端
private nonisolated(unsafe) var hostAttachSignalWriteFd: Int32 = -1

private let hostAttachSignalHandler: @convention(c) (Int32) -> Void = { sig in
  let fd = hostAttachSignalWriteFd
  guard fd >= 0 else { return }
  var code: UInt8
  switch sig {
  case SIGWINCH: code = 1
  case SIGHUP:   code = 2
  case SIGTERM:  code = 3
  case SIGINT:   code = 4
  default:       return
  }
  _ = Darwin.write(fd, &code, 1)
}

/// `haiyin host` 命令入口：管理 Mac 后台 PTY 托管常驻守护进程（`daemon` / `status` / `stop` / `attach`）。
enum HostCommand {

  private struct StatusPayload: Codable {
    var running: Bool
    var pid: Int32?
    var socketPath: String
    var sessionCount: Int
    var sessions: [PtySessionInfo]
  }

  private struct StopPayload: Codable {
    var stopped: Bool
    var socketPath: String
  }

  static func run(_ args: [String]) -> Int32 {
    let sub = args.first ?? "status"
    let rest = args.isEmpty ? [] : Array(args.dropFirst())

    do {
      switch sub {
      case "daemon":
        return try runDaemon(rest)
      case "status":
        return try runStatus(rest)
      case "stop":
        return try runStop(rest)
      case "attach":
        return try runAttach(rest)
      default:
        writeErr("未知 host 子命令：\(sub)\n运行 haiyin host -h 查看用法。")
        return 1
      }
    } catch let attachErr as PtyHostAttachError {
      writeErr(attachErr.localizedDescription)
      return 1
    } catch {
      writeErr("haiyin host \(sub) 失败：\(error.localizedDescription)")
      return 1
    }
  }

  /// 前台运行后台 PTY 守护进程，捕获 `SIGINT` / `SIGTERM` 优雅回收子 PTY 并清理 socket / pid 文件。
  private static func runDaemon(_ args: [String]) throws -> Int32 {
    var socketPath = HaiyinPaths.hostSocketFile
    var it = args.makeIterator()
    while let arg = it.next() {
      switch arg {
      case "--socket":
        guard let next = it.next(), !next.isEmpty else {
          throw HaiyinError.invalidArgument("--socket 缺少路径参数")
        }
        socketPath = next
      default:
        throw HaiyinError.invalidArgument("未知选项：\(arg)\n运行 haiyin host daemon -h 查看用法。")
      }
    }

    let pidPath: String? = (socketPath == HaiyinPaths.hostSocketFile) ? HaiyinPaths.hostPidFile : nil
    let server = PtyHostServer(socketPath: socketPath, pidPath: pidPath)
    try server.start()

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let signalQueue = DispatchQueue(label: "haiyin.ptyhost.signal")

    let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
    intSource.setEventHandler { server.stop() }
    intSource.resume()

    let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
    termSource.setEventHandler { server.stop() }
    termSource.resume()

    server.waitUntilStopped()

    intSource.cancel()
    termSource.cancel()
    server.stop()
    return 0
  }

  /// 查看后台 PTY 守护进程状态与活跃会话（绝不触发自启）。
  private static func runStatus(_ args: [String]) throws -> Int32 {
    let (jsonMode, socketPath) = try parseCommonOptions(args, subcommand: "status")
    let pid = PtyHostClient.ping(socketPath: socketPath, timeout: 1.0)
    let running = pid != nil
    let sessions = running ? PtyHostClient.listIfRunning(socketPath: socketPath, timeout: 2.0) : []

    if jsonMode {
      try printJSON(StatusPayload(
        running: running,
        pid: pid,
        socketPath: socketPath,
        sessionCount: sessions.count,
        sessions: sessions
      ))
      return 0
    }

    if let pid {
      print("运行状态：运行中（PID \(pid)）")
    } else {
      print("运行状态：未运行")
    }
    print("Socket：\(socketPath)")
    print("活跃会话：\(sessions.count)")
    for s in sessions {
      print("  \(s.sessionId) | pid:\(s.pid) | \(s.tty) | \(s.title) | \(HaiyinPaths.pretty(s.cwd))")
    }
    return 0
  }

  /// 优雅停止后台 PTY 守护进程并清理全部托管会话（绝不触发自启）。
  private static func runStop(_ args: [String]) throws -> Int32 {
    let (jsonMode, socketPath) = try parseCommonOptions(args, subcommand: "stop")
    let stopped = try PtyHostClient.shutdown(socketPath: socketPath, timeout: 5.0)
    if stopped {
      let deadline = Date().addingTimeInterval(3.0)
      while Date() < deadline, PtyHostClient.ping(socketPath: socketPath, timeout: 0.2) != nil {
        Thread.sleep(forTimeInterval: 0.05)
      }
    }

    if jsonMode {
      try printJSON(StopPayload(stopped: stopped, socketPath: socketPath))
      return 0
    }
    print(stopped ? "已停止后台 PTY 守护进程。" : "后台 PTY 守护进程本来就没运行。")
    return 0
  }

  /// 无损实时附着到运行中的后台 PTY 会话：
  /// - 真实 TTY 下切 raw mode，透传全部按键（含 Ctrl+C / Esc / 方向键 / 中文），监听 SIGWINCH 同步尺寸；
  /// - 按 `Ctrl+]`（0x1D）或关闭终端标签（SIGHUP）仅脱附并恢复终端，绝不结束后台会话。
  private static func runAttach(_ args: [String]) throws -> Int32 {
    var sessionId: String?
    var socketPath = HaiyinPaths.hostSocketFile
    var it = args.makeIterator()
    while let arg = it.next() {
      switch arg {
      case "--socket":
        guard let next = it.next(), !next.isEmpty else {
          throw HaiyinError.invalidArgument("--socket 缺少路径参数")
        }
        socketPath = next
      default:
        if arg.hasPrefix("-") {
          throw HaiyinError.invalidArgument("未知选项：\(arg)\n运行 haiyin host attach -h 查看用法。")
        }
        if sessionId == nil {
          sessionId = arg
        } else {
          throw HaiyinError.invalidArgument("多余参数：\(arg)\n运行 haiyin host attach -h 查看用法。")
        }
      }
    }

    guard let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty else {
      throw HaiyinError.invalidArgument("缺少会话 ID。\n用法：haiyin host attach <pty-session-id> [--socket <路径>]")
    }

    let stdinIsTTY = isatty(STDIN_FILENO) != 0
    let stdoutIsTTY = isatty(STDOUT_FILENO) != 0
    let initialSize = currentTerminalWindowSize()

    let client = try PtyHostClient.attach(
      sessionId: sid,
      columns: initialSize?.columns,
      rows: initialSize?.rows,
      socketPath: socketPath
    )
    defer { client.close() }

    // 屏蔽 SIGPIPE，防止 socket 断开时直接终止进程而跳过 termios 恢复
    signal(SIGPIPE, SIG_IGN)

    // 建立自唤醒信号管道（async-signal-safe）
    var sigPipe: [Int32] = [-1, -1]
    guard pipe(&sigPipe) == 0 else {
      throw HaiyinError.itermError("创建信号管道失败（errno \(errno)）")
    }
    let sigReadFd = sigPipe[0]
    let sigWriteFd = sigPipe[1]
    _ = fcntl(sigReadFd, F_SETFD, FD_CLOEXEC)
    _ = fcntl(sigWriteFd, F_SETFD, FD_CLOEXEC)
    _ = fcntl(sigReadFd, F_SETFL, fcntl(sigReadFd, F_GETFL, 0) | O_NONBLOCK)
    _ = fcntl(sigWriteFd, F_SETFL, fcntl(sigWriteFd, F_GETFL, 0) | O_NONBLOCK)
    hostAttachSignalWriteFd = sigWriteFd

    var oldWinch = sigaction()
    var oldHup = sigaction()
    var oldTerm = sigaction()
    var oldInt = sigaction()
    installAttachSignalHandler(SIGWINCH, previous: &oldWinch)
    installAttachSignalHandler(SIGHUP, previous: &oldHup)
    installAttachSignalHandler(SIGTERM, previous: &oldTerm)
    installAttachSignalHandler(SIGINT, previous: &oldInt)

    // 保存并切换终端到 raw mode，无论何种退出路径都保证恢复
    var origTermios = termios()
    var termiosRestored = true
    if stdinIsTTY, tcgetattr(STDIN_FILENO, &origTermios) == 0 {
      var raw = origTermios
      cfmakeraw(&raw)
      if tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 {
        termiosRestored = false
      }
    }

    func restoreTerminalIfNeeded() {
      guard !termiosRestored else { return }
      termiosRestored = true
      var restored = origTermios
      _ = tcsetattr(STDIN_FILENO, TCSANOW, &restored)
    }

    defer {
      restoreTerminalIfNeeded()
      hostAttachSignalWriteFd = -1
      _ = sigaction(SIGWINCH, &oldWinch, nil)
      _ = sigaction(SIGHUP, &oldHup, nil)
      _ = sigaction(SIGTERM, &oldTerm, nil)
      _ = sigaction(SIGINT, &oldInt, nil)
      close(sigReadFd)
      close(sigWriteFd)
    }

    // 仅设置终端标签标题（OSC 1），不打印普通文本行以免破坏全屏 TUI 屏幕坐标
    if stdoutIsTTY, let title = client.sessionInfo?.title {
      let safeTitle = ITermBridge.oscSafeTitle(title)
      if !safeTitle.isEmpty {
        let osc = Data("\u{1B}]1;\(safeTitle)\u{07}".utf8)
        _ = writeAllToFd(osc, fd: STDOUT_FILENO)
      }
    }

    enum ExitReason {
      case detachedByUser
      case detachedBySignal
      case sessionExited
      case disconnected
    }

    var exitReason: ExitReason = .disconnected
    var stdinOpen = true
    var rxBuffer = Data()
    var readBuf = [UInt8](repeating: 0, count: 8192)
    let sockFd = client.fileDescriptor

    loop: while sockFd >= 0 {
      var fds: [pollfd] = [
        pollfd(fd: sockFd, events: Int16(POLLIN), revents: 0),
        pollfd(fd: sigReadFd, events: Int16(POLLIN), revents: 0),
      ]
      if stdinOpen {
        fds.append(pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0))
      }

      let ready = poll(&fds, nfds_t(fds.count), -1)
      if ready < 0 {
        if errno == EINTR { continue }
        break loop
      }

      // 1. 先处理信号（窗口缩放、SIGHUP / SIGTERM / SIGINT）
      if (fds[1].revents & Int16(POLLIN)) != 0 {
        var sigBuf = [UInt8](repeating: 0, count: 64)
        var shouldResize = false
        var shouldDetach = false
        while true {
          let n = Darwin.read(sigReadFd, &sigBuf, sigBuf.count)
          if n > 0 {
            for b in sigBuf[0..<n] {
              if b == 1 {
                shouldResize = true
              } else {
                shouldDetach = true
              }
            }
          } else {
            break
          }
        }
        if shouldDetach {
          client.detach()
          exitReason = .detachedBySignal
          break loop
        }
        if shouldResize, let ws = currentTerminalWindowSize() {
          try? client.sendResize(columns: ws.columns, rows: ws.rows)
        }
      }

      // 2. 处理服务端发来的二进制帧（PTY 实时输出 / 会话退出）
      if (fds[0].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
        let n = Darwin.read(sockFd, &readBuf, readBuf.count)
        if n > 0 {
          rxBuffer.append(contentsOf: readBuf[0..<n])
          while true {
            let decoded: (frame: PtyAttachFrame, consumed: Int)?
            do {
              decoded = try PtyAttachFrame.decode(from: rxBuffer)
            } catch {
              exitReason = .disconnected
              break loop
            }
            guard let (frame, consumed) = decoded else { break }
            rxBuffer.removeFirst(consumed)
            switch frame.kind {
            case .data:
              if !frame.payload.isEmpty {
                _ = writeAllToFd(frame.payload, fd: STDOUT_FILENO)
              }
            case .exit:
              exitReason = .sessionExited
              break loop
            case .resize, .detach:
              break
            }
          }
        } else if n == 0 {
          exitReason = .disconnected
          break loop
        } else if errno != EINTR {
          exitReason = .disconnected
          break loop
        }
      }

      // 3. 处理本地键盘输入：识别 Ctrl+] (0x1D) 脱附，其余字节全量原样透传
      if stdinOpen && fds.count >= 3 && (fds[2].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
        let n = Darwin.read(STDIN_FILENO, &readBuf, readBuf.count)
        if n > 0 {
          let slice = readBuf[0..<n]
          if let detachIdx = slice.firstIndex(of: attachDetachControlByte) {
            if detachIdx > 0 {
              try? client.sendData(Data(slice[0..<detachIdx]))
            }
            client.detach()
            exitReason = .detachedByUser
            break loop
          }
          do {
            try client.sendData(Data(slice))
          } catch {
            exitReason = .disconnected
            break loop
          }
        } else if n == 0 {
          stdinOpen = false
        } else if errno != EINTR {
          stdinOpen = false
        }
      }
    }

    client.close()
    restoreTerminalIfNeeded()

    switch exitReason {
    case .detachedByUser:
      writeErr("\n已断开终端视图，后台会话仍在运行。")
      return 0
    case .sessionExited:
      writeErr("\n后台会话已结束。")
      return 0
    case .detachedBySignal, .disconnected:
      return 0
    }
  }

  private static func installAttachSignalHandler(_ sig: Int32, previous: inout sigaction) {
    var action = sigaction()
    action.__sigaction_u.__sa_handler = hostAttachSignalHandler
    sigemptyset(&action.sa_mask)
    action.sa_flags = 0
    _ = sigaction(sig, &action, &previous)
  }

  private static func currentTerminalWindowSize() -> (columns: UInt16, rows: UInt16)? {
    var ws = winsize()
    let fd: Int32 = isatty(STDOUT_FILENO) != 0 ? STDOUT_FILENO : STDIN_FILENO
    guard isatty(fd) != 0 else { return nil }
    guard ioctl(fd, tiocgwinszRequest, &ws) == 0, ws.ws_col > 0, ws.ws_row > 0 else {
      return nil
    }
    return (ws.ws_col, ws.ws_row)
  }

  @discardableResult
  private static func writeAllToFd(_ data: Data, fd: Int32) -> Bool {
    data.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return true }
      var offset = 0
      while offset < rawBuf.count {
        let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
        if written > 0 {
          offset += written
          continue
        }
        if written < 0 && errno == EINTR {
          continue
        }
        if written < 0 && errno == EAGAIN {
          Thread.sleep(forTimeInterval: 0.005)
          continue
        }
        return false
      }
      return true
    }
  }

  private static func parseCommonOptions(_ args: [String], subcommand: String) throws -> (json: Bool, socketPath: String) {
    var jsonMode = false
    var socketPath = HaiyinPaths.hostSocketFile
    var it = args.makeIterator()
    while let arg = it.next() {
      switch arg {
      case "--json":
        jsonMode = true
      case "--socket":
        guard let next = it.next(), !next.isEmpty else {
          throw HaiyinError.invalidArgument("--socket 缺少路径参数")
        }
        socketPath = next
      default:
        throw HaiyinError.invalidArgument("未知选项：\(arg)\n运行 haiyin host \(subcommand) -h 查看用法。")
      }
    }
    return (jsonMode, socketPath)
  }

  private static func printJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(value)
    if let text = String(data: data, encoding: .utf8) {
      print(text)
    }
  }

  private static func writeErr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
  }
}
