import Darwin
import Foundation

@_silgen_name("fork")
private func darwinClientFork() -> pid_t

/// `haiyin host attach` 连接与握手阶段的专用错误类型
public enum PtyHostAttachError: Error, Equatable, LocalizedError {
  case daemonNotRunning(String)
  case unsupportedByDaemon
  case sessionNotFound(String)
  case protocolError(String)

  public var errorDescription: String? {
    switch self {
    case let .daemonNotRunning(path):
      return "后台 PTY 守护进程未运行或无法连接（\(path)）"
    case .unsupportedByDaemon:
      return "当前后台托管服务为旧版，重启海印或新开会话后即可无损附着"
    case let .sessionNotFound(sid):
      return "找不到活跃的后台 PTY 会话：\(sid)"
    case let .protocolError(msg):
      return msg
    }
  }
}

/// 已升级为全双工二进制帧流的 `attach` 客户端连接（供 `haiyin host attach` 与单测直接驱动）。
/// 关闭或脱附仅结束当前客户端连接，绝不停止后台 `PtySession`。
public final class PtyAttachClient: @unchecked Sendable {
  private let lock = NSLock()
  private var _fd: Int32
  public let sessionId: String
  public let sessionInfo: PtySessionInfo?

  init(fd: Int32, sessionId: String, sessionInfo: PtySessionInfo?) {
    self._fd = fd
    self.sessionId = sessionId
    self.sessionInfo = sessionInfo
  }

  deinit {
    close()
  }

  /// 当前底层 socket 文件描述符（供 `poll` 多路复用读取；已关闭时返回 -1）
  public var fileDescriptor: Int32 {
    lock.withLock { _fd }
  }

  /// 发送原始键盘输入字节帧（`0x01`）
  public func sendData(_ data: Data) throws {
    guard !data.isEmpty else { return }
    try sendFrame(.data(data))
  }

  /// 发送窗口尺寸变更帧（`0x02`）
  public func sendResize(columns: UInt16, rows: UInt16) throws {
    guard columns > 0, rows > 0 else { return }
    try sendFrame(.resize(columns: columns, rows: rows))
  }

  /// 发送主动脱附帧（`0x03`）并关闭客户端连接（不停止后台会话）
  public func detach() {
    let fd = lock.withLock { _fd }
    if fd >= 0 {
      _ = PtyAttachFrame.write(.detach(), to: fd)
    }
    close()
  }

  /// 发送任意帧
  public func sendFrame(_ frame: PtyAttachFrame) throws {
    let fd = lock.withLock { _fd }
    guard fd >= 0 else {
      throw PtyHostAttachError.protocolError("attach 连接已关闭")
    }
    guard PtyAttachFrame.write(frame, to: fd) else {
      throw PtyHostAttachError.protocolError("向后台 PTY 守护进程写入帧失败（errno \(errno)）")
    }
  }

  /// 阻塞读取下一帧；对端正常关闭返回 `nil`。
  public func readFrame() throws -> PtyAttachFrame? {
    let fd = lock.withLock { _fd }
    guard fd >= 0 else { return nil }
    return try PtyAttachFrame.read(from: fd)
  }

  /// 关闭底层连接（幂等；不停止后台会话）
  public func close() {
    let fdToClose: Int32 = lock.withLock {
      let current = _fd
      _fd = -1
      return current
    }
    if fdToClose >= 0 {
      _ = Darwin.shutdown(fdToClose, SHUT_RDWR)
      Darwin.close(fdToClose)
    }
  }
}

/// 后台 PTY 托管守护进程同步客户端（供 `HaiyinCore`、`haiyin` CLI 与 `HaiyinApp` 共用）。
/// - `ping` / `listIfRunning` / `shutdown` 绝不触发拉起守护进程。
/// - 其余动作在守护进程未运行时按需静默以独立会话组（double-fork + `setsid`）拉起 `haiyin host daemon`，
///   确保海印 App 退出或重装都不会杀死在跑会话。
public enum PtyHostClient {
  private static let launchLock = NSLock()

