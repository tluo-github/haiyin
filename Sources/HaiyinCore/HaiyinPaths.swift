import CryptoKit
import Foundation

/// 海印 全部本地路径与文件读写工具：
/// 配置、记录、项目数据与运行目录统一在 `~/.haiyin/`，全部只留本机。
public enum HaiyinPaths {
  public static var home: String {
    if let ptr = getenv("HOME") {
      let envHome = String(cString: ptr)
      if !envHome.isEmpty {
        return (envHome as NSString).standardizingPath
      }
    }
    return FileManager.default.homeDirectoryForCurrentUser.path
  }
  /// 系统数据目录。环境变量 `HAIYIN_BASE_DIR` 可覆写（只给隔离自测用，平时不设）
  public static var base: String {
    if let ptr = getenv("HAIYIN_BASE_DIR") {
      let override = String(cString: ptr)
      if !override.isEmpty {
        return (expand(override) as NSString).standardizingPath
      }
    }
    return home + "/.haiyin"
  }
  public static var configFile: String { base + "/config.json" }
  public static var databaseFile: String { base + "/haiyin.sqlite" }
  public static var membersFile: String { base + "/members.json" }
  public static var eventsFile: String { base + "/events.jsonl" }
  // MARK: - 本地数据的目录结构（子目录一律英文；其他代码一律调这里的函数，不自己拼路径）
  //
  //   ~/.haiyin/config/rules/                     BRAIN.md、WORKER.md、QA.md 与自定义守则
  //   ~/.haiyin/config/cards/                     技能页卡片
  //   ~/.haiyin/config/skills.json                技能登记表（原 ~/.haiyin/skill-links.json）
  //   ~/.haiyin/config/presets.json               新建会话预设
  //   ~/.haiyin/projects/<项目>/chats/             项目群：chat.jsonl + 长消息 N.md、meta.json
  //   ~/.haiyin/projects/<项目>/chats/dm-archive/  旧私聊归档（只读）
  //   ~/.haiyin/projects/<项目>/asks/              等你拍板
  //   ~/.haiyin/projects/<项目>/shots/<任务>/      截图只在项目里
  //   ~/.haiyin/projects/<项目>/releases.md        发版记录
  //   ~/.haiyin/groups/<群名>/                     跨项目群：chat.jsonl + 长消息
  //   ~/.haiyin/worktrees/                         工人副本
  //   ~/.haiyin/.trash/                            删群回收站
  // 群放哪（项目群还是跨项目群）由 `ChatStore.groupDir(room:)` 判断，这里只给拼路径的积木。

  /// 用户配置根目录 `~/.haiyin/config`
  public static var configDir: String { documentsDir + "/config" }
  /// 守则目录 `~/.haiyin/config/rules`（内置三份与自定义守则都放这里）
  public static var rulesDir: String { configDir + "/rules" }
  /// 指定守则在守则目录下的完整路径（如 `HaiyinPaths.ruleFile("BRAIN.md")`）
  public static func ruleFile(_ relativePath: String) -> String {
    let cleaned = relativePath.hasPrefix("/") ? String(relativePath.dropFirst()) : relativePath
    return rulesDir + "/" + cleaned
  }
  /// 技能页卡片目录 `~/.haiyin/config/cards`（分组卡片 JSON）
  public static var cardsDir: String { configDir + "/cards" }
  /// 技能登记表 `~/.haiyin/config/skills.json`
  public static var skillRegistryFile: String { configDir + "/skills.json" }
  /// 新建会话角色预设 `~/.haiyin/config/presets.json`
  public static var presetsFile: String { configDir + "/presets.json" }
  /// 全部项目根目录 `~/.haiyin/projects`
  public static var projectsDir: String { documentsDir + "/projects" }
  /// 跨项目群的上级目录 `groups/`（每个子文件夹一个群）
  public static var groupsDir: String { documentsDir + "/groups" }
  /// 删群回收站 `.trash/`
  public static var trashDir: String { documentsDir + "/.trash" }
  /// 群消息记录在群文件夹里的文件名
  public static let groupLogName = "chat.jsonl"
  /// 认不出成员或项目时归到的默认「项目」名
  public static let miscProject = "misc"
  /// 文稿目录顶层保留名：项目名撞上这些（或以点开头）就不能当项目文件夹，它的群改放 `groups/`
  public static let reservedDocumentNames: Set<String> = [
    "config", "projects", "groups", "worktrees", "chats-export", "inbox",
    "dm", "shots", "misc", "global", "海印助手",
  ]

