import Foundation

/// 会话文件只读辅助（T80 起不再推断会话状态或猜会话绑定，全部由 AI CLI hooks 负责）：
/// 仅保留：
/// 1. `Stop` 时读取 hook 记录里的 `transcriptPath` 尾部，判断 Codex / agy 是否停在报错/额度用尽，并补齐缺失的最后一句回复/指令摘录；
/// 2. 报错文案中文提炼 `summarizeErrorDetail`；
/// 3. 工具调用摘要 `summarizeToolInput` 与交付正则 `isDeliveredText`。
public enum SessionInspector {

  /// `Stop` 事件后从单个 `transcriptPath` 文件尾部提取的报错与回复摘录（不用于推断 working / waiting / idle / done）。
  public struct StopTailInfo: Equatable, Sendable {
    public var errorDetail: String?
    public var lastReply: String?
    public var lastPrompt: String?

    public init(errorDetail: String? = nil, lastReply: String? = nil, lastPrompt: String? = nil) {
      self.errorDetail = errorDetail
      self.lastReply = lastReply
      self.lastPrompt = lastPrompt
    }
  }

  private static let deliverPattern = try? NSRegularExpression(
    pattern: #"分支[是：:].*(推送|推到|提交)|已推送[到至]"#
  )

  private static let resetTimePattern = try? NSRegularExpression(
    pattern: #"(?:try again at|resets?)\s+([A-Za-z0-9:\s]+?(?:am|pm))(?:\s*\([^)]*\)|\s*[.,;·]|$)"#,
    options: [.caseInsensitive]
  )

  private static let resetsInPattern = try? NSRegularExpression(
    pattern: #"resets?\s+in\s+((?:\d+h)?(?:\d+m)?(?:\d+(?:\.\d+)?s)?)"#,
    options: [.caseInsensitive]
  )

  // MARK: - Stop 时读单个 transcriptPath 尾部（报错判定 + 缺失回复摘录）

  /// 仅在 `Stop` 时读取 hook 记录给出的 `transcriptPath` 那一个文件的尾部：
  /// - Codex / agy：如果 hook 未携带报错信息，检查尾部是否停在报错 / 额度用尽，并补齐最后回复与最近指令；
  /// - Claude：报错走 `StopFailure` hook，此处仅在 hook 缺少回复/指令时做只读摘录。
  public static func inspectStopTail(tool: AITool, transcriptPath: String) -> StopTailInfo {
    guard !transcriptPath.isEmpty, FileManager.default.fileExists(atPath: transcriptPath) else {
      return StopTailInfo()
    }
    switch tool {
    case .codex:
      return inspectCodexStopTail(transcriptPath)
    case .agy:
      return inspectAgyStopTail(transcriptPath)
    case .claude:
      return inspectClaudeStopTail(transcriptPath)
    case .opencode, .unknown:
      return StopTailInfo()
    }
  }

