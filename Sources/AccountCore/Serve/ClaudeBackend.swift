import Darwin
import Foundation

// MARK: - 翻译后端统一协议与公共子进程设施

public enum ServeBackendError: Error, Equatable, Sendable {
  case unavailable(String)
  case quotaExceeded(ServeBackendKind)
  case timeout
  case failed(String)

  public func toAPIError() -> ServeAPIError {
    switch self {
    case .unavailable(let detail):
      return .backendUnavailable(detail)
    case .quotaExceeded(let backend):
      return .quotaExceeded(backend: backend)
    case .timeout:
      return .backendTimeout
    case .failed(let detail):
      return .backendUnavailable(detail)
    }
  }
}

public protocol TranslateBackend: Sendable {
  var kind: ServeBackendKind { get }
  func warmup() async
  func translate(
    prompt: String,
    timeout: TimeInterval,
    onDelta: @escaping @Sendable (String) -> Void
  ) async throws -> String
  func shutdown() async
}

/// 解析单行流式输出的统一事件。
public enum ServeStreamEvent: Equatable, Sendable {
  case ready
  case delta(String)
  case result(String)
  case error(message: String, code: String?, statusCode: Int?)
  case ignore
}

/// 为常驻翻译 CLI 子进程构建环境：带上代理与完整 PATH，标明 `HAIYIN_SERVE=1`。
enum ServeProcessEnvironment {
  static func make(removeClaudeConfigDir: Bool) -> [String: String] {
    var env = AccountConfig.environment(proxy: AccountConfig.effectiveProxy())
    env["HAIYIN_SERVE"] = "1"
    env.removeValue(forKey: "CLAUDECODE")
    env.removeValue(forKey: "ITERM_SESSION_ID")
    env.removeValue(forKey: "HAIYIN_MEMBER_ID")
    if removeClaudeConfigDir {
      env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
    }

    let extraDirs = [
      AccountPaths.home.appendingPathComponent(".local/bin").path,
      "/opt/homebrew/bin",
      "/usr/local/bin",
      "/usr/bin",
      "/bin",
    ]
    var current = (env["PATH"] ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty }
    for dir in extraDirs where !current.contains(dir) {
      current.append(dir)
    }
    env["PATH"] = current.joined(separator: ":")
    return env
  }
}

/// 常驻 CLI 子进程封装：支持行级流式读取、安全写 stdin、stderr 尾缓冲与防孤儿强杀。
final class ServeChildProcess: @unchecked Sendable {
  let id = UUID()
  private let process: Process
  private let stdinHandle: FileHandle
  private let stderrLock = NSLock()
  private var stderrTail = Data()
  private let stateLock = NSLock()
  private var stdinClosed = false
  private var iterator: AsyncStream<String>.AsyncIterator

  init(
    executablePath: String,
    arguments: [String],
    environment: [String: String],
    workingDirectory: URL? = nil
  ) throws {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executablePath)
    proc.arguments = arguments
    proc.environment = environment
    if let workingDirectory {
      try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
      proc.currentDirectoryURL = workingDirectory
    }

    let inPipe = Pipe()
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    // 防止写入已退出子进程的管道时触发 SIGPIPE
    _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

    try proc.run()

    // 父进程不需要持有子进程端的 fd；关闭子端句柄由 Foundation 内部处理，但保留父端读/写句柄。
    self.process = proc
    self.stdinHandle = inPipe.fileHandleForWriting

    let outReadHandle = outPipe.fileHandleForReading
    let errReadHandle = errPipe.fileHandleForReading

    var streamContinuation: AsyncStream<String>.Continuation!
    let lineStream = AsyncStream<String> { cont in
      streamContinuation = cont
    }
    self.iterator = lineStream.makeAsyncIterator()

    // 后台线程按字节流切行读取 stdout，零缓冲延迟
    let outFD = outReadHandle.fileDescriptor
    DispatchQueue.global(qos: .userInitiated).async {
      defer {
        try? outReadHandle.close()
        streamContinuation.finish()
      }
      var pending = Data()
      var buf = [UInt8](repeating: 0, count: 8192)
      while true {
        let n = Darwin.read(outFD, &buf, buf.count)
        if n > 0 {
          pending.append(contentsOf: buf[0..<n])
          while let nl = pending.firstIndex(of: 0x0A) {
            var lineData = pending[..<nl]
            if lineData.last == 0x0D {
              lineData = lineData.dropLast()
            }
            let line = String(decoding: lineData, as: UTF8.self)
            streamContinuation.yield(line)
            pending.removeSubrange(...nl)
          }
        } else if n < 0 && errno == EINTR {
          continue
        } else {
          break
        }
      }
      if !pending.isEmpty {
        let line = String(decoding: pending, as: UTF8.self)
        streamContinuation.yield(line)
      }
    }

