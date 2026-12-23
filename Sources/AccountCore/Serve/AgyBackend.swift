import Foundation

// MARK: - agy 输出行解析（纯函数）

public enum AgyStreamParser {
  /// 解析 `agy --input-format stream-json --output-format stream-json` 的单行输出。
  public static func parse(line: String) -> ServeStreamEvent {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          let data = trimmed.data(using: .utf8),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let event = root["event"] as? String else {
      return .ignore
    }

    switch event {
    case "init":
      return .ready

    case "step_update":
      guard let update = root["step_update"] as? [String: Any] else {
        return .ignore
      }
      if let errText = extractErrorText(update["error"]), !errText.isEmpty {
        return .error(message: errText, code: extractErrorCode(update["error"]), statusCode: extractErrorStatus(update["error"]))
      }
      if let stepType = update["step_type"] as? String,
         stepType == "agent_response",
         let delta = update["text_delta"] as? String,
         !delta.isEmpty {
        return .delta(delta)
      }
      return .ignore

    case "result":
      guard let result = root["result"] as? [String: Any] else {
        return .ignore
      }
      let status = (result["status"] as? String)?.uppercased() ?? ""
      if status == "ERROR" {
        let msg = extractErrorText(result["error"])
          ?? (result["response"] as? String)
          ?? "agy 执行失败"
        return .error(
          message: msg,
          code: extractErrorCode(result["error"]),
          statusCode: extractErrorStatus(result["error"])
        )
      }
      if let errText = extractErrorText(result["error"]), !errText.isEmpty {
        return .error(
          message: errText,
          code: extractErrorCode(result["error"]),
          statusCode: extractErrorStatus(result["error"])
        )
      }
      let response = result["response"] as? String ?? ""
      return .result(response)

    case "error":
      let errObj = root["error"] ?? root
      let msg = extractErrorText(errObj) ?? "agy 返回错误"
      return .error(
        message: msg,
        code: extractErrorCode(errObj),
        statusCode: extractErrorStatus(errObj)
      )

    default:
      return .ignore
    }
  }

  /// 构造发给 agy stdin 的单行 JSON（必须带 `event` 字段）。
  public static func encodeUserLine(_ content: String) -> String {
    let payload: [String: Any] = [
      "event": "user",
      "message": [
        "content": content,
      ],
    ]
    let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
    return String(decoding: data, as: UTF8.self)
  }

  private static func extractErrorText(_ raw: Any?) -> String? {
    if let s = raw as? String, !s.isEmpty {
      return s
    }
    if let dict = raw as? [String: Any] {
      if let msg = dict["message"] as? String, !msg.isEmpty { return msg }
      if let err = dict["error"] as? String, !err.isEmpty { return err }
      if let detail = dict["detail"] as? String, !detail.isEmpty { return detail }
    }
    return nil
  }

  private static func extractErrorCode(_ raw: Any?) -> String? {
    guard let dict = raw as? [String: Any] else { return nil }
    if let code = dict["code"] as? String { return code }
    if let type = dict["type"] as? String { return type }
    if let status = dict["status"] as? String { return status }
    return nil
  }

  private static func extractErrorStatus(_ raw: Any?) -> Int? {
    guard let dict = raw as? [String: Any] else { return nil }
    if let code = dict["status_code"] as? Int { return code }
    if let code = dict["status"] as? Int { return code }
    if let code = dict["code"] as? Int { return code }
    return nil
  }
}

// MARK: - agy 常驻后端（惰性启动、闲置 10 分钟退出、20 轮换新）

