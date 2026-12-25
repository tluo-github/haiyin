import Darwin
import Foundation

@_silgen_name("fork")
private func darwinFork() -> pid_t

/// macOS `<sys/ttycom.h>` 中 `TIOCSCTTY = _IO('t', 97)`
private let tiocscttyRequest: UInt = 0x2000_7461
/// macOS `<sys/ttycom.h>` 中 `TIOCSWINSZ = _IOW('t', 103, struct winsize)`
private let tiocswinszRequest: UInt = 0x8008_7467

/// 单个原生 POSIX PTY 会话：
/// - 通过 `openpty` 分配伪终端（默认 120×36），子进程以独立会话组（`setsid` + `TIOCSCTTY`）启动，
///   确保 `stop()` 时整组 `kill(-pgid, SIGTERM)` → 2 秒后 `SIGKILL` 彻底回收进程树。
/// - 显式注入 `HAIYIN_PANE_ID`、`TERM`、`COLORTERM`，显式移除 `ITERM_SESSION_ID`。
/// - 后台读线程持续 drain `masterFd`，剥离 ANSI/OSC 后写入 32KB 环形缓冲（仅作排错输出，绝不猜状态）。
public final class PtySession: @unchecked Sendable {
  public static let defaultColumns: UInt16 = 120
  public static let defaultRows: UInt16 = 36
  public static let ringBufferCapacity: Int = 32 * 1024
  public static let rawRingBufferCapacity: Int = 128 * 1024

  private struct AttachSubscriber {
    let onData: (Data) -> Void
    let onClose: ((Int32?) -> Void)?
  }

  public let sessionId: String
  public let pid: Int32
  public let pgid: Int32
  public let tty: String
  public let initialDirectory: String
  public let startedAt: String

  private let stateLock = NSLock()
  private let writeLock = NSLock()
  private let exitSemaphore = DispatchSemaphore(value: 0)
  private let drainDoneSemaphore = DispatchSemaphore(value: 0)

  private var masterFd: Int32
  private var _alive: Bool = true
  private var _title: String
  private var _exitStatus: Int32?
  private var outputBytes: [UInt8] = []
  private var rawOutputRing: [UInt8] = []
  private var attachSubscribers: [UUID: AttachSubscriber] = [:]
  private var ansiRemainder: String = ""
  private var exitCallbackFired = false
  private var onExit: ((String) -> Void)?

  public var isAlive: Bool {
    stateLock.withLock { _alive }
  }

  public var title: String {
    stateLock.withLock { _title }
  }

  public var exitStatus: Int32? {
    stateLock.withLock { _exitStatus }
  }

  /// 生成后台 PTY 启动脚本：补全常用 PATH、禁用自动改标题、`cd <dir>` 后运行命令，
  /// 命令结束后自然退出（绝不 `exec /bin/zsh -l` 残留空闲 shell）。
  public static func launchScriptBody(
    command: String,
    directory: String,
    title: String? = nil,
    scriptRemovesItself: Bool = true
  ) -> String {
    let q = HaiyinPaths.shellQuote
    var lines: [String] = ["#!/bin/zsh"]
    if scriptRemovesItself {
      lines.append("rm -f \"$0\"")
    }
    lines.append("export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH\"")
    lines.append("export DISABLE_AUTO_TITLE=true")
    lines.append("export CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1")
    lines += [
      "if ! cd \(q(directory)); then",
      "  printf '工作目录不存在：%s\\n' \(q(directory)) >&2",
      "  exit 1",
      "fi",
    ]
    let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
    if !cmd.isEmpty {
      lines.append(cmd)
    }
    return lines.joined(separator: "\n") + "\n"
  }

  /// 构建子进程环境变量：注入 `HAIYIN_PANE_ID`、`TERM`、`COLORTERM`，显式移除 `ITERM_SESSION_ID`。
  public static func buildEnvironment(
    sessionId: String,
    base: [String: String] = ProcessInfo.processInfo.environment
  ) -> [String: String] {
    var env = base
    env.removeValue(forKey: "ITERM_SESSION_ID")
    env["HAIYIN_PANE_ID"] = sessionId
    env["TERM"] = "xterm-256color"
    env["COLORTERM"] = "truecolor"
    return env
  }

