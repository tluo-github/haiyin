import Foundation

/// 会话状态：沿用英文与颜色体系（working 橙、waiting 蓝、error 红、done 绿、idle 灰、off 灰）。
public enum SessionState: String, Codable, CaseIterable, Sendable {
  case working
  case waiting
  case error
  case done
  case idle
  case off

  public init(from decoder: Decoder) throws {
    let raw = try decoder.singleValueContainer().decode(String.self)
    if raw == "background" {
      self = .done
      return
    }
    guard let parsed = Self(rawValue: raw) else {
      throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "未知会话状态：\(raw)"))
    }
    self = parsed
  }

  /// 界面英文标签（与 v1 完全一致）
  public var label: String { rawValue }

  /// 对应的颜色语义名（供 App 映射到 SwiftUI Color）
  public var colorName: String {
    switch self {
    case .working: "orange"
    case .waiting: "blue"
    case .error: "red"
    case .done: "green"
    case .idle: "secondary"
    case .off: "gray"
    }
  }
}

public enum AITool: String, Codable, CaseIterable, Sendable {
  case claude
  case agy
  case codex
  case opencode
  case unknown

  public var displayName: String {
    switch self {
    case .claude: "Claude"
    case .agy: "agy"
    case .codex: "Codex"
    case .opencode: "OpenCode"
    case .unknown: "Shell"
    }
  }
}

/// 协作角色标识：自由字符串结构体（统一小写去空白，空串回落为 `.none`）。
/// 保留 `.none` / `.brain` / `.worker` / `.qa` 静态常量与 `allCases` 兼容旧调用，
/// 动态角色元数据与自定义大脑能力由 `RoleStore`（SQLite `roles` 表）统一管理。
public struct CollabRole: RawRepresentable, Codable, Hashable, Sendable {
  public let rawValue: String

  private init(normalized: String) {
    self.rawValue = normalized
  }

  public init(_ rawValue: String) {
    let cleaned = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    self.rawValue = cleaned.isEmpty ? "none" : cleaned
  }

  public init?(rawValue: String) {
    self.init(rawValue)
  }

  public static let none = CollabRole(normalized: "none")
  public static let brain = CollabRole(normalized: "brain")
  public static let worker = CollabRole(normalized: "worker")
  public static let qa = CollabRole(normalized: "qa")

  /// 内置兼容角色列表（供旧 UI 与兼容入口使用）
  public static let allCases: [CollabRole] = [.none, .brain, .worker, .qa]

  public init(from decoder: Decoder) throws {
    let value = try decoder.singleValueContainer()
    if let raw = try? value.decode(String.self) {
      self.init(raw)
    } else {
      self = .none
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }

  /// 是否具备大脑能力（`.brain` 快速返回 `true`，`.none` 返回 `false`，其余查 `RoleStore`）
  public var isBrain: Bool {
    if self == .brain { return true }
    if self == .none { return false }
    return RoleStore.isBrain(self)
  }

  /// 基于已加载角色列表判断大脑能力（避免热路径重复查库）
  public func isBrain(in roles: [RoleRecord]) -> Bool {
    if self == .brain { return true }
    if self == .none { return false }
    return roles.first(where: { $0.id == rawValue })?.isBrain == true
  }

  /// 角色中文显示名（查 `RoleStore` 或内置兜底，未登记时回落 `rawValue`）
  public var label: String {
    RoleStore.displayLabel(for: self)
  }
}

// 缺字段时合成的解码器不会调用身份本身的初始化方法，单独补上默认值。
extension KeyedDecodingContainer {
  func decode(_ type: CollabRole.Type, forKey key: Key) throws -> CollabRole {
    try decodeIfPresent(type, forKey: key) ?? .none
  }
}

/// 一个 iTerm2 分屏（按分屏而非标签统计，确保左右分屏都能被发现）
public struct ITermPane: Codable, Hashable, Sendable {
  public var window: Int
  public var tab: Int
  public var pane: Int
  public var sessionId: String
  public var tty: String
  public var path: String
  public var name: String
  public var windowId: Int? = nil
  public var tabTitle: String? = nil

  public init(window: Int, tab: Int, pane: Int, sessionId: String, tty: String, path: String, name: String) {
    self.window = window
    self.tab = tab
    self.pane = pane
    self.sessionId = sessionId
    self.tty = tty
    self.path = path
    self.name = name
  }

  public var coordinate: String { "\(window).\(tab).\(pane)" }

  /// 是否为海印后台 PTY 托管会话（`pty-` 前缀）
  public var isHostedPty: Bool { PtyHostProtocol.isPtySessionId(sessionId) }
}

/// 持久化在 `~/.haiyin/members.json` 里的成员登记（一对一锁死分屏 ↔ 会话文件）
public struct MemberRecord: Codable, Hashable, Identifiable, Sendable {
  public var id: String
  public var name: String
  public var tool: AITool
  public var sessionId: String?
  public var sessionFile: String?
  public var conversationId: String?
  public var path: String
  public var project: String?
  /// 成员登记的任务号（如 T73），优先于会话文本/标题/分支提取
  public var task: String?
  public var role: CollabRole
  public var account: String?
  /// `haiyin start --model` 指定的模型 ID（没指定为 nil，用各家默认模型）
  public var model: String?
  public var port: Int?
  public var updatedAt: String
  /// 第一次看到新分屏时自动登记的（按「工具 + 目录」起名，认 iTerm 会话 ID）；分屏关掉即删除，名字作废
  public var autoNamed: Bool?

