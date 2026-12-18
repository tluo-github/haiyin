import AccountCore
import AppKit
import HaiyinCore
import Foundation
import SwiftUI

// 协作页的数据：全部基于 HaiyinCore（只读会话文件判断状态 + 按分屏列 iTerm + members.json + events.jsonl + TODO.md）。
// 不调用 Python agentctl，不读取 iTerm 屏幕文本；英文状态与颜色沿用 v1 体系。

enum AgentPaths {
  static var base: String { HaiyinPaths.base }
  static var configDir: String { HaiyinPaths.configDir }
  static var rulesDir: String { HaiyinPaths.rulesDir }
  static var cardsDir: String { HaiyinPaths.cardsDir }
  static var presetsFile: String { HaiyinPaths.presetsFile }
  static var membersFile: String { HaiyinPaths.membersFile }
  static var eventsFile: String { HaiyinPaths.eventsFile }
  static var agyRoot: String { HaiyinPaths.agyRootDir }
  static var claudeProjects: String { HaiyinPaths.claudeProjectsDir }
  static var codexSessions: String { HaiyinPaths.codexSessionsDir }
}

// MARK: - 模型

typealias AgentRole = CollabRole

extension CollabRole {
  static var selectable: [Self] { allCases.filter { $0 != .none } }

  var icon: String {
    switch self {
    case .brain: "brain.head.profile"
    case .worker: "hammer"
    case .qa: "checkmark.seal.fill"
    case .none: "person"
    default: RoleStore.isBrain(self) ? "brain.head.profile" : "person.crop.circle"
    }
  }
}

struct AgentConf: Codable, Hashable, Identifiable {
  var id: String
  var tool: String
  var role: String?
  var account: String?
  var label: String?
  var path: String
  var port: Int?
  var project: String?
  var task: String?
}

enum AgentState: String {
  case error, working, waiting, done, idle, unknown, missing

  static func from(_ state: SessionState) -> AgentState {
    switch state {
    case .error: .error
    case .working: .working
    case .waiting: .waiting
    case .done: .done
    case .idle: .idle
    case .off: .missing
    }
  }

  var label: String {
    switch self {
    case .error: "error"
    case .working: "working"
    case .waiting: "waiting"
    case .done: "done"
    case .idle: "idle"
    case .unknown: "unknown"
    case .missing: "off"
    }
  }

  var color: Color {
    switch self {
    case .error: DS.stateError
    case .working: .orange
    case .waiting: .blue
    case .done: .green
    case .idle: .secondary
    case .unknown: .gray
    case .missing: .gray
    }
  }

  var icon: String {
    switch self {
    case .error: "exclamationmark.triangle.fill"
    case .working: "circle.dotted.circle"
    case .waiting: "hand.raised.fill"
    case .done: "checkmark.circle.fill"
    case .idle: "moon.zzz"
    case .unknown: "questionmark.circle"
    case .missing: "minus.circle"
    }
  }
}

struct HaiyinEvent: Codable, Hashable, Identifiable {
  var ts: String
  var kind: String
  var project: String?
  var task: String?
  var agent: String?
  var by: String?
  var commit: String?
  var text: String?
  var line = 0
  var date: Date?
  var id: Int { line }

  enum CodingKeys: String, CodingKey { case ts, kind, project, task, agent, by, commit, text }

  var kindLabel: String {
    switch kind {
    case "dispatch": "派活"
    case "report": "汇报"
    case "clear": "清空"
    case "verify": "验收"
    case "merge": "合并"
    case "ask_user", "wait_user": "等你定"
    case "deploy": "发版"
    case "note": "备注"
    default: kind
    }
  }

  var kindIcon: String {
    switch kind {
    case "dispatch": "paperplane.fill"
    case "report": "text.bubble.fill"
    case "clear": "eraser"
    case "verify": "checkmark.seal"
    case "merge": "arrow.triangle.merge"
    case "ask_user", "wait_user": "hand.raised.fill"
    case "deploy": "icloud.and.arrow.up"
    default: "note.text"
    }
  }

  var kindColor: Color {
    switch kind {
    case "dispatch": .blue
    case "report": .orange
    case "verify": .orange
    case "merge": .green
    case "ask_user", "wait_user": .purple
    case "deploy": .teal
    default: .gray
    }
  }
}

/// 一个成员当前的会话（agy / Claude Code / Codex）
struct SessionRef: Hashable {
  var tool: String
  var id: String
  var file: String          // transcript.jsonl / 会话 jsonl / rollout
  var folder: String?       // agy 的 brain/<id> 目录
  var prompt: String?       // 最近一条用户指令
  var started: Date?        // 这条指令的时间
  var clearedAt: Date?      // 最近一次 /clear（之后还没发新指令）
  var modified: Date?       // 会话文件最后修改时间（详情页据此重新加载）
  var created: Date?        // 会话文件创建时间（不随新消息变，左栏排序用）
  var stats: SessionStats?  // 会话时长与 token 统计
  var steps: AgentStepPlan? // AI 最近一次更新的步骤清单（T72）

  var resumeCommand: String {
    resumeCommand(account: nil)
  }

  func resumeCommand(account: String?, directory: String? = nil) -> String {
    Clix.resumeCommand(tool: tool, sessionId: id, account: account, directory: directory)
  }
}

/// 协作总览里的一个成员条目：HaiyinCore 实时在线快照 + 会话文件合在一起
struct AgentRow: Identifiable, Hashable {
  var id: String
  var conf: AgentConf?
  var pane: ITermPane?
  var session: SessionRef?
  var tool: String
  var path: String
  var project: String
  var task: String?
  var since: Date?
  var state: AgentState
  var delivered: Bool = false
  var unrecognized: Bool = false
  var unrecognizedHint: String {
    switch tool {
    case "codex": "重开会话或在 Codex 里 /hooks 确认"
    case "opencode": "在「设置 → 权限」装好 OpenCode hooks 后重开会话"
    default: "重开会话以接入 hooks 状态"
    }
  }
  var waitingDetail: String?
  var errorDetail: String?
  var lastReply: String?
  var account: String?
  /// 在副本（git worktree）里干活时：主仓库、任务号与分支
  var worktree: RepoLocation?

  var lastActivity: Date { session?.modified ?? session?.started ?? since ?? .distantPast }
  /// 会话开始 / 派活时间，不随新消息变
  var startedAt: Date { session?.created ?? session?.stats?.startedAt ?? .distantPast }
  /// 左栏排序键：在线用开始时间（不来回跳），离线用最后活动时间
  var sortKey: Date { state != .missing ? startedAt : lastActivity }
  /// 在线优先 → 在线时大脑优先 → sortKey 倒序 → id 升序
  static func sidebarOrder(_ a: AgentRow, _ b: AgentRow) -> Bool {
    let online = a.state != .missing
    if online != (b.state != .missing) { return online }
    if online, a.isBrain != b.isBrain { return a.isBrain }
    if a.sortKey != b.sortKey { return a.sortKey > b.sortKey }
    return a.id < b.id
  }

  var paneSessionId: String? { pane?.sessionId }
  /// 仅离线且已登记成员允许在左栏右键「从列表移除」（在线会话由关闭分屏/标签结束）
  var canRemoveFromList: Bool { state == .missing && conf != nil }

