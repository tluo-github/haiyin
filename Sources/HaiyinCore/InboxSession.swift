import Foundation

/// 分屏 ID 只在这次运行中有效。恢复时用工具自己的会话 ID，不能按目录猜。
public struct InboxSession: Codable, Equatable, Sendable {
  public let member, workspace: String
  public var pane, usedAt: String
  public private(set) var conversationId, sessionFile: String?

  public init(
    member: String,
    workspace: String,
    pane: String,
    conversationId: String? = nil,
    sessionFile: String? = nil,
    usedAt: String = HaiyinTime.nowISO()
  ) {
    self.member = member
    self.workspace = workspace
    self.pane = pane
    self.conversationId = conversationId
    self.sessionFile = sessionFile
    self.usedAt = usedAt
  }

  public func matches(_ presence: AgentPresence, agent: String) -> Bool {
    guard presence.id == member, presence.tool.rawValue == agent, presence.pid != nil,
          presence.pane?.sessionId == pane, !presence.unrecognized else { return false }
    if let cid = conversationId, !cid.isEmpty {
      return presence.conversationId == cid
    }
    return true
  }

  public enum Route: Equatable, Sendable {
    case say(String)
    case resume(String)
  }

  public func route(
    agent: String,
    presences: [AgentPresence],
    fileManager: FileManager = .default
  ) throws -> Route {
    if let live = presences.first(where: { $0.id == member && $0.pid != nil }) {
      guard matches(live, agent: agent), let livePane = live.pane?.sessionId, !livePane.isEmpty else {
        throw HaiyinError.invalidArgument("原分屏已换会话或暂时认不出，请开个新会话")
      }
      return .say(livePane)
    }
    guard let id = conversationId, UUID(uuidString: id) != nil, let sessionFile,
          fileManager.isReadableFile(atPath: sessionFile) else {
      throw HaiyinError.invalidArgument("找不到上次的会话文件，请开个新会话")
    }
    guard !presences.contains(where: { $0.pid != nil && $0.conversationId == id }) else {
      throw HaiyinError.invalidArgument("上次的会话已在其他分屏打开，请先核对")
    }
    var directory: ObjCBool = false
    guard fileManager.fileExists(atPath: workspace, isDirectory: &directory), directory.boolValue else {
      throw HaiyinError.invalidArgument("上次的工作目录已不存在，请开个新会话")
    }
    return .resume(id)
  }

  mutating func bind(_ record: MemberRecord) {
    guard conversationId == nil, member == record.id, pane == record.sessionId,
          let id = record.conversationId, !id.isEmpty, let file = record.sessionFile else { return }
    conversationId = id
    sessionFile = file
  }
}

/// T71：收件面板「交给谁」里的一个已有会话候选项（在线可直接投递，已下线可恢复原会话）。
public struct InboxSessionCandidate: Identifiable, Equatable, Sendable {
  public var id: String { memberId }
  public let memberId: String
  public let name: String
  public let chatName: String
  public let tool: AITool
  public let account: String?
  public let workspace: String
  public let pane: String?
  public let conversationId: String?
  public let sessionFile: String?
  public let online: Bool
  public let state: SessionState
  public let lastUsedAt: Date?
  public let isSameChat: Bool

  public init(
    memberId: String,
    name: String,
    chatName: String,
    tool: AITool,
    account: String?,
    workspace: String,
    pane: String?,
    conversationId: String?,
    sessionFile: String?,
    online: Bool,
    state: SessionState,
    lastUsedAt: Date?,
    isSameChat: Bool
  ) {
    self.memberId = memberId
    self.name = name
    self.chatName = chatName
    self.tool = tool
    self.account = account
    self.workspace = workspace
    self.pane = pane
    self.conversationId = conversationId
    self.sessionFile = sessionFile
    self.online = online
    self.state = state
    self.lastUsedAt = lastUsedAt
    self.isSameChat = isSameChat
  }
}

/// T71：从微信流工作区与群名记忆里查出的可选会话分组。
public struct InboxSessionListing: Equatable, Sendable {
  /// 同一个聊天的会话（按最近活跃时间倒排，第一条即默认选中）
  public let sameChat: [InboxSessionCandidate]
  /// 微信流工作区里其他聊天的会话（界面默认折叠在「其他会话」里）
  public let others: [InboxSessionCandidate]

