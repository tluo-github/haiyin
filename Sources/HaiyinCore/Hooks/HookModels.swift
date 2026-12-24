import Foundation

/// 单条 hook 统一快照：保存在 `~/.haiyin/hooks/state/<工具>-<会话ID>.json`
public struct HookStateRecord: Codable, Hashable, Sendable {
  public var tool: AITool
  public var sessionId: String
  public var transcriptPath: String?
  public var cwd: String?
  /// iTerm2 分屏 UUID（来自环境变量 `ITERM_SESSION_ID` 冒号后面）
  public var paneId: String?
  public var event: String
  public var state: SessionState
  /// 当前动作或原因简述（工具名 + 摘要 / 等批准的命令 / 报错等）
  public var detail: String?
  public var waitingDetail: String?
  public var errorDetail: String?
  /// AI 最后一句回复（Stop 的 `last_assistant_message`，截 500 字）
  public var lastReply: String?
  /// 最近一条用户指令（截 200 字）
  public var lastPrompt: String?
  /// `SessionStart` 事件的来源（如 `"clear"`、`"resume"`、`"compact"`、`"startup"`），用于区分外层换绑与内层套开
  public var sessionSource: String?
  /// 该会话首次启动或首次收到 hook 时的时间戳（秒）
  public var startedAtEpoch: Double?
  /// 是否被判定为同分屏内套开的子会话（true 时不覆盖外层成员状态）
  public var nested: Bool?
  public var updatedAt: String
  public var updatedAtEpoch: Double

  public var updatedDate: Date {
    Date(timeIntervalSince1970: updatedAtEpoch)
  }

  public init(
    tool: AITool,
    sessionId: String,
    transcriptPath: String? = nil,
    cwd: String? = nil,
    paneId: String? = nil,
    event: String,
    state: SessionState,
    detail: String? = nil,
    waitingDetail: String? = nil,
    errorDetail: String? = nil,
    lastReply: String? = nil,
    lastPrompt: String? = nil,
    sessionSource: String? = nil,
    startedAtEpoch: Double? = nil,
    nested: Bool? = nil,
    updatedAt: String,
    updatedAtEpoch: Double
  ) {
    self.tool = tool
    self.sessionId = sessionId
    self.transcriptPath = transcriptPath
    self.cwd = cwd
    self.paneId = paneId
    self.event = event
    self.state = state
    self.detail = detail
    self.waitingDetail = waitingDetail
    self.errorDetail = errorDetail
    self.lastReply = lastReply
    self.lastPrompt = lastPrompt
    self.sessionSource = sessionSource
    self.startedAtEpoch = startedAtEpoch
    self.nested = nested
    self.updatedAt = updatedAt
    self.updatedAtEpoch = updatedAtEpoch
  }

  enum CodingKeys: String, CodingKey {
    case tool, sessionId, transcriptPath, cwd, paneId, event, state
    case detail, waitingDetail, errorDetail, lastReply, lastPrompt
    case sessionSource, startedAtEpoch, nested
    case updatedAt, updatedAtEpoch
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    tool = try c.decode(AITool.self, forKey: .tool)
    sessionId = try c.decode(String.self, forKey: .sessionId)
    transcriptPath = try c.decodeIfPresent(String.self, forKey: .transcriptPath)
    cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
    paneId = try c.decodeIfPresent(String.self, forKey: .paneId)
    event = try c.decode(String.self, forKey: .event)
    state = try c.decode(SessionState.self, forKey: .state)
    detail = try c.decodeIfPresent(String.self, forKey: .detail)
    waitingDetail = try c.decodeIfPresent(String.self, forKey: .waitingDetail)
    errorDetail = try c.decodeIfPresent(String.self, forKey: .errorDetail)
    lastReply = try c.decodeIfPresent(String.self, forKey: .lastReply)
    lastPrompt = try c.decodeIfPresent(String.self, forKey: .lastPrompt)
    if tool == .claude {
      if let rawPrompt = lastPrompt {
        let clean = ClaudeMessageText.stripPastedContentTags(rawPrompt).trimmingCharacters(in: .whitespacesAndNewlines)
        lastPrompt = clean.isEmpty ? nil : clean
      }
      if event == "UserPromptSubmit", let rawDetail = detail {
        let clean = ClaudeMessageText.stripPastedContentTags(rawDetail).trimmingCharacters(in: .whitespacesAndNewlines)
        detail = clean.isEmpty ? nil : clean
      }
    }
    sessionSource = try c.decodeIfPresent(String.self, forKey: .sessionSource)
    startedAtEpoch = try c.decodeIfPresent(Double.self, forKey: .startedAtEpoch)
    nested = try c.decodeIfPresent(Bool.self, forKey: .nested)
    updatedAt = try c.decode(String.self, forKey: .updatedAt)
    if let epoch = try c.decodeIfPresent(Double.self, forKey: .updatedAtEpoch) {
      updatedAtEpoch = epoch
    } else {
      updatedAtEpoch = HaiyinTime.parse(updatedAt)?.timeIntervalSince1970 ?? 0
    }
  }