  var role: AgentRole {
    if let r = conf?.role, !r.isEmpty { return AgentRole(rawValue: r) ?? .none }
    return (tool == "claude" && conf != nil) ? .brain : .worker
  }

  var isBrain: Bool { RoleStore.isBrain(role) }
  /// Codex 工人（或开启 codexYolo 的角色）必须新开会话（不 resume），以吃到项目级配置和 YOLO mode
  var isCodexWorker: Bool {
    guard tool == "codex" else { return false }
    return RoleStore.get(id: role.rawValue)?.codexYolo ?? (role == .worker)
  }

  var title: String {
    if let c = conf {
      if let l = c.label, !l.isEmpty, c.account.map({ l == "\(c.id) · \($0)" }) != true { return l }
      return c.id
    }
    if let n = pane?.name, !n.isEmpty { return n }
    return URL(fileURLWithPath: path).lastPathComponent
  }

  var symbol: String {
    switch tool {
    case "agy": "sparkles"
    case "codex": "chevron.left.forwardslash.chevron.right"
    case "claude": "brain.head.profile"
    default: "terminal"
    }
  }

  var tint: Color {
    switch tool {
    case "agy": .blue
    case "codex": .green
    case "claude": .orange
    default: .gray
    }
  }

  /// 只读会话文件提取的最新一句摘要（不读屏幕）
  var lastLine: String? {
    if state == .error, let ed = errorDetail, !ed.isEmpty { return ed }
    if state == .waiting, let wd = waitingDetail, !wd.isEmpty { return wd }
    if let reply = lastReply, !reply.isEmpty {
      let first = reply.split(whereSeparator: \.isNewline).first.map(String.init) ?? reply
      return first.count > 120 ? String(first.prefix(120)) + "…" : first
    }
    return nil
  }
}

// MARK: - 共用小工具