  public init(
    sessionId: String = PtyHostProtocol.makeSessionId(),
    command: String,
    directory: String,
    title: String? = nil,
    columns: UInt16 = PtySession.defaultColumns,
    rows: UInt16 = PtySession.defaultRows,
    baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
    onExit: ((String) -> Void)? = nil
  ) throws {
    let trimmedCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedCmd.isEmpty else {
      throw HaiyinError.invalidArgument("启动后台 PTY 会话需要提供非空命令")
    }
    let expandedDir = HaiyinPaths.normalizePath(directory)
    var isDir: ObjCBool = false
    guard !expandedDir.isEmpty,
          FileManager.default.fileExists(atPath: expandedDir, isDirectory: &isDir),
          isDir.boolValue else {
      throw HaiyinError.invalidArgument("工作目录不存在：\(directory)")
    }

    let cleanTitle = ITermBridge.normalizeTitle(title)
    let scriptPath = try Self.writeLaunchScript(
      sessionId: sessionId,
      command: trimmedCmd,
      directory: expandedDir,
      title: cleanTitle.isEmpty ? nil : cleanTitle
    )

    var mfd: Int32 = -1
    var sfd: Int32 = -1
    var nameBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
    var ws = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
    guard openpty(&mfd, &sfd, &nameBuf, nil, &ws) == 0 else {
      let err = errno
      try? FileManager.default.removeItem(atPath: scriptPath)
      throw HaiyinError.itermError("openpty 失败（errno \(err)：\(String(cString: strerror(err)))）")
    }

    _ = fcntl(mfd, F_SETFD, FD_CLOEXEC)
    let ttyPath = String(cString: nameBuf)

    // fork 前在父进程完成全部内存分配与 C 字符串构建，保证子进程仅执行 async-signal-safe 系统调用
    let execPath = strdup("/bin/zsh")
    let cDir = strdup(expandedDir)
    let argvStrings = ["/bin/zsh", scriptPath]
    var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
    argv.append(nil)

    let envDict = Self.buildEnvironment(sessionId: sessionId, base: baseEnvironment)
    var envp: [UnsafeMutablePointer<CChar>?] = envDict.map { strdup("\($0.key)=\($0.value)") }
    envp.append(nil)

    defer {
      if let execPath { free(execPath) }
      if let cDir { free(cDir) }
      for ptr in argv where ptr != nil { free(ptr) }
      for ptr in envp where ptr != nil { free(ptr) }
    }

    let childPid = darwinFork()
    if childPid < 0 {
      let err = errno
      close(mfd)
      close(sfd)
      try? FileManager.default.removeItem(atPath: scriptPath)
      throw HaiyinError.itermError("fork 失败（errno \(err)：\(String(cString: strerror(err)))）")
    }

    if childPid == 0 {
      // 子进程：脱离原会话组并绑定 slave 作为控制终端
      close(mfd)
      _ = setsid()
      _ = ioctl(sfd, tiocscttyRequest, 0)
      _ = dup2(sfd, STDIN_FILENO)
      _ = dup2(sfd, STDOUT_FILENO)
      _ = dup2(sfd, STDERR_FILENO)
      if sfd > STDERR_FILENO {
        close(sfd)
      }
      // 清理可能继承的其他文件描述符，避免阻塞父进程管道或 socket
      for fd in Int32(3)..<Int32(256) {
        close(fd)
      }
      if let cDir {
        _ = chdir(cDir)
      }
      if let execPath {
        argv.withUnsafeMutableBufferPointer { argvBuf in
          envp.withUnsafeMutableBufferPointer { envpBuf in
            _ = execve(execPath, argvBuf.baseAddress, envpBuf.baseAddress)
          }
        }
      }
      _exit(127)
    }

    // 父进程：关闭 slave 端，保留 master 端
    close(sfd)

    self.sessionId = sessionId
    self.pid = childPid
    self.pgid = childPid
    self.tty = ttyPath
    self.initialDirectory = expandedDir
    self.startedAt = HaiyinTime.nowISO()
    self.masterFd = mfd
    self._title = cleanTitle.isEmpty ? URL(fileURLWithPath: expandedDir).lastPathComponent : cleanTitle
    self.onExit = onExit

    startDrainThread(fd: mfd)
    startWaitThread()
  }

  deinit {
    closeMasterIfOpen()
  }

  /// 更新会话标题
  public func rename(_ newTitle: String) throws {
    let clean = ITermBridge.normalizeTitle(newTitle)
    guard !clean.isEmpty else {
      throw HaiyinError.invalidArgument("请输入标签标题")
    }
    stateLock.withLock {
      _title = clean
    }
  }