  /// 与同一会话上一份快照合并：保留缺失的元信息、最近指令与上一句回复，SessionStart 则按新会话重置。
  public func merging(previous: HookStateRecord?) -> HookStateRecord {
    guard let prev = previous else {
      var initial = self
      if initial.startedAtEpoch == nil { initial.startedAtEpoch = updatedAtEpoch }
      return initial
    }
    var merged = self
    if merged.transcriptPath == nil { merged.transcriptPath = prev.transcriptPath }
    if merged.cwd == nil { merged.cwd = prev.cwd }
    if merged.paneId == nil { merged.paneId = prev.paneId }

    if event == "SessionStart" {
      // 新会话开始，清空旧回复、旧指令和旧报错
      if merged.startedAtEpoch == nil { merged.startedAtEpoch = updatedAtEpoch }
      return merged
    }

    if merged.sessionSource == nil {
      merged.sessionSource = prev.sessionSource
    }
    if merged.startedAtEpoch == nil {
      merged.startedAtEpoch = prev.startedAtEpoch ?? prev.updatedAtEpoch
    }
    if merged.nested == nil {
      merged.nested = prev.nested
    }
    if merged.lastPrompt == nil {
      merged.lastPrompt = prev.lastPrompt
    }
    if event != "UserPromptSubmit" && merged.lastReply == nil {
      merged.lastReply = prev.lastReply
    }
    if merged.state != .waiting {
      merged.waitingDetail = nil
    }
    if merged.state != .error {
      merged.errorDetail = nil
    }
    return merged
  }
}

/// 同分屏多会话隔离与外层换绑策略（`HookStore` 与 `HookEventWatcher` 共用）：
/// - 区分原则：
///   1. 外层正在 `.working`（执行工具命令）期间，同分屏冒出的其他 sessionId（除非显式带 `SessionStart(source: clear/resume/compact)`）一律判为内层套开子会话，拉入该分屏黑名单并在整个生命周期内拦截；
///   2. 已登记固定工具的分屏收到另一种工具的事件时，不改外层成员状态；
///   3. 外层处于非 `.working`（已 `SessionEnd` 变 `.off`，或处于 `idle`/`done`/`error` 空闲态）时，允许非黑名单的会话入口事件（`SessionStart` / `UserPromptSubmit` / `PreInvocation`）正常换绑（支持 `/clear`、`/new`、`/resume` 与恢复会话）。
public enum HookPaneSessionPolicy {
  public static let explicitRebindSources: Set<String> = ["clear", "resume", "compact"]
  public static let entryEvents: Set<String> = ["SessionStart", "UserPromptSubmit", "PreInvocation"]
  public static let openCodeEntryEvents: Set<String> = ["session.created", "session.status", "message.updated", "tool.before"]
  private static let maxIgnoredCount = 32