  public init(sameChat: [InboxSessionCandidate], others: [InboxSessionCandidate]) {
    self.sameChat = sameChat
    self.others = others
  }

  /// 同一聊天最近那个；从没处理过的聊天返回 nil（面板默认选「开新会话」）。
  public var defaultCandidate: InboxSessionCandidate? { sameChat.first }
  public var isEmpty: Bool { sameChat.isEmpty && others.isEmpty }
  public var all: [InboxSessionCandidate] { sameChat + others }
}

/// T71：续办时解析目标会话（支持选同一聊天、其他聊天，或老记忆里任意可恢复的会话）。
public struct InboxSessionTarget: Equatable, Sendable {
  public let memberId: String
  public let name: String
  public let agent: String
  public let account: String?
  public let workspace: String
  public var session: InboxSession
  public let rememberedSkill: String?

  public init(
    memberId: String,
    name: String,
    agent: String,
    account: String?,
    workspace: String,
    session: InboxSession,
    rememberedSkill: String?
  ) {
    self.memberId = memberId
    self.name = name
    self.agent = agent
    self.account = account
    self.workspace = workspace
    self.session = session
    self.rememberedSkill = rememberedSkill
  }

  public static func resolve(
    memberId: String,
    expectedConversationId: String? = nil,
    source: String,
    chat: String,
    presences: [AgentPresence],
    members: [MemberRecord],
    memories: [InboxMemory]
  ) throws -> InboxSessionTarget {
    let presence = presences.first { $0.id == memberId }
    let record = members.first { $0.id == memberId }
    let memoryByMember = memories.first { $0.session?.member == memberId }
    let memoryByChat = memories.first { $0.source == source && $0.chat == chat }

    let tool: AITool? = {
      if let p = presence, p.tool != .unknown { return p.tool }
      if let r = record, r.tool != .unknown { return r.tool }
      if let raw = memoryByMember?.agent, let t = AITool(rawValue: raw), t != .unknown { return t }
      return nil
    }()
    guard let tool,
          let rawWorkspace = nonEmpty(presence?.path) ?? nonEmpty(record?.path) ?? nonEmpty(memoryByMember?.session?.workspace) else {
      throw HaiyinError.invalidArgument("找不到这个已有会话的记录，请开个新会话")
    }
    let workspace = HaiyinPaths.normalizePath(rawWorkspace)
    let pane = nonEmpty(presence?.pane?.sessionId) ?? nonEmpty(record?.sessionId) ?? nonEmpty(memoryByMember?.session?.pane) ?? ""
    let cid = nonEmpty(expectedConversationId)
      ?? nonEmpty(presence?.conversationId)
      ?? nonEmpty(record?.conversationId)
      ?? nonEmpty(memoryByMember?.session?.conversationId)
    let sfile = nonEmpty(presence?.sessionFile)
      ?? nonEmpty(record?.sessionFile)
      ?? nonEmpty(memoryByMember?.session?.sessionFile)
    let account = nonEmpty(presence?.account) ?? nonEmpty(record?.account) ?? nonEmpty(memoryByMember?.account)
    let fallbackName = (source == "wechatflow" ? "微信" : source) + "·" + String(chat.prefix(20))
    let name = nonEmpty(presence?.name) ?? nonEmpty(record?.name) ?? fallbackName
    let usedAt = nonEmpty(memoryByMember?.session?.usedAt) ?? nonEmpty(record?.updatedAt) ?? HaiyinTime.nowISO()
    let session = InboxSession(
      member: memberId,
      workspace: workspace,
      pane: pane,
      conversationId: cid,
      sessionFile: sfile,
      usedAt: usedAt
    )
    let skill = nonEmpty(memoryByMember?.skill) ?? nonEmpty(memoryByChat?.skill)
    return InboxSessionTarget(
      memberId: memberId,
      name: name,
      agent: tool.rawValue,
      account: account,
      workspace: workspace,
      session: session,
      rememberedSkill: skill
    )
  }

  private static func nonEmpty(_ s: String?) -> String? {
    guard let s else { return nil }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
  }
}