  /// 自动登记、且还没被设成大脑/工人的记录：只用来认人，App 不把它当成「已配置成员」
  public var isAutoOnly: Bool { autoNamed == true && role == .none }

  /// 是否已绑定真实对话记录（有会话文件或对话 ID）；自由对话关闭终端后凭此保留为离线历史
  public var hasRecordedSession: Bool {
    (sessionFile?.isEmpty == false) || (conversationId?.isEmpty == false)
  }

  public init(
    id: String,
    name: String,
    tool: AITool,
    sessionId: String? = nil,
    sessionFile: String? = nil,
    conversationId: String? = nil,
    path: String,
    project: String? = nil,
    task: String? = nil,
    role: CollabRole = .none,
    account: String? = nil,
    model: String? = nil,
    port: Int? = nil,
    updatedAt: String = HaiyinTime.nowISO(),
    autoNamed: Bool? = nil
  ) {
    self.id = id
    self.name = name
    self.tool = tool
    self.sessionId = sessionId
    self.sessionFile = sessionFile
    self.conversationId = conversationId
    self.path = path
    self.project = project
    self.task = task
    self.role = role
    self.account = account
    self.model = model
    self.port = port
    self.updatedAt = updatedAt
    self.autoNamed = autoNamed
  }
}

/// 单个 AI 会话的只读文件检查结果
public struct SessionInspection: Codable, Hashable, Sendable {
  public var state: SessionState
  public var sessionFile: String?
  public var conversationId: String?
  public var delivered: Bool
  public var unrecognized: Bool
  public var waitingDetail: String?
  public var errorDetail: String?
  public var lastReply: String?
  public var lastPrompt: String?
  public var updatedAt: Date?

  public init(
    state: SessionState,
    sessionFile: String? = nil,
    conversationId: String? = nil,
    delivered: Bool = false,
    unrecognized: Bool = false,
    waitingDetail: String? = nil,
    errorDetail: String? = nil,
    lastReply: String? = nil,
    lastPrompt: String? = nil,
    updatedAt: Date? = nil
  ) {
    self.state = state
    self.sessionFile = sessionFile
    self.conversationId = conversationId
    self.delivered = delivered
    self.unrecognized = unrecognized
    self.waitingDetail = waitingDetail
    self.errorDetail = errorDetail
    self.lastReply = lastReply
    self.lastPrompt = lastPrompt
    self.updatedAt = updatedAt
  }
}

/// 实时在线快照（`haiyin who` 与 App 协作总览的唯一数据源）
public struct AgentPresence: Codable, Hashable, Identifiable, Sendable {
  public var id: String
  public var name: String
  public var tool: AITool
  public var role: CollabRole
  public var account: String?
  public var model: String?
  public var port: Int?
  public var project: String?
  /// 成员登记在 members.json 里的任务号（如有）
  public var task: String?
  public var path: String
  public var pane: ITermPane?
  public var pid: Int32?
  public var state: SessionState
  public var delivered: Bool
  public var unrecognized: Bool
  public var sessionFile: String?
  public var conversationId: String?
  public var waitingDetail: String?
  public var errorDetail: String?
  public var lastReply: String?
  public var lastPrompt: String?
  public var groups: [String]
  /// 状态判定来源：`"hook"` 表示来自 AI CLI hooks 实时上报，`"mq-live"` 表示来自工人主动 `haiyin mq live` 报到，`"unhooked"` 表示在线但尚未收到 hook 或 live 报到（未接入）
  public var stateSource: String?

  public init(
    id: String,
    name: String,
    tool: AITool,
    role: CollabRole = .none,
    account: String? = nil,
    model: String? = nil,
    port: Int? = nil,
    project: String? = nil,
    task: String? = nil,
    path: String,
    pane: ITermPane? = nil,
    pid: Int32? = nil,
    state: SessionState,
    delivered: Bool = false,
    unrecognized: Bool = false,
    sessionFile: String? = nil,
    conversationId: String? = nil,
    waitingDetail: String? = nil,
    errorDetail: String? = nil,
    lastReply: String? = nil,
    lastPrompt: String? = nil,
    groups: [String] = [],
    stateSource: String? = nil
  ) {
    self.id = id
    self.name = name
    self.tool = tool
    self.role = role
    self.account = account
    self.model = model
    self.port = port
    self.project = project
    self.task = task
    self.path = path
    self.pane = pane
    self.pid = pid
    self.state = state
    self.delivered = delivered
    self.unrecognized = unrecognized
    self.sessionFile = sessionFile
    self.conversationId = conversationId
    self.waitingDetail = waitingDetail
    self.errorDetail = errorDetail
    self.lastReply = lastReply
    self.lastPrompt = lastPrompt
    self.groups = groups
    self.stateSource = stateSource
  }
}

public enum ChatKind: String, Codable, Sendable {
  case group
  case dm
}

/// 群聊/私聊元数据（`meta.json`）
public struct ChatMeta: Codable, Hashable, Sendable {
  public var room: String
  public var kind: ChatKind
  public var topic: String
  public var creator: String
  public var members: [String]
  public var workspace: String?
  /// 有值就是项目群（含「其他」群）；跨项目群、全局 AI 群和旧私聊为 nil。
  public var project: String?
  /// 跨项目群创建时的成员项目，成员下线或登记移除后仍可显示。
  public var memberProjects: [String: String]?
  public var createdAt: String
  public var updatedAt: String