  public struct PaneBinding: Codable, Hashable, Sendable {
    public var tool: AITool
    public var sessionId: String
    public var state: SessionState
    public var updatedAtEpoch: Double
    public var ignoredSessionIds: [String]

    public init(
      tool: AITool,
      sessionId: String,
      state: SessionState,
      updatedAtEpoch: Double,
      ignoredSessionIds: [String] = []
    ) {
      self.tool = tool
      self.sessionId = sessionId
      self.state = state
      self.updatedAtEpoch = updatedAtEpoch
      self.ignoredSessionIds = ignoredSessionIds
    }
  }

  public static func isExplicitRebind(event: String, sessionSource: String?) -> Bool {
    guard event == "SessionStart", let src = sessionSource?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
      return false
    }
    return explicitRebindSources.contains(src)
  }

  public static func isPlaceholderOpenCodeSessionId(_ id: String) -> Bool {
    id.hasPrefix("opencode-")
  }

  public static func evaluate(
    binding: PaneBinding?,
    tool: AITool,
    sessionId: String,
    event: String,
    state: SessionState,
    sessionSource: String?,
    updatedAtEpoch: Double,
    registeredTool: AITool? = nil
  ) -> (accepted: Bool, updatedBinding: PaneBinding?) {
    // 若分屏已固定登记为某工具，另一种工具的事件绝不能改这个成员的状态
    if let reg = registeredTool, reg != .unknown, tool != .unknown, tool != reg {
      if var existing = binding {
        appendIgnored(sessionId, to: &existing)
        return (false, existing)
      }
      return (false, nil)
    }

    guard var current = binding else {
      let fresh = PaneBinding(tool: tool, sessionId: sessionId, state: state, updatedAtEpoch: updatedAtEpoch)
      return (true, fresh)
    }

    let sameTool = current.tool == .unknown || tool == .unknown || current.tool == tool
    if current.sessionId == sessionId && sameTool {
      if current.tool == .unknown && tool != .unknown { current.tool = tool }
      current.state = state
      current.updatedAtEpoch = max(current.updatedAtEpoch, updatedAtEpoch)
      return (true, current)
    }

    let explicitRebind = sameTool && isExplicitRebind(event: event, sessionSource: sessionSource)
    let wasIgnored = current.ignoredSessionIds.contains(sessionId)
    let isEntry = entryEvents.contains(event) || (tool == .opencode && openCodeEntryEvents.contains(event))
    let upgradesOpenCodePlaceholder = sameTool
      && (current.tool == .opencode || tool == .opencode)
      && isPlaceholderOpenCodeSessionId(current.sessionId)
      && !isPlaceholderOpenCodeSessionId(sessionId)

    let canRebind: Bool
    if upgradesOpenCodePlaceholder {
      // OpenCode 启动占位 ID 被真实会话 ID 替换时，无条件接管并清除历史误拉黑记录
      canRebind = true
    } else if explicitRebind {
      // 显式 /clear、/resume、/compact：一定属于外层会话换绑
      canRebind = true
    } else if wasIgnored {
      // 已被判定为内层套开的子会话：哪怕外层稍后停下，其滞后的 Stop / SessionEnd 也不能反过来换绑
      canRebind = false
    } else if current.state == .off {
      // 原外层会话已结束（SessionEnd 或进程退出）：允许新会话（含同工具恢复或新工具 SessionStart）接管
      canRebind = sameTool || isEntry
    } else if current.state != .working {
      // 外层处于 idle / done / error 空闲态：
      // - 同工具收到会话入口事件（SessionStart / UserPromptSubmit / PreInvocation）→ 正常换绑（/clear、/new、恢复会话）
      // - 不同工具仅在明确收到 SessionStart 且分屏未锁定工具时允许换绑（用户退掉旧 AI 后在同分屏开了新 AI）
      canRebind = (sameTool && isEntry) || (!sameTool && event == "SessionStart")
    } else {
      // 外层正在 working（跑命令期间）：同分屏其他 sessionId 一律视为套开子会话
      canRebind = false
    }

    if canRebind {
      var nextIgnored = current.ignoredSessionIds
      nextIgnored.removeAll { $0 == sessionId }
      let next = PaneBinding(
        tool: tool == .unknown ? current.tool : tool,
        sessionId: sessionId,
        state: state,
        updatedAtEpoch: updatedAtEpoch,
        ignoredSessionIds: nextIgnored
      )
      return (true, next)
    }

    appendIgnored(sessionId, to: &current)
    return (false, current)
  }

  private static func appendIgnored(_ sessionId: String, to binding: inout PaneBinding) {
    guard !sessionId.isEmpty else { return }
    if !binding.ignoredSessionIds.contains(sessionId) {
      binding.ignoredSessionIds.append(sessionId)
      if binding.ignoredSessionIds.count > maxIgnoredCount {
        binding.ignoredSessionIds.removeFirst(binding.ignoredSessionIds.count - maxIgnoredCount)
      }
    }
  }
}