  /// 项目文件夹 `~/.haiyin/projects/<项目>/`（项目名按文件名净化）
  public static func projectDir(_ project: String) -> String { projectsDir + "/" + sanitizeFileName(project) }
  /// 项目群文件夹 `projects/<项目>/chats/`
  public static func projectChatsDir(_ project: String) -> String { projectDir(project) + "/chats" }
  /// 旧私聊只读归档目录 `projects/<项目>/chats/dm-archive/`
  public static func projectDMArchiveDir(_ project: String) -> String { projectChatsDir(project) + "/dm-archive" }
  /// 某项目的截图根 `projects/<项目>/shots/`；`misc` 是认不出成员时用的
  public static func shotsDir(_ project: String) -> String { projectDir(project) + "/shots" }
  /// 某项目（及可选任务）的截图目录 `projects/<项目>/shots[/<任务>]`
  public static func shotsDir(project: String, task: String?) -> String {
    let base = shotsDir(project)
    guard let task = task?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty else {
      return base
    }
    return base + "/" + sanitizeFileName(task)
  }
  /// 某项目的发版记录文件 `projects/<项目>/releases.md`
  public static func releasesFile(project: String) -> String { projectDir(project) + "/releases.md" }
  /// 跨项目群文件夹 `groups/<群名>/`（以点开头的名字前面加 `_`，免得和 `..` 混）
  public static func crossGroupDir(_ room: String) -> String {
    let safe = sanitizeFileName(room)
    return groupsDir + "/" + (safe.hasPrefix(".") ? "_" + safe : safe)
  }
  /// 项目名能不能当项目文件夹
  public static func isUsableProjectName(_ project: String) -> Bool {
    let safe = sanitizeFileName(project)
    if safe == "inbox", FileManager.default.fileExists(atPath: projectChatsDir(safe) + "/" + groupLogName) { return true }
    return !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !safe.hasPrefix(".") && !reservedDocumentNames.contains(safe)
  }
  /// 磁盘上已有项目群文件夹的项目（`projects/<项目>/chats/` 存在）
  public static func projectsWithChats() -> [String] {
    let fm = FileManager.default
    return ((try? fm.contentsOfDirectory(atPath: projectsDir)) ?? []).filter { name in
      guard isUsableProjectName(name) else { return false }
      var isDir: ObjCBool = false
      return fm.fileExists(atPath: projectChatsDir(name), isDirectory: &isDir) && isDir.boolValue
    }.sorted()
  }
  /// 磁盘上全部旧私聊只读归档目录（各项目及 `misc` 下的 `chats/dm-archive/`）
  public static func dmArchiveDirs() -> [String] {
    let fm = FileManager.default
    return ((try? fm.contentsOfDirectory(atPath: projectsDir)) ?? [])
      .filter { !$0.hasPrefix(".") }
      .sorted()
      .map { projectDMArchiveDir($0) }
      .filter { var d: ObjCBool = false; return fm.fileExists(atPath: $0, isDirectory: &d) && d.boolValue }
  }
  /// 磁盘上现有的全部群文件夹（绝对路径）：各项目的 `chats/` 加 `groups/` 下的子文件夹
  public static func groupFolders() -> [String] {
    let fm = FileManager.default
    let cross = ((try? fm.contentsOfDirectory(atPath: groupsDir)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
      .map { groupsDir + "/" + $0 }
      .filter { var d: ObjCBool = false; return fm.fileExists(atPath: $0, isDirectory: &d) && d.boolValue }
    return projectsWithChats().map(projectChatsDir) + cross
  }
  /// 要挂监听才能发现新群的目录：文稿根、`projects/`、各项目文件夹（等 `chats/` 出现）、`groups/`
  public static func groupWatchDirs() -> [String] {
    let projects = ((try? fmContents(projectsDir)) ?? [])
      .filter(isUsableProjectName).sorted().map(projectDir)
    return [documentsDir, projectsDir] + projects + [groupsDir]
  }

  private static func fmContents(_ dir: String) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: dir)
  }

