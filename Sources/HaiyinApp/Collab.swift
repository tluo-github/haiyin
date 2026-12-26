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
  /// 预计算的大脑标记（由 buildRows 一次查表填好，避免排序与重绘时反复查库）
  var roleIsBrain: Bool? = nil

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

  /// 预计算排序键的一次性左栏排序（Schwartzian 变换，比较闭包零查库、零拷贝 AgentRow）
  static func sortedForSidebar(_ rows: [AgentRow], roles: [RoleRecord]? = nil) -> [AgentRow] {
    guard rows.count > 1 else { return rows }
    let needsRoles = rows.contains { $0.state != .missing && $0.roleIsBrain == nil && $0.role != .brain && $0.role != .none }
    let resolvedRoles: [RoleRecord]? = roles ?? (needsRoles ? RoleStore.list() : nil)
    struct Key {
      var index: Int
      var online: Bool
      var isBrain: Bool
      var sortKey: Date
      var id: String
    }
    var keys: [Key] = []
    keys.reserveCapacity(rows.count)
    for (i, r) in rows.enumerated() {
      let online = r.state != .missing
      let brain: Bool
      if !online {
        brain = false
      } else if let cached = r.roleIsBrain {
        brain = cached
      } else if r.role == .brain {
        brain = true
      } else if r.role == .none {
        brain = false
      } else {
        brain = RoleStore.isBrain(r.role, roles: resolvedRoles)
      }
      keys.append(Key(index: i, online: online, isBrain: brain, sortKey: r.sortKey, id: r.id))
    }
    keys.sort { a, b in
      if a.online != b.online { return a.online }
      if a.online, a.isBrain != b.isBrain { return a.isBrain }
      if a.sortKey != b.sortKey { return a.sortKey > b.sortKey }
      return a.id < b.id
    }
    return keys.map { rows[$0.index] }
  }

  var paneSessionId: String? { pane?.sessionId }
  /// 是否为后台 PTY 托管会话（`pty-` 前缀）
  var isHostedPty: Bool { paneSessionId.map(PtyHostProtocol.isPtySessionId) ?? false }
  /// 仅离线且已登记成员允许在左栏右键「从列表移除」（在线会话由关闭分屏/标签结束）
  var canRemoveFromList: Bool { state == .missing && conf != nil }

  var role: AgentRole {
    if let r = conf?.role, !r.isEmpty { return AgentRole(rawValue: r) ?? .none }
    return (tool == "claude" && conf != nil) ? .brain : .worker
  }

  var isBrain: Bool {
    let r = role
    if r == .brain { return true }
    if r == .none { return false }
    if let cached = roleIsBrain { return cached }
    return RoleStore.isBrain(r)
  }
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
  static func size(_ path: String) -> UInt64 { HaiyinPaths.fileSize(of: path) }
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

/// 预规范化后的工作区索引：在 buildRows / load 开头算一次，避免每个成员循环反复排序、规范化路径和重复探测 git worktree
final class PreparedWorkspaces {
  struct Entry {
    var name: String
    var normPath: String
    var folderName: String
    var mainNorm: String
  }

  let entries: [Entry]
  let nonProjectRoots: [String]
  let home: String
  let codePrefix: String
  private var mainRepoCache: [String: RepoLocation?] = [:]
  private var autoProjectCache: [String: String?] = [:]

  init(workspaces: [HaiyinProject]) {
    let homeDir = HaiyinPaths.home
    self.home = homeDir
    self.codePrefix = NSHomeDirectory() + "/Code/"
    func fastNorm(_ raw: String) -> String {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return "" }
      let expanded: String
      if trimmed == "~" {
        expanded = homeDir
      } else if trimmed.hasPrefix("~/") {
        expanded = homeDir + "/" + String(trimmed.dropFirst(2))
      } else {
        expanded = (trimmed as NSString).expandingTildeInPath
      }
      let std = (expanded as NSString).standardizingPath
      if std.count > 1, std.hasSuffix("/") { return String(std.dropLast()) }
      return std
    }
    let docsDir = HaiyinPaths.documentsDir
    self.nonProjectRoots = [
      HaiyinPaths.configDir,
      HaiyinPaths.groupsDir,
      docsDir + "/海印助手",
      docsDir + "/global",
    ].map { ($0 as NSString).standardizingPath }