enum TaskID {
  /// 文字里的第一个任务编号：T60、T55b、V2-1
  static func first(in text: String) -> String? {
    guard let r = text.range(of: #"(?<![A-Za-z0-9])(T\d+[a-z]?|V\d+-\d+)(?![A-Za-z0-9])"#, options: .regularExpression) else { return nil }
    return String(text[r])
  }
  /// T55b → T55（看板上归到同一条下面）
  static func base(_ id: String) -> String {
    id.replacingOccurrences(of: #"(\d)[a-z]$"#, with: "$1", options: .regularExpression)
  }
}

enum ISO {
  static func date(_ s: String?) -> Date? { HaiyinTime.parse(s) }
}

enum FileTail {
  static func modified(_ path: String) -> Date? { HaiyinPaths.modifiedDate(of: path) }
  static func lines(_ path: String, bytes: Int) -> [String] { HaiyinPaths.tailLines(of: path, bytes: bytes) }
  static func firstLine(_ path: String, max: Int = 256 * 1024) -> String? { HaiyinPaths.firstLine(of: path, maxBytes: max) }

  static func headLines(_ path: String, bytes: Int) -> [String] {
    guard let h = FileHandle(forReadingAtPath: path) else { return [] }
    defer { try? h.close() }
    let data = (try? h.read(upToCount: bytes)) ?? Data()
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
  }

  static func json(_ line: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
  }
}

func projectName(of conf: AgentConf, among all: [AgentConf], workspaces: [HaiyinProject]? = nil) -> String {
  // 保留目录（config / groups / 历史海印助手 / global）不当作项目，避免侧栏或看板冒出假项目
  let normPath = (HaiyinPaths.expand(conf.path) as NSString).standardizingPath
  let nonProjectRoots = [
    HaiyinPaths.configDir,
    HaiyinPaths.groupsDir,
    HaiyinPaths.documentsDir + "/海印助手",
    HaiyinPaths.documentsDir + "/global",
  ].map { ($0 as NSString).standardizingPath }
  if nonProjectRoots.contains(where: { normPath == $0 || normPath.hasPrefix($0 + "/") }) {
    return ""
  }
  // 优先按已配置工作区路径前缀归组（如 ~/Documents/微信流/<聊天名> → wechatflow），再看 members.json 记的旧 project
  if let ws = autoProject(path: conf.path, known: [], onlyConfiguredWorkspaces: true, workspaces: workspaces) {
    return ws
  }
  if let p = conf.project, !p.isEmpty {
    return HaiyinPaths.isUsableProjectName(p) ? p : ""
  }
  let name = URL(fileURLWithPath: conf.path).lastPathComponent
  if !HaiyinPaths.isUsableProjectName(name) { return "" }
  if name.hasSuffix("-" + conf.id) { return String(name.dropLast(conf.id.count + 1)) }
  for o in all where o.id != conf.id {
    let n = URL(fileURLWithPath: o.path).lastPathComponent
    if name.hasPrefix(n + "-") { return n }
  }
  return name
}

/// 按已配置工作区自动归组（任意本地文件夹，不再写死 ~/Code/）；
/// 当 onlyConfiguredWorkspaces 为 true 时，只匹配 config.json 里已添加的工作区（及其副本目录），不再自动抓取 ~/Code/ 下的其他目录。
func autoProject(path: String, known: [String], onlyConfiguredWorkspaces: Bool = false, workspaces: [HaiyinProject]? = nil) -> String? {
  let norm = HaiyinPaths.normalizePath(path)
  guard !norm.isEmpty else { return nil }
  // 1. 优先按用户在 config.json 配置的工作区路径前缀匹配（最长的优先；含子目录，如 ~/Documents/微信流/<聊天名> → wechatflow）
  let workspaces = (workspaces ?? ConfigStore.shared.config.workspaces)
    .sorted { HaiyinPaths.normalizePath($0.path).count > HaiyinPaths.normalizePath($1.path).count }
  for ws in workspaces {
    let wsPath = HaiyinPaths.normalizePath(ws.path)
    if HaiyinPaths.isPath(norm, inside: wsPath) {
      return ws.name
    }
    let wsFolder = URL(fileURLWithPath: wsPath).lastPathComponent
    let curFolder = URL(fileURLWithPath: norm).lastPathComponent
    if !wsFolder.isEmpty && curFolder.hasPrefix(wsFolder + "-") {
      return ws.name
    }
  }
  // 2. 副本（git worktree，如 ~/Documents/海印/worktrees/<项目>/<任务>-<工具>，旧副本在 ~/.haiyin/worktrees）：按主仓库反查归到原项目下，不看路径前缀（T8 / T11②）
  if let loc = WorktreeManager.resolveMainRepo(for: norm), loc.isLinkedWorktree {
    let mainNorm = WorktreeManager.normalize(loc.mainRoot)
    if let ws = workspaces.first(where: { WorktreeManager.normalize($0.fullPath) == mainNorm }) {
      return ws.name
    }
    if !onlyConfiguredWorkspaces { return loc.project }
  }
  guard !onlyConfiguredWorkspaces else { return nil }
  // 3. 兼容老习惯：~/Code/<项目名>（仅关闭「只显示已配工作区」时启用）
  let code = NSHomeDirectory() + "/Code/"
  guard norm.hasPrefix(code), let name = norm.dropFirst(code.count).split(separator: "/").first.map(String.init) else { return nil }
  if let k = known.sorted(by: { $0.count > $1.count }).first(where: { name == $0 || name.hasPrefix($0 + "-") }) { return k }
  return name
}

func projectRoot(_ project: String, among all: [AgentConf], workspaces: [HaiyinProject]? = nil) -> String? {
  if let c = all.first(where: { URL(fileURLWithPath: $0.path).lastPathComponent == project }) { return c.path }
  for c in all where projectName(of: c, among: all, workspaces: workspaces) == project {
    let p = URL(fileURLWithPath: c.path).deletingLastPathComponent().appendingPathComponent(project).path
    if FileManager.default.fileExists(atPath: p) { return p }
  }
  return nil
}

// MARK: - 读取（后台，全部走 HaiyinCore）

/// 在截取最近的事件之前记下合并时间。不同项目、T28 和 T28c 各算各的。
struct MergeTimes {
  private var dates: [String: [String: Date]] = [:]

  mutating func record(_ event: HaiyinEvent) {
    guard event.kind == "merge", let project = event.project, let task = event.task,
          let date = event.date else { return }
    dates[project, default: [:]][task] = date
  }

  subscript(project: String, task: String) -> Date? { dates[project]?[task] }
}

struct CollabData {
  var merges = MergeTimes()
  var agents: [AgentConf] = []
  var presences: [AgentPresence] = []
  var snapError: String?
  var events: [HaiyinEvent] = []
  /// 发给大脑的群聊 / 私聊消息（工人汇报），作战地图「今日时间线」画成汇报点；只读群和私聊记录，不写
  var reports: [HaiyinEvent] = []
  var sessions: [String: SessionRef] = [:] // key: hook 绑定的 sessionFile
  var boards: [TodoBoard] = []
}

actor CollabLoader {
  private var mtimes: [String: Date] = [:]
  private var events: [HaiyinEvent] = []
  private var merges = MergeTimes()
  private var boards: [String: TodoBoard] = [:]
  private var statsCache: [String: (Date?, SessionStats)] = [:]
  private var stepsCache: [String: (Date?, AgentStepPlan?)] = [:]
  /// 会话文件创建时间：每个文件只 stat 一次
  private var createdCache: [String: Date] = [:]

  private func createdDate(_ file: String) -> Date? {
    if let d = createdCache[file] { return d }
    let d = HaiyinPaths.creationDate(of: file)
    if let d { createdCache[file] = d }
    return d
  }
  /// 每个聊天 .jsonl 解析出的「发给大脑的消息」，文件没改就不重读
  private var reportCache: [String: (Date?, [HaiyinEvent])] = [:]

  private func changed(_ path: String) -> Bool {
    let m = FileTail.modified(path)
    if mtimes[path] == m, m != nil { return false }
    mtimes[path] = m
    return true
  }

  private static func mapAgents(_ members: [MemberRecord]) -> [AgentConf] {
    members.filter { !$0.isAutoOnly }.map { m in
      AgentConf(
        id: m.id,
        tool: m.tool.rawValue,
        role: m.role == .none ? nil : m.role.rawValue,
        account: m.account,
        label: m.name,
        path: m.path,
        port: m.port,
        project: m.project,
        task: m.task
      )
    }
  }

  /// 为 presences 组装轻量 SessionRef：只读文件修改时间 + 复用内存缓存，不扫大文件（不挡首屏）
  private func buildBasicSessions(for presences: [AgentPresence]) -> [String: SessionRef] {
    var out: [String: SessionRef] = [:]
    let fm = FileManager.default
    for p in presences {
      guard let file = p.sessionFile, !file.isEmpty else { continue }
      let isOpenCodeRef = OpenCodeSessionStore.parseRef(file) != nil
      guard isOpenCodeRef ? OpenCodeSessionStore.exists(file) : fm.fileExists(atPath: file) else { continue }
      let tool = p.tool.rawValue
      let convId = p.conversationId ?? OpenCodeSessionStore.parseRef(file)?.sessionId ?? URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
      let folder: String? = (tool == "agy" && !convId.isEmpty) ? (AgentPaths.agyRoot + "/brain/" + convId) : nil
      let ocMeta = isOpenCodeRef ? OpenCodeSessionStore.readMeta(ref: file) : nil
      let mod = isOpenCodeRef ? (ocMeta?.updatedAt ?? OpenCodeSessionStore.modifiedDate(ref: file)) : FileTail.modified(file)
      let created = isOpenCodeRef ? ocMeta?.createdAt : createdDate(file)
      let prompt = p.lastPrompt ?? ocMeta?.title

      var ref = SessionRef(
        tool: tool,
        id: convId,
        file: file,
        folder: folder,
        prompt: prompt,
        started: created ?? mod,
        clearedAt: p.state == .idle && prompt == nil ? mod : nil,
        modified: mod,
        created: created
      )
      if let cached = statsCache[file], cached.0 == mod {
        ref.stats = cached.1
      }
      if let cached = stepsCache[file], cached.0 == mod {
        ref.steps = cached.1
      }
      out[file] = ref
    }
    return out
  }

  /// 启动首屏极速预览（零 AppleScript、零会话文件大扫描、零写文件）：
  /// 几十毫秒内先把工作区与成员画出来，完整 iTerm 分屏紧接着在后台补齐。
  func loadQuick(config: HaiyinConfig) -> CollabData {
    var d = CollabData()
    let members = MemberStore.load()
    d.presences = HaiyinCoordinator.quickPresenceSnapshot(includeOfflineMembers: true, members: members)
    d.agents = Self.mapAgents(members)
    loadEvents()
    d.events = events
    d.merges = merges
    d.sessions = buildBasicSessions(for: d.presences)
    return d
  }

  func load(config: HaiyinConfig) -> CollabData {
    var d = CollabData()

    // 1. 直接调 HaiyinCore.who()：按分屏读取 iTerm2 + sysctl 进程 + 只读会话文件状态
    do {
      d.presences = try HaiyinCoordinator.who(includeOfflineMembers: true)
      d.snapError = nil
    } catch HaiyinError.itermNotRunning {
      d.presences = (try? HaiyinCoordinator.who(includeOfflineMembers: true)) ?? []
      d.snapError = "iTerm 没开"
    } catch {
      d.presences = []
      d.snapError = error.localizedDescription
    }

    // 2. 成员名单（用于项目归组与 TODO.md 看板）
    // 自动登记（只为认人、没设大脑/工人）的不算已配置成员，界面上仍按未登记分屏展示
    let allMembers = MemberStore.load()
    let members = allMembers.filter { !$0.isAutoOnly }
    InboxStore().bindSessions(members)
    InboxLearning.refresh(members) { changed($0) }
    d.agents = Self.mapAgents(allMembers)

    loadEvents()
    d.events = events
    d.merges = merges
    d.reports = loadReports(agents: d.agents, workspaces: config.workspaces)

    // 3. 为每个 presence 构建轻量 SessionRef（只读 mtime + 命中缓存；在线会话的 token/steps 在后台另行补齐，不阻塞列表出屏）
    d.sessions = buildBasicSessions(for: d.presences)

    // 4. TODO.md 任务看板（同时扫描成员涉及的项目与已配置工作区，方便海印助手「全景」汇总全部项目）
    // 站长 12-14：从工作区删掉的项目（如 mac-setup）不再出现在海印助手；
    // 不在工作区里的项目，只有此刻有成员在线时才扫它的看板。
    var projectRoots: [(name: String, root: String)] = []
    var seenProjects = Set<String>()
    let configuredWorkspaces = config.workspaces
    let workspaceNames = Set(configuredWorkspaces.map(\.name))
    for a in d.agents {
      let p = projectName(of: a, among: d.agents, workspaces: configuredWorkspaces)
      guard !p.isEmpty, HaiyinPaths.isUsableProjectName(p), !seenProjects.contains(p) else { continue }
      guard workspaceNames.contains(p) || d.agents.contains(where: { other in
        projectName(of: other, among: d.agents, workspaces: configuredWorkspaces) == p
          && d.presences.contains { $0.id == other.id && $0.state != .off }
      }) else { continue }
      if let root = projectRoot(p, among: d.agents, workspaces: configuredWorkspaces) {
        seenProjects.insert(p)
        projectRoots.append((p, root))
      }
    }
    for ws in configuredWorkspaces {
      let p = ws.name
      guard !p.isEmpty, HaiyinPaths.isUsableProjectName(p), !seenProjects.contains(p) else { continue }
      seenProjects.insert(p)
      projectRoots.append((p, ws.fullPath))
    }
    let hiddenProjects = Set(config.hiddenProjects)
    for item in projectRoots where !hiddenProjects.contains(item.name) {
      let file = item.root + "/TODO.md"
      guard FileManager.default.fileExists(atPath: file) else { continue }
      if changed(file) || boards[file] == nil {
        if let text = try? String(contentsOfFile: file, encoding: .utf8) {
          boards[file] = TodoBoard.parse(project: item.name, file: file, text: text)
        }
      }
      if let b = boards[file] { d.boards.append(b) }
    }

    return d
  }

  /// 后台增量补齐在线会话的 token 统计与步骤清单（不扫已下线历史会话，不挡工作区和分屏上屏）
  struct EnrichedSession: Sendable {
    var modified: Date?
    var stats: SessionStats
    var steps: AgentStepPlan?
  }

  func enrichOnlineSessions(for presences: [AgentPresence]) -> [String: EnrichedSession] {
    var updated: [String: EnrichedSession] = [:]
    let fm = FileManager.default
    var visited = Set<String>()
    for p in presences where p.state != .off {
      guard let file = p.sessionFile, !file.isEmpty, visited.insert(file).inserted else { continue }
      let isOpenCodeRef = OpenCodeSessionStore.parseRef(file) != nil
      guard isOpenCodeRef ? OpenCodeSessionStore.exists(file) : fm.fileExists(atPath: file) else { continue }
      let ocMeta = isOpenCodeRef ? OpenCodeSessionStore.readMeta(ref: file) : nil
      let mod = isOpenCodeRef ? (ocMeta?.updatedAt ?? OpenCodeSessionStore.modifiedDate(ref: file)) : FileTail.modified(file)
      let hasStats = statsCache[file]?.0 == mod
      let hasSteps = stepsCache[file]?.0 == mod
      if hasStats && hasSteps { continue }

      let tool = p.tool.rawValue
      let convId = p.conversationId ?? OpenCodeSessionStore.parseRef(file)?.sessionId ?? URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
      let folder: String? = (tool == "agy" && !convId.isEmpty) ? (AgentPaths.agyRoot + "/brain/" + convId) : nil
      let created = isOpenCodeRef ? ocMeta?.createdAt : createdDate(file)
      let prompt = p.lastPrompt ?? ocMeta?.title
      let ref = SessionRef(
        tool: tool,
        id: convId,
        file: file,
        folder: folder,
        prompt: prompt,
        started: created ?? mod,
        clearedAt: p.state == .idle && prompt == nil ? mod : nil,
        modified: mod,
        created: created
      )
      let computedStats: SessionStats
      if let cached = statsCache[file], cached.0 == mod {
        computedStats = cached.1
      } else {
        computedStats = SessionReader.stats(ref)
        statsCache[file] = (mod, computedStats)
      }
      let computedSteps: AgentStepPlan?
      if let cached = stepsCache[file], cached.0 == mod {
        computedSteps = cached.1
      } else {
        computedSteps = SessionStepParser.plan(tool: p.tool, file: file, deepScan: true)
        stepsCache[file] = (mod, computedSteps)
      }
      updated[file] = EnrichedSession(modified: mod, stats: computedStats, steps: computedSteps)
    }
    return updated
  }

  /// 读群聊与旧私聊里发给大脑（@、to、inbox 里有大脑）的消息，转成「汇报」事件；只保留今天的
  private func loadReports(agents: [AgentConf], workspaces: [HaiyinProject]) -> [HaiyinEvent] {
    var brainProject: [String: String] = [:]   // 大脑 ID 或名字 → 所属项目
    var senderTask: [String: String] = [:]     // 成员 ID 或名字 → members.json 登记的任务号
    for a in agents {
      if a.role == AgentRole.brain.rawValue {
        let p = projectName(of: a, among: agents, workspaces: workspaces)
        brainProject[a.id] = p
        if let l = a.label, !l.isEmpty { brainProject[l] = p }
      }
      if let t = a.task?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
        senderTask[a.id] = t
        if let l = a.label, !l.isEmpty { senderTask[l] = t }
      }
    }
    guard !brainProject.isEmpty else { return [] }
    // 群和私聊的消息记录文件（T47：位置统一由 HaiyinPaths / ChatStore 定）
    let files = ChatStore.roomLogFiles().map(\.path)
    let dec = JSONDecoder()
    let cal = Calendar.current
    var out: [HaiyinEvent] = []
    var seen = Set<String>()
    for f in files {
      let mod = FileTail.modified(f)
      // 聊天记录只增不改，修改时间都不在今天的旧文件不可能含今日汇报，直接跳过不读盘
      if let mod, !cal.isDateInToday(mod) { continue }
      var list: [HaiyinEvent]
      if let cached = reportCache[f], cached.0 == mod {
        list = cached.1
      } else {
        list = []
        let text = (try? String(contentsOfFile: f, encoding: .utf8)) ?? ""
        for line in text.split(separator: "\n") {
          guard let m = try? dec.decode(ChatMessage.self, from: Data(line.utf8)) else { continue }
          guard brainProject[m.from] == nil, m.from != "system" else { continue }
          let targets = (m.mentions ?? []) + m.to + (m.inbox ?? [])
          guard let brain = targets.first(where: { brainProject[$0] != nil }) else { continue }
          let firstLine = m.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? m.text
          let reportProject = m.project.flatMap { $0.isEmpty ? nil : $0 } ?? brainProject[brain]
          var e = HaiyinEvent(ts: m.ts, kind: "report", project: reportProject, task: TaskID.first(in: m.text),
                            agent: m.from, by: brain, text: firstLine.replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespaces))
          e.date = ISO.date(m.ts)
          list.append(e)
        }
        reportCache[f] = (mod, list)
      }
      for var e in list {
        guard let d = e.date, cal.isDateInToday(d) else { continue }
        if let from = e.agent, let registered = senderTask[from] {
          e.task = registered
        }
        // 同一条消息可能同时出现在项目群和旧私聊里：按「时间 + 发言人」去重
        let key = e.ts + "|" + (e.agent ?? "")
        if seen.insert(key).inserted { out.append(e) }
      }
    }
    out.sort { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    for i in out.indices { out[i].line = 1_000_000 + i } // 和 events.jsonl 的行号错开，当作唯一 ID
    return out
  }

  private var lastEventsDbStamp: String = ""

  private func loadEvents() {
    guard let db = try? HaiyinDatabase.shared() else {
      events = []
      return
    }
    let stamp = db.changeStamp()
    guard stamp != lastEventsDbStamp else { return }
    lastEventsDbStamp = stamp
    merges = MergeTimes()
    let stored = db.loadEvents(limit: 5000)
    var list: [HaiyinEvent] = []
    list.reserveCapacity(stored.count)
    for row in stored {
      var e = HaiyinEvent(
        ts: row.ts,
        kind: row.kind,
        project: row.project,
        task: row.task,
        agent: row.agent,
        by: row.by,
        commit: row.commit,
        text: row.text
      )
      e.line = row.id
      e.date = row.tsEpoch > 0 ? Date(timeIntervalSince1970: row.tsEpoch) : ISO.date(row.ts)
      merges.record(e)
      list.append(e)
    }
    events = list
  }
}

// MARK: - 全局状态

enum CollabTab: String, CaseIterable, Identifiable {
  case live, chat, board, history
  var id: String { rawValue }
  var title: String {
    switch self {
    case .live: "总览"
    case .chat: "群聊"
    case .board: "任务"
    case .history: "历史"
    }
  }
}

@MainActor @Observable final class Collab {
  static let shared = Collab()