  /// 探测守护进程是否在线，在线返回其 PID，否则返回 nil（绝不触发自启）。
  public static func ping(
    socketPath: String = HaiyinPaths.hostSocketFile,
    timeout: TimeInterval = 1.0
  ) -> Int32? {
    guard FileManager.default.fileExists(atPath: socketPath) else { return nil }
    guard let resp = try? sendOnce(PtyHostRequest(action: .ping), socketPath: socketPath, timeout: timeout),
          resp.ok else {
      return nil
    }
    return resp.pid ?? 0
  }

  /// 列出活跃后台 PTY 会话：socket 不存在或连不上直接返回 `[]`，绝不触发拉起守护进程。
  public static func listIfRunning(
    socketPath: String = HaiyinPaths.hostSocketFile,
    timeout: TimeInterval = 2.0
  ) -> [PtySessionInfo] {
    guard FileManager.default.fileExists(atPath: socketPath) else { return [] }
    guard let resp = try? sendOnce(PtyHostRequest(action: .list), socketPath: socketPath, timeout: timeout),
          resp.ok else {
      return []
    }
    return resp.sessions ?? []
  }

  /// 启动一个新的后台 PTY 会话（必要时按需静默自启守护进程）。
  public static func start(
    command: String,
    directory: String,
    title: String? = nil,
    socketPath: String = HaiyinPaths.hostSocketFile,
    autoStart: Bool = true,
    timeout: TimeInterval = 15.0
  ) throws -> PtySessionInfo {
    let req = PtyHostRequest(action: .start, command: command, directory: directory, title: title)
    let resp = try sendWithOptionalAutoStart(req, socketPath: socketPath, autoStart: autoStart, timeout: timeout)
    guard resp.ok, let session = resp.session else {
      throw mapError(resp, sessionId: nil)
    }
    return session
  }

  /// 向指定后台 PTY 会话投递单行文本并回车。
  public static func sendLine(
    sessionId: String,
    text: String,
    socketPath: String = HaiyinPaths.hostSocketFile,
    autoStart: Bool = true,
    timeout: TimeInterval = 15.0
  ) throws {
    let req = PtyHostRequest(action: .sendLine, sessionId: sessionId, text: text)
    let resp = try sendWithOptionalAutoStart(req, socketPath: socketPath, autoStart: autoStart, timeout: timeout)
    guard resp.ok else { throw mapError(resp, sessionId: sessionId) }
  }

  /// 向指定后台 PTY 会话以括号粘贴写入正文并回车。
  public static func pasteText(
    sessionId: String,
    text: String,
    socketPath: String = HaiyinPaths.hostSocketFile,
    autoStart: Bool = true,
    timeout: TimeInterval = 15.0
  ) throws {
    let req = PtyHostRequest(action: .pasteText, sessionId: sessionId, text: text)
    let resp = try sendWithOptionalAutoStart(req, socketPath: socketPath, autoStart: autoStart, timeout: timeout)
    guard resp.ok else { throw mapError(resp, sessionId: sessionId) }
  }

  /// 向指定后台 PTY 会话发送一次回车。
  public static func pressEnter(
    sessionId: String,
    socketPath: String = HaiyinPaths.hostSocketFile,
    autoStart: Bool = true,
    timeout: TimeInterval = 15.0
  ) throws {
    let req = PtyHostRequest(action: .pressEnter, sessionId: sessionId)
    let resp = try sendWithOptionalAutoStart(req, socketPath: socketPath, autoStart: autoStart, timeout: timeout)
    guard resp.ok else { throw mapError(resp, sessionId: sessionId) }
  }

