import Darwin
import Foundation

/// 独立后台 PTY 托管守护进程服务端：
/// 监听本机 Unix Domain Socket（权限 `0600`），多连接并发处理 JSON-Line RPC 请求，
/// 统一管理所有 `PtySession` 生命周期，收到 `shutdown` 或 `SIGINT`/`SIGTERM` 时优雅清理全部子 PTY 与 socket/pid 文件。
public final class PtyHostServer: @unchecked Sendable {
  public let socketPath: String
  public let pidPath: String?

  private let lock = NSLock()
  private let stopSemaphore = DispatchSemaphore(value: 0)
  private let requestQueue = DispatchQueue(label: "haiyin.ptyhost.requests", attributes: .concurrent)

  private var listenFd: Int32 = -1
  private var sessions: [String: PtySession] = [:]
  private var started = false
  private var stopped = false

  public init(
    socketPath: String = HaiyinPaths.hostSocketFile,
    pidPath: String? = HaiyinPaths.hostPidFile
  ) {
    self.socketPath = socketPath
    self.pidPath = pidPath
  }

  deinit {
    stop()
  }

  /// 绑定 Unix Domain Socket 并开始在后台线程 accept 客户端连接。
  public func start() throws {
    try lock.withLock {
      guard !started else { return }
      guard !stopped else {
        throw HaiyinError.itermError("PtyHostServer 已停止，无法重复启动")
      }
      started = true
    }

    // 屏蔽 SIGPIPE，防止对端提前断开连接杀死守护进程
    signal(SIGPIPE, SIG_IGN)

    let sockDir = URL(fileURLWithPath: socketPath).deletingLastPathComponent().path
    try HaiyinPaths.ensureDir(sockDir)

    if FileManager.default.fileExists(atPath: socketPath) {
      if let existingPid = PtyHostClient.ping(socketPath: socketPath, timeout: 0.4) {
        lock.withLock { started = false }
        throw HaiyinError.itermError("后台 PTY 守护进程已在运行（PID \(existingPid)，socket \(socketPath)）")
      }
      _ = unlink(socketPath)
    }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
      let err = errno
      lock.withLock { started = false }
      throw HaiyinError.itermError("创建 Unix Socket 失败（errno \(err)：\(String(cString: strerror(err)))）")
    }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

    do {
      var addr = try Self.makeUnixAddress(path: socketPath)
      let bindRc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
          bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      guard bindRc == 0 else {
        let err = errno
        throw HaiyinError.itermError("绑定 Socket 失败（\(socketPath)，errno \(err)：\(String(cString: strerror(err)))）")
      }
      _ = chmod(socketPath, 0o600)

      guard listen(fd, 64) == 0 else {
        let err = errno
        throw HaiyinError.itermError("监听 Socket 失败（errno \(err)：\(String(cString: strerror(err)))）")
      }
    } catch {
      close(fd)
      _ = unlink(socketPath)
      lock.withLock { started = false }
      throw error
    }

    lock.withLock {
      listenFd = fd
    }

    if let pidPath {
      try? HaiyinPaths.atomicWrite(Data("\(getpid())\n".utf8), to: pidPath)
    }