/// T71：按聊天与微信流工作区目录列出已有会话（纯函数，便于单元测试）。
public enum InboxSessionFinder {
  public static func list(
    source: String,
    chat: String,
    materialDirectory: String,
    presences: [AgentPresence],
    members: [MemberRecord],
    memories: [InboxMemory],
    logEntries: [InboxLogEntry] = [],
    wechatflowRoot: String = HaiyinPaths.wechatflowWorkspaceRoot(),
    fileManager: FileManager = .default
  ) -> InboxSessionListing {
    let normRoot = HaiyinPaths.normalizePath(wechatflowRoot)
    let normMaterialDir = HaiyinPaths.normalizePath(materialDirectory)
    let materialInWechat = HaiyinPaths.isPath(normMaterialDir, inside: normRoot) && normMaterialDir != normRoot
    let chatMemory = memories.first { $0.source == source && $0.chat == chat }

    let memberById = Dictionary(members.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let memoryByMember = Dictionary(
      memories.compactMap { m -> (String, InboxMemory)? in
        guard let id = m.session?.member else { return nil }
        return (id, m)
      },
      uniquingKeysWith: { first, _ in first }
    )
    let latestLogByMember = Dictionary(
      logEntries.compactMap { e -> (String, InboxLogEntry)? in
        guard let id = e.member, !id.isEmpty else { return nil }
        return (id, e)
      },
      uniquingKeysWith: { first, _ in first }
    )

    // 收集所有候选成员 ID：实时在线/离线 presences + members.json + 同聊天记忆会话
    var orderedIds = [String]()
    var seenIds = Set<String>()
    func addId(_ id: String) {
      if !id.isEmpty, seenIds.insert(id).inserted { orderedIds.append(id) }
    }
    for p in presences { addId(p.id) }
    for m in members { addId(m.id) }
    if let memId = chatMemory?.session?.member { addId(memId) }

    let presenceById = Dictionary(presences.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var sameChat = [InboxSessionCandidate]()
    var others = [InboxSessionCandidate]()

    for id in orderedIds {
      let presence = presenceById[id]
      let record = memberById[id]
      let mem = memoryByMember[id]
      let log = latestLogByMember[id]

      let tool: AITool = {
        if let p = presence, p.tool != .unknown { return p.tool }
        if let r = record, r.tool != .unknown { return r.tool }
        if let raw = mem?.agent, let t = AITool(rawValue: raw) { return t }
        return .unknown
      }()
      guard tool != .unknown else { continue }

      let rawWorkspace = nonEmpty(presence?.path) ?? nonEmpty(record?.path) ?? nonEmpty(mem?.session?.workspace) ?? ""
      let workspace = HaiyinPaths.normalizePath(rawWorkspace)
      guard !workspace.isEmpty else { continue }

      let inWechatWorkspace = HaiyinPaths.isPath(workspace, inside: normRoot)
      let isMemoryForThisChat = chatMemory?.session?.member == id
      // 只列微信流工作区里的会话（含子目录），外加当前聊天明确记住的会话（例如技能声明了别的 workspace）
      guard inWechatWorkspace || isMemoryForThisChat else { continue }

      let online = presence?.pid != nil && presence?.pane != nil && presence?.unrecognized != true
      let cid = nonEmpty(presence?.conversationId) ?? nonEmpty(record?.conversationId) ?? nonEmpty(mem?.session?.conversationId)
      let sfile = nonEmpty(presence?.sessionFile) ?? nonEmpty(record?.sessionFile) ?? nonEmpty(mem?.session?.sessionFile)

      if !online {
        // 已下线会话必须能恢复（合法会话 ID + 会话文件可读 + 工作目录存在），避免列出已删目录的僵尸记录
        guard let cid, UUID(uuidString: cid) != nil,
              let sfile, fileManager.isReadableFile(atPath: sfile) else { continue }
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: workspace, isDirectory: &isDir), isDir.boolValue else { continue }
      }

      let name = nonEmpty(presence?.name) ?? nonEmpty(record?.name) ?? id
      let account = nonEmpty(presence?.account) ?? nonEmpty(record?.account) ?? nonEmpty(mem?.account)
      let pane = nonEmpty(presence?.pane?.sessionId) ?? nonEmpty(record?.sessionId) ?? nonEmpty(mem?.session?.pane)
      let state: SessionState = online ? (presence?.state ?? .idle) : .off

      let inferredChat = inferChatName(
        memory: mem,
        log: log,
        memberName: name,
        workspace: workspace,
        wechatflowRoot: normRoot
      )

      let logMatchesChat = log.map { $0.source == source && $0.chat == chat } == true
      let dirMatchesChat = materialInWechat && workspace == normMaterialDir
      let nameMatchesChat = !inferredChat.isEmpty && inferredChat == chat
      let isSame = isMemoryForThisChat || logMatchesChat || dirMatchesChat || (source == "wechatflow" && nameMatchesChat)

      let lastUsedAt = latestDate([
        HaiyinTime.parse(mem?.session?.usedAt),
        HaiyinTime.parse(log?.receivedAt),
        sfile.flatMap { HaiyinPaths.modifiedDate(of: $0) },
        HaiyinTime.parse(record?.updatedAt),
      ])

      let candidate = InboxSessionCandidate(
        memberId: id,
        name: name,
        chatName: inferredChat.isEmpty ? name : inferredChat,
        tool: tool,
        account: account,
        workspace: workspace,
        pane: pane,
        conversationId: cid,
        sessionFile: sfile,
        online: online,
        state: state,
        lastUsedAt: lastUsedAt,
        isSameChat: isSame
      )

      if isSame {
        sameChat.append(candidate)
      } else {
        others.append(candidate)
      }
    }

    let compare: (InboxSessionCandidate, InboxSessionCandidate) -> Bool = { a, b in
      let ta = a.lastUsedAt ?? .distantPast
      let tb = b.lastUsedAt ?? .distantPast
      if ta != tb { return ta > tb }
      if a.online != b.online { return a.online && !b.online }
      return a.memberId < b.memberId
    }
    sameChat.sort(by: compare)
    others.sort(by: compare)

    return InboxSessionListing(sameChat: sameChat, others: others)
  }

  private static func inferChatName(
    memory: InboxMemory?,
    log: InboxLogEntry?,
    memberName: String,
    workspace: String,
    wechatflowRoot: String
  ) -> String {
    if let c = nonEmpty(memory?.chat) { return c }
    if let c = nonEmpty(log?.chat) { return c }
    if memberName.hasPrefix("微信·") {
      let stripped = String(memberName.dropFirst("微信·".count)).trimmingCharacters(in: .whitespacesAndNewlines)
      if !stripped.isEmpty { return stripped }
    }
    if HaiyinPaths.isPath(workspace, inside: wechatflowRoot), workspace != wechatflowRoot {
      let rel = String(workspace.dropFirst(wechatflowRoot.count + 1))
      if let first = rel.split(separator: "/").first, !first.isEmpty {
        return String(first)
      }
    }
    return ""
  }

  private static func latestDate(_ dates: [Date?]) -> Date? {
    dates.compactMap { $0 }.max()
  }

  private static func nonEmpty(_ s: String?) -> String? {
    guard let s else { return nil }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
  }
}

extension InboxStore {
  /// 新开时文件还没生成，等成员登记确认后只补一次，避免 /new 把原会话换掉。
  public func bindSessions(_ members: [MemberRecord]) {
    guard let rows = try? memories() else { return }
    for var row in rows where row.session != nil && row.session?.conversationId == nil {
      guard let record = members.first(where: { $0.id == row.session?.member && $0.tool.rawValue == row.agent }) else { continue }
      row.session?.bind(record)
      if row.session?.conversationId != nil { try? update(row, binding: true) }
    }
  }
}

extension InboxManifest {
  /// T71 增量投递话术：只告诉 AI 这次新增了哪段消息、哪些附件，不让它重读旧内容。
  /// - Parameters:
  ///   - previousFiles: 该会话此前已收到的文件清单；有值时自动过滤掉已经发过的旧附件。
  ///   - targetWorkspace: 目标会话当前工作目录；与材料目录相同时用相对路径，不同时用完整绝对路径。
  public func continuationPrompt(
    previousFiles: [String] = [],
    targetWorkspace: String? = nil,
    timeZone: TimeZone = .current
  ) -> String {
    let base = HaiyinPaths.normalizePath(self.directory.path)
    let sameWorkspace = targetWorkspace.map { HaiyinPaths.normalizePath($0) == base } ?? true
    let prefix = base == "/" ? "/" : base + "/"

    func displayPath(_ path: String) -> String {
      let norm = HaiyinPaths.normalizePath(path)
      if sameWorkspace, norm.hasPrefix(prefix) {
        return String(norm.dropFirst(prefix.count))
      }
      return norm
    }

    func fence(_ text: String) -> String {
      var ticks = "`"
      while text.contains(ticks) { ticks += "`" }
      let pad = text.hasPrefix("`") || text.hasSuffix("`") ? " " : ""
      return ticks + pad + text + pad + ticks
    }

    let prevSet = Set(previousFiles.map(HaiyinPaths.normalizePath))
    let mdFiles = files.filter { $0.lowercased().hasSuffix(".md") }
    let allAttachments = files.filter { !$0.lowercased().hasSuffix(".md") }
    let newAttachments: [String] = prevSet.isEmpty
      ? allAttachments
      : allAttachments.filter { !prevSet.contains(HaiyinPaths.normalizePath($0)) }

    let mdDisplay = mdFiles.map { fence(displayPath($0)) }.joined(separator: "、")
    let meta = self.meta
    let timeText = Self.formatTimeRange(meta?.timeRange, timeZone: timeZone)

    var clauses = [String]()
    if let count = meta?.messageCount {
      var part = "新增 \(count) 条消息"
      if let timeText { part += "（\(timeText)）" }
      if !mdDisplay.isEmpty { part += "，在 \(mdDisplay) 末尾" }
      clauses.append(part)
    } else if let timeText {
      var part = "新增消息（\(timeText)）"
      if !mdDisplay.isEmpty { part += "，在 \(mdDisplay) 末尾" }
      clauses.append(part)
    } else if !mdDisplay.isEmpty {
      clauses.append("新消息已追加在 \(mdDisplay) 末尾")
    }

    if !newAttachments.isEmpty {
      let list = newAttachments.map { displayPath($0) }.joined(separator: "、")
      clauses.append("新增附件：\(list)")
    } else if clauses.isEmpty && !files.isEmpty {
      let list = files.map { displayPath($0) }.joined(separator: "、")
      clauses.append("新增文件：\(list)")
    }

    let detail = clauses.joined(separator: "；")
    let raw = detail.isEmpty
      ? "\(chat) 有新材料。接着前面的处理，不用重读旧内容。"
      : "\(chat) 有新材料：\(detail)。接着前面的处理，不用重读旧内容。"
    return raw.components(separatedBy: .newlines).joined(separator: " ")
  }