  /// 向指定后台 PTY 会话发送一次 Esc。
  public static func pressEscape(
    sessionId: String,
    socketPath: String = HaiyinPaths.hostSocketFile,
    autoStart: Bool = true,
    timeout: TimeInterval = 15.0
  ) throws {
    let req = PtyHostRequest(action: .pressEscape, sessionId: sessionId)
    let resp = try sendWithOptionalAutoStart(req, socketPath: socketPath, autoStart: autoStart, timeout: timeout)
    guard resp.ok else { throw mapError(resp, sessionId: sessionId) }
  }

  /// 向指定后台 PTY 会话发送一次 Ctrl+C（`0x03`）。
  public static func pressCtrlC(
    sessionId: String,
    socketPath: String = HaiyinPaths.hostSocketFile,
    autoStart: Bool = true,
    timeout: TimeInterval = 15.0
  ) throws {
    let req = PtyHostRequest(action: .pressCtrlC, sessionId: sessionId)
    let resp = try sendWithOptionalAutoStart(req, socketPath: socketPath, autoStart: autoStart, timeout: timeout)
    guard resp.ok else { throw mapError(resp, sessionId: sessionId) }
  }

  /// 更新指定后台 PTY 会话的标题。
  public static func rename(
    sessionId: String,
    title: String,
    socketPath: String = HaiyinPaths.hostSocketFile,
    autoStart: Bool = true,
    timeout: TimeInterval = 15.0
  ) throws {
    let req = PtyHostRequest(action: .rename, sessionId: sessionId, title: title)
    let resp = try sendWithOptionalAutoStart(req, socketPath: socketPath, autoStart: autoStart, timeout: timeout)
    guard resp.ok else { throw mapError(resp, sessionId: sessionId) }
  }

  /// 停止指定后台 PTY 会话（整组进程树回收）。
  public static func stop(
    sessionId: String,
    socketPath: String = HaiyinPaths.hostSocketFile,
    autoStart: Bool = true,
    timeout: TimeInterval = 15.0
  ) throws {
    let req = PtyHostRequest(action: .stop, sessionId: sessionId)
    let resp = try sendWithOptionalAutoStart(req, socketPath: socketPath, autoStart: autoStart, timeout: timeout)
    guard resp.ok else { throw mapError(resp, sessionId: sessionId) }
  }

  /// 读取指定后台 PTY 会话最近输出（已剥离 ANSI/OSC，仅排错查看）。
  public static func tail(
    sessionId: String,
    maxBytes: Int = PtySession.ringBufferCapacity,
    socketPath: String = HaiyinPaths.hostSocketFile,
    autoStart: Bool = true,
    timeout: TimeInterval = 10.0
  ) throws -> String {
    let req = PtyHostRequest(action: .tail, sessionId: sessionId, maxBytes: maxBytes)
    let resp = try sendWithOptionalAutoStart(req, socketPath: socketPath, autoStart: autoStart, timeout: timeout)
    guard resp.ok else { throw mapError(resp, sessionId: sessionId) }
    return resp.output ?? ""
  }

  /// 停止守护进程（绝不触发自启）。返回 `true` 表示已发出停止指令，`false` 表示守护进程原本未运行。
  @discardableResult
  public static func shutdown(
    socketPath: String = HaiyinPaths.hostSocketFile,
    timeout: TimeInterval = 5.0
  ) throws -> Bool {
    guard FileManager.default.fileExists(atPath: socketPath) else { return false }
    do {
      let resp = try sendOnce(PtyHostRequest(action: .shutdown), socketPath: socketPath, timeout: timeout)
      guard resp.ok else { throw mapError(resp, sessionId: nil) }
      return true
    } catch TransportError.connectFailed {
      return false
    }
  }