  /// 获取当前会话元信息快照（优先读内核 tty 最新工作目录，读不到时回退启动目录）
  public func snapshotInfo() -> PtySessionInfo {
    let (alive, title) = stateLock.withLock { (_alive, _title) }
    let cwd = alive ? (ProcessScanner.cwdForTTY(tty) ?? initialDirectory) : initialDirectory
    return PtySessionInfo(
      sessionId: sessionId,
      pid: pid,
      pgid: pgid,
      tty: tty,
      cwd: cwd,
      title: title,
      startedAt: startedAt,
      alive: alive
    )
  }

  /// 读取 32KB 环形缓冲里的最近输出（已剥离 ANSI/OSC 控制序列，仅用于排错查看）
  public func recentOutput(maxBytes: Int = PtySession.ringBufferCapacity) -> String {
    let limit = max(0, min(maxBytes, Self.ringBufferCapacity))
    return stateLock.withLock {
      guard limit > 0, !outputBytes.isEmpty else { return "" }
      if outputBytes.count <= limit {
        return String(decoding: outputBytes, as: UTF8.self)
      }
      var start = outputBytes.count - limit
      // 对齐到合法 UTF-8 字符起始字节（跳过续字节 10xxxxxx）
      while start < outputBytes.count && (outputBytes[start] & 0xC0) == 0x80 {
        start += 1
      }
      return String(decoding: outputBytes[start...], as: UTF8.self)
    }
  }

  /// 读取 128KB 原始字节环形缓冲的快照（含全部 ANSI/OSC 控制序列，供 attach 恢复屏幕上下文）
  public func recentRawOutput(maxBytes: Int = PtySession.rawRingBufferCapacity) -> Data {
    let limit = max(0, min(maxBytes, Self.rawRingBufferCapacity))
    return stateLock.withLock {
      guard limit > 0, !rawOutputRing.isEmpty else { return Data() }
      if rawOutputRing.count <= limit {
        return Data(rawOutputRing)
      }
      return Data(rawOutputRing[(rawOutputRing.count - limit)...])
    }
  }

  /// 注册实时附着订阅者：返回订阅 ID 与当前 128KB 原始字节快照；
  /// 会话自然退出或被 `stop()` 时通过 `onClose` 通知所有订阅者关闭连接。
  public func addAttachSubscriber(
    _ handler: @escaping (Data) -> Void,
    onClose: ((Int32?) -> Void)? = nil
  ) -> (id: UUID, snapshot: Data) {
    let id = UUID()
    let (snapshot, alreadyExited, exitCode): (Data, Bool, Int32?) = stateLock.withLock {
      let snap = Data(rawOutputRing)
      if _alive {
        attachSubscribers[id] = AttachSubscriber(onData: handler, onClose: onClose)
        return (snap, false, nil)
      }
      return (snap, true, _exitStatus)
    }
    if alreadyExited {
      onClose?(exitCode)
    }
    return (id: id, snapshot: snapshot)
  }

  /// 移除实时附着订阅者（只断开订阅，绝不影响后台 PTY 会话运行）
  public func removeAttachSubscriber(_ id: UUID) {
    stateLock.withLock {
      _ = attachSubscribers.removeValue(forKey: id)
    }
  }

  /// 原样透传原始字节到 PTY master（供键盘输入、Esc、Ctrl+C、方向键、中文输入等透传）
  public func writeRaw(_ data: Data) throws {
    guard !data.isEmpty else { return }
    try writeLock.withLock {
      try writeAllLocked(data)
    }
  }

  /// 同步调整 PTY 窗口尺寸并向子进程组发送 `SIGWINCH`，触发底层 TUI 立即按新尺寸重绘整屏
  public func resize(columns: UInt16, rows: UInt16) throws {
    guard columns > 0, rows > 0 else { return }
    var ws = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
    let ioctlResult: (alive: Bool, rc: Int32, err: Int32) = stateLock.withLock {
      guard _alive, masterFd >= 0 else {
        return (false, -1, 0)
      }
      let rc = ioctl(masterFd, tiocswinszRequest, &ws)
      return (true, rc, rc == 0 ? 0 : errno)
    }
    guard ioctlResult.alive else {
      throw HaiyinError.targetOffline(name: sessionId)
    }
    guard ioctlResult.rc == 0 else {
      throw HaiyinError.itermError(
        "设置 PTY 窗口尺寸失败（\(columns)x\(rows)，errno \(ioctlResult.err)：\(String(cString: strerror(ioctlResult.err)))）"
      )
    }
    _ = kill(-pgid, SIGWINCH)
  }