/// 追加到 `~/.haiyin/hooks/events-<年月日>.jsonl` 的单行事件记录
public struct HookEventLine: Codable, Hashable, Sendable {
  public var ts: String
  public var tool: AITool
  public var sessionId: String
  public var transcriptPath: String?
  public var paneId: String?
  public var cwd: String?
  public var event: String
  public var state: SessionState
  public var detail: String?
  public var lastPrompt: String?
  public var lastReply: String?
  public var sessionSource: String?
  public var nested: Bool?

  public init(from record: HookStateRecord) {
    ts = record.updatedAt
    tool = record.tool
    sessionId = record.sessionId
    transcriptPath = record.transcriptPath
    paneId = record.paneId
    cwd = record.cwd
    event = record.event
    state = record.state
    detail = record.detail ?? record.waitingDetail ?? record.errorDetail
    lastPrompt = record.lastPrompt
    lastReply = record.lastReply
    sessionSource = record.sessionSource
    nested = record.nested
  }
}

/// 三家 AI CLI hook stdin JSON 解析器：把 Claude / Codex / agy 各自字段统一为 `HookStateRecord`
public enum HookParser {
  public static let maxReplyLength = 500
  public static let maxPromptLength = 200
  public static let maxDetailLength = 200

  /// 解析三家 AI CLI 传给 stdin 的 JSON；若数据无效或为无需改变状态的事件（如 Claude 非等批准类 Notification）则返回 nil。
  public static func parse(
    tool: AITool,
    data: Data,
    env: [String: String] = ProcessInfo.processInfo.environment,
    now: Date = Date()
  ) -> HookStateRecord? {
    guard !data.isEmpty,
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    let paneId = ITermBridge.currentSessionIdFromEnv(env)
    switch tool {
    case .claude, .codex:
      return parseClaudeOrCodex(tool: tool, obj: obj, paneId: paneId, now: now)
    case .agy:
      return parseAgy(obj: obj, paneId: paneId, now: now)
    case .opencode:
      return parseOpenCode(obj: obj, paneId: paneId, now: now)
    case .unknown:
      return nil
    }
  }

  // MARK: - Claude / Codex（蛇形字段）