  /// 无损附着到正在运行的后台 PTY 会话：握手成功后连接升级为全双工 `PtyAttachFrame` 帧流（绝不触发自启）。
  public static func attach(
    sessionId: String,
    columns: UInt16? = nil,
    rows: UInt16? = nil,
    socketPath: String = HaiyinPaths.hostSocketFile,
    timeout: TimeInterval = 10.0
  ) throws -> PtyAttachClient {
    let trimmedId = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedId.isEmpty else {
      throw HaiyinError.invalidArgument("请提供要附着的后台 PTY 会话 ID")
    }
    guard FileManager.default.fileExists(atPath: socketPath) else {
      throw PtyHostAttachError.daemonNotRunning(socketPath)
    }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw PtyHostAttachError.protocolError("创建客户端 Socket 失败（errno \(errno)）")
    }
    var ownershipTransferred = false
    defer {
      if !ownershipTransferred {
        close(fd)
      }
    }

    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    PtyHostServer.setSocketTimeout(fd: fd, seconds: timeout)

    var addr = try PtyHostServer.makeUnixAddress(path: socketPath)
    let rc = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard rc == 0 else {
      throw PtyHostAttachError.daemonNotRunning(socketPath)
    }

    let req = PtyHostRequest(
      action: .attach,
      sessionId: trimmedId,
      columns: columns,
      rows: rows
    )
    var payload = try JSONEncoder().encode(req)
    payload.append(0x0A)
    guard PtyHostServer.writeAll(payload, to: fd) else {
      throw PtyHostAttachError.protocolError("发送 attach 握手请求失败（errno \(errno)）")
    }

    // 必须逐字节读到首个换行符，避免吞掉紧随其后的首帧 snapshot 二进制字节
    guard let lineData = PtyHostServer.readLineExact(from: fd, maxBytes: 1024 * 1024) else {
      throw PtyHostAttachError.protocolError("后台 PTY 守护进程未返回 attach 握手响应")
    }
    let resp: PtyHostResponse
    do {
      resp = try JSONDecoder().decode(PtyHostResponse.self, from: lineData)
    } catch {
      throw PtyHostAttachError.protocolError("解析 attach 握手响应失败：\(error.localizedDescription)")
    }

    guard resp.ok else {
      if resp.notFound == true {
        throw PtyHostAttachError.sessionNotFound(trimmedId)
      }
      if isLegacyUnsupportedAttachError(resp.error) {
        throw PtyHostAttachError.unsupportedByDaemon
      }
      throw PtyHostAttachError.protocolError(resp.error ?? "attach 握手失败")
    }