    self.entries = workspaces.compactMap { ws -> Entry? in
      let np = fastNorm(ws.path)
      guard !np.isEmpty else { return nil }
      let folder = URL(fileURLWithPath: np).lastPathComponent
      let mainNorm = WorktreeManager.normalize(np)
      return Entry(name: ws.name, normPath: np, folderName: folder, mainNorm: mainNorm)
    }.sorted { $0.normPath.count > $1.normPath.count }
  }

  func normalizePath(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let expanded: String
    if trimmed == "~" {
      expanded = home
    } else if trimmed.hasPrefix("~/") {
      expanded = home + "/" + String(trimmed.dropFirst(2))
    } else {
      expanded = (trimmed as NSString).expandingTildeInPath
    }
    let std = (expanded as NSString).standardizingPath
    if std.count > 1, std.hasSuffix("/") { return String(std.dropLast()) }
    return std
  }

  private static let worktreeCacheLock = NSLock()
  nonisolated(unsafe) private static var worktreeCache: [String: (expires: TimeInterval, loc: RepoLocation?)] = [:]

  func resolveMainRepo(for normOrRaw: String) -> RepoLocation? {
    if let hit = mainRepoCache[normOrRaw] { return hit }
    let now = ProcessInfo.processInfo.systemUptime
    Self.worktreeCacheLock.lock()
    if let entry = Self.worktreeCache[normOrRaw], entry.expires > now {
      let cached = entry.loc
      Self.worktreeCacheLock.unlock()
      mainRepoCache[normOrRaw] = cached
      return cached
    }
    Self.worktreeCacheLock.unlock()

    let resolved = WorktreeManager.resolveMainRepo(for: normOrRaw)
    mainRepoCache[normOrRaw] = resolved
    Self.worktreeCacheLock.lock()
    if Self.worktreeCache.count > 1024 {
      Self.worktreeCache.removeAll(keepingCapacity: true)
    }
    Self.worktreeCache[normOrRaw] = (now + 60, resolved)
    Self.worktreeCacheLock.unlock()
    return resolved
  }

  func autoProject(path: String, knownDesc: [String], onlyConfiguredWorkspaces: Bool) -> String? {
    let norm = normalizePath(path)
    guard !norm.isEmpty else { return nil }
    let cacheKey = (onlyConfiguredWorkspaces ? "1|" : "0|") + norm
    if knownDesc.isEmpty, let cached = autoProjectCache[cacheKey] {
      return cached
    }
    let result: String? = {
      let curFolder = URL(fileURLWithPath: norm).lastPathComponent
      for ws in entries {
        guard !ws.normPath.isEmpty else { continue }
        if ws.normPath == "/" ? norm.hasPrefix("/") : (norm == ws.normPath || norm.hasPrefix(ws.normPath + "/")) {
          return ws.name
        }
        if !ws.folderName.isEmpty && curFolder.hasPrefix(ws.folderName + "-") {
          return ws.name
        }
      }
      if let loc = resolveMainRepo(for: norm), loc.isLinkedWorktree {
        let mainNorm = WorktreeManager.normalize(loc.mainRoot)
        if !mainNorm.isEmpty, let ws = entries.first(where: { !$0.mainNorm.isEmpty && $0.mainNorm == mainNorm }) {
          return ws.name
        }
        if !onlyConfiguredWorkspaces { return loc.project }
      }
      guard !onlyConfiguredWorkspaces else { return nil }
      guard norm.hasPrefix(codePrefix),
            let name = norm.dropFirst(codePrefix.count).split(separator: "/").first.map(String.init) else { return nil }
      if let k = knownDesc.first(where: { name == $0 || name.hasPrefix($0 + "-") }) { return k }
      return name
    }()
    if knownDesc.isEmpty {
      autoProjectCache[cacheKey] = result
    }
    return result
  }

  func projectName(of conf: AgentConf, among all: [AgentConf]) -> String {
    let normPath = normalizePath(conf.path)
    if nonProjectRoots.contains(where: { normPath == $0 || normPath.hasPrefix($0 + "/") }) {
      return ""
    }
    if let ws = autoProject(path: conf.path, knownDesc: [], onlyConfiguredWorkspaces: true) {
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
}

func projectName(of conf: AgentConf, among all: [AgentConf], workspaces: [HaiyinProject]? = nil) -> String {
  let prepared = PreparedWorkspaces(workspaces: workspaces ?? ConfigStore.shared.config.workspaces)
  return prepared.projectName(of: conf, among: all)
}

/// 按已配置工作区自动归组（任意本地文件夹，不再写死 ~/Code/）；
/// 当 onlyConfiguredWorkspaces 为 true 时，只匹配 config.json 里已添加的工作区（及其副本目录），不再自动抓取 ~/Code/ 下的其他目录。
func autoProject(path: String, known: [String], onlyConfiguredWorkspaces: Bool = false, workspaces: [HaiyinProject]? = nil) -> String? {
  let prepared = PreparedWorkspaces(workspaces: workspaces ?? ConfigStore.shared.config.workspaces)
  let knownDesc = known.sorted { $0.count > $1.count }
  return prepared.autoProject(path: path, knownDesc: knownDesc, onlyConfiguredWorkspaces: onlyConfiguredWorkspaces)
}

func projectRoot(
  _ project: String,
  among all: [AgentConf],
  workspaces: [HaiyinProject]? = nil,
  prepared: PreparedWorkspaces? = nil
) -> String? {
  if let c = all.first(where: { URL(fileURLWithPath: $0.path).lastPathComponent == project }) { return c.path }
  let ws = prepared ?? PreparedWorkspaces(workspaces: workspaces ?? ConfigStore.shared.config.workspaces)
  for c in all where ws.projectName(of: c, among: all) == project {
    let p = URL(fileURLWithPath: c.path).deletingLastPathComponent().appendingPathComponent(project).path
    if FileManager.default.fileExists(atPath: p) { return p }
  }
  return nil
}

// MARK: - 读取（后台，全部走 HaiyinCore）

/// 在截取最近的事件之前记下合并时间。不同项目、T28 和 T28c 各算各的。
struct MergeTimes: Equatable {
  private var dates: [String: [String: Date]] = [:]

  mutating func record(_ event: HaiyinEvent) {
    guard event.kind == "merge", let project = event.project, let task = event.task,
          let date = event.date else { return }
    dates[project, default: [:]][task] = date
  }

  subscript(project: String, task: String) -> Date? { dates[project]?[task] }
}

struct CollabData: Equatable {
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
  struct StepScanCacheEntry: Equatable {
    /// 最后一次完整确认（快扫命中或深扫完成）对应的文件修改时间；节流跳过时不推进此时间
    var confirmedMod: Date?
    /// 最近一次已知的步骤清单（节流等待期间继续展示，避免每 5 秒刷成空）
    var plan: AgentStepPlan?
  }

  /// 在线会话步骤扫描策略（纯函数，便于单测）：
  /// - 首次：深扫并记录 confirmedMod 与 lastDeepScanAt；
  /// - 已有增量状态（preferIncremental == true，当前仅 Claude）：直接走增量（deepScan 内部只读新增完整行），立即更新并推进 confirmedMod，不再等 30 秒；
  /// - 其余非首次（agy / Codex 或尚未建立增量状态）：先尾部快扫（deepScan: false），命中则立即推进 confirmedMod；
  /// - 快扫未命中：满 deepScanInterval（默认 30s）才补深扫并推进 confirmedMod；
  ///   未满间隔时沿用旧步骤展示，但**不**推进 confirmedMod，让后续轮询在满间隔后补一次深扫。
  static func resolveStepScan(
    currentMod: Date?,
    cached: StepScanCacheEntry?,
    lastDeepScanAt: TimeInterval?,
    now: TimeInterval,
    deepScanInterval: TimeInterval = 30,
    preferIncremental: Bool = false,
    fastScan: () -> AgentStepPlan?,
    deepScan: () -> AgentStepPlan?
  ) -> (entry: StepScanCacheEntry, lastDeepScanAt: TimeInterval?) {
    if let cached, cached.confirmedMod == currentMod {
      return (cached, lastDeepScanAt)
    }
    if preferIncremental {
      let plan = deepScan()
      return (StepScanCacheEntry(confirmedMod: currentMod, plan: plan), lastDeepScanAt ?? now)
    }
    guard let lastDeep = lastDeepScanAt else {
      let plan = deepScan()
      return (StepScanCacheEntry(confirmedMod: currentMod, plan: plan), now)
    }
    if let fast = fastScan() {
      return (StepScanCacheEntry(confirmedMod: currentMod, plan: fast), lastDeep)
    }
    if now - lastDeep >= deepScanInterval {
      let plan = deepScan()
      return (StepScanCacheEntry(confirmedMod: currentMod, plan: plan), now)
    }
    // 节流期内沿用旧步骤，保持旧 confirmedMod 不变，待满间隔后自动补深扫
    return (StepScanCacheEntry(confirmedMod: cached?.confirmedMod, plan: cached?.plan), lastDeep)
  }

  private var statsCache: [String: (Date?, SessionStats)] = [:]
  private var stepsCache: [String: StepScanCacheEntry] = [:]
  /// 每个在线会话上次执行深扫（deepScan: true）的 uptime，避免大文件频繁追加时每 5 秒全量深扫
  private var stepsDeepScanAt: [String: TimeInterval] = [:]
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
      if let cached = stepsCache[file] {
        // 节流等待深扫期间继续沿用最近一次已知步骤，不闪空
        ref.steps = cached.plan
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
    let preparedWorkspaces = PreparedWorkspaces(workspaces: configuredWorkspaces)
    let workspaceNames = Set(configuredWorkspaces.map(\.name))
    let onlinePresenceIds = Set(d.presences.lazy.filter { $0.state != .off }.map(\.id))
    let agentProjects = Dictionary(uniqueKeysWithValues: d.agents.map { ($0.id, preparedWorkspaces.projectName(of: $0, among: d.agents)) })
    let projectsWithOnlineAgents = Set(d.agents.compactMap { onlinePresenceIds.contains($0.id) ? agentProjects[$0.id] : nil })
    for a in d.agents {
      let p = agentProjects[a.id] ?? ""
      guard !p.isEmpty, HaiyinPaths.isUsableProjectName(p), !seenProjects.contains(p) else { continue }
      guard workspaceNames.contains(p) || projectsWithOnlineAgents.contains(p) else { continue }
      if let root = projectRoot(p, among: d.agents, workspaces: configuredWorkspaces, prepared: preparedWorkspaces) {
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
      let hasSteps = stepsCache[file]?.confirmedMod == mod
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
      let hasIncremental = SessionStepParser.hasIncrementalState(tool: p.tool, file: file)
      let stepResult = Self.resolveStepScan(
        currentMod: mod,
        cached: stepsCache[file],
        lastDeepScanAt: stepsDeepScanAt[file],
        now: ProcessInfo.processInfo.systemUptime,
        preferIncremental: hasIncremental,
        fastScan: { SessionStepParser.plan(tool: p.tool, file: file, deepScan: false) },
        deepScan: { SessionStepParser.plan(tool: p.tool, file: file, deepScan: true) }
      )
      stepsCache[file] = stepResult.entry
      if let updatedDeep = stepResult.lastDeepScanAt {
        stepsDeepScanAt[file] = updatedDeep
      }
      updated[file] = EnrichedSession(modified: mod, stats: computedStats, steps: stepResult.entry.plan)
    }
    return updated
  }

  /// 读群聊与旧私聊里发给大脑（@、to、inbox 里有大脑）的消息，转成「汇报」事件；只保留今天的
  private func loadReports(agents: [AgentConf], workspaces: [HaiyinProject]) -> [HaiyinEvent] {
    var brainProject: [String: String] = [:]   // 大脑 ID 或名字 → 所属项目
    var senderTask: [String: String] = [:]     // 成员 ID 或名字 → members.json 登记的任务号
    let preparedWorkspaces = PreparedWorkspaces(workspaces: workspaces)
    for a in agents {
      if a.role == AgentRole.brain.rawValue {
        let p = preparedWorkspaces.projectName(of: a, among: agents)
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

/// 在线会话关闭策略（纯逻辑，便于单测）：
/// - 离线（paneSessionId == nil）不可关闭；
/// - 大脑 / working / waiting / 未接入 hooks 弹确认框；
/// - 其余在线态（done / idle / error 且非大脑、已接入）直接关闭，零弹窗。
struct SessionClosePolicy {
  /// 仅存在在线 iTerm 分屏时允许执行「关闭会话（关终端）」
  static func canClose(_ row: AgentRow) -> Bool {
    guard let sid = row.paneSessionId, !sid.isEmpty else { return false }
    return true
  }

  /// 返回 nil 表示可直接关闭（或离线不可关，调用方先以 canClose 判断）；
  /// 返回非空元组表示需先弹确认框，用户确认后再以 force: true 关闭。
  static func confirmation(for row: AgentRow) -> (title: String, message: String)? {
    guard canClose(row) else { return nil }
    let name = row.title
    if row.isBrain {
      return (
        title: "关闭调度大脑「\(name)」？",
        message: "这是调度大脑分屏，确认关闭后将结束该终端分屏并保留历史记录。"
      )
    }
    if row.state == .working {
      return (
        title: "强制关闭「\(name)」？",
        message: "该会话正在运行，强制关闭会中断当前任务，终端分屏将关闭并保留历史记录。"
      )
    }
    if row.state == .waiting {
      return (
        title: "关闭等待中的「\(name)」？",
        message: "该会话正在等待回复或批准，确认关闭该终端分屏并保留历史记录？"
      )
    }
    if row.unrecognized {
      return (
        title: "关闭未接入会话「\(name)」？",
        message: "该会话尚未接入 hooks，无法确认是否仍在运行，确认关闭该终端分屏并保留历史记录？"
      )
    }
    return nil
  }
}

/// 待确认关闭的在线会话弹窗负载
struct PendingSessionClose: Identifiable {
  let row: AgentRow
  let title: String
  let message: String
  var id: String { row.paneSessionId ?? row.id }
}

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
  /// 递增时通知左栏在处于 `.waiting` / `.error` 战时筛选时自动退回 `.all`（新建会话跳转用）
  var sidebarFilterResetNonce: Int = 0
  let inspectorEvents = MQInspectorModel()
  var data = CollabData()
  var rows: [AgentRow] = []
  /// 按左栏规则预排好的会话行（仅在 rows 真正变化时重排一次，左栏直接读）
  private(set) var sortedRows: [AgentRow] = []
  /// rows 实质变化版本号（全字段）
  private(set) var rowsRevision: Int = 0
  /// 群聊关心的会话字段变化版本号（忽略 stats/steps/modified 等只影响单会话页的高频变动，避免群聊白白重建）
  private(set) var chatRowsRevision: Int = 0
  /// boards 实质变化版本号
  private(set) var boardsRevision: Int = 0
  @ObservationIgnored private var lastChatRowsSnapshot: [ChatRowSignature] = []

  private struct ChatRowSignature: Equatable {
    var id: String
    var title: String
    var tool: String
    var project: String
    var state: AgentState
    var errorDetail: String?
    var waitingDetail: String?
    var paneSessionId: String?
    var confRole: String?
    var task: String?
    var roleIsBrain: Bool?
  }
  /// O(1) 行下标索引（仅随 rows 变化重建，不触发多余重绘）
  @ObservationIgnored private(set) var rowIndexById: [String: Int] = [:]
  @ObservationIgnored private(set) var rowIndexByTitle: [String: Int] = [:]
  @ObservationIgnored private(set) var rowIndexByLowerKey: [String: Int] = [:]
  var clixProfiles: [String: [Clix.Profile]] = [:]
  /// 本地磁盘缓存的额度摘要（纯读缓存，零网络、零钥匙串，供卡片和新建会话显示）
  var cachedUsage: [AccountTool: ToolUsageReport] = [:]
  var lastRefresh: Date?
  var refreshing = false
  /// 正在关闭中的在线分屏 ID（用于显示迷你转圈、防止重复点击）
  var closingSessionIds: Set<String> = []
  /// 待用户确认关闭的在线会话（由三处 UI 入口统一触发）
  var pendingSessionClose: PendingSessionClose?
  /// 关闭在线会话失败时的错误提示（由弹窗展示）
  var closeSessionError: String?
  /// 仅用于隔离截图预览（需同时存在 HAIYIN_PREVIEW_CMD_FILE 环境变量），日常运行恒为 false
  var previewDemoError = false
  var previewDemoUnhooked = false
  var previewDemoQuestionFile: String? = nil

  @ObservationIgnored private let loader = CollabLoader()
  @ObservationIgnored private var enrichTask: Task<Void, Never>?
  @ObservationIgnored private var isRefreshing = false

  /// 统一更新 rows：值完全没变时不触发 @Observable 通知，避免无谓整页重绘
  private func applyRowsIfChanged(_ next: [AgentRow], roles: [RoleRecord]? = nil) {
    guard rows != next else { return }
    rows = next
    sortedRows = AgentRow.sortedForSidebar(next, roles: roles)
    var byId: [String: Int] = [:]
    var byTitle: [String: Int] = [:]
    var byLower: [String: Int] = [:]
    byId.reserveCapacity(next.count)
    byTitle.reserveCapacity(next.count)
    byLower.reserveCapacity(next.count * 2)
    for (i, r) in next.enumerated() {
      if byId[r.id] == nil { byId[r.id] = i }
      if byTitle[r.title] == nil { byTitle[r.title] = i }
      let lt = r.title.lowercased()
      let li = r.id.lowercased()
      if byLower[lt] == nil { byLower[lt] = i }
      if byLower[li] == nil { byLower[li] = i }
    }
    rowIndexById = byId
    rowIndexByTitle = byTitle
    rowIndexByLowerKey = byLower
    rowsRevision += 1
    let chatSig = next.map {
      ChatRowSignature(
        id: $0.id,
        title: $0.title,
        tool: $0.tool,
        project: $0.project,
        state: $0.state,
        errorDetail: $0.errorDetail,
        waitingDetail: $0.waitingDetail,
        paneSessionId: $0.paneSessionId,
        confRole: $0.conf?.role,
        task: $0.task,
        roleIsBrain: $0.roleIsBrain
      )
    }
    if chatSig != lastChatRowsSnapshot {
      lastChatRowsSnapshot = chatSig
      chatRowsRevision += 1
    }
    SessionNotifier.shared.observe(rows: next)
  }

  /// 统一更新 data：无实质变化时不触发 @Observable 通知
  private func applyDataIfChanged(_ next: CollabData) -> Bool {
    guard data != next else { return false }
    let boardsChanged = data.boards != next.boards
    data = next
    if boardsChanged { boardsRevision += 1 }
    return true
  }

  private static func usageReportsEqual(_ a: [AccountTool: ToolUsageReport], _ b: [AccountTool: ToolUsageReport]) -> Bool {
    guard a.count == b.count else { return false }
    for (tool, ra) in a {
      guard let rb = b[tool],
            ra.generatedAt == rb.generatedAt,
            ra.keychainProfile == rb.keychainProfile,
            ra.accounts.count == rb.accounts.count else { return false }
    }
    return true
  }

  /// 只在协作页开着、窗口看得见的时候轮询
  func loop() async {
    var first = true
    while !Task.isCancelled {
      if first || Collab.hasVisibleMainWindow() { await refresh(silent: !first) }
      first = false
      try? await Task.sleep(for: .seconds(5))
    }
  }

  func refresh(silent: Bool = false) async {
    guard !isRefreshing else { return }
    isRefreshing = true
    let showSpinner = !silent || lastRefresh == nil
    if showSpinner && !refreshing { refreshing = true }
    defer {
      isRefreshing = false
      if refreshing { refreshing = false }
    }
    let cfg = ConfigStore.shared.config

    // 冷启动首帧：先零 AppleScript、零大文件扫描地把工作区与成员画出来（几十毫秒内出屏）
    if lastRefresh == nil && rows.isEmpty {
      let quickData = await loader.loadQuick(config: cfg)
      if !quickData.presences.isEmpty {
        let (quickRows, quickRoles) = await Task.detached(priority: .userInitiated) {
          let roles = RoleStore.list()
          return (Collab.buildRows(quickData, config: cfg, roles: roles), roles)
        }.value
        if rows.isEmpty {
          _ = applyDataIfChanged(quickData)
          applyRowsIfChanged(applyPreviewDemoIfNeeded(quickRows), roles: quickRoles)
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
    let (builtRows, roles) = await Task.detached(priority: .userInitiated) {
      let roles = RoleStore.list()
      return (Collab.buildRows(d, config: cfg, roles: roles), roles)
    }.value
    let dataChanged = applyDataIfChanged(d)
    if clixProfiles != profiles { clixProfiles = profiles }
    if !Self.usageReportsEqual(cachedUsage, usage) { cachedUsage = usage }
    let prevRevision = rowsRevision
    applyRowsIfChanged(applyPreviewDemoIfNeeded(builtRows), roles: roles)
    if previewDemoError,
       let errRow = rows.first(where: { $0.state == .error }),
       rows.first(where: { $0.id == selected })?.state != .error {
      selected = errRow.id
    }
    if previewDemoQuestionFile != nil,
       rows.contains(where: { $0.id == "preview-agy-question" }),
       selected != "preview-agy-question" {
      selected = "preview-agy-question"
    }
    let now = Date()
    let minuteChanged: Bool = {
      guard let prev = lastRefresh else { return true }
      return Int(prev.timeIntervalSince1970 / 60) != Int(now.timeIntervalSince1970 / 60)
    }()
    if dataChanged || rowsRevision != prevRevision || minuteChanged {
      lastRefresh = now
    }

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
        if ref.stats != info.stats || ref.steps != info.steps {
          ref.stats = info.stats
          ref.steps = info.steps
          updated.sessions[file] = ref
          changed = true
        }
      }
      guard changed else { return }
      let snapshot = updated
      let (rebuilt, roles) = await Task.detached(priority: .utility) {
        let roles = RoleStore.list()
        return (Collab.buildRows(snapshot, config: cfg, roles: roles), roles)
      }.value
      guard !Task.isCancelled else { return }
      _ = self.applyDataIfChanged(updated)
      self.applyRowsIfChanged(self.applyPreviewDemoIfNeeded(rebuilt), roles: roles)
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

  /// 判定单个窗口是否为当前实际可见的主窗口（纯函数，便于单测）
  nonisolated static func isMainWindowVisible(
    isVisible: Bool,
    isMiniaturized: Bool,
    isOccludedVisible: Bool,
    isTitled: Bool,
    width: CGFloat
  ) -> Bool {
    isVisible && !isMiniaturized && isOccludedVisible && isTitled && width >= 600
  }

  /// 是否存在当前实际可见的主窗口（未隐藏、未最小化、未被完全遮挡/位于当前桌面 Space、带标题栏且宽度 >= 600）。
  /// 前台轮询、后台补刷与通知前台判定共用此口径，避免遮挡/跨桌面死区。
  @MainActor static func hasVisibleMainWindow() -> Bool {
    (NSApp?.windows ?? []).contains {
      isMainWindowVisible(
        isVisible: $0.isVisible,
        isMiniaturized: $0.isMiniaturized,
        isOccludedVisible: $0.occlusionState.contains(.visible),
        isTitled: $0.styleMask.contains(.titled),
        width: $0.frame.width
      )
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
      let ordered = sortedRows.filter { $0.project == p }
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
    let roles = RoleStore.list()
    applyRowsIfChanged(Collab.buildRows(data, roles: roles), roles: roles)
    if selected == row.id {
      selected = rows.first?.id
    }
    Task { await refresh() }
  }

  /// 是否正在关闭指定在线会话
  func isClosingSession(_ row: AgentRow) -> Bool {
    guard let sid = row.paneSessionId, !sid.isEmpty else { return false }
    return closingSessionIds.contains(sid)
  }

  /// 三处 UI 入口共用的关闭触发逻辑：先查策略，需确认则弹框，免确认则直接关闭
  func requestCloseOnlineSession(_ row: AgentRow) {
    guard SessionClosePolicy.canClose(row), !isClosingSession(row) else { return }
    if let confirm = SessionClosePolicy.confirmation(for: row) {
      pendingSessionClose = PendingSessionClose(
        row: row,
        title: confirm.title,
        message: confirm.message
      )
    } else {
      Task { await performCloseOnlineSession(row, force: false) }
    }
  }

  /// 确认弹窗点击「确认关闭」后以 force: true 执行关闭
  func confirmPendingSessionClose() {
    guard let pending = pendingSessionClose else { return }
    pendingSessionClose = nil
    Task { await performCloseOnlineSession(pending.row, force: true) }
  }

  private func performCloseOnlineSession(_ row: AgentRow, force: Bool) async {
    if let err = await closeOnlineSession(row, force: force) {
      closeSessionError = err
    }
  }

  /// 异步关闭在线会话（优雅结束进程并关闭 iTerm 分屏；forget 固定 false 以保留离线历史）。
  /// 失败时返回中文错误信息，成功返回 nil。
  func closeOnlineSession(_ row: AgentRow, force: Bool) async -> String? {
    guard let sessionId = row.paneSessionId, !sessionId.isEmpty else {
      return "该会话已离线，无需关闭分屏"
    }
    guard !closingSessionIds.contains(sessionId) else { return nil }
    closingSessionIds.insert(sessionId)
    defer { closingSessionIds.remove(sessionId) }

    let wasSelected = (selected == row.id)
    let closedSessionFile = row.session?.file

    let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
      do {
        _ = try TabManager.close(sessionId, force: force, forget: false, allowBrain: force, allowOwnPane: true)
        return .success(())
      } catch {
        return .failure(error)
      }
    }.value

    switch result {
    case .success:
      while isRefreshing {
        try? await Task.sleep(for: .milliseconds(80))
      }
      await refresh()
      // 若当前正查看这个会话且刷新后 ID 变更为离线历史行，平滑切过去维持查看离线历史
      if wasSelected,
         !rows.contains(where: { $0.id == row.id }),
         let file = closedSessionFile,
         let offlineMatch = rows.first(where: { $0.session?.file == file }) {
        selected = offlineMatch.id
      }
      return nil
    case .failure(let error):
      Task { await refresh() }
      return error.localizedDescription
    }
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
    let roles = RoleStore.list()
    applyRowsIfChanged(applyPreviewDemoIfNeeded(Collab.buildRows(data, roles: roles)), roles: roles)
    if let sel = selected, !rows.contains(where: { $0.id == sel }) {
      selected = rows.first?.id
    }
  }

  /// 仅在隔离截图预览模式下（设置了 HAIYIN_PREVIEW_CMD_FILE 且收到 demo=error / demo=unhooked 指令），
  /// 注入或标记演示行供浅色/暗夜双主题视觉验收，不改动任何真实文件。
  private func applyPreviewDemoIfNeeded(_ list: [AgentRow]) -> [AgentRow] {
    guard (previewDemoError || previewDemoUnhooked || previewDemoQuestionFile != nil),
          let env = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"],
          !env.isEmpty else {
      return list
    }
    var mutated = list
    if let qFile = previewDemoQuestionFile, !qFile.isEmpty,
       !mutated.contains(where: { $0.id == "preview-agy-question" }) {
      mutated.insert(AgentRow(
        id: "preview-agy-question",
        conf: AgentConf(id: "agy-t211", tool: "agy", role: "worker", label: "agy-t211", path: "/tmp/haiyin-demo", project: "haiyin"),
        pane: ITermPane(window: 1, tab: 2, pane: 1, sessionId: "PREVIEW-QUESTION-PANE", tty: "/dev/ttys098", path: "/tmp/haiyin-demo", name: "agy"),
        session: SessionRef(tool: "agy", id: "preview-question", file: qFile),
        tool: "agy",
        path: "/tmp/haiyin-demo",
        project: "haiyin",
        task: "T211",
        state: .waiting,
        waitingDetail: "新版本默认主题策略怎么定？"
      ), at: 0)
    }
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

  /// 解析刚开启会话在 `rows` 中对应的行 ID：优先按 `paneSessionId` 精确匹配，未命中时回退到 `boundMemberId`。
  nonisolated static func resolveLaunchedRowId(
    paneSessionId: String,
    boundMemberId: String?,
    in rows: [AgentRow]
  ) -> String? {
    if !paneSessionId.isEmpty, let row = rows.first(where: { $0.paneSessionId == paneSessionId }) {
      return row.id
    }
    if let boundMemberId, !boundMemberId.isEmpty {
      return boundMemberId
    }
    return nil
  }

  /// 二次刷新后判定是否应同步更新 `selected`（自由对话由临时 `pane-xxxx` 升级为正式 ID 或首次未命中，且用户尚未手动切走）。
  nonisolated static func shouldSyncSelectedAfterSecondaryRefresh(
    currentSelected: String?,
    initialSelected: String?,
    resolvedId: String?
  ) -> Bool {
    guard let resolvedId, !resolvedId.isEmpty else { return false }
    guard resolvedId != currentSelected else { return false }
    return currentSelected == nil || currentSelected == initialSelected
  }

  private func expandWorkspaceForLaunchedSession(resolvedId: String?, expectedProject: String?) {
    let matchedProject: String? = {
      if let id = resolvedId, let row = rows.first(where: { $0.id == id }), !row.project.isEmpty {
        return row.project
      }
      if let expected = expectedProject?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty {
        return expected
      }
      return nil
    }()
    if let matchedProject {
      collapsedProjects.remove(matchedProject)
    }
    if let fp = focusedProject, !fp.isEmpty, fp != matchedProject {
      focusedProject = nil
    }
  }

  /// 切回海印主窗口的「会话」单会话视图并选中刚开启的会话。
  @MainActor @discardableResult
  func focusLaunchedSession(
    paneSessionId: String,
    boundMemberId: String? = nil,
    expectedProject: String? = nil
  ) -> String? {
    Haiyin.shared.pane = .collab
    Haiyin.shared.showingNewChat = false
    Haiyin.shared.chatThread = nil
    Haiyin.shared.showingAsks = false
    view = .live
    sessionMemberCard = false

    let targetId = Self.resolveLaunchedRowId(
      paneSessionId: paneSessionId,
      boundMemberId: boundMemberId,
      in: rows
    )
    expandWorkspaceForLaunchedSession(resolvedId: targetId, expectedProject: expectedProject)
    sidebarFilterResetNonce &+= 1
    if let targetId {
      selected = targetId
    }
    Haiyin.shared.showMain()
    return targetId
  }

  /// 按通知携带的 sessionId 匹配会话行：优先 row.id，回退 paneSessionId 与 session.id
  nonisolated static func resolveNotificationRow(sessionId: String, in rows: [AgentRow]) -> AgentRow? {
    rows.first(where: { $0.id == sessionId })
      ?? rows.first(where: { $0.paneSessionId == sessionId })
      ?? rows.first(where: { $0.session?.id == sessionId })
  }

  /// 点击会话桌面通知横幅：切到「会话」单会话视图、展开所属工作区、清空筛选并前置主窗口
  @MainActor
  func focusSessionFromNotification(sessionId: String) {
    Haiyin.shared.pane = .collab
    Haiyin.shared.showingNewChat = false
    Haiyin.shared.chatThread = nil
    Haiyin.shared.showingAsks = false
    view = .live
    sessionMemberCard = false

    if let matched = Self.resolveNotificationRow(sessionId: sessionId, in: rows) {
      expandWorkspaceForLaunchedSession(resolvedId: matched.id, expectedProject: matched.project)
      sidebarFilterResetNonce &+= 1
      selected = matched.id
    } else {
      sidebarFilterResetNonce &+= 1
    }
    Haiyin.shared.showMain()
  }

  /// 二次刷新后，若用户未手动切走且会话行 ID 已就绪或升级，同步更新 `selected` 并展开所属工作区；
  /// 返回二次刷新后解析出的行 ID（供调用方迁移启动中开场气泡）。
  @MainActor @discardableResult
  func syncLaunchedSelectionIfUnchanged(
    paneSessionId: String,
    boundMemberId: String? = nil,
    expectedProject: String? = nil,
    initialSelected: String?
  ) -> String? {
    let resolvedId = Self.resolveLaunchedRowId(
      paneSessionId: paneSessionId,
      boundMemberId: boundMemberId,
      in: rows
    )
    if Self.shouldSyncSelectedAfterSecondaryRefresh(
      currentSelected: selected,
      initialSelected: initialSelected,
      resolvedId: resolvedId
    ), let resolvedId {
      expandWorkspaceForLaunchedSession(resolvedId: resolvedId, expectedProject: expectedProject)
      selected = resolvedId
    }
    return resolvedId
  }

  func launchCLI(tool: String, role: AgentRole, path: String, project: String? = nil,
                 task: String? = nil,
                 label: String? = nil, account: String? = nil, model: String? = nil, effort: String? = nil, lmContext: Int? = nil, port: Int? = nil, register: Bool = false,
                 preset: LaunchPreset? = nil, extraPrompt: String? = nil, useDefaultPreset: Bool = true,
                 overrideDocs: [RuleDoc]? = nil, overrideCodexYolo: Bool? = nil) {
    let expanded = Paths.expand(path)
    let resolvedPreset = preset ?? (useDefaultPreset ? PresetStore.shared.defaultPreset(for: role, tool: tool, project: project) : nil)
    let roleName = resolvedPreset?.name ?? (useDefaultPreset ? role.label : "自由对话")
    let resolvedLabel = register ? (label ?? roleName) : label
    let explicitTitle: String? = {
      let raw = resolvedLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return raw.isEmpty ? nil : raw
    }()

    let plan = Clix.launchPlan(
      tool: tool,
      account: account,
      role: role,
      preset: resolvedPreset,
      extraPrompt: extraPrompt,
      useDefaultRulesWhenNoPreset: useDefaultPreset,
      overrideDocs: overrideDocs,
      overrideCodexYolo: overrideCodexYolo,
      directory: expanded,
      model: model, effort: effort, lmContext: lmContext
    )
    Clix.prepareWorkspaceTrustBeforeLaunch(tool: tool, account: account, directory: expanded)

    let normalizedTool = tool.lowercased()
    Task {
      // 拿到新后台 PTY 会话 ID 后再原子绑定成员，默认零终端窗口后台托管
      guard let sessionId = try? await Terminal.openHostedPty(plan.command, in: expanded, title: explicitTitle) else {
        return
      }
      let bound = await Task.detached(priority: .userInitiated) {
        AgentStore.bindLaunchedSession(
          sessionId: sessionId,
          tool: tool,
          role: role,
          path: expanded,
          project: project,
          task: task,
          label: resolvedLabel,
          account: account,
          model: model,
          port: port,
          register: register
        )
      }.value
      await refresh()
      let initialSelected = focusLaunchedSession(
        paneSessionId: sessionId,
        boundMemberId: bound?.id,
        expectedProject: project
      )

      let trimmedExtra = extraPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let trimmedDeferred = plan.deferredAgyPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let initialTarget = initialSelected ?? bound?.id ?? sessionId
      let openingId: UUID? = {
        guard !trimmedExtra.isEmpty || !trimmedDeferred.isEmpty else { return nil }
        let displayText = !trimmedExtra.isEmpty ? trimmedExtra : trimmedDeferred
        let matchText = !trimmedDeferred.isEmpty ? trimmedDeferred : trimmedExtra
        return PendingSendStore.shared.addOpening(
          memberId: initialTarget,
          displayText: displayText,
          matchText: matchText
        )
      }()
      let finishOpening: (_ resolvedId: String?, _ failureReason: String?) -> Void = { resolvedId, failureReason in
        let finalTarget = resolvedId ?? initialTarget
        if finalTarget != initialTarget {
          PendingSendStore.shared.migrate(from: initialTarget, to: finalTarget)
        }
        guard let openingId else { return }
        if let failureReason {
          PendingSendStore.shared.update(openingId, memberId: finalTarget, status: .failed(failureReason))
        } else {
          PendingSendStore.shared.update(openingId, memberId: finalTarget, status: .delivered)
        }
      }

      if normalizedTool == "agy" {
        let memberId = bound?.id ?? ""
        if let deferredPrompt = plan.deferredAgyPrompt, !deferredPrompt.isEmpty {
          let outcome = await Task.detached(priority: .userInitiated) {
            let res = AgyStartupDelivery.deliverOpeningTask(
              paneId: sessionId,
              memberId: memberId,
              sessionTitle: explicitTitle,
              openingTask: deferredPrompt,
              deadline: Date().addingTimeInterval(60)
            )
            if let fatal = res.fatalError,
               let record = HookStore.recordStartupError(
                 tool: .agy,
                 paneId: sessionId,
                 cwd: expanded,
                 errorDetail: fatal
               ) {
              _ = MQHookBridge.handleIngestedHook(record: record, previousState: nil)
            }
            return res
          }.value
          await refresh()
          let resolvedId = syncLaunchedSelectionIfUnchanged(
            paneSessionId: sessionId,
            boundMemberId: bound?.id,
            expectedProject: project,
            initialSelected: initialSelected
          )
          let failureReason = outcome.delivered
            ? nil
            : (Terminal.agyDeliveryFailureMessage(for: outcome) ?? "开场消息未能自动送达")
          finishOpening(resolvedId, failureReason)
          Terminal.presentAgyDeliveryFailureIfNeeded(outcome)
        } else {
          let fatalError = await Task.detached(priority: .userInitiated) { () -> String? in
            let fatal = AgyStartupDelivery.applyTitleAfterStartup(
              paneId: sessionId,
              sessionTitle: explicitTitle,
              deadline: Date().addingTimeInterval(6)
            )
            if let fatal,
               let record = HookStore.recordStartupError(
                 tool: .agy,
                 paneId: sessionId,
                 cwd: expanded,
                 errorDetail: fatal
               ) {
              _ = MQHookBridge.handleIngestedHook(record: record, previousState: nil)
            }
            return fatal
          }.value
          await refresh()
          let resolvedId = syncLaunchedSelectionIfUnchanged(
            paneSessionId: sessionId,
            boundMemberId: bound?.id,
            expectedProject: project,
            initialSelected: initialSelected
          )
          finishOpening(resolvedId, fatalError)
          if let fatalError {
            Terminal.presentAgyDeliveryFailureIfNeeded(
              AgyStartupDelivery.Outcome(delivered: false, warning: fatalError, fatalError: fatalError)
            )
          }
        }
      } else {
        try? await Task.sleep(for: .milliseconds(1500))
        await refresh()
        let resolvedId = syncLaunchedSelectionIfUnchanged(
          paneSessionId: sessionId,
          boundMemberId: bound?.id,
          expectedProject: project,
          initialSelected: initialSelected
        )
        finishOpening(resolvedId, nil)
      }
    }
  }

  /// 在后台 PTY 无窗口恢复离线可恢复会话；若附带 `initialText` / `attachments`（离线输入框直发），
  /// 待就绪后自动投递（agy 走 `AgyStartupDelivery` 读日志确认就绪，其余走 `PendingSendStore`）。
  /// 成功返回 nil，失败返回错误文案。
  @MainActor
  func resumeHostedSession(
    _ row: AgentRow,
    initialText: String? = nil,
    attachments: [String] = []
  ) async -> String? {
    guard !row.isCodexWorker else {
      return "Codex 工人会话请使用「新开会话」启动"
    }
    guard let session = row.session else {
      return "没找到这个会话的记录文件，无法恢复"
    }
    let expanded = Paths.expand(row.path)
    let acc = launchAccount(for: row)
    let resumeCmd = session.resumeCommand(account: acc, directory: expanded)
    Clix.prepareWorkspaceTrustBeforeLaunch(tool: session.tool, account: acc, directory: expanded)

    let explicitTitle: String? = {
      let t = row.title.trimmingCharacters(in: .whitespacesAndNewlines)
      return t.isEmpty ? nil : t
    }()

    let sessionId: String
    do {
      sessionId = try await Terminal.openHostedPty(
        resumeCmd,
        in: expanded,
        title: explicitTitle,
        showAlertOnFailure: false
      )
    } catch {
      return error.localizedDescription
    }

    let bound = await Task.detached(priority: .userInitiated) {
      AgentStore.bindResumedSession(
        sessionId: sessionId,
        memberId: row.conf?.id ?? row.id,
        tool: row.tool,
        path: expanded,
        project: row.project.isEmpty ? nil : row.project,
        label: explicitTitle,
        account: acc,
        sessionFile: session.file,
        conversationId: session.id
      )
    }.value

    while isRefreshing {
      try? await Task.sleep(for: .milliseconds(80))
    }
    await refresh()
    let initialSelected = focusLaunchedSession(
      paneSessionId: sessionId,
      boundMemberId: bound?.id ?? row.id,
      expectedProject: row.project.isEmpty ? nil : row.project
    )
    let resolvedMemberId = initialSelected ?? bound?.id ?? row.id

    let trimmedText = initialText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let hasInitialMessage = !trimmedText.isEmpty || !attachments.isEmpty

    if hasInitialMessage {
      let normalizedTool = row.tool.lowercased()
      if normalizedTool == "agy" {
        let composed = ComposerImages.compose(text: initialText ?? "", attachments: attachments)
        let pendingItem = PendingSend(
          memberId: resolvedMemberId,
          text: initialText ?? "",
          attachments: attachments
        )
        PendingSendStore.shared.add(pendingItem)
        let outcome = await Task.detached(priority: .userInitiated) {
          let res = AgyStartupDelivery.deliverOpeningTask(
            paneId: sessionId,
            memberId: resolvedMemberId,
            sessionTitle: explicitTitle,
            openingTask: composed,
            deadline: Date().addingTimeInterval(60)
          )
          if let fatal = res.fatalError,
             let record = HookStore.recordStartupError(
               tool: .agy,
               paneId: sessionId,
               cwd: expanded,
               errorDetail: fatal
             ) {
            _ = MQHookBridge.handleIngestedHook(record: record, previousState: nil)
          }
          return res
        }.value
        await refresh()
        syncLaunchedSelectionIfUnchanged(
          paneSessionId: sessionId,
          boundMemberId: bound?.id ?? row.id,
          expectedProject: row.project.isEmpty ? nil : row.project,
          initialSelected: initialSelected
        )
        if outcome.delivered {
          PendingSendStore.shared.update(pendingItem.id, memberId: resolvedMemberId, status: .delivered)
          return Terminal.agyDeliveryFailureMessage(for: outcome)
        } else {
          let detail = Terminal.agyDeliveryFailureMessage(for: outcome) ?? "agy 恢复后消息未能送达"
          PendingSendStore.shared.update(pendingItem.id, memberId: resolvedMemberId, status: .failed(detail))
          return detail
        }
      } else {
        try? await Task.sleep(for: .milliseconds(1200))
        while isRefreshing {
          try? await Task.sleep(for: .milliseconds(80))
        }
        await refresh()
        syncLaunchedSelectionIfUnchanged(
          paneSessionId: sessionId,
          boundMemberId: bound?.id ?? row.id,
          expectedProject: row.project.isEmpty ? nil : row.project,
          initialSelected: initialSelected
        )
        let finalTargetId = Self.resolveLaunchedRowId(
          paneSessionId: sessionId,
          boundMemberId: bound?.id ?? row.id,
          in: rows
        ) ?? resolvedMemberId
        PendingSendStore.shared.submit(
          memberId: finalTargetId,
          text: initialText ?? "",
          attachments: attachments
        )
        return nil
      }
    }

    Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(1500))
      guard let self else { return }
      await self.refresh()
      self.syncLaunchedSelectionIfUnchanged(
        paneSessionId: sessionId,
        boundMemberId: bound?.id ?? row.id,
        expectedProject: row.project.isEmpty ? nil : row.project,
        initialSelected: initialSelected
      )
    }
    return nil
  }

  /// 在外部可见终端中无损打开在线会话：
  /// - 后台 PTY 会话直接通过 `haiyin host attach` 实时附着（不停止后台进程、不中断当前对话）；
  /// - 非 PTY（手动 iTerm2 会话）直接切到对应分屏。
  @MainActor
  @discardableResult
  func handoffToExternalTerminal(_ row: AgentRow) async -> String? {
    guard let sid = row.paneSessionId, !sid.isEmpty else { return nil }
    guard row.isHostedPty else {
      Terminal.focus(session: sid)
      return nil
    }
    let title = row.title
    let path = row.path
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      Terminal.attachInExternalTerminal(sessionId: sid, title: title, in: path) { _ in
        continuation.resume()
      }
    }
    return nil
  }

  nonisolated static func buildRows(_ d: CollabData, config: HaiyinConfig? = nil, roles: [RoleRecord]? = nil) -> [AgentRow] {
    let confById = Dictionary(uniqueKeysWithValues: d.agents.map { ($0.id, $0) })
    let cfg = config ?? ConfigStore.shared.config
    let workspaces = cfg.workspaces
    let preparedWorkspaces = PreparedWorkspaces(workspaces: workspaces)
    let resolvedRoles = roles ?? RoleStore.list()
    let agentProjectById = Dictionary(uniqueKeysWithValues: d.agents.map { ($0.id, preparedWorkspaces.projectName(of: $0, among: d.agents)) })
    let knownProjectsDesc = Array(Set(agentProjectById.values)).sorted { $0.count > $1.count }
    let onlyConfigured = cfg.onlyShowConfiguredWorkspaces && !workspaces.isEmpty
    let configuredNames = Set(workspaces.map(\.name))
    var rows: [AgentRow] = []
    rows.reserveCapacity(d.presences.count)

    for p in d.presences {
      let conf = confById[p.id]
      let session: SessionRef? = p.sessionFile.flatMap { d.sessions[$0] }
      let matchedWorkspace = preparedWorkspaces.autoProject(path: p.path, knownDesc: knownProjectsDesc, onlyConfiguredWorkspaces: onlyConfigured)
      let project: String = {
        if onlyConfigured {
          if let m = matchedWorkspace { return m }
          if let c = conf {
            let pn = agentProjectById[c.id] ?? preparedWorkspaces.projectName(of: c, among: d.agents)
            if configuredNames.contains(pn) { return pn }
          }
          return ""
        }
        if let c = conf { return agentProjectById[c.id] ?? preparedWorkspaces.projectName(of: c, among: d.agents) }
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
      row.roleIsBrain = RoleStore.isBrain(row.role, roles: resolvedRoles)
      let normPath = preparedWorkspaces.normalizePath(p.path)
      if let loc = preparedWorkspaces.resolveMainRepo(for: normPath), loc.isLinkedWorktree {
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
    try? MemberStore.update { list in
      _ = upsertRecord(
        tool: tool,
        role: role,
        path: path,
        project: project,
        task: task,
        label: label,
        account: account,
        model: model,
        port: port,
        in: &list
      )
    }
  }

  /// 纯函数：登记或更新全新空槽位（绝不覆写 `sessionId != nil` 或 `hasRecordedSession == true` 的已有历史/在线成员）。
  @discardableResult
  static func upsertRecord(
    tool: String,
    role: AgentRole,
    path: String,
    project: String?,
    task: String? = nil,
    label: String?,
    account: String?,
    model: String? = nil,
    port: Int?,
    in list: inout [MemberRecord]
  ) -> MemberRecord {
    let normalizedTool = tool.lowercased()
    let aiTool = AITool(rawValue: normalizedTool) ?? .unknown
    let expanded = HaiyinPaths.expand(path)
    let cleanLabel = normalizedNonEmpty(label)
    let cleanAcc = normalizedNonEmpty(account)
    let cleanModel = normalizedNonEmpty(model)
    let cleanProj = normalizedNonEmpty(project)
    let cleanTask = normalizedNonEmpty(task)
    let resolvedProj = resolvedProjectName(explicit: cleanProj, expandedPath: expanded)
    let now = HaiyinTime.nowISO()

    // 只允许复用尚未绑定分屏且无历史对话的全新正式空槽位；绝不覆写已有在线或离线历史成员
    if let idx = list.firstIndex(where: {
      $0.autoNamed != true
        && HaiyinPaths.expand($0.path) == expanded
        && $0.tool == aiTool
        && $0.role == role
        && $0.sessionId == nil
        && !$0.hasRecordedSession
    }) {
      if let l = cleanLabel { list[idx].name = l }
      list[idx].account = cleanAcc
      list[idx].model = cleanModel
      if let p = cleanProj { list[idx].project = p }
      if let t = cleanTask { list[idx].task = t }
      if let port { list[idx].port = port }
      list[idx].autoNamed = nil
      list[idx].updatedAt = now
      return list[idx]
    }

    let id = uniqueID(base: normalizedTool, existing: list)
    let name = cleanLabel ?? role.label
    let record = MemberRecord(
      id: id,
      name: name,
      tool: aiTool,
      path: expanded,
      project: resolvedProj,
      task: cleanTask,
      role: role,
      account: cleanAcc,
      model: cleanModel,
      port: port,
      updatedAt: now,
      autoNamed: nil
    )
    list.append(record)
    return record
  }

  /// 打开新 iTerm 标签拿到 `sessionId` 后，在 SQLite IMMEDIATE 事务里直接绑定到新成员槽位。
  @discardableResult
  static func bindLaunchedSession(
    sessionId: String,
    tool: String,
    role: AgentRole,
    path: String,
    project: String? = nil,
    task: String? = nil,
    label: String? = nil,
    account: String? = nil,
    model: String? = nil,
    port: Int? = nil,
    register: Bool
  ) -> MemberRecord? {
    var result: MemberRecord?
    try? MemberStore.update { list in
      result = bindLaunchedSessionRecord(
        sessionId: sessionId,
        tool: tool,
        role: role,
        path: path,
        project: project,
        task: task,
        label: label,
        account: account,
        model: model,
        port: port,
        register: register,
        in: &list
      )
    }
    return result
  }

  /// 纯函数：把新开的 `sessionId` 精准绑定到本次启动的成员记录。
  /// - 绝不覆写已有 `sessionId != nil` 或 `hasRecordedSession == true` 的历史/在线成员；
  /// - 若定时刷新已抢先为该 `sessionId` 生成 `autoNamed == true` 临时记录，先合并其已探到的会话信息并清理重复条目；
  /// - `register == true`：写入正式成员（`autoNamed = nil`）；
  /// - `register == false`：仅在选了账号或模型时写入 `autoNamed = true` 自由对话记录并保留 `account / model`。
  @discardableResult
  static func bindLaunchedSessionRecord(
    sessionId: String,
    tool: String,
    role: AgentRole,
    path: String,
    project: String? = nil,
    task: String? = nil,
    label: String? = nil,
    account: String? = nil,
    model: String? = nil,
    port: Int? = nil,
    register: Bool,
    in list: inout [MemberRecord]
  ) -> MemberRecord? {
    guard let cleanSessionId = normalizedNonEmpty(sessionId) else { return nil }
    let normalizedTool = tool.lowercased()
    let aiTool = AITool(rawValue: normalizedTool) ?? .unknown
    let expanded = HaiyinPaths.expand(path)
    let cleanLabel = normalizedNonEmpty(label)
    let cleanAcc = normalizedNonEmpty(account)
    let cleanModel = normalizedNonEmpty(model)
    let cleanProj = normalizedNonEmpty(project)
    let cleanTask = normalizedNonEmpty(task)

    if !register {
      guard aiTool != .unknown, (cleanAcc != nil || cleanModel != nil) else { return nil }
    }

    // 清理可能被定时刷新抢先创建的同 sessionId 自动临时记录，同时保留它可能已探到的会话文件/对话 ID
    var preservedSessionFile: String?
    var preservedConversationId: String?
    list.removeAll { rec in
      guard rec.sessionId == cleanSessionId, rec.autoNamed == true else { return false }
      if preservedSessionFile == nil, let sf = normalizedNonEmpty(rec.sessionFile) {
        preservedSessionFile = sf
      }
      if preservedConversationId == nil, let cid = normalizedNonEmpty(rec.conversationId) {
        preservedConversationId = cid
      }
      return true
    }

    let resolvedProj = resolvedProjectName(explicit: cleanProj, expandedPath: expanded)
    let now = HaiyinTime.nowISO()

    if register {
      if let idx = list.firstIndex(where: {
        $0.autoNamed != true
          && HaiyinPaths.expand($0.path) == expanded
          && $0.tool == aiTool
          && $0.role == role
          && $0.sessionId == nil
          && !$0.hasRecordedSession
      }) {
        list[idx].sessionId = cleanSessionId
        list[idx].sessionFile = preservedSessionFile
        list[idx].conversationId = preservedConversationId
        if let l = cleanLabel { list[idx].name = l }
        list[idx].account = cleanAcc
        list[idx].model = cleanModel
        if let p = resolvedProj { list[idx].project = p }
        if let t = cleanTask { list[idx].task = t }
        if let port { list[idx].port = port }
        list[idx].autoNamed = nil
        list[idx].updatedAt = now
        return list[idx]
      }

      let id = uniqueID(base: normalizedTool, existing: list)
      let name = cleanLabel ?? role.label
      let record = MemberRecord(
        id: id,
        name: name,
        tool: aiTool,
        sessionId: cleanSessionId,
        sessionFile: preservedSessionFile,
        conversationId: preservedConversationId,
        path: expanded,
        project: resolvedProj,
        task: cleanTask,
        role: role,
        account: cleanAcc,
        model: cleanModel,
        port: port,
        updatedAt: now,
        autoNamed: nil
      )
      list.append(record)
      return record
    }

    if let idx = list.firstIndex(where: {
      $0.autoNamed == true
        && HaiyinPaths.expand($0.path) == expanded
        && $0.tool == aiTool
        && $0.role == .none
        && $0.sessionId == nil
        && !$0.hasRecordedSession
    }) {
      list[idx].sessionId = cleanSessionId
      list[idx].sessionFile = preservedSessionFile
      list[idx].conversationId = preservedConversationId
      list[idx].account = cleanAcc
      list[idx].model = cleanModel
      if let p = resolvedProj { list[idx].project = p }
      list[idx].updatedAt = now
      return list[idx]
    }

    let name = MemberStore.autoName(tool: aiTool, path: expanded, existing: list)
    let record = MemberRecord(
      id: name,
      name: name,
      tool: aiTool,
      sessionId: cleanSessionId,
      sessionFile: preservedSessionFile,
      conversationId: preservedConversationId,
      path: expanded,
      project: resolvedProj,
      role: .none,
      account: cleanAcc,
      model: cleanModel,
      updatedAt: now,
      autoNamed: true
    )
    list.append(record)
    return record
  }

  /// 后台 PTY 恢复离线会话后，将原成员记录（或未登记的历史会话）绑定到新 `pty-...` ID。
  @discardableResult
  static func bindResumedSession(
    sessionId: String,
    memberId: String,
    tool: String,
    path: String,
    project: String? = nil,
    label: String? = nil,
    account: String? = nil,
    sessionFile: String? = nil,
    conversationId: String? = nil
  ) -> MemberRecord? {
    var result: MemberRecord?
    try? MemberStore.update { list in
      result = bindResumedSessionRecord(
        sessionId: sessionId,
        memberId: memberId,
        tool: tool,
        path: path,
        project: project,
        label: label,
        account: account,
        sessionFile: sessionFile,
        conversationId: conversationId,
        in: &list
      )
    }
    return result
  }

  /// 纯函数：将恢复出的 `sessionId` 写回原成员记录（优先按 memberId，其次按 sessionFile / conversationId）；
  /// 若原记录未登记则新增一条自动记录关联该会话文件与新 `sessionId`。
  @discardableResult
  static func bindResumedSessionRecord(
    sessionId: String,
    memberId: String,
    tool: String,
    path: String,
    project: String? = nil,
    label: String? = nil,
    account: String? = nil,
    sessionFile: String? = nil,
    conversationId: String? = nil,
    in list: inout [MemberRecord]
  ) -> MemberRecord? {
    guard let cleanSessionId = normalizedNonEmpty(sessionId) else { return nil }
    let cleanMemberId = normalizedNonEmpty(memberId)
    let cleanFile = normalizedNonEmpty(sessionFile)
    let cleanConvId = normalizedNonEmpty(conversationId)
    let now = HaiyinTime.nowISO()

    // 先找到目标已有成员
    let matchIndex: Int? = {
      if let mid = cleanMemberId, let idx = list.firstIndex(where: { $0.id == mid }) {
        return idx
      }
      if let file = cleanFile, let idx = list.firstIndex(where: { $0.sessionFile == file }) {
        return idx
      }
      if let cid = cleanConvId, let idx = list.firstIndex(where: { $0.conversationId == cid }) {
        return idx
      }
      return nil
    }()

    if let idx = matchIndex {
      let targetId = list[idx].id
      // 清理定时刷新可能为该新 sessionId 抢先建的重复临时记录
      list.removeAll { rec in
        rec.id != targetId && rec.sessionId == cleanSessionId && rec.autoNamed == true
      }
      guard let refreshedIdx = list.firstIndex(where: { $0.id == targetId }) else { return nil }
      list[refreshedIdx].sessionId = cleanSessionId
      if list[refreshedIdx].sessionFile == nil { list[refreshedIdx].sessionFile = cleanFile }
      if list[refreshedIdx].conversationId == nil { list[refreshedIdx].conversationId = cleanConvId }
      list[refreshedIdx].updatedAt = now
      return list[refreshedIdx]
    }

    // 未登记的历史会话：清理同 sessionId 临时记录后建一条自动记录以维持关联
    list.removeAll { rec in
      rec.sessionId == cleanSessionId && rec.autoNamed == true
    }
    let normalizedTool = tool.lowercased()
    let aiTool = AITool(rawValue: normalizedTool) ?? .unknown
    let expanded = HaiyinPaths.expand(path)
    let resolvedProj = resolvedProjectName(explicit: normalizedNonEmpty(project), expandedPath: expanded)
    let id = MemberStore.autoName(tool: aiTool, path: expanded, existing: list)
    let record = MemberRecord(
      id: id,
      name: normalizedNonEmpty(label) ?? id,
      tool: aiTool,
      sessionId: cleanSessionId,
      sessionFile: cleanFile,
      conversationId: cleanConvId,
      path: expanded,
      project: resolvedProj,
      role: .none,
      account: normalizedNonEmpty(account),
      updatedAt: now,
      autoNamed: true
    )
    list.append(record)
    return record
  }

  private static func normalizedNonEmpty(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
      return nil
    }
    return trimmed
  }

  private static func resolvedProjectName(explicit: String?, expandedPath: String) -> String? {
    if let explicit { return explicit }
    let inferred = MemberStore.inferProjectName(path: expandedPath)
    return inferred.isEmpty ? nil : inferred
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