  var view: CollabTab = CollabTab(rawValue: UserDefaults.standard.string(forKey: "collabView") ?? "") ?? .live {
    didSet { UserDefaults.standard.set(view.rawValue, forKey: "collabView") }
  }
  var selected: String? = UserDefaults.standard.string(forKey: "collabSelect")
  var focusedProject: String? = UserDefaults.standard.string(forKey: "collabFocusedProject") {
    didSet { UserDefaults.standard.set(focusedProject, forKey: "collabFocusedProject") }
  }
  var collapsedProjects: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "collabCollapsedProjects") ?? []) {
    didSet { UserDefaults.standard.set(Array(collapsedProjects).sorted(), forKey: "collabCollapsedProjects") }
  }
  /// 「会话」页右栏正在显示成员信息卡（T28）：点左栏头像或再点一次已选中的成员行切换，点「返回」回到会话概览
  var sessionMemberCard = false
  let inspectorEvents = MQInspectorModel()
  var data = CollabData()
  var rows: [AgentRow] = []
  var clixProfiles: [String: [Clix.Profile]] = [:]
  /// 本地磁盘缓存的额度摘要（纯读缓存，零网络、零钥匙串，供卡片和新建会话显示）
  var cachedUsage: [AccountTool: ToolUsageReport] = [:]
  var lastRefresh: Date?
  var refreshing = false
  /// 仅用于隔离截图预览（需同时存在 HAIYIN_PREVIEW_CMD_FILE 环境变量），日常运行恒为 false
  var previewDemoError = false
  var previewDemoUnhooked = false

  @ObservationIgnored private let loader = CollabLoader()
  @ObservationIgnored private var enrichTask: Task<Void, Never>?

  /// 只在协作页开着、窗口看得见的时候轮询
  func loop() async {
    var first = true
    while !Task.isCancelled {
      if first || Collab.windowVisible() { await refresh() }
      first = false
      try? await Task.sleep(for: .seconds(5))
    }
  }

  func refresh() async {
    guard !refreshing else { return }
    refreshing = true
    defer { refreshing = false }
    let cfg = ConfigStore.shared.config

    // 冷启动首帧：先零 AppleScript、零大文件扫描地把工作区与成员画出来（几十毫秒内出屏）
    if lastRefresh == nil && rows.isEmpty {
      let quickData = await loader.loadQuick(config: cfg)
      if !quickData.presences.isEmpty {
        let quickRows = await Task.detached(priority: .userInitiated) {
          Collab.buildRows(quickData, config: cfg)
        }.value
        if rows.isEmpty {
          data = quickData
          rows = applyPreviewDemoIfNeeded(quickRows)
        }
      }
    }

    async let loadedData = loader.load(config: cfg)
    async let accountData = Task.detached(priority: .utility) {
      let usage = AccountManager.loadCachedUsage()
      return (Clix.loadProfiles(usage: usage), usage)
    }.value
    let d = await loadedData
    let (profiles, usage) = await accountData
    let builtRows = await Task.detached(priority: .userInitiated) {
      Collab.buildRows(d, config: cfg)
    }.value
    data = d
    clixProfiles = profiles
    cachedUsage = usage
    rows = applyPreviewDemoIfNeeded(builtRows)
    if previewDemoError,
       let errRow = rows.first(where: { $0.state == .error }),
       rows.first(where: { $0.id == selected })?.state != .error {
      selected = errRow.id
    }
    lastRefresh = Date()

    scheduleOnlineSessionEnrichment(for: d.presences, config: cfg)
  }

  /// 在后台为在线会话补齐 token 统计与步骤清单，不挡工作区和分屏刷新
  private func scheduleOnlineSessionEnrichment(for presences: [AgentPresence], config cfg: HaiyinConfig) {
    let onlineHasFiles = presences.contains { $0.state != .off && !($0.sessionFile ?? "").isEmpty }
    guard onlineHasFiles else { return }
    enrichTask?.cancel()
    let loaderRef = loader
    enrichTask = Task(priority: .utility) { [weak self] in
      let enriched = await loaderRef.enrichOnlineSessions(for: presences)
      guard !Task.isCancelled, !enriched.isEmpty, let self else { return }
      var updated = self.data
      var changed = false
      for (file, info) in enriched {
        guard var ref = updated.sessions[file], ref.modified == info.modified else { continue }
        ref.stats = info.stats
        ref.steps = info.steps
        updated.sessions[file] = ref
        changed = true
      }
      guard changed else { return }
      let snapshot = updated
      let rebuilt = await Task.detached(priority: .utility) {
        Collab.buildRows(snapshot, config: cfg)
      }.value
      guard !Task.isCancelled else { return }
      self.data = updated
      self.rows = self.applyPreviewDemoIfNeeded(rebuilt)
    }
  }

  func accountProfile(for row: AgentRow) -> Clix.Profile? {
    guard let tool = AccountTool(rawValue: row.tool) else { return nil }
    return AccountManager.sessionProfile(
      tool: tool, account: row.conf?.account ?? row.account,
      paths: [row.session?.file, row.session?.folder, row.path].compactMap { $0 },
      profiles: clixProfiles[row.tool] ?? [], currentAgy: cachedUsage[.agy]?.keychainProfile
    )
  }

  func defaultAccount(for tool: String) -> Clix.Profile? {
    Clix.defaultProfile(in: clixProfiles[tool] ?? [])
  }

  func launchAccount(for row: AgentRow) -> String? {
    let registered = row.conf?.account ?? row.account
    if let profile = accountProfile(for: row), row.tool != "agy" || registered != nil {
      return profile.isDefault ? nil : profile.name
    }
    return registered
  }

  /// 查询某工具 + 账号的本地缓存额度短文（如「已用 18%」或「剩 85%」）
  func usageSummary(tool: String, account: String?) -> String? {
    guard let t = AccountTool(rawValue: tool), let report = cachedUsage[t] else { return nil }
    let profile = AccountManager.sessionProfile(
      tool: t, account: account, paths: [], profiles: clixProfiles[tool] ?? [], currentAgy: report.keychainProfile
    )
    return report.accounts.first { $0.profile == profile?.name }?.primarySummary(for: t)
  }

  private static func windowVisible() -> Bool {
    NSApp.windows.contains {
      $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible)
        && $0.styleMask.contains(.titled) && $0.frame.width >= 600
    }
  }

  var row: AgentRow? { rows.first { $0.id == selected } }
  var projects: [String] {
    var seen: [String] = []
    for r in rows where r.conf != nil && !r.project.isEmpty && HaiyinPaths.isUsableProjectName(r.project) && !seen.contains(r.project) { seen.append(r.project) }
    for e in data.events { if let p = e.project, !p.isEmpty, HaiyinPaths.isUsableProjectName(p), !seen.contains(p) { seen.append(p) } }
    for r in rows where !r.project.isEmpty && HaiyinPaths.isUsableProjectName(r.project) && !seen.contains(r.project) { seen.append(r.project) }
    return seen
  }

  func board(_ project: String) -> TodoBoard? { data.boards.first { $0.project == project } }
  func taskTitle(_ id: String, project: String) -> String? {
    board(project)?.items.last { $0.id == TaskID.base(id) }?.title
  }
  func rowsWorking(on id: String, project: String) -> [AgentRow] {
    rows.filter { $0.project == project && $0.task.map(TaskID.base) == id && $0.state != .missing }
  }
  func lastEvent(task id: String, project: String) -> HaiyinEvent? {
    data.events.last { $0.task.map(TaskID.base) == id && ($0.project == nil || $0.project == project) }
  }

  func projectDirectory(for project: String) -> String {
    if let ws = ConfigStore.shared.config.workspaces.first(where: { $0.name == project }) {
      return ws.fullPath
    }
    if let root = projectRoot(project, among: data.agents) { return root }
    let codeDir = Paths.home + "/Code/" + project
    if FileManager.default.fileExists(atPath: codeDir) { return codeDir }
    if let first = rows.first(where: { $0.project == project && !$0.path.isEmpty }) { return first.path }
    return Paths.home
  }

  func setRole(_ row: AgentRow, to role: AgentRole) {
    AgentStore.setRole(for: row, to: role)
    Task { await refresh() }
  }

  func toggleCollapse(_ project: String) {
    if collapsedProjects.contains(project) {
      collapsedProjects.remove(project)
    } else {
      collapsedProjects.insert(project)
    }
  }

  func focusProject(_ project: String?) {
    focusedProject = project
    if let p = project {
      let ms = rows.filter { $0.project == p }
      let ordered = ms.sorted(by: AgentRow.sidebarOrder)
      if let cur = selected, ordered.contains(where: { $0.id == cur }) { return }
      if let first = ordered.first { selected = first.id }
    }
  }

  func removeFromRoster(_ id: String) {
    AgentStore.remove(id: id)
    Task { await refresh() }
  }

  /// 从左侧会话列表移除一条离线已登记记录（只删 members.json 登记，不删本地文件、不碰分屏）
  func removeOffline(_ row: AgentRow) {
    guard row.canRemoveFromList, let conf = row.conf else { return }
    AgentStore.remove(id: conf.id)
    data.agents.removeAll { $0.id == conf.id }
    data.presences.removeAll { $0.id == conf.id && $0.state == .off }
    rows = Collab.buildRows(data)
    if selected == row.id {
      selected = rows.first?.id
    }
    Task { await refresh() }
  }

  /// 一键清理某个工作区下全部离线（off）登记记录
  func removeOfflineMembers(in project: String) {
    let targets = rows.filter { $0.project == project && $0.canRemoveFromList }
    guard !targets.isEmpty else { return }
    for r in targets {
      if let id = r.conf?.id { AgentStore.remove(id: id) }
    }
    Task { await refresh() }
  }

  /// 切换「仅显示已配置工作区」后立即刷新列表
  func rebuildVisibleRows() {
    rows = applyPreviewDemoIfNeeded(Collab.buildRows(data))
    if let sel = selected, !rows.contains(where: { $0.id == sel }) {
      selected = rows.first?.id
    }
  }

  /// 仅在隔离截图预览模式下（设置了 HAIYIN_PREVIEW_CMD_FILE 且收到 demo=error / demo=unhooked 指令），
  /// 注入或标记演示行供浅色/暗夜双主题视觉验收，不改动任何真实文件。
  private func applyPreviewDemoIfNeeded(_ list: [AgentRow]) -> [AgentRow] {
    guard (previewDemoError || previewDemoUnhooked),
          let env = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"],
          !env.isEmpty else {
      return list
    }
    var mutated = list
    if previewDemoUnhooked && !mutated.contains(where: { $0.unrecognized && $0.state != .missing }) {
      mutated.append(AgentRow(
        id: "preview-codex-unhooked",
        conf: AgentConf(id: "codex-old-session", tool: "codex", role: "worker", label: "codex-old", path: Paths.home + "/Code/haiyin", project: "haiyin"),
        pane: ITermPane(window: 1, tab: 4, pane: 1, sessionId: "PREVIEW-UNHOOKED-PANE", tty: "/dev/ttys099", path: Paths.home + "/Code/haiyin", name: "codex"),
        tool: "codex",
        path: Paths.home + "/Code/haiyin",
        project: "haiyin",
        state: .idle,
        unrecognized: true
      ))
    }
    if previewDemoError && !mutated.contains(where: { $0.state == .error }) {
      let targetIdx = mutated.firstIndex(where: { $0.state != .missing && !$0.isBrain && !$0.unrecognized })
        ?? mutated.firstIndex(where: { $0.state != .missing && !$0.unrecognized })
        ?? mutated.indices.first
      if let idx = targetIdx {
        mutated[idx].state = .error
        mutated[idx].delivered = false
        mutated[idx].errorDetail = "额度已用完（9:45 PM 恢复）"
      } else {
        mutated.append(AgentRow(
          id: "preview-codex-error",
          tool: "codex",
          path: Paths.home + "/Code/haiyin",
          project: "haiyin",
          task: "T25",
          state: .error,
          errorDetail: "额度已用完（9:45 PM 恢复）",
          lastReply: "You've hit your usage limit. Try again at 9:45 PM."
        ))
      }
    }
    return mutated
  }

  func launchCLI(tool: String, role: AgentRole, path: String, project: String? = nil,
                 task: String? = nil,
                 label: String? = nil, account: String? = nil, model: String? = nil, lmContext: Int? = nil, port: Int? = nil, register: Bool = false,
                 preset: LaunchPreset? = nil, extraPrompt: String? = nil, useDefaultPreset: Bool = true,
                 overrideDocs: [RuleDoc]? = nil, overrideCodexYolo: Bool? = nil) {
    let expanded = Paths.expand(path)
    let resolvedPreset = preset ?? (useDefaultPreset ? PresetStore.shared.defaultPreset(for: role, tool: tool, project: project) : nil)
    if register {
      let roleName = resolvedPreset?.name ?? (useDefaultPreset ? role.label : "自由对话")
      AgentStore.upsert(tool: tool, role: role, path: expanded, project: project, task: task, label: label ?? roleName, account: account, model: model, port: port)
    } else if let aiTool = AITool(rawValue: tool.lowercased()), aiTool != .unknown,
              (account?.isEmpty == false || model?.isEmpty == false) {
      // 自由对话也把本次选中的账号/模型写入临时待绑槽位，防止新分屏丢账号或串到同目录其他旧成员
      try? MemberStore.update { list in
        let name = MemberStore.autoName(tool: aiTool, path: expanded, existing: list)
        let proj = (project?.isEmpty == false) ? project : MemberStore.inferProjectName(path: expanded)
        var rec = MemberRecord(
          id: name,
          name: name,
          tool: aiTool,
          sessionId: nil,
          path: expanded,
          project: proj,
          role: .none,
          account: account?.isEmpty == false ? account : nil,
          model: model?.isEmpty == false ? model : nil,
          autoNamed: true
        )
        rec.updatedAt = HaiyinTime.nowISO()
        list.append(rec)
      }
    }
    let cmd = Clix.launchCommand(
      tool: tool,
      account: account,
      role: role,
      preset: resolvedPreset,
      extraPrompt: extraPrompt,
      useDefaultRulesWhenNoPreset: useDefaultPreset,
      overrideDocs: overrideDocs,
      overrideCodexYolo: overrideCodexYolo,
      directory: expanded,
      model: model, lmContext: lmContext
    )
    Clix.prepareWorkspaceTrustBeforeLaunch(tool: tool, account: account, directory: expanded)
    Terminal.run(cmd, in: expanded)
    Task {
      await refresh()
      try? await Task.sleep(for: .milliseconds(1500))
      await refresh()
    }
  }

  nonisolated static func buildRows(_ d: CollabData, config: HaiyinConfig? = nil) -> [AgentRow] {
    let confById = Dictionary(uniqueKeysWithValues: d.agents.map { ($0.id, $0) })
    let cfg = config ?? ConfigStore.shared.config
    let workspaces = cfg.workspaces
    let knownProjects = Array(Set(d.agents.map { projectName(of: $0, among: d.agents, workspaces: workspaces) }))
    let onlyConfigured = cfg.onlyShowConfiguredWorkspaces && !workspaces.isEmpty
    let configuredNames = Set(workspaces.map(\.name))
    var rows: [AgentRow] = []

    for p in d.presences {
      let conf = confById[p.id]
      let session: SessionRef? = p.sessionFile.flatMap { d.sessions[$0] }
      let matchedWorkspace = autoProject(path: p.path, known: knownProjects, onlyConfiguredWorkspaces: onlyConfigured, workspaces: workspaces)
      let project: String = {
        if onlyConfigured {
          if let m = matchedWorkspace { return m }
          if let c = conf {
            let pn = projectName(of: c, among: d.agents, workspaces: workspaces)
            if configuredNames.contains(pn) { return pn }
          }
          return ""
        }
        if let c = conf { return projectName(of: c, among: d.agents, workspaces: workspaces) }
        if let auto = matchedWorkspace { return auto }
        return ""
      }()

      // 开启「只同步已配置工作区」时，不在已配置工作区里的会话全部不展示
      if onlyConfigured && project.isEmpty { continue }

      var row = AgentRow(
        id: p.id,
        conf: conf,
        pane: p.pane,
        session: session,
        tool: p.tool == .unknown ? "shell" : p.tool.rawValue,
        path: p.path,
        project: project,
        state: AgentState.from(p.state),
        delivered: p.delivered,
        unrecognized: p.unrecognized,
        waitingDetail: p.waitingDetail,
        errorDetail: p.errorDetail,
        lastReply: p.lastReply,
        account: p.account
      )
      if let loc = WorktreeManager.resolveMainRepo(for: p.path), loc.isLinkedWorktree {
        row.worktree = loc
      }

      (row.task, row.since) = resolveTask(
        registeredTask: conf?.task ?? p.task,
        registeredTitle: conf?.label,
        paneTitle: p.pane?.name,
        isBrain: row.isBrain,
        isRegistered: conf != nil,
        agents: [p.id, p.name],
        session: session,
        worktreeTask: row.worktree?.task,
        events: d.events
      )
      rows.append(row)
    }
    return rows
  }

  /// 解析会话行要展示的任务号与开始时间（T73）：
  /// 1. 优先使用 members.json 里登记的任务号（member.task），绝不被会话文本里的其他 Txx 覆盖；
  /// 2. 未登记 member.task 时：
  ///    - 大脑只认明确派给它的 dispatch 事件，不从对话/标题/分支猜任务；
  ///    - 其他成员依次回退：最近派活事件（dispatch）→ 登记标题 → 副本文件夹/分支 → 分屏标题 → 会话提示词。
  nonisolated static func resolveTask(
    registeredTask: String?,
    registeredTitle: String?,
    paneTitle: String?,
    isBrain: Bool,
    isRegistered: Bool,
    agents: Set<String>,
    session: SessionRef?,
    worktreeTask: String?,
    events: [HaiyinEvent]
  ) -> (task: String?, since: Date?) {
    let dispatchEvent = events.last(where: { $0.kind == "dispatch" && $0.agent.map(agents.contains) == true })
    let dispatchTask: String? = {
      guard let e = dispatchEvent, let t = e.task?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
        return nil
      }
      if let cleared = session?.clearedAt, cleared > (e.date ?? .distantPast) {
        return nil
      }
      return t
    }()

    // 1. members.json 已登记任务号（member.task）：最高优先级，不被会话文本里的其他 Txx 覆盖
    if let explicit = registeredTask?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
      return (explicit, session?.started ?? dispatchEvent?.date)
    }

    // 2. 大脑收到的话里满是别人的任务编号（工人回报、站长吩咐「T11 先派」），不能拿来当它自己的任务；
    //    大脑只认 `haiyin log dispatch --agent <大脑>` 明确派给它的
    if isBrain {
      if isRegistered, let dt = dispatchTask {
        return (dt, session?.started ?? dispatchEvent?.date)
      }
      return (nil, nil)
    }

    // 3. 未登记 member.task 时的回退链
    if isRegistered, let dt = dispatchTask {
      return (dt, session?.started ?? dispatchEvent?.date)
    }
    if let title = registeredTitle, let id = TaskID.first(in: title) {
      return (id, session?.started)
    }
    if let wt = worktreeTask?.trimmingCharacters(in: .whitespacesAndNewlines), !wt.isEmpty {
      return (TaskID.first(in: wt) ?? wt, session?.started)
    }
    if let pane = paneTitle, let id = TaskID.first(in: pane) {
      return (id, session?.started)
    }
    if let prompt = session?.prompt, session?.clearedAt == nil, let id = TaskID.first(in: prompt) {
      return (id, session?.started)
    }
    return (nil, session?.started)
  }
}