    // 握手成功后取消接收超时，进入无限期全双工帧流模式
    PtyHostServer.setSocketTimeouts(fd: fd, receiveSeconds: 0, sendSeconds: 10)
    ownershipTransferred = true
    return PtyAttachClient(fd: fd, sessionId: trimmedId, sessionInfo: resp.session)
  }

  /// 识别旧版守护进程不支持 `attach` 动作时返回的典型错误文案
  public static func isLegacyUnsupportedAttachError(_ errorMessage: String?) -> Bool {
    guard let msg = errorMessage, !msg.isEmpty else { return false }
    let lower = msg.lowercased()
    return msg.contains("请求 JSON 解析失败")
      || lower.contains("attach")
      || lower.contains("cannot initialize ptyhostaction")
      || lower.contains("未知动作")
  }

  // MARK: - 按需静默自启守护进程

  /// 定位当前可执行 `haiyin` 路径：
  /// 优先 `Bundle.main` 内置 `Contents/MacOS/haiyin`，其次当前进程路径，再回退 `~/.haiyin/bin/haiyin`。
  public static func resolveHaiyinExecutable() -> String? {
    let fm = FileManager.default
    var candidates: [String] = []

    // 1. 海印.app 内置 CLI
    let bundled = Bundle.main.bundleURL
      .appendingPathComponent("Contents/MacOS/haiyin").path
    candidates.append(bundled)

    // 2. 当前进程自身（若正是 haiyin）或其同级目录（如开发构建目录）
    if let exeURL = currentExecutableURL() {
      if exeURL.lastPathComponent == "haiyin" {
        candidates.append(exeURL.path)
      } else {
        candidates.append(exeURL.deletingLastPathComponent().appendingPathComponent("haiyin").path)
      }
    }

    // 3. 标准安装软链 ~/.haiyin/bin/haiyin
    candidates.append(HaiyinPaths.haiyinCLIPath)
    candidates.append("/opt/homebrew/bin/haiyin")
    candidates.append("/usr/local/bin/haiyin")

    for path in candidates where !path.isEmpty {
      if fm.isExecutableFile(atPath: path) {
        return path
      }
    }
    return nil
  }

  /// 若守护进程未运行，以脱离进程组（double-fork + `setsid`）拉起 `haiyin host daemon` 并轮询等待 `ping` 就绪（最长 3 秒）。
  public static func ensureDaemonRunning(
    socketPath: String = HaiyinPaths.hostSocketFile,
    timeout: TimeInterval = 3.0
  ) throws {
    try launchLock.withLock {
      if ping(socketPath: socketPath, timeout: 0.3) != nil {
        return
      }
      guard let executable = resolveHaiyinExecutable() else {
        throw HaiyinError.itermError("找不到 haiyin 可执行文件，无法自启后台 PTY 守护进程")
      }
      try spawnDetachedDaemon(executable: executable, socketPath: socketPath)

      let deadline = Date().addingTimeInterval(max(0.5, timeout))
      while Date() < deadline {
        if ping(socketPath: socketPath, timeout: 0.3) != nil {
          return
        }
        Thread.sleep(forTimeInterval: 0.05)
      }
      throw HaiyinError.itermError("后台 PTY 守护进程启动超时（已等 \(Int(timeout)) 秒，socket：\(socketPath)）")
    }
  }

  private static func spawnDetachedDaemon(executable: String, socketPath: String) throws {
    let logPath = HaiyinPaths.hostLogFile
    try? HaiyinPaths.ensureDir(URL(fileURLWithPath: logPath).deletingLastPathComponent().path)
    try? HaiyinPaths.ensureDir(URL(fileURLWithPath: socketPath).deletingLastPathComponent().path)

    let execC = strdup(executable)
    let logC = strdup(logPath)
    let devNullC = strdup("/dev/null")
    var argv: [UnsafeMutablePointer<CChar>?] = [
      strdup(executable),
      strdup("host"),
      strdup("daemon"),
      strdup("--socket"),
      strdup(socketPath),
      nil,
    ]
    var env = ProcessInfo.processInfo.environment
    env.removeValue(forKey: "ITERM_SESSION_ID")
    env.removeValue(forKey: "HAIYIN_PANE_ID")
    var envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") }
    envp.append(nil)

    defer {
      if let execC { free(execC) }
      if let logC { free(logC) }
      if let devNullC { free(devNullC) }
      for p in argv where p != nil { free(p) }
      for p in envp where p != nil { free(p) }
    }

    let firstPid = darwinClientFork()
    if firstPid < 0 {
      let err = errno
      throw HaiyinError.itermError("启动后台 PTY 守护进程 fork 失败（errno \(err)）")
    }
    if firstPid == 0 {
      // 第一层子进程：脱离当前会话组后再次 fork 并立即退出，让守护进程由 pid 1 收养、绝不随父进程退出
      _ = setsid()
      let secondPid = darwinClientFork()
      if secondPid != 0 {
        _exit(secondPid > 0 ? 0 : 1)
      }

      if let devNullC {
        let nullFd = open(devNullC, O_RDONLY)
        if nullFd >= 0 {
          _ = dup2(nullFd, STDIN_FILENO)
          if nullFd > STDERR_FILENO { close(nullFd) }
        }
      }
      var outFd: Int32 = -1
      if let logC {
        outFd = open(logC, O_WRONLY | O_CREAT | O_APPEND, 0o600)
      }
      if outFd < 0, let devNullC {
        outFd = open(devNullC, O_WRONLY)
      }
      if outFd >= 0 {
        _ = dup2(outFd, STDOUT_FILENO)
        _ = dup2(outFd, STDERR_FILENO)
        if outFd > STDERR_FILENO { close(outFd) }
      }
      for fd in Int32(3)..<Int32(256) {
        close(fd)
      }
      if let execC {
        argv.withUnsafeMutableBufferPointer { aBuf in
          envp.withUnsafeMutableBufferPointer { eBuf in
            _ = execve(execC, aBuf.baseAddress, eBuf.baseAddress)
          }
        }
      }
      _exit(127)
    }

    // 立即回收第一层临时子进程，避免僵尸进程
    var status: Int32 = 0
    while waitpid(firstPid, &status, 0) < 0 && errno == EINTR {}
  }

  private static func currentExecutableURL() -> URL? {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    if size > 0 {
      var buf = [CChar](repeating: 0, count: Int(size))
      if _NSGetExecutablePath(&buf, &size) == 0 {
        return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath()
      }
    }
    guard let arg0 = CommandLine.arguments.first, !arg0.isEmpty else { return nil }
    return URL(fileURLWithPath: arg0).resolvingSymlinksInPath()
  }

  // MARK: - 底层 Unix Socket 传输

  private enum TransportError: Error {
    case connectFailed(Int32)
    case ioFailed(String)
  }

  private static func sendWithOptionalAutoStart(
    _ request: PtyHostRequest,
    socketPath: String,
    autoStart: Bool,
    timeout: TimeInterval
  ) throws -> PtyHostResponse {
    do {
      return try sendOnce(request, socketPath: socketPath, timeout: timeout)
    } catch TransportError.connectFailed(let err) {
      guard autoStart else {
        throw HaiyinError.itermError("无法连接后台 PTY 守护进程（\(socketPath)，errno \(err)）")
      }
      try ensureDaemonRunning(socketPath: socketPath, timeout: 3.0)
      do {
        return try sendOnce(request, socketPath: socketPath, timeout: timeout)
      } catch TransportError.connectFailed(let retryErr) {
        throw HaiyinError.itermError("连接后台 PTY 守护进程失败（\(socketPath)，errno \(retryErr)）")
      } catch TransportError.ioFailed(let msg) {
        throw HaiyinError.itermError(msg)
      }
    } catch TransportError.ioFailed(let msg) {
      throw HaiyinError.itermError(msg)
    }
  }

  private static func sendOnce(
    _ request: PtyHostRequest,
    socketPath: String,
    timeout: TimeInterval
  ) throws -> PtyHostResponse {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw TransportError.ioFailed("创建客户端 Socket 失败（errno \(errno)）")
    }
    defer { close(fd) }

    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    PtyHostServer.setSocketTimeout(fd: fd, seconds: timeout)

    var addr = try PtyHostServer.makeUnixAddress(path: socketPath)
    let rc = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard rc == 0 else {
      throw TransportError.connectFailed(errno)
    }

    var payload = try JSONEncoder().encode(request)
    payload.append(0x0A)
    guard PtyHostServer.writeAll(payload, to: fd) else {
      throw TransportError.ioFailed("发送请求到后台 PTY 守护进程失败（errno \(errno)）")
    }

    guard let lineData = PtyHostServer.readLine(from: fd, maxBytes: 4 * 1024 * 1024) else {
      throw TransportError.ioFailed("后台 PTY 守护进程未返回响应")
    }
    do {
      return try JSONDecoder().decode(PtyHostResponse.self, from: lineData)
    } catch {
      throw TransportError.ioFailed("解析守护进程响应失败：\(error.localizedDescription)")
    }
  }

  private static func mapError(_ response: PtyHostResponse, sessionId: String?) -> Error {
    if response.notFound == true, let sid = sessionId, !sid.isEmpty {
      return HaiyinError.targetOffline(name: sid)
    }
    return HaiyinError.itermError(response.error ?? "后台 PTY 守护进程操作失败")
  }
}