    // 后台线程消费 stderr，避免 pipe 写满阻塞子进程；仅保留末尾 4KB 用于错误诊断
    let errFD = errReadHandle.fileDescriptor
    DispatchQueue.global(qos: .utility).async { [weak self] in
      defer { try? errReadHandle.close() }
      var buf = [UInt8](repeating: 0, count: 4096)
      while true {
        let n = Darwin.read(errFD, &buf, buf.count)
        if n > 0 {
          self?.appendStderr(Data(buf[0..<n]))
        } else if n < 0 && errno == EINTR {
          continue
        } else {
          break
        }
      }
    }
  }

  var isRunning: Bool { process.isRunning }
  var pid: pid_t { process.processIdentifier }

  private func appendStderr(_ chunk: Data) {
    stderrLock.lock()
    defer { stderrLock.unlock() }
    stderrTail.append(chunk)
    if stderrTail.count > 4096 {
      stderrTail.removeFirst(stderrTail.count - 4096)
    }
  }

  func recentStderr() -> String {
    stderrLock.lock()
    defer { stderrLock.unlock() }
    return String(decoding: stderrTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func writeLine(_ line: String) throws {
    var data = Data(line.utf8)
    data.append(0x0A)
    let fd = stdinHandle.fileDescriptor
    let writeErrno: Int32 = data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return 0 }
      var offset = 0
      while offset < raw.count {
        let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
        if n < 0 {
          if errno == EINTR { continue }
          return errno
        }
        offset += n
      }
      return 0
    }
    if writeErrno != 0 {
      throw ServeBackendError.unavailable("写入后端进程失败：\(String(cString: strerror(writeErrno)))")
    }
  }

  func nextLine() async -> String? {
    await iterator.next()
  }

  func closeStdin() {
    stateLock.lock()
    let shouldClose = !stdinClosed
    stdinClosed = true
    stateLock.unlock()
    if shouldClose {
      try? stdinHandle.close()
    }
  }

  /// 优雅关闭：先关 stdin，等待短时间后 SIGTERM，再超时则 SIGKILL。
  func terminateGracefully() {
    closeStdin()
    guard process.isRunning else { return }
    let childPID = process.processIdentifier
    DispatchQueue.global(qos: .utility).async { [process] in
      let deadline = Date().addingTimeInterval(1.5)
      while process.isRunning && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.05)
      }
      if process.isRunning {
        process.terminate()
      }
      let killDeadline = Date().addingTimeInterval(1.0)
      while process.isRunning && Date() < killDeadline {
        Thread.sleep(forTimeInterval: 0.05)
      }
      if process.isRunning && childPID > 0 {
        _ = Darwin.kill(childPID, SIGKILL)
      }
    }
  }

  /// 立即终止并同步等待短时间，确保不留孤儿进程（用于超时或 SIGTERM 退出）。
  func terminateImmediately(waitSeconds: TimeInterval = 0.8) {
    closeStdin()
    guard process.isRunning else { return }
    let childPID = process.processIdentifier
    process.terminate()
    let deadline = Date().addingTimeInterval(waitSeconds)
    while process.isRunning && Date() < deadline {
      Thread.sleep(forTimeInterval: 0.02)
    }
    if process.isRunning && childPID > 0 {
      _ = Darwin.kill(childPID, SIGKILL)
    }
  }
}

/// 单轮超时标志（线程安全）。
final class ServeTurnTimeoutState: @unchecked Sendable {
  private let lock = NSLock()
  private var finished = false
  private var timedOut = false

  func markFinished() {
    lock.lock()
    finished = true
    lock.unlock()
  }

  func triggerTimeoutIfPending() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if finished { return false }
    timedOut = true
    return true
  }

  var didTimeOut: Bool {
    lock.lock()
    defer { lock.unlock() }
    return timedOut
  }
}

// MARK: - Claude 输出行解析（纯函数）