// MARK: - 读写 ~/.haiyin/members.json（通过 HaiyinCore.MemberStore 统一维护）

enum AgentStore {
  static func setRole(for row: AgentRow, to role: AgentRole) {
    guard var list = try? MemberStore.loadChecked() else { return }
    let resolvedTool = AITool(rawValue: row.tool) ?? .claude

    if let idx = list.firstIndex(where: { $0.id == row.id || ($0.sessionId != nil && $0.sessionId == row.paneSessionId) }) {
      list[idx].role = role
      list[idx].autoNamed = nil   // 站长亲手设了身份，就转成正式登记，分屏关掉也保留
      list[idx].updatedAt = HaiyinTime.nowISO()
      try? MemberStore.save(list)
      return
    }

    let record = MemberRecord(
      id: uniqueID(base: resolvedTool.rawValue, existing: list),
      name: row.title,
      tool: resolvedTool,
      sessionId: row.paneSessionId,
      sessionFile: row.session?.file,
      conversationId: row.session?.id,
      path: row.path,
      project: row.project.isEmpty ? nil : row.project,
      role: role,
      account: row.account
    )
    list.append(record)
    try? MemberStore.save(list)
  }

  static func upsert(tool: String, role: AgentRole, path: String, project: String?, task: String? = nil, label: String?, account: String?, model: String? = nil, port: Int?) {
    guard var list = try? MemberStore.loadChecked() else { return }
    let aiTool = AITool(rawValue: tool) ?? .unknown
    let expanded = HaiyinPaths.expand(path)
    let cleanLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanAcc = account?.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanProj = project?.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanTask = task?.trimmingCharacters(in: .whitespacesAndNewlines)

    // 允许同一目录存在不同角色/分屏的成员：只更新尚未在线占用的同工具同目录同角色记录，否则新增
    if let idx = list.firstIndex(where: {
      HaiyinPaths.expand($0.path) == expanded && $0.tool == aiTool && $0.role == role
    }) {
      if let l = cleanLabel, !l.isEmpty { list[idx].name = l }
      list[idx].account = (cleanAcc?.isEmpty == false) ? cleanAcc : nil
      list[idx].model = model
      if let p = cleanProj, !p.isEmpty { list[idx].project = p }
      if let t = cleanTask, !t.isEmpty { list[idx].task = t }
      if let port { list[idx].port = port }
      list[idx].updatedAt = HaiyinTime.nowISO()
    } else {
      let id = uniqueID(base: tool, existing: list)
      let name = (cleanLabel?.isEmpty == false) ? cleanLabel! : role.label
      list.append(MemberRecord(
        id: id,
        name: name,
        tool: aiTool,
        path: expanded,
        project: (cleanProj?.isEmpty == false) ? cleanProj : MemberStore.inferProjectName(path: expanded),
        task: (cleanTask?.isEmpty == false) ? cleanTask : nil,
        role: role,
        account: (cleanAcc?.isEmpty == false) ? cleanAcc : nil,
        model: model,
        port: port
      ))
    }
    try? MemberStore.save(list)
  }