  public var isProjectGroup: Bool { kind == .group && project != nil }

  public init(
    room: String,
    kind: ChatKind,
    topic: String,
    creator: String,
    members: [String],
    workspace: String? = nil,
    project: String? = nil,
    memberProjects: [String: String]? = nil,
    createdAt: String = HaiyinTime.nowISO(),
    updatedAt: String = HaiyinTime.nowISO()
  ) {
    self.room = room
    self.kind = kind
    self.topic = topic
    self.creator = creator
    self.members = members
    self.workspace = workspace
    self.project = project
    self.memberProjects = memberProjects
    self.createdAt = createdAt
    self.updatedAt = updatedAt
  }
}

/// 群聊/私聊单条记录（对齐 docs/v2-design.md 5.3）
public struct ChatMessage: Codable, Hashable, Identifiable, Sendable {
  public var seq: Int
  public var ts: String
  public var from: String
  public var to: [String]
  public var text: String
  public var file: String?
  public var delivered: Bool
  public var error: String?
  /// 发言人所属项目标签（T102 全局 AI 群用；站长或系统消息可为空）
  public var project: String?
  /// 这些收件人（大脑）不往分屏打字：消息只存进 chats，「已存，待大脑读取」，由大脑 `haiyin watch --inbox` 收
  public var inbox: [String]?
  /// 这条消息 @ 了谁（只往被 @ 的 AI 终端打字；没 @ 任何人的只存档）
  public var mentions: [String]?
  public var ask: AskReference?

  public var id: Int { seq }

  public init(
    seq: Int,
    ts: String = HaiyinTime.nowISO(),
    from: String,
    to: [String] = [],
    text: String,
    file: String? = nil,
    delivered: Bool = true,
    error: String? = nil,
    project: String? = nil,
    inbox: [String]? = nil,
    mentions: [String]? = nil
  ) {
    self.seq = seq
    self.ts = ts
    self.from = from
    self.to = to
    self.text = text
    self.file = file
    self.delivered = delivered
    self.error = error
    self.project = project
    self.inbox = inbox
    self.mentions = mentions
  }
}

/// 协作事件（`~/.haiyin/events.jsonl`）
public struct HaiyinEventRecord: Codable, Hashable, Sendable {
  public var ts: String
  public var kind: String
  public var project: String?
  public var task: String?
  public var agent: String?
  public var by: String?
  public var commit: String?
  public var text: String?

  public init(
    ts: String = HaiyinTime.nowISO(),
    kind: String,
    project: String? = nil,
    task: String? = nil,
    agent: String? = nil,
    by: String? = nil,
    commit: String? = nil,
    text: String? = nil
  ) {
    self.ts = ts
    self.kind = kind
    self.project = project
    self.task = task
    self.agent = agent
    self.by = by
    self.commit = commit
    self.text = text
  }
}

public enum HaiyinError: LocalizedError {
  case itermNotRunning
  case itermError(String)
  case roomNotFound(String)
  case roomAlreadyExists(String)
  case rateLimitReached(room: String, sender: String, retryAfterSeconds: Int)
  case targetNotFound(String)
  case targetWaiting(name: String, detail: String?)
  case targetOffline(name: String)
  case waitTimeout(name: String, seconds: Int)
  case invalidArgument(String)

  public var errorDescription: String? {
    switch self {
    case .itermNotRunning:
      return "iTerm2 没有运行（不会自动拉起它）"
    case .itermError(let msg):
      return "iTerm2 操作失败：\(msg)"
    case .roomNotFound(let r):
      return "没有找到群或私聊：\(r)"
    case .roomAlreadyExists(let r):
      return "群「\(r)」已经存在"
    case .rateLimitReached(let r, let s, let sec):
      return "群「\(r)」里 \(s) 发得太快，请 \(sec) 秒后再发"
    case .targetNotFound(let t):
      return "找不到目标成员或群：\(t)"
    case .targetWaiting(let name, let detail):
      if let detail, !detail.isEmpty {
        return "\(name) 正在等批准（\(detail)），请人先处理"
      }
      return "\(name) 正在等批准，请人先处理"
    case .targetOffline(let name):
      return "\(name) 当前处于离线状态（off），无法投递"
    case .waitTimeout(let name, let sec):
      return "等待 \(name) 空闲超时（已等 \(sec) 秒），消息已记录但未投递"
    case .invalidArgument(let msg):
      return msg
    }
  }
}