  private static func parseClaudeOrCodex(
    tool: AITool,
    obj: [String: Any],
    paneId: String?,
    now: Date
  ) -> HookStateRecord? {
    guard let event = nonEmpty(obj["hook_event_name"] as? String),
          let sessionId = nonEmpty(obj["session_id"] as? String) else {
      return nil
    }
    let transcriptPath = nonEmpty(obj["transcript_path"] as? String)
    let cwd = nonEmpty(obj["cwd"] as? String)
    let toolName = nonEmpty(obj["tool_name"] as? String)
    let toolInput = decodeObject(obj["tool_input"])
    let toolDetail = toolName.map { SessionInspector.summarizeToolInput(name: $0, input: toolInput) }

    let state: SessionState
    var detail: String? = nil
    var waitingDetail: String? = nil
    var errorDetail: String? = nil
    var lastReply: String? = nil
    var lastPrompt: String? = nil
    var sessionSource: String? = nil

    switch event {
    case "SessionStart":
      state = .idle
      sessionSource = nonEmpty(obj["source"] as? String)
      detail = sessionSource

    case "UserPromptSubmit":
      state = .working
      let rawPrompt = obj["prompt"] as? String
      let cleanPrompt = tool == .claude ? rawPrompt.map(ClaudeMessageText.stripPastedContentTags) : rawPrompt
      lastPrompt = truncate(cleanPrompt, maxChars: maxPromptLength)
      detail = lastPrompt

    case "PreToolUse":
      if tool == .claude && toolName == "AskUserQuestion" {
        state = .waiting
        let firstQ = extractFirstQuestionTitle(from: toolInput) ?? "等待回答询问"
        waitingDetail = truncate(firstQ, maxChars: maxDetailLength)
        detail = waitingDetail
      } else {
        state = .working
        detail = truncate(toolDetail, maxChars: maxDetailLength)
      }

    case "PostToolUse":
      state = .working
      detail = truncate(toolDetail, maxChars: maxDetailLength)

    case "PermissionRequest":
      let msg = nonEmpty(obj["message"] as? String)
      let summary = toolDetail ?? msg ?? toolName ?? "等待批准"
      if tool == .codex && !codexNeedsHumanApproval(obj, transcriptPath: transcriptPath) {
        state = .working
        let command = nonEmpty(toolInput?["command"] as? String) ?? summary
        detail = truncate("自动审核中：" + command.replacingOccurrences(of: "\n", with: " "), maxChars: maxDetailLength)
      } else {
        state = .waiting
        waitingDetail = truncate(summary, maxChars: maxDetailLength)
        detail = waitingDetail
      }

    case "Notification":
      guard isPermissionNotification(obj) else { return nil }
      state = .waiting
      let msg = nonEmpty(obj["message"] as? String)
        ?? nonEmpty(obj["title"] as? String)
        ?? nonEmpty(obj["notification_type"] as? String)
        ?? "等待批准"
      waitingDetail = truncate(msg, maxChars: maxDetailLength)
      detail = waitingDetail

    case "Stop":
      state = .done
      lastReply = truncate(obj["last_assistant_message"] as? String, maxChars: maxReplyLength)

    case "StopFailure":
      state = .error
      let rawErr = extractErrorText(from: obj)
      errorDetail = formatHookError(rawErr, fallback: "会话停止异常")
      detail = errorDetail

    case "SessionEnd":
      state = .off
      detail = truncate(nonEmpty(obj["reason"] as? String), maxChars: maxDetailLength)

    default:
      return nil
    }

    return HookStateRecord(
      tool: tool,
      sessionId: sessionId,
      transcriptPath: transcriptPath,
      cwd: cwd,
      paneId: paneId,
      event: event,
      state: state,
      detail: detail,
      waitingDetail: waitingDetail,
      errorDetail: errorDetail,
      lastReply: lastReply,
      lastPrompt: lastPrompt,
      sessionSource: sessionSource,
      startedAtEpoch: event == "SessionStart" ? now.timeIntervalSince1970 : nil,
      updatedAt: HaiyinTime.iso(now),
      updatedAtEpoch: now.timeIntervalSince1970
    )
  }