  static func remove(id: String) {
    guard let list = try? MemberStore.loadChecked().filter({ $0.id != id }) else { return }
    try? MemberStore.save(list)
  }

  private static func uniqueID(base: String, existing: [MemberRecord]) -> String {
    let used = Set(existing.map(\.id))
    let clean = base.isEmpty ? "agent" : base
    if !used.contains(clean) { return clean }
    var i = 2
    while used.contains("\(clean)\(i)") { i += 1 }
    return "\(clean)\(i)"
  }
}

// MARK: - 作战地图与成员信息卡共用的只读查询（T29 建，T28 复用）
// 数据只来自 members.json（rows）+ TODO.md（boards）+ events.jsonl（events），不读屏幕、不写任何文件。

extension Collab {
  /// 按成员 ID 找成员：先认 members.json 的 id / 分屏 ID，再认显示名
  func member(_ id: String) -> AgentRow? {
    rows.first { $0.id == id } ?? rows.first { $0.conf?.id == id } ?? rows.first { $0.title == id }
  }

  /// 这条事件是不是这个成员的（事件里的 agent 可能写成员 ID，也可能写显示名）
  func event(_ e: HaiyinEvent, belongsTo r: AgentRow) -> Bool {
    guard let a = e.agent, !a.isEmpty else { return false }
    return a == r.id || a == r.conf?.id || a == r.title
  }

