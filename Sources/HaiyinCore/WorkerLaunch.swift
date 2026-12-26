import Foundation

/// `haiyin start` 拼启动命令（纯函数，方便单测）
public enum WorkerLaunch {
  public static let lmStudioModelPrefix = "lmstudio:"

  /// 解析 `lmstudio:<model>` 前缀，返回剥离前缀后的真实模型 ID；非该前缀返回 nil
  public static func parseLMStudioModel(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix(lmStudioModelPrefix) else { return nil }
    let id = String(trimmed.dropFirst(lmStudioModelPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    return id.isEmpty ? nil : id
  }

  /// 模型为 OpenCode 的「供应商/模型」标识，认证由 OpenCode 自己处理。
  public static func openCodeCommand(binary: String, model: String?, prompt: String, sessionID: String? = nil) -> String {
    let quote = HaiyinPaths.shellQuote
    var parts = [quote(binary), "mini", "--standalone"]
    if let id = sessionID, !id.isEmpty { parts += ["--session", quote(id)] }
    if let model, !model.isEmpty { parts += ["--model", quote(model)] }
    if !prompt.isEmpty { parts.append("--prompt=" + quote(prompt)) }
    return parts.joined(separator: " ")
  }

  /// 拼启动命令：`<haiyin> <工具> [账号] <自动审核参数> [模型参数] [开场任务]`，
  /// 账号、模型、开场任务一律单引号转义；OpenCode 统一承载本地模型（`lmstudio:<model>`）和 API 模型（`<provider>/<model>`）。
  /// - Parameters:
  ///   - executable: haiyin 的绝对路径
  ///   - model: 模型 ID，照传不校验（名字错了由各家 CLI 自己报错）；空或 nil 就不传，用各家默认模型；
  ///            OpenCode 支持 `lmstudio:<model>`（本地模型）或 `<provider>/<model>`（API 模型）
  ///   - effort: 思考强度（如 low / medium / high / xhigh / max）；Claude Code 直接传 `--effort`；
  ///             agy 仅当未指定模型或模型 ID 本身不带强度后缀时才追加 `--effort`
  ///   - gitDir: 副本对应的主仓库 `.git`（只有 Codex 用，加成可写目录）
  ///   - memberId: 可选，只对 Claude 生效：以环境变量 `HAIYIN_MEMBER_ID` 告诉会话自己的成员 ID（T181）
  ///   - lmContext: 可选，OpenCode 启动本机 LM Studio 模型时的上下文窗口长度
  public static func startCommand(
    executable: String,
    tool: AITool,
    account: String?,
    model: String? = nil,
    effort: String? = nil,
    gitDir: String?,
    openingTask: String,
    resumeID: String? = nil,
    lmContext: Int? = nil,
    memberId: String? = nil
  ) -> String {
    let cleanResume = resumeID?.trimmingCharacters(in: .whitespacesAndNewlines)
    let mdl = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let eff = effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if tool == .opencode {
      let quote = HaiyinPaths.shellQuote
      var parts: [String]
      if let lmID = parseLMStudioModel(mdl) {
        parts = [quote(executable), "account", "model", "lmstudio", quote(lmID)]
        if let lmContext, lmContext > 0 { parts.append(String(lmContext)) }
      } else if !mdl.isEmpty {
        parts = [quote(executable), "account", "model", "api", quote(mdl)]
      } else {
        return openCodeCommand(binary: "opencode", model: nil, prompt: openingTask, sessionID: cleanResume)
      }
      if let resume = cleanResume, !resume.isEmpty { parts += ["--session", quote(resume)] }
      if !openingTask.isEmpty { parts.append("--prompt=" + quote(openingTask)) }
      return parts.joined(separator: " ")
    }

    let acc = account?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    var parts = [HaiyinPaths.shellQuote(executable), tool.rawValue]
    if tool == .claude {
      // T111：关掉 Claude Code 写 OSC 终端标题（只作用于本条命令的进程，不改 settings.json），
      // 免得盖掉 haiyin 用 OSC 1 设的标签标题
      parts.insert("CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1", at: 0)
      if let memberId, !memberId.isEmpty {
        parts.insert("HAIYIN_MEMBER_ID=" + HaiyinPaths.shellQuote(memberId), at: 1)
      }
    }
    switch tool {
    case .claude, .codex:
      // 总是带上账号（没指定用 default），免得开场任务被当成账号名
      parts.append(HaiyinPaths.shellQuote(acc.isEmpty ? "default" : acc))
    case .agy, .opencode, .unknown:
      if !acc.isEmpty { parts.append(HaiyinPaths.shellQuote(acc)) }
    }
    // 权限固定写在这里，不对外暴露开关：Claude / Codex 用各自「自动审核」模式（不用站长点批准，由自带审核员把关）；
    // agy 用 --dangerously-skip-permissions（避免 --mode auto 强制套终端沙箱并覆盖 --sandbox=false）
    let hasResume = cleanResume?.isEmpty == false
    if tool == .codex, hasResume {
      // Codex 恢复子命令用法：`codex resume [OPTIONS] [SESSION_ID] [PROMPT]`，子命令必须排在选项之前
      parts.append("resume")
    }
    switch tool {
    case .claude:
      parts += ["--permission-mode", "auto"]
    case .codex:
      parts.append("--approve-for-me")
      // 禁用 Codex TUI 动态写 OSC 标题（spinner/目录名），仅作用于本次进程、不改用户 config.toml
      parts += ["-c", HaiyinPaths.shellQuote("tui.terminal_title=[]")]
      if let gitDir { parts += ["--add-dir", HaiyinPaths.shellQuote(gitDir)] }
    case .agy:
      parts.append("--dangerously-skip-permissions")
    case .opencode, .unknown:
      break
    }
    // 指定模型（T51）：Claude Code / agy 用 --model，Codex 用 -m
    if !mdl.isEmpty {
      switch tool {
      case .claude, .agy: parts += ["--model", HaiyinPaths.shellQuote(mdl)]
      case .codex: parts += ["-m", HaiyinPaths.shellQuote(mdl)]
      case .opencode, .unknown: break
      }
    }
    // 思考强度（T240）：Claude Code 透传 --effort；agy 仅在未传模型或模型不带强度后缀时追加，避免冲突
    if !eff.isEmpty {
      switch tool {
      case .claude:
        parts += ["--effort", HaiyinPaths.shellQuote(eff)]
      case .agy:
        if mdl.isEmpty || !CLIModelCatalog.hasEffortSuffix(mdl) {
          parts += ["--effort", HaiyinPaths.shellQuote(eff)]
        }
      case .codex, .opencode, .unknown:
        break
      }
    }
    if let resume = cleanResume, !resume.isEmpty {
      let id = HaiyinPaths.shellQuote(resume)
      switch tool {
      case .claude: parts += ["--resume", id]
      case .codex: parts.append(id)
      case .agy: parts += ["--conversation", id]
      case .opencode, .unknown: break
      }
    }
    if !openingTask.isEmpty {
      switch tool {
      case .agy:
        // agy 登录后会异步刷新实验开关列表，命令行 -i 首条消息若在刷新前到达会导致 hooks 被剥离；
        // 因此 agy 启动命令不带 -i，由 `AgyStartupDelivery` 读 agy 日志判就绪后再投递开场任务。
        break
      case .claude, .codex, .opencode, .unknown:
        if openingTask.hasPrefix("-") { parts.append("--") }
        parts.append(HaiyinPaths.shellQuote(openingTask))
      }
    }
    return parts.joined(separator: " ")
  }
}

/// `haiyin start agy` 延后投递开场任务（读 agy 自身启动日志判就绪和送达）：
/// 1. 先等新分屏里真正 `execve` 起 `agy` 进程（自动跳过多开时的 `AgyKeychainLock` 排队等待）；
/// 2. 按 pid 在 `agyLogDir` 找到对应的 `cli-*.log`，等待日志出现就绪标记（`Experiments refreshed after login`）；
/// 3. 按 Esc 后投递开场任务，轮询同一份日志确认新增了匹配的 `HandleUserInput` 记录；
///    未确认时先补按一次回车，仍未确认则按 Esc 重新投递同一份内容，最多投 3 次。
public enum AgyStartupDelivery {
  public struct Outcome: Equatable, Sendable {
    public var delivered: Bool
    public var enterRetried: Bool
    public var resent: Bool
    public var warning: String?
    public var fatalError: String?

    public init(
      delivered: Bool,
      enterRetried: Bool = false,
      resent: Bool = false,
      warning: String? = nil,
      fatalError: String? = nil
    ) {
      self.delivered = delivered
      self.enterRetried = enterRetried
      self.resent = resent
      self.warning = warning
      self.fatalError = fatalError
    }
  }

  public struct Config: Sendable {
    /// 无开场白启动时，`applyTitleAfterStartup` 等待 TUI 最小预热的时间
    public var minTuiWarmup: TimeInterval
    /// 单次投递后轮询日志等待送达确认的最长时间
    public var confirmTimeout: TimeInterval
    /// 投递后多久日志里仍未见匹配输入就补按一次回车（防长文被 TUI 当成粘贴停在输入框）
    public var enterRetryAfter: TimeInterval
    /// 轮询间隔
    public var pollInterval: TimeInterval
    /// 投递前先按一次 Esc（关掉首次启动提示框）后的等待时间
    public var escapeWait: TimeInterval
    /// 最多投递次数（默认 3 次）
    public var maxAttempts: Int

    public init(
      minTuiWarmup: TimeInterval = 0.8,
      confirmTimeout: TimeInterval = 8.0,
      enterRetryAfter: TimeInterval = 2.5,
      pollInterval: TimeInterval = 0.2,
      escapeWait: TimeInterval = 0.3,
      maxAttempts: Int = 3
    ) {
      self.minTuiWarmup = minTuiWarmup
      self.confirmTimeout = confirmTimeout
      self.enterRetryAfter = enterRetryAfter
      self.pollInterval = pollInterval
      self.escapeWait = escapeWait
      self.maxAttempts = maxAttempts
    }
  }

  public struct Environment {
    public var now: () -> Date
    public var sleep: (TimeInterval) -> Void
    public var findAgyProcess: (_ paneId: String) -> (pid: Int32, startDate: Date)?
    public var isProcessAlive: (_ pid: Int32) -> Bool
    public var sendLine: (_ paneId: String, _ text: String, _ timeout: TimeInterval) throws -> Void
    public var pasteText: (_ paneId: String, _ text: String, _ timeout: TimeInterval) throws -> Void
    public var pressEnter: (_ paneId: String, _ timeout: TimeInterval) throws -> Void
    public var pressEscape: (_ paneId: String, _ timeout: TimeInterval) throws -> Void
    public var setSessionTitle: (_ paneId: String, _ title: String, _ timeout: TimeInterval) throws -> Void
    public var agyLogDir: String
    public var openingsDir: String

    public init(
      now: @escaping () -> Date = { Date() },
      sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
      findAgyProcess: @escaping (_ paneId: String) -> (pid: Int32, startDate: Date)? = { paneId in
        guard let proc = ProcessScanner.liveAIProcessesBySessionId()[paneId],
              proc.tool == .agy else { return nil }
        return (proc.pid, ProcessScanner.startDate(pid: proc.pid) ?? Date())
      },
      isProcessAlive: @escaping (_ pid: Int32) -> Bool = { ProcessScanner.isProcessAlive($0) },
      sendLine: @escaping (_ paneId: String, _ text: String, _ timeout: TimeInterval) throws -> Void = { sid, text, timeout in
        try ITermBridge.sendLine(sessionId: sid, text: text, timeout: timeout)
      },
      pasteText: @escaping (_ paneId: String, _ text: String, _ timeout: TimeInterval) throws -> Void = { sid, text, timeout in
        try ITermBridge.pasteText(sessionId: sid, text: text, timeout: timeout)
      },
      pressEnter: @escaping (_ paneId: String, _ timeout: TimeInterval) throws -> Void = { sid, timeout in
        try ITermBridge.pressEnter(sessionId: sid, timeout: timeout)
      },
      pressEscape: @escaping (_ paneId: String, _ timeout: TimeInterval) throws -> Void = { sid, timeout in
        try ITermBridge.pressEscape(sessionId: sid, timeout: timeout)
      },
      setSessionTitle: @escaping (_ paneId: String, _ title: String, _ timeout: TimeInterval) throws -> Void = { sid, title, timeout in
        try ITermBridge.rename(sessionId: sid, title: title, timeout: timeout)
      },
      agyLogDir: String = AgyLog.defaultLogDir,
      openingsDir: String = HaiyinPaths.stateDir + "/openings"
    ) {
      self.now = now
      self.sleep = sleep
      self.findAgyProcess = findAgyProcess
      self.isProcessAlive = isProcessAlive
      self.sendLine = sendLine
      self.pasteText = pasteText
      self.pressEnter = pressEnter
      self.pressEscape = pressEscape
      self.setSessionTitle = setSessionTitle
      self.agyLogDir = agyLogDir
      self.openingsDir = openingsDir
    }
  }

  /// 开场白投递方式：
  /// - `inline`：单行且 ≤ 500 字，直接单行打字；
  /// - `paste`：多行或 501...4000 字，用终端括号粘贴保留换行一次送入；
  /// - `file`：超过 4000 字，原子落盘并只投递一行路径指引。
  public enum DeliveryMode: Equatable, Sendable {
    case inline(String)
    case paste(String)
    case file(line: String, path: String)
  }

  public static let inlineMaxChars = 500
  public static let pasteMaxChars = 4000

  /// 将开场白全文原子写进 `<openingsDir>/<memberId>.md`，返回一行路径指引和文件路径。
  public static func writeOpeningFile(
    openingTask: String,
    memberId: String,
    openingsDir: String = HaiyinPaths.stateDir + "/openings"
  ) throws -> (line: String, path: String) {
    let trimmed = openingTask.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanId = memberId.trimmingCharacters(in: .whitespacesAndNewlines)
    let safeId = HaiyinPaths.sanitizeFileName(cleanId.isEmpty ? "agy-\(UUID().uuidString.prefix(8).lowercased())" : cleanId)
    let filePath = openingsDir + "/\(safeId).md"
    try HaiyinPaths.atomicWrite(Data(trimmed.utf8), to: filePath)
    return ("开场任务全文在 \(filePath)，请先完整读它再开工。", filePath)
  }

  /// 按开场白形态决定投递方式：单行 ≤ 500 字直打；多行或 > 500 且 ≤ 4000 字走括号粘贴；> 4000 字落盘。
  public static func prepareDelivery(
    openingTask: String,
    memberId: String,
    openingsDir: String = HaiyinPaths.stateDir + "/openings"
  ) throws -> DeliveryMode {
    let trimmed = openingTask.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.count > pasteMaxChars {
      let written = try writeOpeningFile(openingTask: trimmed, memberId: memberId, openingsDir: openingsDir)
      return .file(line: written.line, path: written.path)
    }
    let isMultiLine = trimmed.contains(where: \.isNewline)
    if isMultiLine || trimmed.count > inlineMaxChars {
      return .paste(trimmed)
    }
    return .inline(trimmed)
  }

  /// 兼容旧调用：按 `prepareDelivery` 决策返回要投递的文本与落盘路径（直打与粘贴不落盘，返回 nil）。
  public static func prepareDeliveryLine(
    openingTask: String,
    memberId: String,
    openingsDir: String = HaiyinPaths.stateDir + "/openings"
  ) throws -> (line: String, filePath: String?) {
    switch try prepareDelivery(openingTask: openingTask, memberId: memberId, openingsDir: openingsDir) {
    case .inline(let text), .paste(let text):
      return (text, nil)
    case .file(let line, let path):
      return (line, path)
    }
  }

  /// 无开场白启动 `agy` 时：等进程启动并完成 TUI 最小预热后再设一次会话名，防止 agy 启动标题盖掉任务名；
  /// 同时检测启动日志中的致命错误（如账号不可用 / 资格校验失败），命中时返回报错文案，无错返回 nil。
  @discardableResult
  public static func applyTitleAfterStartup(
    paneId: String,
    sessionTitle: String?,
    deadline: Date,
    config: Config = Config(),
    env: Environment = Environment()
  ) -> String? {
    guard !paneId.isEmpty else { return nil }
    let cleanTitle = ITermBridge.normalizeTitle(sessionTitle)

    func applyTitle() {
      guard !cleanTitle.isEmpty else { return }
      let timeout = max(1.0, min(5.0, deadline.timeIntervalSince(env.now())))
      try? env.setSessionTitle(paneId, cleanTitle, timeout)
    }

    var agyProc: (pid: Int32, startDate: Date)?
    while env.now() < deadline {
      if let found = env.findAgyProcess(paneId) {
        agyProc = found
        break
      }
      let remaining = deadline.timeIntervalSince(env.now())
      if remaining > 0 { env.sleep(min(config.pollInterval, remaining)) }
    }

    var logPath: String?
    func checkLog() -> (fatal: String?, ready: Bool) {
      guard let proc = agyProc else { return (nil, false) }
      if logPath == nil {
        logPath = AgyLog.findLog(pid: proc.pid, startDate: proc.startDate, dir: env.agyLogDir)
      }
      guard let path = logPath, let content = AgyLog.readLog(at: path) else {
        return (nil, false)
      }
      if let fatal = AgyLog.fatalStartupError(logText: content) {
        return (fatal, false)
      }
      return (nil, AgyLog.isReady(logText: content))
    }

    if let proc = agyProc {
      let warmupEnd = min(proc.startDate.addingTimeInterval(config.minTuiWarmup), deadline)
      while env.now() < warmupEnd {
        let status = checkLog()
        if let fatal = status.fatal {
          applyTitle()
          return fatal
        }
        if !env.isProcessAlive(proc.pid) { return nil }
        let remaining = warmupEnd.timeIntervalSince(env.now())
        if remaining > 0 { env.sleep(min(config.pollInterval, remaining)) }
      }
    }

    applyTitle()

    // 若已定位到本次进程的启动日志，继续在剩余预算内等待就绪或致命错误（未找到日志时不额外阻塞）
    let initial = checkLog()
    if let fatal = initial.fatal {
      return fatal
    }
    if initial.ready || logPath == nil {
      return nil
    }
    if let proc = agyProc {
      while env.now() < deadline {
        let status = checkLog()
        if let fatal = status.fatal {
          applyTitle()
          return fatal
        }
        if status.ready {
          applyTitle()
          return nil
        }
        if !env.isProcessAlive(proc.pid) { return nil }
        let remaining = deadline.timeIntervalSince(env.now())
        if remaining > 0 { env.sleep(min(config.pollInterval, remaining)) }
      }
    }
    return checkLog().fatal
  }

  /// 往 agy 分屏投递一段文本并按启动日志确认送达（已在运行的 agy 也适用：进程、日志、就绪标记都会立即命中）。
  /// `label` 只影响失败说明里的称呼（`haiyin send` 传「消息」）。
  public static func deliverOpeningTask(
    paneId: String,
    memberId: String = "",
    sessionTitle: String? = nil,
    openingTask: String,
    deadline: Date,
    label: String = "开场任务",
    config: Config = Config(),
    env: Environment = Environment()
  ) -> Outcome {
    let trimmed = openingTask.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !paneId.isEmpty, !trimmed.isEmpty else {
      return Outcome(delivered: true)
    }

    let cleanTitle = ITermBridge.normalizeTitle(sessionTitle)
    func applySessionTitle() {
      guard !cleanTitle.isEmpty else { return }
      let timeout = max(1.0, min(5.0, deadline.timeIntervalSince(env.now())))
      try? env.setSessionTitle(paneId, cleanTitle, timeout)
    }

    // 1. 等新分屏里真正 execve 启动 agy 进程（切号锁排队期间尚未启动）
    let launchWaitCap = deadline.addingTimeInterval(-max(2.0, min(config.confirmTimeout, 4.0)))
    var agyProc: (pid: Int32, startDate: Date)?
    while true {
      if let found = env.findAgyProcess(paneId) {
        agyProc = found
        break
      }
      let remaining = launchWaitCap.timeIntervalSince(env.now())
      guard remaining > 0 else { break }
      env.sleep(min(config.pollInterval, remaining))
    }
    guard let proc = agyProc else {
      return Outcome(
        delivered: false,
        warning: "等待 agy 进程启动超时，尚未投递\(label)，请检查新分屏是否卡在切号或登录"
      )
    }

    // 2. 用 AgyLog.findLog 按 pid 找到这份 agy 进程对应的启动日志
    var foundLogPath: String?
    while true {
      if !env.isProcessAlive(proc.pid) {
        return Outcome(
          delivered: false,
          warning: "agy 进程（pid \(proc.pid)）在查找启动日志阶段已退出（目录：\(env.agyLogDir)），未能投递\(label)"
        )
      }
      if let path = AgyLog.findLog(pid: proc.pid, startDate: proc.startDate, dir: env.agyLogDir) {
        foundLogPath = path
        break
      }
      let remaining = deadline.timeIntervalSince(env.now())
      guard remaining > 0 else { break }
      env.sleep(min(config.pollInterval, remaining))
    }
    guard let logPath = foundLogPath else {
      return Outcome(
        delivered: false,
        warning: "未找到 agy 进程（pid \(proc.pid)）的启动日志（目录：\(env.agyLogDir)），尚未投递\(label)"
      )
    }

    // 3. 等日志出现就绪标记行（Experiments refreshed after login），优先拦截致命启动错误
    var ready = false
    while true {
      if let content = AgyLog.readLog(at: logPath) {
        if let fatal = AgyLog.fatalStartupError(logText: content) {
          applySessionTitle()
          return Outcome(
            delivered: false,
            warning: fatal,
            fatalError: fatal
          )
        }
        if AgyLog.isReady(logText: content) {
          ready = true
          break
        }
      }
      if !env.isProcessAlive(proc.pid) {
        return Outcome(
          delivered: false,
          warning: "agy 进程在等待就绪阶段已退出（日志：\(logPath)），未能投递\(label)"
        )
      }
      let remaining = deadline.timeIntervalSince(env.now())
      guard remaining > 0 else { break }
      env.sleep(min(config.pollInterval, remaining))
    }
    guard ready else {
      return Outcome(
        delivered: false,
        warning: "等待 agy 启动就绪超时（未见 \(AgyLog.readyMarker)，日志：\(logPath)），尚未投递\(label)"
      )
    }

    if !env.isProcessAlive(proc.pid) {
      return Outcome(
        delivered: false,
        warning: "agy 进程在投递前已退出（日志：\(logPath)），未能投递\(label)"
      )
    }

    // T103：agy TUI 就绪后先复设一次会话名，清掉启动阶段的标题覆盖
    applySessionTitle()

    // 决策投递方式：单行 ≤ 500 字直打；多行或 501...4000 字括号粘贴；超过 4000 字落盘后发路径指引
    let effectiveMemberId = memberId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? paneId : memberId
    let mode: DeliveryMode
    do {
      mode = try prepareDelivery(
        openingTask: trimmed,
        memberId: effectiveMemberId,
        openingsDir: env.openingsDir
      )
    } catch {
      return Outcome(
        delivered: false,
        warning: "保存 agy \(label)文件失败（日志：\(logPath)）：\(error.localizedDescription)"
      )
    }

    enum AttemptAction {
      case sendLine(String)
      case pasteText(String)

      var payload: String {
        switch self {
        case .sendLine(let text), .pasteText(let text): return text
        }
      }
    }

    enum AttemptResult {
      case confirmed(enterRetried: Bool)
      case unconfirmed(enterRetried: Bool)
      case processExited(enterRetried: Bool)
      case fatalError(String, enterRetried: Bool)
      case sendFailed(Error)
    }

    // 4-6. 按 Esc -> 记录投递前日志输入条数 -> 投递 -> confirmTimeout 内轮询日志确认；
    //      超时未确认前先补按一次回车再看日志；仍未确认则重投，最多 3 次。
    //      每次读取日志均优先检查致命启动错误，一旦命中立刻中止。
    func attemptSendAndConfirm(_ action: AttemptAction) -> AttemptResult {
      if let preContent = AgyLog.readLog(at: logPath),
         let fatal = AgyLog.fatalStartupError(logText: preContent) {
        return .fatalError(fatal, enterRetried: false)
      }

      let escTimeout = max(1.0, min(5.0, deadline.timeIntervalSince(env.now())))
      try? env.pressEscape(paneId, escTimeout)
      let escWait = min(config.escapeWait, max(0, deadline.timeIntervalSince(env.now())))
      if escWait > 0 {
        env.sleep(escWait)
      }

      let beforeContent = AgyLog.readLog(at: logPath)
      if let beforeContent, let fatal = AgyLog.fatalStartupError(logText: beforeContent) {
        return .fatalError(fatal, enterRetried: false)
      }
      let beforeCount = beforeContent.map { AgyLog.receivedInputs(logText: $0).count } ?? 0

      let sendTimeout = max(2.0, min(15.0, deadline.timeIntervalSince(env.now())))
      do {
        switch action {
        case .sendLine(let line):
          try env.sendLine(paneId, line, sendTimeout)
        case .pasteText(let text):
          try env.pasteText(paneId, text, sendTimeout)
        }
      } catch {
        return .sendFailed(error)
      }

      enum ConfirmProbe {
        case fatal(String)
        case matched
        case waiting
      }

      func probeLog() -> ConfirmProbe {
        guard let text = AgyLog.readLog(at: logPath) else { return .waiting }
        if let fatal = AgyLog.fatalStartupError(logText: text) {
          return .fatal(fatal)
        }
        let inputs = AgyLog.receivedInputs(logText: text)
        guard inputs.count > beforeCount else { return .waiting }
        let hit = inputs.dropFirst(beforeCount).contains {
          AgyLog.matches(received: $0, sent: action.payload)
        }
        return hit ? .matched : .waiting
      }

      let sentAt = env.now()
      let confirmDeadline = min(sentAt.addingTimeInterval(config.confirmTimeout), deadline)
      var retriedEnter = false

      while true {
        switch probeLog() {
        case .fatal(let err):
          return .fatalError(err, enterRetried: retriedEnter)
        case .matched:
          return .confirmed(enterRetried: retriedEnter)
        case .waiting:
          break
        }
        if !env.isProcessAlive(proc.pid) {
          return .processExited(enterRetried: retriedEnter)
        }
        if env.now() >= confirmDeadline {
          break
        }
        if !retriedEnter, env.now().timeIntervalSince(sentAt) >= config.enterRetryAfter {
          retriedEnter = true
          let enterTimeout = max(1.0, min(5.0, confirmDeadline.timeIntervalSince(env.now())))
          try? env.pressEnter(paneId, enterTimeout)
          switch probeLog() {
          case .fatal(let err):
            return .fatalError(err, enterRetried: retriedEnter)
          case .matched:
            return .confirmed(enterRetried: retriedEnter)
          case .waiting:
            break
          }
        }
        let left = confirmDeadline.timeIntervalSince(env.now())
        if left > 0 {
          env.sleep(min(config.pollInterval, left))
        }
      }

      return .unconfirmed(enterRetried: retriedEnter)
    }

    let action: AttemptAction
    switch mode {
    case .inline(let text): action = .sendLine(text)
    case .paste(let text): action = .pasteText(text)
    case .file(let line, _): action = .sendLine(line)
    }

    let maxAttempts = max(1, config.maxAttempts)
    var anyEnterRetried = false
    var attemptsMade = 0

    for attempt in 1...maxAttempts {
      if attempt > 1 {
        let minRetryRemaining = config.escapeWait + max(0.5, config.pollInterval)
        guard env.isProcessAlive(proc.pid) else {
          applySessionTitle()
          return Outcome(
            delivered: false,
            enterRetried: anyEnterRetried,
            resent: attemptsMade > 1,
            warning: "agy 进程在投递确认后已退出（已投递 \(attemptsMade) 次均未送达，日志：\(logPath)）"
          )
        }
        guard deadline.timeIntervalSince(env.now()) > minRetryRemaining else {
          applySessionTitle()
          return Outcome(
            delivered: false,
            enterRetried: anyEnterRetried,
            resent: attemptsMade > 1,
            warning: "向 agy 投递\(label)超时（已投递 \(attemptsMade) 次均未在日志确认送达，日志：\(logPath)）"
          )
        }
      }

      attemptsMade = attempt
      let result = attemptSendAndConfirm(action)
      switch result {
      case .confirmed(let enterRetried):
        anyEnterRetried = anyEnterRetried || enterRetried
        // T103：首条消息送达确认后再复设一次会话名，防止 agy 按首条消息重设终端标题
        applySessionTitle()
        return Outcome(
          delivered: true,
          enterRetried: anyEnterRetried,
          resent: attempt > 1
        )
      case .sendFailed(let error):
        applySessionTitle()
        return Outcome(
          delivered: false,
          enterRetried: anyEnterRetried,
          resent: attempt > 1,
          warning: "第 \(attempt) 次向 agy 投递\(label)失败（日志：\(logPath)）：\(error.localizedDescription)"
        )
      case .fatalError(let err, let enterRetried):
        anyEnterRetried = anyEnterRetried || enterRetried
        applySessionTitle()
        return Outcome(
          delivered: false,
          enterRetried: anyEnterRetried,
          resent: attempt > 1,
          warning: err,
          fatalError: err
        )
      case .processExited(let enterRetried):
        anyEnterRetried = anyEnterRetried || enterRetried
        applySessionTitle()
        return Outcome(
          delivered: false,
          enterRetried: anyEnterRetried,
          resent: attempt > 1,
          warning: "agy 进程在第 \(attempt) 次投递确认期间已退出（日志：\(logPath)），\(label)未送达"
        )
      case .unconfirmed(let enterRetried):
        anyEnterRetried = anyEnterRetried || enterRetried
      }
    }

    // 7. 全部重试均未在日志中确认送达：明确报错，不落盘、不发文件指针、不再做别的补救
    applySessionTitle()
    return Outcome(
      delivered: false,
      enterRetried: anyEnterRetried,
      resent: attemptsMade > 1,
      warning: "向 agy 投递\(label)连续 \(attemptsMade) 次均未在日志中确认送达（日志：\(logPath)）"
    )
  }
}