  /// 运行状态（不算项目数据）：大脑收件箱游标 `.inbox-cursor-<成员>.json` 等
  public static var stateDir: String { base + "/state" }
  /// 后台 PTY 托管守护进程 Unix Domain Socket 路径（默认 `~/.haiyin/state/host.sock`；
  /// 超过 96 字节时按 `base` 稳定短哈希落盘到 `/tmp/hy-host-<hash8>.sock`，规避 `sun_path` 104 字节上限）
  public static var hostSocketFile: String { hostSocketPath(forBase: base) }
  /// 后台 PTY 托管守护进程 PID 文件
  public static var hostPidFile: String { stateDir + "/host.pid" }
  /// 后台 PTY 托管守护进程日志文件
  public static var hostLogFile: String { stateDir + "/host.log" }

  /// 计算指定 `base` 目录对应的后台 PTY 守护进程 Socket 路径（纯函数，便于隔离单测）
  public static func hostSocketPath(forBase baseDir: String) -> String {
    let stdBase = normalizePath(baseDir)
    let candidate = stdBase + "/state/host.sock"
    if candidate.utf8.count <= 96 {
      return candidate
    }
    let digest = SHA256.hash(data: Data(stdBase.utf8))
    let hash8 = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    return "/tmp/hy-host-\(hash8).sock"
  }
  /// 群消息逐条已读回执目录（T100）：`~/.haiyin/state/chat-reads/<房间>.json`，不改写只增不改的 `chat.jsonl`
  public static var chatReadsDir: String { stateDir + "/chat-reads" }
  /// Claude Code 未输出被打断后待清行标记目录（T227）：`~/.haiyin/state/pending-clear/<paneId>.json`
  public static var pendingClearDir: String { stateDir + "/pending-clear" }
  /// 统一 AI CLI hooks 数据目录（T79）：state/<工具>-<会话ID>.json 最新快照 + events-<年月日>.jsonl 每日日志
  public static var hooksDir: String { base + "/hooks" }
  public static var hooksStateDir: String { hooksDir + "/state" }
  /// 海印本地 MQ 数据目录（T92）：topics/<topic>/log.jsonl + consumers/<consumerId>.json
  public static var mqDir: String { base + "/mq" }
  public static var mqTopicsDir: String { mqDir + "/topics" }
  public static var mqConsumersDir: String { mqDir + "/consumers" }
  public static func mqTopicDir(_ topic: String) -> String { mqTopicsDir + "/" + sanitizeFileName(topic) }
  public static func mqTopicLogFile(_ topic: String) -> String { mqTopicDir(topic) + "/log.jsonl" }
  public static var binDir: String { base + "/bin" }
  public static var haiyinCLIPath: String { binDir + "/haiyin" }
  /// 全部本地数据目录，默认与 `base` 相同（`~/.haiyin/`）。
  /// 环境变量 `HAIYIN_DOCS_DIR` 可覆写（只给隔离自测用）；未设置时跟随 `HAIYIN_BASE_DIR`。
  public static var documentsDir: String {
    let env = ProcessInfo.processInfo.environment
    if let override = env["HAIYIN_DOCS_DIR"], !override.isEmpty {
      return (expand(override) as NSString).standardizingPath
    }
    return base
  }
  /// 聊天导出默认目录 `~/.haiyin/chats-export`
  public static var chatsExportDir: String { documentsDir + "/chats-export" }
  /// 多人同仓干活的新副本（git worktree）统一放在 `~/.haiyin/worktrees/<项目>/<任务>-<工具>`。
  /// 环境变量 `HAIYIN_WORKTREES_ROOT` 可覆写（隔离自测用）；目录在建副本时按需自动创建。
  public static var worktreesDir: String {
    if let override = ProcessInfo.processInfo.environment["HAIYIN_WORKTREES_ROOT"], !override.isEmpty {
      return (expand(override) as NSString).standardizingPath
    }
    return base + "/worktrees"
  }
  /// 认副本时要看的根目录
  public static var worktreeRoots: [String] { [worktreesDir] }