  /// 成员的全部事件（旧在前）
  func events(of r: AgentRow) -> [HaiyinEvent] {
    data.events.filter { event($0, belongsTo: r) }
  }

  /// 某条任务的全部事件（T55b 归到 T55，旧在前）
  func taskEvents(_ id: String, project: String) -> [HaiyinEvent] {
    data.events.filter { $0.task.map(TaskID.base) == id && ($0.project == nil || $0.project == project) }
  }

  /// 负责这条任务的成员：手上正做它的在线成员优先，其次看最近一次派活事件派给了谁
  func worker(forTask id: String, project: String) -> AgentRow? {
    let cands = rows.filter { $0.project == project && $0.role == .worker && $0.task.map(TaskID.base) == id }
    if let online = cands.first(where: { $0.state != .missing }) { return online }
    for event in taskEvents(id, project: project).reversed() where event.kind == "dispatch" {
      if let agent = event.agent, let row = member(agent), row.role == .worker { return row }
    }
    return cands.first
  }

  /// 任务的开工时间（第一次派活）与合并时间（最后一次合并）
  func taskSpan(_ id: String, project: String) -> (start: Date?, merged: Date?) {
    let evs = taskEvents(id, project: project)
    return (evs.first { $0.kind == "dispatch" }?.date, data.merges[project, id])
  }