  private static func inspectCodexStopTail(_ path: String) -> StopTailInfo {
    let lines = HaiyinPaths.tailLines(of: path, bytes: 256 * 1024)
    var errorDetail: String?
    var lastReply: String?
    var lastPrompt: String?

    for line in lines {
      guard let data = line.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = obj["type"] as? String else { continue }

      if type == "event_msg", let payload = obj["payload"] as? [String: Any],
         let ptype = payload["type"] as? String {
        switch ptype {
        case "task_started", "user_message":
          errorDetail = nil
          if let msg = payload["message"] as? String {
            let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { lastPrompt = trimmed }
          }
        case "task_complete":
          if let errInfo = extractErrorInfo(from: payload["error"]) {
            errorDetail = summarizeErrorDetail(code: errInfo.code, message: errInfo.message)
          } else {
            errorDetail = nil
            if let msg = payload["last_agent_message"] as? String {
              let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
              if !trimmed.isEmpty { lastReply = trimmed }
            }
          }
        case "error", "stream_error", "turn_error", "fatal_error":
          if (payload["will_retry"] as? Bool) != true {
            let errInfo = extractErrorInfo(from: payload["error"]) ?? extractErrorInfo(from: payload)
            errorDetail = summarizeErrorDetail(code: errInfo?.code, message: errInfo?.message)
          }
        case "turn_aborted":
          if let errInfo = extractErrorInfo(from: payload["error"]) {
            errorDetail = summarizeErrorDetail(code: errInfo.code, message: errInfo.message)
          } else {
            errorDetail = nil
          }
        case "agent_message":
          errorDetail = nil
          if let msg = payload["message"] as? String, !msg.hasPrefix("[external_agent_tool_") {
            let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { lastReply = trimmed }
          }
        default:
          break
        }
      } else if type == "error" {
        let payload = obj["payload"] ?? obj
        if ((payload as? [String: Any])?["will_retry"] as? Bool) != true {
          let errInfo = extractErrorInfo(from: (payload as? [String: Any])?["error"]) ?? extractErrorInfo(from: payload)
          errorDetail = summarizeErrorDetail(code: errInfo?.code, message: errInfo?.message)
        }
      } else if type == "response_item", let payload = obj["payload"] as? [String: Any] {
        let ptype = payload["type"] as? String
        switch ptype {
        case "reasoning", "function_call", "function_call_output", "custom_tool_call", "custom_tool_call_output":
          errorDetail = nil
        case "message":
          errorDetail = nil
          if let role = payload["role"] as? String,
             role == "user" || role == "assistant",
             let blocks = payload["content"] as? [[String: Any]] {
            let texts = blocks.compactMap { b -> String? in
              (b["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
            if !texts.isEmpty {
              let joined = texts.joined(separator: "\n")
              if role == "user" { lastPrompt = joined } else { lastReply = joined }
            }
          }
        default:
          break
        }
      }
    }

    return StopTailInfo(errorDetail: errorDetail, lastReply: lastReply, lastPrompt: lastPrompt)
  }

  private static func inspectAgyStopTail(_ path: String) -> StopTailInfo {
    let lines = HaiyinPaths.tailLines(of: path, bytes: 256 * 1024)
    var errorDetail: String?
    var lastReply: String?
    var lastPrompt: String?

    for line in lines {
      guard let data = line.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = obj["type"] as? String else { continue }

      let status = (obj["status"] as? String)?.uppercased()
      switch type {
      case "USER_INPUT":
        errorDetail = nil
        if let content = obj["content"] as? String {
          let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty { lastPrompt = trimmed }
        }
      case "GENERIC":
        // GENERIC 的 status=ERROR 属于普通工具执行失败（如文件不存在），不是致命会话报错
        errorDetail = nil
      case "SYSTEM_MESSAGE":
        if let errInfo = extractErrorInfo(from: obj["error"]) {
          errorDetail = summarizeErrorDetail(code: errInfo.code, message: errInfo.message)
        } else {
          errorDetail = nil
        }
      case "ERROR_MESSAGE":
        let errInfo = extractErrorInfo(from: obj["error"]) ?? extractErrorInfo(from: obj["content"])
        errorDetail = summarizeErrorDetail(code: errInfo?.code, message: errInfo?.message)
      case "PLANNER_RESPONSE":
        if status == "ERROR" {
          let errInfo = extractErrorInfo(from: obj["error"]) ?? extractErrorInfo(from: obj["content"])
          errorDetail = summarizeErrorDetail(code: errInfo?.code, message: errInfo?.message)
        } else {
          errorDetail = nil
          if let content = obj["content"] as? String {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { lastReply = trimmed }
          }
        }
      default:
        break
      }
    }

    return StopTailInfo(errorDetail: errorDetail, lastReply: lastReply, lastPrompt: lastPrompt)
  }

  private static func inspectClaudeStopTail(_ path: String) -> StopTailInfo {
    let lines = HaiyinPaths.tailLines(of: path, bytes: 256 * 1024)
    var lastReply: String?
    var lastPrompt: String?

    for line in lines {
      guard let data = line.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            (obj["isMeta"] as? Bool) != true,
            let type = obj["type"] as? String,
            let msg = obj["message"] as? [String: Any] else { continue }

      if type == "user" {
        let originKind = ((obj["origin"] as? [String: Any])?["kind"] as? String)
          ?? ((msg["origin"] as? [String: Any])?["kind"] as? String)
        if let originKind, !originKind.isEmpty, originKind != "human" { continue }
        let isHuman = (originKind == "human")
        if let str = msg["content"] as? String {
          let clean = ClaudeMessageText.stripPastedContentTags(str)
            .trimmingCharacters(in: .whitespacesAndNewlines)
          if !clean.isEmpty, isHuman || !ClaudeMessageText.startsWithSystemTag(clean) {
            lastPrompt = clean
          }
        } else if let blocks = msg["content"] as? [[String: Any]] {
          if blocks.contains(where: { ($0["type"] as? String) == "tool_result" }) { continue }
          let texts = blocks.compactMap { b -> String? in
            guard (b["type"] as? String) == "text" else { return nil }
            let raw = (b["text"] as? String) ?? ""
            let clean = ClaudeMessageText.stripPastedContentTags(raw)
              .trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? nil : clean
          }
          if !texts.isEmpty {
            let joined = texts.joined(separator: "\n")
            if isHuman || !ClaudeMessageText.startsWithSystemTag(joined) {
              lastPrompt = joined
            }
          }
        }
      } else if type == "assistant", (obj["isApiErrorMessage"] as? Bool) != true {
        if let blocks = msg["content"] as? [[String: Any]] {
          let texts = blocks.compactMap { b -> String? in
            guard (b["type"] as? String) == "text" else { return nil }
            let clean = (b["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return clean.isEmpty ? nil : clean
          }
          if !texts.isEmpty { lastReply = texts.joined(separator: "\n") }
        }
      }
    }

    return StopTailInfo(errorDetail: nil, lastReply: lastReply, lastPrompt: lastPrompt)
  }

  // MARK: - 报错文案提炼与公共辅助

  /// 从各家 JSON 的 error 字段（字符串或对象）提取错误码与原始报错信息
  static func extractErrorInfo(from raw: Any?) -> (code: String?, message: String?)? {
    guard let raw, !(raw is NSNull) else { return nil }
    if let str = raw as? String {
      let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return nil }
      if !trimmed.contains(" ") && trimmed.count <= 40 {
        return (trimmed, nil)
      }
      return (nil, trimmed)
    }
    if let dict = raw as? [String: Any] {
      let code: String? = {
        for k in ["codex_error_info", "code", "error_code", "status"] {
          if let s = dict[k] as? String, !s.isEmpty { return s }
          if let sub = dict[k] as? [String: Any], let firstKey = sub.keys.first { return firstKey }
        }
        if let t = dict["type"] as? String,
           !["error", "stream_error", "turn_error", "fatal_error", "system"].contains(t.lowercased()) {
          return t
        }
        return nil
      }()
      let msg: String? = {
        for k in ["message", "detail", "reason", "error"] {
          if let s = dict[k] as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
          }
        }
        return nil
      }()
      if code != nil || msg != nil {
        return (code, msg)
      }
    }
    return nil
  }

  /// 将三家原始英文报错提炼为中文友好简述（如「额度已用完」「网络/连接错误」「API 报错」）
  public static func summarizeErrorDetail(code: String?, message: String?) -> String {
    let lowCode = (code ?? "").lowercased()
    let rawMsg = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let lowMsg = rawMsg.lowercased()
    let combined = lowCode + " " + lowMsg

    // 1. 额度 / 限流 / 余额不足
    let isQuota = lowCode.contains("usage_limit")
      || lowCode.contains("rate_limit")
      || lowCode.contains("quota")
      || lowCode.contains("billing")
      || lowCode.contains("resource_exhausted")
      || combined.contains("usage limit")
      || combined.contains("spend limit")
      || combined.contains("5-hour limit")
      || combined.contains("weekly limit")
      || combined.contains("rate limit")
      || combined.contains("quota exceeded")
      || combined.contains("quota reached")
      || combined.contains("resource_exhausted")
      || combined.contains("credit balance")
      || combined.contains("insufficient_quota")
      || combined.contains("too many requests")
      || combined.contains("http 429")
      || combined.contains("status 429")
      || combined.contains("code 429")
      || combined.contains("hit your") && combined.contains("limit")
    if isQuota {
      if let reset = extractResetTime(from: rawMsg) {
        return "额度已用完（\(reset) 恢复）"
      }
      if let duration = extractResetDuration(from: rawMsg) {
        return "额度已用完（约 \(duration)后恢复）"
      }
      return "额度已用完"
    }

    // 2. 登录 / 鉴权失效
    let isAuth = lowCode.contains("authentication")
      || lowCode.contains("unauthorized")
      || combined.contains("not logged in")
      || combined.contains("please run /login")
      || combined.contains("invalid api key")
      || combined.contains("authentication_failed")
      || combined.contains("token expired")
      || combined.contains("http 401")
      || combined.contains("status 401")
      || combined.contains("http 403")
      || combined.contains("unauthorized")
    if isAuth {
      return "登录失效，请重新登录"
    }

    // 3. 网络 / 代理 / 连接中断 / 超时（先于泛化 server_error 判断，避免 ECONNRESET 被吞成服务错误）
    let isNetwork = combined.contains("econnreset")
      || combined.contains("connection dropped")
      || combined.contains("connection lost")
      || combined.contains("connection refused")
      || combined.contains("broken pipe")
      || combined.contains("unexpected eof")
      || combined.contains(": eof")
      || lowMsg.hasSuffix(" eof")
      || combined.contains("tls handshake")
      || combined.contains("timeout")
      || combined.contains("timed out")
      || combined.contains("context deadline exceeded")
      || combined.contains("no response from api")
      || combined.contains("https_proxy")
      || combined.contains("dial tcp")
      || combined.contains("network")
    if isNetwork {
      return "网络/连接错误"
    }

    // 4. 上下文超限
    let isContext = combined.contains("context_length")
      || combined.contains("context window")
      || combined.contains("prompt is too long")
      || combined.contains("maximum context")
      || combined.contains("too many tokens")
    if isContext {
      return "上下文超出上限"
    }

    // 5. 服务端过载 / 不可用
    let isOverload = lowCode.contains("server_error")
      || lowCode.contains("overloaded")
      || combined.contains("no capacity")
      || combined.contains("overloaded")
      || combined.contains("unavailable")
      || combined.contains("http 503")
      || combined.contains("code 503")
      || combined.contains("http 529")
      || combined.contains("http 502")
      || combined.contains("http 500")
      || combined.contains("internal server error")
    if isOverload {
      return "服务暂时不可用"
    }

    return "API 报错"
  }

  private static func extractResetTime(from text: String) -> String? {
    guard !text.isEmpty, let regex = resetTimePattern else { return nil }
    let ns = text as NSString
    guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
          m.numberOfRanges > 1 else { return nil }
    let raw = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty, raw.count <= 24 else { return nil }
    return raw
  }

  /// 识别 `Resets in 3h47m42s` 类相对重置时长并转为中文简述
  private static func extractResetDuration(from text: String) -> String? {
    guard !text.isEmpty, let regex = resetsInPattern else { return nil }
    let ns = text as NSString
    guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
          m.numberOfRanges > 1 else { return nil }
    let raw = ns.substring(with: m.range(at: 1))
    guard !raw.isEmpty else { return nil }
    var total: Double = 0
    var digits = ""
    for ch in raw {
      if ch.isNumber || ch == "." {
        digits.append(ch)
        continue
      }
      let v = Double(digits) ?? 0
      digits = ""
      switch ch {
      case "h", "H": total += v * 3600
      case "m", "M": total += v * 60
      case "s", "S": total += v
      default: break
      }
    }
    let left = Int(total)
    guard left > 0 else { return nil }
    let h = left / 3600
    let min = (left % 3600) / 60
    if h > 0 && min > 0 { return "\(h) 小时 \(min) 分" }
    if h > 0 { return "\(h) 小时" }
    if min > 0 { return "\(min) 分钟" }
    return "不到 1 分钟"
  }

  static func isDeliveredText(_ text: String?) -> Bool {
    guard let text, !text.isEmpty, let regex = deliverPattern else { return false }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.firstMatch(in: text, range: range) != nil
  }

  static func summarizeToolInput(name: String, input: [String: Any]?) -> String {
    guard let input else { return name }
    for key in ["command", "CommandLine", "file_path", "Path", "path", "pattern", "query"] {
      if let v = input[key] as? String, !v.isEmpty {
        let single = v.replacingOccurrences(of: "\n", with: " ")
        let clipped = single.count > 80 ? String(single.prefix(80)) + "…" : single
        return "\(name): \(clipped)"
      }
    }
    return name
  }
}