  // 各 AI CLI 本地数据目录（仅只读，绝不修改其配置或会话）
  public static var claudeSessionsDir: String { home + "/.claude/sessions" }
  public static var claudeProjectsDir: String { home + "/.claude/projects" }
  public static var agyRootDir: String { home + "/.gemini/antigravity-cli" }
  public static var agyHistoryFile: String { agyRootDir + "/history.jsonl" }
  public static var agyBrainDir: String { agyRootDir + "/brain" }
  public static var codexSessionsDir: String { home + "/.codex/sessions" }

  public static func expand(_ path: String) -> String {
    if path == "~" { return home }
    if path.hasPrefix("~/") { return home + "/" + String(path.dropFirst(2)) }
    return (path as NSString).expandingTildeInPath
  }

  /// 标准化路径（展开 `~` 并去掉多余的 `/` 和 `.`），便于做工作区路径前缀归组。
  public static func normalizePath(_ path: String) -> String {
    let expanded = expand(path.trimmingCharacters(in: .whitespacesAndNewlines))
    guard !expanded.isEmpty else { return "" }
    let std = (expanded as NSString).standardizingPath
    if std.count > 1, std.hasSuffix("/") {
      return String(std.dropLast())
    }
    return std
  }

  /// 判断 `path` 是否等于 `root` 或在其子目录下（按路径边界匹配，避免相似目录名串前缀）。
  public static func isPath(_ path: String, inside root: String) -> Bool {
    let p = normalizePath(path)
    let r = normalizePath(root)
    guard !p.isEmpty, !r.isEmpty else { return false }
    if r == "/" { return p.hasPrefix("/") }
    return p == r || p.hasPrefix(r + "/")
  }

  private struct ConfigWorkspacesFile: Decodable {
    struct Entry: Decodable { var name: String; var path: String }
    var workspaces: [Entry]?
    var useHooksForStatus: Bool?
    var disabledTools: [String]?
  }

  /// 「设置 → 权限」里停用的 AI 工具 id（`config.json` 的 `disabledTools`，缺省为空）；CLI 的 quota / usage / start 据此跳过
  public static func disabledTools(configFile: String = HaiyinPaths.configFile) -> Set<String> {
    guard let data = FileManager.default.contents(atPath: configFile),
          let cfg = try? JSONDecoder().decode(ConfigWorkspacesFile.self, from: data) else { return [] }
    return Set(cfg.disabledTools ?? [])
  }

  /// 是否启用 hooks 判状态（`~/.haiyin/config.json` 里的 `useHooksForStatus`，缺省为 true）
  public static func useHooksForStatus(configFile: String = HaiyinPaths.configFile) -> Bool {
    guard let data = FileManager.default.contents(atPath: configFile),
          let cfg = try? JSONDecoder().decode(ConfigWorkspacesFile.self, from: data) else {
      return true
    }
    return cfg.useHooksForStatus ?? true
  }

  /// 读取 config.json 中已配置的工作区（name + 标准化后的绝对路径）。
  public static func configuredWorkspaces(configFile: String = HaiyinPaths.configFile) -> [(name: String, path: String)] {
    guard let data = FileManager.default.contents(atPath: configFile),
          let cfg = try? JSONDecoder().decode(ConfigWorkspacesFile.self, from: data) else { return [] }
    return (cfg.workspaces ?? []).compactMap { ws in
      let norm = normalizePath(ws.path)
      return norm.isEmpty ? nil : (ws.name, norm)
    }
  }