  // Codex 0.177.3 的两种审批都发 PermissionRequest，permission_mode 都是 default。
  // 人工请求只在客户端协议里另发 requestApproval。海印只能从本轮会话记录确认审核人。
  private static func codexNeedsHumanApproval(_ obj: [String: Any], transcriptPath: String?) -> Bool {
    if let reviewer = obj["approvals_reviewer"] as? String { return reviewer == "user" }
    guard let path = transcriptPath, let file = FileHandle(forReadingAtPath: path),
          var end = try? file.seekToEnd() else { return false }
    defer { try? file.close() }
    let turn = obj["turn_id"] as? String
    // 从末尾按整行往前读。遇到超长的工具输出时扩大窗口，避免反复拼接同一行。
    let marker = Data(#""turn_context""#.utf8)
    var window: UInt64 = 64 * 1024
    while end > 0 {
      let start = end - min(end, window)
      guard (try? file.seek(toOffset: start)) != nil,
            let data = try? file.read(upToCount: Int(end - start)) else { break }
      let first: Int
      if start == 0 {
        first = 0
      } else if let newline = data.firstIndex(of: 10) {
        first = newline + 1
      } else {
        window *= 2
        continue
      }
      end = start == 0 ? 0 : start + UInt64(first - 1)
      window = 64 * 1024
      for line in data[first...].split(separator: 10).reversed() {
        guard line.range(of: marker) != nil,
              let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              row["type"] as? String == "turn_context",
              let payload = row["payload"] as? [String: Any] else { continue }
        guard turn == nil || turn == payload["turn_id"] as? String else { return false }
        return payload["approvals_reviewer"] as? String == "user"
      }
    }
    return false
  }

  /// 判断 Claude Code 的 Notification 事件是否属于「等用户批准/确认」类，避免把 idle_prompt 等通知误判成 waiting。
  private static func isPermissionNotification(_ obj: [String: Any]) -> Bool {
    if let ntype = nonEmpty(obj["notification_type"] as? String) ?? nonEmpty(obj["type"] as? String) {
      let low = ntype.lowercased()
      if low == "permission_prompt" || low == "elicitation_dialog"
        || low.contains("permission") || low.contains("approval") || low.contains("approve") {
        return true
      }
      return false
    }
    let text = [obj["title"] as? String, obj["message"] as? String]
      .compactMap { $0 }
      .joined(separator: " ")
      .lowercased()
    return text.contains("permission") || text.contains("approval") || text.contains("approve")
      || text.contains("批准") || text.contains("允许")
  }

  // MARK: - agy（驼峰字段）

  private static func parseAgy(
    obj: [String: Any],
    paneId: String?,
    now: Date
  ) -> HookStateRecord? {
    guard let event = nonEmpty(obj["hookEventName"] as? String),
          let sessionId = nonEmpty(obj["conversationId"] as? String) else {
      return nil
    }
    let transcriptPath = nonEmpty(obj["transcriptPath"] as? String)
    let workspacePaths = obj["workspacePaths"] as? [String]
    let cwd = nonEmpty(obj["cwd"] as? String) ?? workspacePaths?.first.flatMap(nonEmpty)
    let lastPrompt = truncate(obj["lastUserInput"] as? String, maxChars: maxPromptLength)

    let toolCall = obj["toolCall"] as? [String: Any]
    let toolName = nonEmpty(toolCall?["name"] as? String)
    let toolArgs = decodeObject(toolCall?["args"])
    let toolDetail = toolName.map { SessionInspector.summarizeToolInput(name: $0, input: toolArgs) }

    let state: SessionState
    var detail: String? = nil
    var waitingDetail: String? = nil
    var errorDetail: String? = nil
    var lastReply: String? = nil
    var sessionSource: String? = nil

    switch event {
    case "SessionStart":
      state = .idle
      sessionSource = nonEmpty(obj["source"] as? String)

    case "PreInvocation", "PostInvocation":
      state = .working
      detail = truncate(toolDetail ?? lastPrompt, maxChars: maxDetailLength)

    case "PreToolUse":
      if toolName == "ask_question" {
        state = .waiting
        let firstQ = extractFirstQuestionTitle(from: toolArgs) ?? "等待回答询问"
        waitingDetail = truncate(firstQ, maxChars: maxDetailLength)
        detail = waitingDetail
      } else {
        state = .working
        detail = truncate(toolDetail, maxChars: maxDetailLength)
      }

    case "PostToolUse":
      state = .working
      detail = truncate(toolDetail, maxChars: maxDetailLength)

    case "Stop":
      let reason = nonEmpty(obj["terminationReason"] as? String)?.uppercased()
      let errText = extractErrorText(from: obj)
      if reason == "ERROR" || errText != nil {
        state = .error
        errorDetail = formatHookError(errText, fallback: "执行出错")
        detail = errorDetail
      } else if reason == "USER_CANCELED" {
        state = .idle
        detail = "已取消"
      } else {
        state = .done
        lastReply = truncate(
          (obj["lastAssistantMessage"] as? String) ?? (obj["last_assistant_message"] as? String),
          maxChars: maxReplyLength
        )
      }

    default:
      return nil
    }

    return HookStateRecord(
      tool: .agy,
      sessionId: sessionId,
      transcriptPath: transcriptPath,
      cwd: cwd,
      paneId: paneId,
      event: event,
      state: state,
      detail: detail,
      waitingDetail: waitingDetail,
      errorDetail: errorDetail,
      lastReply: lastReply,
      lastPrompt: event == "SessionStart" ? nil : lastPrompt,
      sessionSource: sessionSource,
      startedAtEpoch: event == "SessionStart" ? now.timeIntervalSince1970 : nil,
      updatedAt: HaiyinTime.iso(now),
      updatedAtEpoch: now.timeIntervalSince1970
    )
  }

  // MARK: - OpenCode（插件事件 JSON）

  private static func parseOpenCode(
    obj: [String: Any],
    paneId: String?,
    now: Date
  ) -> HookStateRecord? {
    guard let event = nonEmpty(obj["event"] as? String) else { return nil }
    let data = decodeObject(obj["data"]) ?? [:]
    let sessionId = nonEmpty(obj["session_id"] as? String)
      ?? nonEmpty(data["sessionID"] as? String)
      ?? nonEmpty(data["sessionId"] as? String)
      ?? paneId.map { "opencode-\($0)" }
    guard let sessionId else { return nil }

    let cwd = nonEmpty(obj["cwd"] as? String)
      ?? nonEmpty((data["location"] as? [String: Any])?["directory"] as? String)
    let toolName = nonEmpty(obj["tool_name"] as? String)
    let toolInput = decodeObject(obj["tool_input"])
    let toolDetail = toolName.map { SessionInspector.summarizeToolInput(name: $0, input: toolInput) }

    let state: SessionState
    var detail: String? = nil
    var waitingDetail: String? = nil
    var errorDetail: String? = nil
    var isStart = false

    switch event {
    case "session.ready", "session.created":
      state = .idle
      isStart = true

    case "session.status":
      let statusObj = decodeObject(data["status"]) ?? [:]
      let statusType = nonEmpty(statusObj["type"] as? String) ?? nonEmpty(data["status"] as? String) ?? ""
      switch statusType.lowercased() {
      case "busy", "running":
        state = .working
      case "retry":
        state = .working
        detail = truncate(nonEmpty(statusObj["message"] as? String) ?? "重试中", maxChars: maxDetailLength)
      case "idle":
        state = .done
      default:
        return nil
      }

    case "session.idle":
      state = .done

    case "session.error":
      state = .error
      let errText = extractErrorText(from: data) ?? extractErrorText(from: obj)
      errorDetail = formatHookError(errText, fallback: "执行出错")
      detail = errorDetail

    case "permission.asked":
      state = .waiting
      let permTool = nonEmpty(data["permission"] as? String)
        ?? nonEmpty(data["title"] as? String)
        ?? nonEmpty(data["tool"] as? String)
      let permDetail = permTool.map { "等待批准：\($0)" } ?? "等待批准操作"
      waitingDetail = truncate(permDetail, maxChars: maxDetailLength)
      detail = waitingDetail

    case "form.created":
      state = .waiting
      let title = nonEmpty(data["title"] as? String) ?? nonEmpty(data["question"] as? String)
      waitingDetail = truncate(title.map { "等待确认：\($0)" } ?? "等待确认", maxChars: maxDetailLength)
      detail = waitingDetail

    case "permission.replied", "form.replied", "form.cancelled":
      state = .working

    case "tool.before", "tool.after":
      state = .working
      detail = truncate(toolDetail, maxChars: maxDetailLength)

    default:
      return nil
    }

    let transcriptPath: String? = {
      if let explicit = nonEmpty(obj["transcript_path"] as? String) { return explicit }
      if sessionId.hasPrefix("ses_") {
        return OpenCodeSessionStore.makeRef(sessionId: sessionId)
      }
      return nil
    }()

    return HookStateRecord(
      tool: .opencode,
      sessionId: sessionId,
      transcriptPath: transcriptPath,
      cwd: cwd,
      paneId: paneId,
      event: event,
      state: state,
      detail: detail,
      waitingDetail: waitingDetail,
      errorDetail: errorDetail,
      lastReply: nil,
      lastPrompt: nil,
      sessionSource: nil,
      startedAtEpoch: isStart ? now.timeIntervalSince1970 : nil,
      updatedAt: HaiyinTime.iso(now),
      updatedAtEpoch: now.timeIntervalSince1970
    )
  }

  // MARK: - 通用字段提取与截断

  static func nonEmpty(_ raw: String?) -> String? {
    guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
    return s
  }

  static func truncate(_ raw: String?, maxChars: Int) -> String? {
    guard let clean = nonEmpty(raw), maxChars > 0 else { return nil }
    if clean.count <= maxChars { return clean }
    return String(clean.prefix(maxChars)) + "…"
  }

  private static func decodeObject(_ raw: Any?) -> [String: Any]? {
    if let dict = raw as? [String: Any] { return dict }
    if let str = raw as? String, let data = str.data(using: .utf8),
       let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      return dict
    }
    return nil
  }