public enum ClaudeStreamParser {
  /// 解析 `claude --output-format stream-json --include-partial-messages --verbose` 的单行输出。
  public static func parse(line: String) -> ServeStreamEvent {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          let data = trimmed.data(using: .utf8),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let type = root["type"] as? String else {
      return .ignore
    }

    switch type {
    case "stream_event":
      guard let event = root["event"] as? [String: Any],
            let eventType = event["type"] as? String else {
        return .ignore
      }
      if eventType == "content_block_delta",
         let delta = event["delta"] as? [String: Any],
         let text = delta["text"] as? String,
         !text.isEmpty {
        return .delta(text)
      }
      if eventType == "error", let err = event["error"] as? [String: Any] {
        let msg = (err["message"] as? String) ?? "Claude 流式返回错误"
        let code = (err["type"] as? String) ?? (err["code"] as? String)
        return .error(message: msg, code: code, statusCode: nil)
      }
      return .ignore

    case "result":
      let isError = (root["is_error"] as? Bool) ?? false
      let resultText = root["result"] as? String ?? ""
      let subtype = root["subtype"] as? String
      if isError {
        let errors = (root["errors"] as? [String])?.joined(separator: "; ")
        let msg = !resultText.isEmpty ? resultText : (errors ?? subtype ?? "Claude 执行出错")
        return .error(message: msg, code: subtype, statusCode: nil)
      }
      return .result(resultText)

    case "error":
      if let err = root["error"] as? [String: Any] {
        let msg = (err["message"] as? String) ?? "Claude 返回错误"
        let code = (err["type"] as? String) ?? (err["code"] as? String)
        let status = err["status"] as? Int
        return .error(message: msg, code: code, statusCode: status)
      }
      let msg = (root["message"] as? String) ?? "Claude 返回错误"
      return .error(message: msg, code: root["code"] as? String, statusCode: nil)

    default:
      return .ignore
    }
  }

  /// 构造发给 Claude stdin 的单行 JSON。
  public static func encodeUserLine(_ content: String) -> String {
    let payload: [String: Any] = [
      "type": "user",
      "message": [
        "role": "user",
        "content": content,
      ],
    ]
    let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
    return String(decoding: data, as: UTF8.self)
  }
}

// MARK: - Claude 常驻后端

