import AppKit
import Foundation
import UserNotifications

/// 会话桌面横幅通知类型
enum SessionNotificationKind: String, Hashable {
  case done
  case waiting
  case error

  var titleSuffix: String {
    switch self {
    case .done: "已回复"
    case .waiting: "等你确认"
    case .error: "出错了"
    }
  }

  var fallbackBody: String {
    switch self {
    case .done: "AI 回复完了"
    case .waiting: "AI 在等你确认"
    case .error: "运行出错了，点开看看"
    }
  }
}

/// 通知判定上下文（纯数据结构，便于零 GUI 单测）
struct SessionNotificationContext: Equatable {
  var enabled: Bool
  var appInForeground: Bool
  var viewingSessionId: String?
}

/// 待投递的会话桌面通知内容
struct SessionNotificationPayload: Equatable {
  var sessionId: String
  var kind: SessionNotificationKind
  var title: String
  var body: String
}

/// 会话状态跃迁通知策略（纯状态机，无 GUI / 系统通知依赖）
struct SessionNotificationPolicy {
  struct CooldownKey: Hashable {
    var sessionId: String
    var kind: SessionNotificationKind
  }

  private(set) var lastStates: [String: AgentState] = [:]
  private(set) var lastSent: [CooldownKey: Date] = [:]
  var cooldown: TimeInterval

  init(cooldown: TimeInterval = 15) {
    self.cooldown = cooldown
  }

  /// 观察最新会话列表，返回本轮应弹出的桌面通知载荷。
  /// 只认 `working -> done / waiting / error` 跃迁；首次冷启动只记录基线不发通知。
  mutating func observe(
    rows: [AgentRow],
    context: SessionNotificationContext,
    now: Date = Date()
  ) -> [SessionNotificationPayload] {
    var payloads: [SessionNotificationPayload] = []
    var activeIds = Set<String>()
    activeIds.reserveCapacity(rows.count)

    for row in rows {
      activeIds.insert(row.id)
      let previous = lastStates[row.id]
      lastStates[row.id] = row.state

      guard previous == .working else { continue }
      guard let kind = Self.notificationKind(for: row.state) else { continue }
      guard context.enabled else { continue }
      if context.appInForeground && context.viewingSessionId == row.id {
        continue
      }

      let key = CooldownKey(sessionId: row.id, kind: kind)
      if let prevSent = lastSent[key], now.timeIntervalSince(prevSent) < cooldown {
        continue
      }
      lastSent[key] = now

      payloads.append(SessionNotificationPayload(
        sessionId: row.id,
        kind: kind,
        title: Self.formatTitle(row: row, kind: kind),
        body: Self.formatBody(row: row, kind: kind)
      ))
    }

    // 清理已从列表消失的会话，避免长期运行内存滞留
    lastStates = lastStates.filter { activeIds.contains($0.key) }
    return payloads
  }

  private static func notificationKind(for state: AgentState) -> SessionNotificationKind? {
    switch state {
    case .done: .done
    case .waiting: .waiting
    case .error: .error
    default: nil
    }
  }

  static func formatTitle(row: AgentRow, kind: SessionNotificationKind) -> String {
    let isPathFallbackWithEmptyPath = row.conf == nil
      && (row.pane?.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
      && row.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let rawTitle = isPathFallbackWithEmptyPath ? "" : row.title.trimmingCharacters(in: .whitespacesAndNewlines)
    let baseTitle = rawTitle.isEmpty ? "新对话" : rawTitle
    let project = row.project.trimmingCharacters(in: .whitespacesAndNewlines)
    let prefix: String
    if !project.isEmpty && !baseTitle.localizedCaseInsensitiveContains(project) {
      prefix = "\(project) · \(baseTitle)"
    } else {
      prefix = baseTitle
    }
    return "\(prefix) · \(kind.titleSuffix)"
  }

  static func formatBody(row: AgentRow, kind: SessionNotificationKind) -> String {
    let detail: String? = switch kind {
    case .done: row.lastReply
    case .waiting: row.waitingDetail
    case .error: row.errorDetail
    }
    return cleanSummary(detail, fallback: kind.fallbackBody, maxLength: 80)
  }

  /// 将 Markdown 摘要压成单行、去除常见格式符号并截断至最多 maxLength 字（超长加 `…`）
  static func cleanSummary(_ raw: String?, fallback: String, maxLength: Int = 80) -> String {
    guard let raw, !raw.isEmpty else { return fallback }
    var text = raw
    // 去掉代码块围栏（保留代码内容）
    text = text.replacingOccurrences(of: #"```[A-Za-z0-9_-]*"#, with: " ", options: .regularExpression)
    // 去掉行首标题标记（如 "# "、"### "）
    text = text.replacingOccurrences(of: #"(?m)^\s*#{1,6}\s+"#, with: "", options: .regularExpression)
    // 去掉行首引用与无序列表标记
    text = text.replacingOccurrences(of: #"(?m)^\s*(?:>\s?|[-*+]\s+)"#, with: "", options: .regularExpression)
    // Markdown 链接 [文本](url) 保留显示文字
    text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
    // 去掉粗体、删除线与行内代码反引号
    for token in ["**", "__", "~~", "`"] {
      text = text.replacingOccurrences(of: token, with: "")
    }
    // 压缩换行与连续空白为单空格
    text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)

    guard !text.isEmpty else { return fallback }
    guard maxLength > 0 else { return "" }
    guard text.count > maxLength else { return text }
    if maxLength == 1 { return "…" }
    return String(text.prefix(maxLength - 1)) + "…"
  }
}

/// macOS 会话桌面横幅通知发送器（封装环境上下文与 `UNUserNotificationCenter`）
@MainActor final class SessionNotifier {
  static let shared = SessionNotifier()
  static let enabledKey = "notifications.sessionEnabled"

  private var policy = SessionNotificationPolicy()

  private init() {}

  static var isEnabled: Bool {
    UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
  }

  static var canDeliverSystemNotifications: Bool {
    Bundle.main.bundleIdentifier != nil
      && NSClassFromString("XCTestCase") == nil
      && ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"] == nil
  }

  func currentContext() -> SessionNotificationContext {
    let appInForeground: Bool
    if let app = NSApp {
      appInForeground = app.isActive && app.windows.contains {
        $0.isVisible && !$0.isMiniaturized && $0.styleMask.contains(.titled) && $0.frame.width >= 600
      }
    } else {
      appInForeground = false
    }

    let desk = Haiyin.shared
    let viewingSessionId: String? = (desk.pane == .collab && desk.chatThread == nil && !desk.showingAsks)
      ? Collab.shared.selected
      : nil

    return SessionNotificationContext(
      enabled: Self.isEnabled,
      appInForeground: appInForeground,
      viewingSessionId: viewingSessionId
    )
  }

  func observe(rows: [AgentRow]) {
    let payloads = policy.observe(rows: rows, context: currentContext())
    guard !payloads.isEmpty, Self.canDeliverSystemNotifications else { return }
    let center = UNUserNotificationCenter.current()
    for payload in payloads {
      let content = UNMutableNotificationContent()
      content.title = payload.title
      content.body = payload.body
      content.sound = .default
      content.userInfo = ["sessionId": payload.sessionId]
      let request = UNNotificationRequest(
        identifier: "session-\(payload.sessionId)-\(payload.kind.rawValue)",
        content: content,
        trigger: nil
      )
      center.add(request)
    }
  }
}