  /// 从 ask_question / AskUserQuestion 参数中提取第一个问题的标题（压平换行，未命中返回 nil）
  private static func extractFirstQuestionTitle(from args: [String: Any]?) -> String? {
    guard let args else { return nil }
    var list = args["questions"] as? [Any]
    if list == nil, let rawStr = args["questions"] as? String,
       let data = rawStr.data(using: .utf8),
       let decoded = try? JSONSerialization.jsonObject(with: data) as? [Any] {
      list = decoded
    }
    guard let questions = list, !questions.isEmpty else { return nil }
    for entry in questions {
      let candidate: String?
      if let dict = entry as? [String: Any] {
        candidate = nonEmpty(dict["question"] as? String)
          ?? nonEmpty(dict["title"] as? String)
          ?? nonEmpty(dict["header"] as? String)
      } else if let str = entry as? String {
        candidate = nonEmpty(str)
      } else {
        candidate = nil
      }
      if let candidate {
        let singleLine = candidate
          .replacingOccurrences(of: "\r\n", with: " ")
          .replacingOccurrences(of: "\n", with: " ")
          .replacingOccurrences(of: "\r", with: " ")
        if let clean = nonEmpty(singleLine) { return clean }
      }
    }
    return nil
  }

  /// 将 hook 传来的原始报错提炼为中文简述；若是未归类的具体报错则保留截断原文
  private static func formatHookError(_ raw: String?, fallback: String) -> String {
    guard let raw = nonEmpty(raw) else { return fallback }
    let summary = SessionInspector.summarizeErrorDetail(code: nil, message: raw)
    if summary != "API 报错" { return summary }
    return truncate(raw, maxChars: maxDetailLength) ?? fallback
  }

  private static func extractErrorText(from obj: [String: Any]) -> String? {
    for key in ["error_message", "error", "message", "reason", "stop_reason"] {
      guard let val = obj[key] else { continue }
      if let s = nonEmpty(val as? String) { return s }
      if let dict = val as? [String: Any] {
        if let m = nonEmpty(dict["message"] as? String) { return m }
        if let e = nonEmpty(dict["error"] as? String) { return e }
        if let d = nonEmpty(dict["detail"] as? String) { return d }
        if let c = nonEmpty(dict["code"] as? String) { return c }
      }
    }
    return nil
  }
}