  /// 投递单行文本并按字数延迟后回车（换行符压平为空格）
  public func sendLine(_ text: String) throws {
    let singleLine = text
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
      .trimmingCharacters(in: .whitespaces)
    guard !singleLine.isEmpty else { return }

    try writeLock.withLock {
      try writeAllLocked(Data(singleLine.utf8))
      Thread.sleep(forTimeInterval: ITermBridge.enterDelay(forTextLength: singleLine.count))
      try writeAllLocked(Data([0x0D]))
    }
  }

  /// 以终端括号粘贴（`ESC[200~`…`ESC[201~`）写入正文，稍等后发送回车
  public func pasteText(_ text: String) throws {
    let normalized = text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

    let payload = "\u{1B}[200~" + normalized + "\u{1B}[201~"
    try writeLock.withLock {
      try writeAllLocked(Data(payload.utf8))
      Thread.sleep(forTimeInterval: ITermBridge.enterDelay(forTextLength: normalized.count) + 0.3)
      try writeAllLocked(Data([0x0D]))
    }
  }

  /// 发送一次回车（`\r`）
  public func pressEnter() throws {
    try writeLock.withLock {
      try writeAllLocked(Data([0x0D]))
    }
  }

  /// 发送一次 Esc（`0x1B`）
  public func pressEscape() throws {
    try writeLock.withLock {
      try writeAllLocked(Data([0x1B]))
    }
  }

  /// 发送一次 Ctrl+C（`0x03`，用于清空 CLI 输入框残留内容）
  public func pressCtrlC() throws {
    try writeLock.withLock {
      try writeAllLocked(Data([0x03]))
    }
  }

  /// 停止会话：向整组发 `SIGTERM`，等待 `graceSeconds`（默认 2 秒）后仍存活则补发 `SIGKILL`，彻底回收进程树。
  public func stop(graceSeconds: TimeInterval = 2.0) {
    if !isAlive {
      let remainingClosers = drainSubscribersForExit()
      for onClose in remainingClosers.closers {
        onClose(remainingClosers.status)
      }
      closeMasterIfOpen()
      return
    }

    _ = kill(-pgid, SIGTERM)
    let waitResult = exitSemaphore.wait(timeout: .now() + max(0.1, graceSeconds))
    if waitResult == .timedOut && isAlive {
      _ = kill(-pgid, SIGKILL)
      _ = exitSemaphore.wait(timeout: .now() + 2.0)
    }
    // 唤醒可能已收到退出信号的后续等待者（幂等）
    if !isAlive {
      exitSemaphore.signal()
    }
    let remainingClosers = drainSubscribersForExit()
    for onClose in remainingClosers.closers {
      onClose(remainingClosers.status)
    }
    closeMasterIfOpen()
  }

  // MARK: - 内部实现