    let acceptThread = Thread { [weak self] in
      self?.acceptLoop(listenFd: fd)
    }
    acceptThread.name = "haiyin.ptyhost.accept"
    acceptThread.start()
  }

  /// 阻塞等待直到收到 `shutdown` 或外部调用 `stop()`。
  public func waitUntilStopped() {
    stopSemaphore.wait()
  }

  /// 优雅停掉监听器、全部子 PTY 会话，并清理 socket 与 pid 文件（幂等）。
  public func stop() {
    let (fdToClose, activeSessions, shouldCleanup): (Int32, [PtySession], Bool) = lock.withLock {
      if stopped {
        return (-1, [], false)
      }
      stopped = true
      let fd = listenFd
      listenFd = -1
      let list = Array(sessions.values)
      sessions.removeAll()
      return (fd, list, started)
    }

    if fdToClose >= 0 {
      _ = shutdown(fdToClose, SHUT_RDWR)
      close(fdToClose)
    }

    if !activeSessions.isEmpty {
      DispatchQueue.concurrentPerform(iterations: activeSessions.count) { idx in
        activeSessions[idx].stop()
      }
    }

    if shouldCleanup {
      _ = unlink(socketPath)
      if let pidPath {
        // 仅在 pid 文件记录的是自身 PID 时删除，避免误删新实例
        if let raw = try? String(contentsOfFile: pidPath, encoding: .utf8),
           Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)) == getpid() {
          try? FileManager.default.removeItem(atPath: pidPath)
        }
      }
    }

    stopSemaphore.signal()
  }

  /// 当前活跃会话数量
  public var activeSessionCount: Int {
    lock.withLock { sessions.count }
  }

  // MARK: - 连接接收与请求分发

  private func acceptLoop(listenFd: Int32) {
    while true {
      var clientAddr = sockaddr_un()
      var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
      let clientFd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
          accept(listenFd, sockPtr, &clientLen)
        }
      }
      if clientFd < 0 {
        if errno == EINTR { continue }
        break
      }
      _ = fcntl(clientFd, F_SETFD, FD_CLOEXEC)
      var noSigPipe: Int32 = 1
      _ = setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

      requestQueue.async { [weak self] in
        self?.handleConnection(clientFd)
      }
    }
  }

  private func handleConnection(_ fd: Int32) {
    defer { close(fd) }
    Self.setSocketTimeout(fd: fd, seconds: 30)

    guard let lineData = Self.readLine(from: fd, maxBytes: 4 * 1024 * 1024), !lineData.isEmpty else {
      return
    }

    let request: PtyHostRequest
    do {
      request = try JSONDecoder().decode(PtyHostRequest.self, from: lineData)
    } catch {
      Self.writeResponse(.failure("请求 JSON 解析失败：\(error.localizedDescription)"), to: fd)
      return
    }

    if request.action == .shutdown {
      Self.writeResponse(PtyHostResponse(ok: true, pid: getpid()), to: fd)
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        self?.stop()
      }
      return
    }

    let response = dispatch(request)
    Self.writeResponse(response, to: fd)
  }

  private func dispatch(_ req: PtyHostRequest) -> PtyHostResponse {
    switch req.action {
    case .ping:
      return PtyHostResponse(ok: true, pid: getpid())

    case .list:
      let active = lock.withLock { Array(sessions.values) }
      let infos = active
        .filter(\.isAlive)
        .map { $0.snapshotInfo() }
        .sorted { $0.startedAt < $1.startedAt }
      return PtyHostResponse(ok: true, sessions: infos)

    case .start:
      guard let command = req.command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return .failure("start 缺少 command 参数")
      }
      guard let directory = req.directory, !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return .failure("start 缺少 directory 参数")
      }
      let sid = makeUniqueSessionId()
      do {
        let session = try PtySession(
          sessionId: sid,
          command: command,
          directory: directory,
          title: req.title,
          onExit: { [weak self] exitedId in
            self?.removeSession(exitedId)
          }
        )
        lock.withLock {
          if !stopped {
            sessions[sid] = session
          } else {
            session.stop()
          }
        }
        return PtyHostResponse(ok: true, session: session.snapshotInfo())
      } catch {
        return .failure(error.localizedDescription)
      }

    case .sendLine:
      guard let sid = req.sessionId, let session = lookupSession(sid) else {
        return .failure("找不到后台 PTY 会话：\(req.sessionId ?? "")", notFound: true)
      }
      do {
        try session.sendLine(req.text ?? "")
        return PtyHostResponse(ok: true)
      } catch {
        return .failure(error.localizedDescription, notFound: !session.isAlive)
      }

    case .pasteText:
      guard let sid = req.sessionId, let session = lookupSession(sid) else {
        return .failure("找不到后台 PTY 会话：\(req.sessionId ?? "")", notFound: true)
      }
      do {
        try session.pasteText(req.text ?? "")
        return PtyHostResponse(ok: true)
      } catch {
        return .failure(error.localizedDescription, notFound: !session.isAlive)
      }

    case .pressEnter:
      guard let sid = req.sessionId, let session = lookupSession(sid) else {
        return .failure("找不到后台 PTY 会话：\(req.sessionId ?? "")", notFound: true)
      }
      do {
        try session.pressEnter()
        return PtyHostResponse(ok: true)
      } catch {
        return .failure(error.localizedDescription, notFound: !session.isAlive)
      }

    case .pressEscape:
      guard let sid = req.sessionId, let session = lookupSession(sid) else {
        return .failure("找不到后台 PTY 会话：\(req.sessionId ?? "")", notFound: true)
      }
      do {
        try session.pressEscape()
        return PtyHostResponse(ok: true)
      } catch {
        return .failure(error.localizedDescription, notFound: !session.isAlive)
      }

    case .rename:
      guard let sid = req.sessionId, let session = lookupSession(sid) else {
        return .failure("找不到后台 PTY 会话：\(req.sessionId ?? "")", notFound: true)
      }
      do {
        try session.rename(req.title ?? "")
        return PtyHostResponse(ok: true, session: session.snapshotInfo())
      } catch {
        return .failure(error.localizedDescription)
      }

    case .stop:
      guard let sid = req.sessionId else {
        return .failure("stop 缺少 sessionId 参数")
      }
      let session: PtySession? = lock.withLock { sessions.removeValue(forKey: sid) }
      guard let session else {
        return .failure("找不到后台 PTY 会话：\(sid)", notFound: true)
      }
      session.stop()
      return PtyHostResponse(ok: true)

    case .tail:
      guard let sid = req.sessionId, let session = lookupSession(sid) else {
        return .failure("找不到后台 PTY 会话：\(req.sessionId ?? "")", notFound: true)
      }
      let limit = req.maxBytes ?? PtySession.ringBufferCapacity
      return PtyHostResponse(ok: true, output: session.recentOutput(maxBytes: limit))

    case .shutdown:
      return PtyHostResponse(ok: true, pid: getpid())
    }
  }

  private func makeUniqueSessionId() -> String {
    lock.withLock {
      for _ in 0..<16 {
        let candidate = PtyHostProtocol.makeSessionId()
        if sessions[candidate] == nil { return candidate }
      }
      return PtyHostProtocol.makeSessionId()
    }
  }

  private func lookupSession(_ sessionId: String) -> PtySession? {
    lock.withLock {
      guard let session = sessions[sessionId], session.isAlive else { return nil }
      return session
    }
  }

  private func removeSession(_ sessionId: String) {
    lock.withLock {
      _ = sessions.removeValue(forKey: sessionId)
    }
  }

  // MARK: - Socket 底层辅助（与 PtyHostClient 复用）

  static func makeUnixAddress(path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    let bytes = Array(path.utf8)
    guard bytes.count < maxLen else {
      throw HaiyinError.itermError("Unix Socket 路径超过上限（\(bytes.count) >= \(maxLen)）：\(path)")
    }
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
      raw.initializeMemory(as: UInt8.self, repeating: 0)
      for (i, b) in bytes.enumerated() {
        raw[i] = b
      }
    }
    return addr
  }

  static func setSocketTimeout(fd: Int32, seconds: TimeInterval) {
    let clamped = max(0.1, seconds)
    let sec = Int(clamped)
    let usec = Int32((clamped - Double(sec)) * 1_000_000)
    var tv = timeval(tv_sec: sec, tv_usec: usec)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
  }

  static func readLine(from fd: Int32, maxBytes: Int) -> Data? {
    var out = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while out.count < maxBytes {
      let n = read(fd, &buf, min(buf.count, maxBytes - out.count))
      if n > 0 {
        if let nlIndex = buf[0..<n].firstIndex(of: 0x0A) {
          out.append(contentsOf: buf[0..<nlIndex])
          return out
        }
        out.append(contentsOf: buf[0..<n])
      } else if n < 0 && errno == EINTR {
        continue
      } else {
        break
      }
    }
    return out.isEmpty ? nil : out
  }

  @discardableResult
  static func writeAll(_ data: Data, to fd: Int32) -> Bool {
    data.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return true }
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
        return false
      }
      return true
    }
  }

  private static func writeResponse(_ response: PtyHostResponse, to fd: Int32) {
    guard var payload = try? JSONEncoder().encode(response) else { return }
    payload.append(0x0A)
    _ = writeAll(payload, to: fd)
  }
}