  /// 成员做过的任务编号（最近的在前、去重）
  func tasksHandled(by r: AgentRow) -> [String] {
    var out: [String] = []
    for e in events(of: r).reversed() {
      guard let t = e.task, !t.isEmpty else { continue }
      let id = TaskID.base(t)
      if !out.contains(id) { out.append(id) }
    }
    if let cur = r.task.map(TaskID.base), !out.contains(cur) { out.insert(cur, at: 0) }
    return out
  }

  /// 当天某项目的协作事件（events.jsonl 的派活 / 合并…… + 群聊里发给大脑的汇报），同一人同一任务同类事件 90 秒内只留一条
  func todayEvents(project: String) -> [HaiyinEvent] {
    let cal = Calendar.current
    var out: [HaiyinEvent] = []
    let merged = (data.events + data.reports).sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    for e in merged {
      guard let d = e.date, cal.isDateInToday(d) else { continue }
      guard e.project == nil || e.project == project else { continue }
      if let prev = out.last(where: { $0.kind == e.kind && $0.agent == e.agent && $0.task == e.task }),
         let pd = prev.date, d.timeIntervalSince(pd) < 90 {
        continue
      }
      out.append(e)
    }
    return out
  }
}

/// 时长的大白话写法：「12 分」「1 小时 5 分」「2 天 3 小时」
func spanText(_ seconds: TimeInterval) -> String {
  let s = max(0, Int(seconds))
  if s < 60 { return "不到 1 分" }
  if s < 3600 { return "\(s / 60) 分" }
  if s < 86400 { return "\(s / 3600) 小时 \(s % 3600 / 60) 分" }
  return "\(s / 86400) 天 \(s % 86400 / 3600) 小时"
}