  private func writeAllLocked(_ data: Data) throws {
    guard !data.isEmpty else { return }
    let (fd, alive) = stateLock.withLock { (masterFd, _alive) }
    guard alive, fd >= 0 else {
      throw HaiyinError.targetOffline(name: sessionId)
    }

    try data.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return }
      var offset = 0
      while offset < rawBuf.count {
        let written = write(fd, base.advanced(by: offset), rawBuf.count - offset)
        if written > 0 {
          offset += written
          continue
        }
        if written < 0 && errno == EINTR {
          continue
        }
        if written < 0 && errno == EAGAIN {
          Thread.sleep(forTimeInterval: 0.01)
          continue
        }
        throw HaiyinError.targetOffline(name: sessionId)
      }
    }
  }

  private func startDrainThread(fd: Int32) {
    let thread = Thread { [weak self] in
      defer { self?.drainDoneSemaphore.signal() }
      var buf = [UInt8](repeating: 0, count: 4096)
      while true {
        let n = read(fd, &buf, buf.count)
        if n > 0 {
          guard let self else { break }
          let rawSlice = buf[0..<n]
          let rawData = Data(rawSlice)
          let chunk = String(decoding: rawSlice, as: UTF8.self)
          // 先在锁内写环形缓冲并拷贝订阅者列表，释放 stateLock 后再广播，避免持锁外部写入死锁
          let subscribers = self.appendOutputAndCollectSubscribers(rawSlice: rawSlice, textChunk: chunk)
          for notify in subscribers {
            notify(rawData)
          }
        } else if n < 0 && errno == EINTR {
          continue
        } else {
          break
        }
      }
      self?.flushOutputRemainder()
    }
    thread.name = "haiyin.pty.drain.\(sessionId)"
    thread.qualityOfService = .utility
    thread.start()
  }

  private func startWaitThread() {
    let childPid = self.pid
    let sid = self.sessionId
    let thread = Thread { [weak self] in
      var status: Int32 = 0
      while true {
        let ret = waitpid(childPid, &status, 0)
        if ret < 0 && errno == EINTR {
          continue
        }
        break
      }
      guard let self else { return }
      // 短等 drain 线程排空残余 PTY 缓冲，避免短命命令最后几行输出丢失
      _ = self.drainDoneSemaphore.wait(timeout: .now() + 0.2)
      let (callback, closeCallbacks): (((String) -> Void)?, [(Int32?) -> Void]) = self.stateLock.withLock {
        self._alive = false
        self._exitStatus = status
        if self.masterFd >= 0 {
          close(self.masterFd)
          self.masterFd = -1
        }
        let closers = self.attachSubscribers.values.compactMap(\.onClose)
        self.attachSubscribers.removeAll()
        let exitCb: ((String) -> Void)?
        if !self.exitCallbackFired {
          self.exitCallbackFired = true
          exitCb = self.onExit
        } else {
          exitCb = nil
        }
        return (exitCb, closers)
      }
      for onClose in closeCallbacks {
        onClose(status)
      }
      self.exitSemaphore.signal()
      callback?(sid)
    }
    thread.name = "haiyin.pty.wait.\(sessionId)"
    thread.qualityOfService = .utility
    thread.start()
  }

  private func drainSubscribersForExit() -> (closers: [(Int32?) -> Void], status: Int32?) {
    stateLock.withLock {
      let closers = attachSubscribers.values.compactMap(\.onClose)
      attachSubscribers.removeAll()
      return (closers, _exitStatus)
    }
  }

  private func flushOutputRemainder() {
    stateLock.withLock {
      guard !ansiRemainder.isEmpty else { return }
      let cleaned = PtyHostProtocol.stripANSI(ansiRemainder)
      ansiRemainder = ""
      guard !cleaned.isEmpty else { return }
      outputBytes.append(contentsOf: cleaned.utf8)
      if outputBytes.count > Self.ringBufferCapacity {
        var drop = outputBytes.count - Self.ringBufferCapacity
        while drop < outputBytes.count && (outputBytes[drop] & 0xC0) == 0x80 {
          drop += 1
        }
        outputBytes.removeFirst(drop)
      }
    }
  }

  private func appendOutputAndCollectSubscribers(
    rawSlice: ArraySlice<UInt8>,
    textChunk: String
  ) -> [(Data) -> Void] {
    stateLock.withLock {
      // 1. 追加原始字节到 128KB 环形缓冲（保留全部 ANSI/OSC 控制序列）
      rawOutputRing.append(contentsOf: rawSlice)
      if rawOutputRing.count > Self.rawRingBufferCapacity {
        rawOutputRing.removeFirst(rawOutputRing.count - Self.rawRingBufferCapacity)
      }

      // 2. 剥离 ANSI/OSC 追加到 32KB 纯文本环形缓冲（供 tail 排错）
      let combined = ansiRemainder + textChunk
      let parsed = PtyHostProtocol.stripANSIWithRemainder(combined)
      ansiRemainder = parsed.remainder
      if !parsed.cleaned.isEmpty {
        outputBytes.append(contentsOf: parsed.cleaned.utf8)
        if outputBytes.count > Self.ringBufferCapacity {
          var drop = outputBytes.count - Self.ringBufferCapacity
          while drop < outputBytes.count && (outputBytes[drop] & 0xC0) == 0x80 {
            drop += 1
          }
          outputBytes.removeFirst(drop)
        }
      }

      // 3. 拷贝订阅者闭包，释放锁后再回调
      return attachSubscribers.values.map(\.onData)
    }
  }

  private func closeMasterIfOpen() {
    stateLock.withLock {
      if masterFd >= 0 {
        close(masterFd)
        masterFd = -1
      }
    }
  }

  private static func writeLaunchScript(
    sessionId: String,
    command: String,
    directory: String,
    title: String?
  ) throws -> String {
    let name = "hy-pty-\(sessionId)-\(UUID().uuidString.prefix(8).lowercased()).zsh"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    let body = launchScriptBody(command: command, directory: directory, title: title)
    try body.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    return url.path
  }
}