  /// 兼容旧调用点（无参数版默认按当前 manifest 拼增量话术）。
  public var continuationPrompt: String {
    continuationPrompt(previousFiles: [], targetWorkspace: nil)
  }

  private static func formatTimeRange(_ range: Meta.Range?, timeZone: TimeZone) -> String? {
    guard let range else { return nil }
    let start = HaiyinTime.parse(range.start)
    let end = HaiyinTime.parse(range.end)
    guard start != nil || end != nil else { return nil }

    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone

    let full = DateFormatter()
    full.calendar = cal
    full.timeZone = timeZone
    full.locale = Locale(identifier: "zh_CN")
    full.dateFormat = "yyyy年M月d日 HH:mm"

    let mdhm = DateFormatter()
    mdhm.calendar = cal
    mdhm.timeZone = timeZone
    mdhm.locale = Locale(identifier: "zh_CN")
    mdhm.dateFormat = "M月d日 HH:mm"

    let hm = DateFormatter()
    hm.calendar = cal
    hm.timeZone = timeZone
    hm.locale = Locale(identifier: "zh_CN")
    hm.dateFormat = "HH:mm"

    if let s = start, let e = end {
      let sameYear = cal.component(.year, from: s) == cal.component(.year, from: e)
      let sameDay = cal.isDate(s, inSameDayAs: e)
      if sameDay {
        let a = mdhm.string(from: s)
        let b = hm.string(from: e)
        return hm.string(from: s) == b ? a : "\(a)～\(b)"
      }
      if sameYear {
        return "\(mdhm.string(from: s))～\(mdhm.string(from: e))"
      }
      return "\(full.string(from: s))～\(full.string(from: e))"
    }
    if let s = start { return mdhm.string(from: s) + " 起" }
    if let e = end { return "截至 " + mdhm.string(from: e) }
    return nil
  }
}