public actor AgyTranslateBackend: TranslateBackend {
  public nonisolated let kind: ServeBackendKind = .agy

  public static let maxTurnsPerProcess = 20
  public static let idleTimeoutSeconds: TimeInterval = 600
  public static let modelName = "gemini-4-neon-high"

  private let executablePathOverride: String?
  private let argumentsOverride: [String]?
  private let workingDirectoryOverride: URL?
  private var activeProcess: ServeChildProcess?
  private var retiringProcesses: [UUID: ServeChildProcess] = [:]
  private var turnsUsed = 0
  private var idleTask: Task<Void, Never>?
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

  /// 严禁带 `--dangerously-skip-permissions`；始终开启 `--no-server --sandbox`。
  public static func buildArguments() -> [String] {
    [
      "--model", modelName,
      "--disable-slash-commands",
      "--no-server",
      "--sandbox",
      "--input-format", "stream-json",
      "--output-format", "stream-json",
      "-p", "",
    ]
  }

  /// agy 第一次用到才启动，服务启动时不预热。
  public func warmup() async {}

  public func translate(
    prompt: String,
    timeout: TimeInterval,
    onDelta: @escaping @Sendable (String) -> Void
  ) async throws -> String {
    guard !isShutDown else {
      throw ServeBackendError.unavailable("服务正在关闭")
    }
    idleTask?.cancel()
    idleTask = nil

    let proc = try ensureActiveProcess()
    let line = AgyStreamParser.encodeUserLine(prompt)
    let result: String
    do {
      try proc.writeLine(line)
      result = try await runTurn(on: proc, timeout: timeout, onDelta: onDelta)
    } catch ServeBackendError.unavailable {
      // 管道可能已被远端关闭，重建进程重试一次
      if activeProcess?.id == proc.id {
        discardProcess(proc, immediate: true)
      }
      let fresh = try ensureActiveProcess()
      try fresh.writeLine(line)
      result = try await runTurn(on: fresh, timeout: timeout, onDelta: onDelta)
    }

    scheduleIdleShutdown()
    return result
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
      switch AgyStreamParser.parse(line: rawLine) {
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
          throw ServeBackendError.quotaExceeded(.agy)
        }
        throw ServeBackendError.failed("agy 执行失败：\(message)")
      }
    }

    discardProcess(proc, immediate: true)

    if timeoutState.didTimeOut {
      throw ServeBackendError.timeout
    }

    let stderr = proc.recentStderr()
    if ServeQuotaDetector.isQuotaExceeded(message: stderr) {
      throw ServeBackendError.quotaExceeded(.agy)
    }
    let detail = stderr.isEmpty ? "agy 进程异常退出" : "agy 不可用：\(stderr.prefix(240))"
    throw ServeBackendError.unavailable(detail)
  }

  private func rotateIfNeeded() {
    guard turnsUsed >= Self.maxTurnsPerProcess, let old = activeProcess else { return }
    do {
      let fresh = try createChildProcess()
      activeProcess = fresh
      turnsUsed = 0
      retireProcess(old)
    } catch {
      discardProcess(old, immediate: false)
    }
  }

  private func scheduleIdleShutdown() {
    idleTask?.cancel()
    let seconds = Self.idleTimeoutSeconds
    idleTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      guard !Task.isCancelled else { return }
      await self?.closeIdleProcess()
    }
  }

  private func closeIdleProcess() {
    guard let proc = activeProcess else { return }
    activeProcess = nil
    turnsUsed = 0
    retireProcess(proc)
  }

  private func ensureActiveProcess() throws -> ServeChildProcess {
    if let proc = activeProcess, proc.isRunning {
      return proc
    }
    if let dead = activeProcess {
      discardProcess(dead, immediate: true)
    }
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
        binary = try AgyAccounts.binary()
      } catch {
        throw ServeBackendError.unavailable("找不到 agy CLI，请先安装并登录 agy")
      }
    }
    do {
      return try ServeChildProcess(
        executablePath: binary,
        arguments: argumentsOverride ?? Self.buildArguments(),
        environment: ServeProcessEnvironment.make(removeClaudeConfigDir: false),
        workingDirectory: workingDirectoryOverride ?? ServePaths.agyWorkDir
      )
    } catch {
      throw ServeBackendError.unavailable("无法启动 agy：\(error.localizedDescription)")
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
    idleTask?.cancel()
    idleTask = nil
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