  /// 按路径前缀匹配已配置的工作区名（最长路径优先；子目录也算，如 `~/Documents/微信流/<聊天名>` → `wechatflow`）。
  public static func matchingWorkspaceName(for path: String, configFile: String = HaiyinPaths.configFile) -> String? {
    let norm = normalizePath(path)
    guard !norm.isEmpty else { return nil }
    let sorted = configuredWorkspaces(configFile: configFile).sorted { $0.path.count > $1.path.count }
    return sorted.first { isPath(norm, inside: $0.path) }?.name
  }

  /// 「微信流」资料工作区根目录：优先读 config.json 里名为 `wechatflow` 的工作区路径，找不到时退回 `~/Documents/微信流`。
  public static func wechatflowWorkspaceRoot(configFile: String = HaiyinPaths.configFile) -> String {
    if let hit = configuredWorkspaces(configFile: configFile).first(where: { $0.name == "wechatflow" }) {
      return hit.path
    }
    return normalizePath(home + "/Documents/微信流")
  }

  public static func pretty(_ path: String) -> String {
    if path == home { return "~" }
    if path.hasPrefix(home + "/") {
      return "~" + path.dropFirst(home.count)
    }
    return path
  }

  /// POSIX 单引号安全转义（带空格、单引号、全角符号均安全）
  public static func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  public static func ensureDir(_ path: String) throws {
    try FileManager.default.createDirectory(
      at: URL(fileURLWithPath: path),
      withIntermediateDirectories: true
    )
  }

  public static func atomicWrite(_ data: Data, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    try ensureDir(url.deletingLastPathComponent().path)
    try data.write(to: url, options: .atomic)
  }

  public static func appendLine(_ line: String, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    try ensureDir(url.deletingLastPathComponent().path)
    let payload = Data((line + "\n").utf8)
    let fm = FileManager.default
    if !fm.fileExists(atPath: path) {
      try payload.write(to: url, options: .atomic)
      return
    }
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: payload)
  }

  public static func modifiedDate(of path: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
  }

  /// 文件创建时间（birth time），不随写入变
  public static func creationDate(of path: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.creationDate] as? Date
  }

  public static func fileSize(of path: String) -> UInt64 {
    ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.uint64Value ?? 0
  }

  /// 仅读取大文件尾部 bytes 字节并按行拆分（跳过可能被截断的第一行）
  public static func tailLines(of path: String, bytes: Int = 512 * 1024) -> [String] {
    guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
    try? handle.seek(toOffset: start)
    let data = (try? handle.readToEnd()) ?? Data()
    var lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    if start > 0, !lines.isEmpty {
      lines.removeFirst()
    }
    return lines
  }

  /// 仅读取文件第一行（用于 Codex rollout 的 session_meta）
  public static func firstLine(of path: String, maxBytes: Int = 256 * 1024) -> String? {
    guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
    let line = data.split(separator: UInt8(ascii: "\n"), maxSplits: 1).first ?? data
    return String(decoding: line, as: UTF8.self)
  }

  /// 清理文件名里的非法路径字符，保留中文、字母、数字、连字符和下划线
  public static func sanitizeFileName(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let invalid = CharacterSet(charactersIn: "/:\\\0\n\r\t")
    let cleaned = trimmed.components(separatedBy: invalid).joined(separator: "-")
    return cleaned.isEmpty ? "unnamed" : cleaned
  }
}

/// 统一 ISO8601 时间工具（本地时区带秒，解析兼容带小数秒和不带小数秒）
public enum HaiyinTime {
  private static let localFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.timeZone = TimeZone.current
    f.formatOptions = [.withInternetDateTime]
    return f
  }()

  private static let plainParser: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
  }()

  private static let fracParser: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()

  public static func nowISO() -> String {
    localFormatter.string(from: Date())
  }

  public static func iso(_ date: Date) -> String {
    localFormatter.string(from: date)
  }

  public static func parse(_ s: String?) -> Date? {
    guard let s, !s.isEmpty else { return nil }
    return plainParser.date(from: s) ?? fracParser.date(from: s)
  }
}