public actor ClaudeTranslateBackend: TranslateBackend {
  public nonisolated let kind: ServeBackendKind = .claude

  public static let maxTurnsPerProcess = 20
  public static let systemPrompt = "你是一个准确、简洁的翻译助手。严格按要求只输出最终结果。"
  public static let modelName = "claude-haiku-5-5"

  private let executablePathOverride: String?
  private let argumentsOverride: [String]?
  private let workingDirectoryOverride: URL?
  private var activeProcess: ServeChildProcess?
  private var retiringProcesses: [UUID: ServeChildProcess] = [:]
  private var turnsUsed = 0
  private var isShutDown = false

  public init(
    executablePathOverride: String? = nil,
    argumentsOverride: [String]? = nil,
    workingDirectoryOverride: URL? = nil
  ) {
    self.executablePathOverride = executablePathOverride
    self.argumentsOverride = argumentsOverride
    self.workingDirectoryOverride = workingDirectoryOverride
  }

  public static func buildArguments() -> [String] {
    [
      "-p",
      "--safe-mode",
      "--tools", "",
      "--strict-mcp-config",
      "--no-session-persistence",
      "--system-prompt", systemPrompt,
      "--model", modelName,
      "--input-format", "stream-json",
      "--output-format", "stream-json",
      "--include-partial-messages",
      "--verbose",
    ]
  }

  public func warmup() async {
    guard !isShutDown, activeProcess == nil else { return }
    _ = try? spawnNewProcess()
  }

  public func translate(
    prompt: String,
    timeout: TimeInterval,
    onDelta: @escaping @Sendable (String) -> Void
  ) async throws -> String {
    guard !isShutDown else {
      throw ServeBackendError.unavailable("服务正在关闭")
    }

    let proc = try ensureActiveProcess()
    let line = ClaudeStreamParser.encodeUserLine(prompt)
    do {
      try proc.writeLine(line)
    } catch {
      // 管道已断，丢弃旧进程并重建重试一次
      discardProcess(proc, immediate: true)
      let fresh = try ensureActiveProcess()
      try fresh.writeLine(line)
      return try await runTurn(on: fresh, timeout: timeout, onDelta: onDelta)
    }
    return try await runTurn(on: proc, timeout: timeout, onDelta: onDelta)
  }

  private func runTurn(
    on proc: ServeChildProcess,
    timeout: TimeInterval,
    onDelta: @escaping @Sendable (String) -> Void
  ) async throws -> String {
    let timeoutState = ServeTurnTimeoutState()
    let watchdog = Task {
      try? await Task.sleep(for: .seconds(max(1, timeout)))
      if timeoutState.triggerTimeoutIfPending() {
        proc.terminateImmediately(waitSeconds: 0.5)
      }
    }
    defer {
      timeoutState.markFinished()
      watchdog.cancel()
    }

    var streamedText = ""
    while let rawLine = await proc.nextLine() {
      switch ClaudeStreamParser.parse(line: rawLine) {
      case .ready, .ignore:
        continue
      case .delta(let text):
        streamedText += text
        onDelta(text)
      case .result(let finalText):
        let resolved = finalText.isEmpty ? streamedText : finalText
        if streamedText.isEmpty && !resolved.isEmpty {
          onDelta(resolved)
        }
        turnsUsed += 1
        rotateIfNeeded()
        return resolved
      case .error(let message, let code, let statusCode):
        // 中途错误事件之后子进程可能继续吐出旧 result，必须立即丢弃该进程避免串到下一轮
        discardProcess(proc, immediate: true)
        if ServeQuotaDetector.isQuotaExceeded(statusCode: statusCode, errorCode: code, message: message) {
          throw ServeBackendError.quotaExceeded(.claude)
        }
        throw ServeBackendError.failed("Claude 执行失败：\(message)")
      }
    }

    // stdout EOF：可能是超时被杀，也可能是 CLI 异常退出
    discardProcess(proc, immediate: true)

    if timeoutState.didTimeOut {
      // 超时杀进程后后台预热新进程，避免下次冷启动
      _ = try? spawnNewProcess()
      throw ServeBackendError.timeout
    }

    let stderr = proc.recentStderr()
    if ServeQuotaDetector.isQuotaExceeded(message: stderr) {
      throw ServeBackendError.quotaExceeded(.claude)
    }
    let detail = stderr.isEmpty ? "Claude 进程异常退出" : "Claude 不可用：\(stderr.prefix(240))"
    throw ServeBackendError.unavailable(detail)
  }

  /// 翻满 20 轮无缝换新：先起好新的再关旧的。
  private func rotateIfNeeded() {
    guard turnsUsed >= Self.maxTurnsPerProcess, let old = activeProcess else { return }
    do {
      let fresh = try createChildProcess()
      activeProcess = fresh
      turnsUsed = 0
      retireProcess(old)
    } catch {
      // 换新失败时先释放旧进程，下次请求再按需拉起
      discardProcess(old, immediate: false)
    }
  }

  private func ensureActiveProcess() throws -> ServeChildProcess {
    if let proc = activeProcess, proc.isRunning {
      return proc
    }
    if let dead = activeProcess {
      discardProcess(dead, immediate: true)
    }
    return try spawnNewProcess()
  }

  @discardableResult
  private func spawnNewProcess() throws -> ServeChildProcess {
    let proc = try createChildProcess()
    activeProcess = proc
    turnsUsed = 0
    return proc
  }

  private func createChildProcess() throws -> ServeChildProcess {
    let binary: String
    if let override = executablePathOverride {
      binary = override
    } else {
      do {
        binary = try ClaudeAccounts.binary()
      } catch {
        throw ServeBackendError.unavailable("找不到 claude CLI，请先安装并登录 Claude Code")
      }
    }
    do {
      return try ServeChildProcess(
        executablePath: binary,
        arguments: argumentsOverride ?? Self.buildArguments(),
        environment: ServeProcessEnvironment.make(removeClaudeConfigDir: true),
        workingDirectory: workingDirectoryOverride ?? ServePaths.claudeWorkDir
      )
    } catch {
      throw ServeBackendError.unavailable("无法启动 claude：\(error.localizedDescription)")
    }
  }

  private func retireProcess(_ proc: ServeChildProcess) {
    let id = proc.id
    retiringProcesses[id] = proc
    proc.terminateGracefully()
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(3.5))
      await self?.removeRetired(id: id)
    }
  }

  private func removeRetired(id: UUID) {
    retiringProcesses.removeValue(forKey: id)
  }

  private func discardProcess(_ proc: ServeChildProcess, immediate: Bool) {
    if activeProcess?.id == proc.id {
      activeProcess = nil
      turnsUsed = 0
    }
    if immediate {
      proc.terminateImmediately(waitSeconds: 0.4)
    } else {
      retireProcess(proc)
    }
  }

  public func shutdown() async {
    isShutDown = true
    if let proc = activeProcess {
      activeProcess = nil
      turnsUsed = 0
      proc.terminateImmediately(waitSeconds: 0.8)
    }
    for (_, proc) in retiringProcesses {
      proc.terminateImmediately(waitSeconds: 0.4)
    }
    retiringProcesses.removeAll()
  }
}
