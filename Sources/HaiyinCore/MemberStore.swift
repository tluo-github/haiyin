import Foundation
import OSLog

/// 管理成员登记（`~/.haiyin/haiyin.sqlite` `members` 表，首次自动从旧 `~/.haiyin/members.json` 迁移）：
/// 登记成员身份，并将「分屏 id ↔ 会话文件」一对一锁死。
public enum MemberStore {

  private static let log = Logger(subsystem: "local.luotao.haiyin", category: "MemberStore")

  private struct MembersFile: Codable {
    var members: [MemberRecord]
    var skipped = 0
    enum CodingKeys: String, CodingKey { case members }

    init(members: [MemberRecord]) { self.members = members }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      var rows = try container.nestedUnkeyedContainer(forKey: .members)
      var ids = Set<String>()
      members = []
      while !rows.isAtEnd {
        // 先取出一整条，即使成员字段有误也能继续读下一条。
        let row = try rows.superDecoder()
        do {
          let member = try MemberRecord(from: row)
          guard ids.insert(member.id).inserted else { throw HaiyinError.invalidArgument("成员 ID 重复") }
          members.append(member)
        } catch {
          skipped += 1
          log.error("members.json 第 \(rows.currentIndex) 条无效，已跳过：\(String(describing: error))")
        }
      }
      if skipped > 0 && members.isEmpty {
        throw HaiyinError.invalidArgument("名单里没有一条有效记录")
      }
    }
  }

  // 同一份坏文件会被定时轮询多次，按修改时间复用备份，绝不覆盖已有备份。
  @discardableResult
  private static func backup(_ data: Data, at url: URL) throws -> URL {
    let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? Date()
    let stamp = Int64(date.timeIntervalSince1970 * 1000)
    var suffix = 0
    while true {
      let name = url.path + ".bad-\(stamp)" + (suffix == 0 ? "" : "-\(suffix)")
      let target = URL(fileURLWithPath: name)
      do {
        try data.write(to: target, options: .withoutOverwriting)
        return target
      } catch let error as CocoaError where error.code == .fileWriteFileExists {
        if try Data(contentsOf: target) == data { return target }
        suffix += 1
      }
    }
  }

  /// 首次迁移旧 `members.json` 到 SQLite；若旧文件损坏则保留备份并抛错，绝不静默丢数据。
  private static func ensureMigrated(db: HaiyinDatabase) throws {
    if db.isMembersMigrated() { return }
    let url = URL(fileURLWithPath: HaiyinPaths.membersFile)
    let data: Data
    do { data = try Data(contentsOf: url) }
    catch let error as CocoaError where error.code == .fileReadNoSuchFile { return }

    let file: MembersFile
    do {
      file = try JSONDecoder().decode(MembersFile.self, from: data)
    } catch {
      let copy = try backup(data, at: url)
      throw HaiyinError.invalidArgument("members.json 无法解析，已备份到 \(copy.lastPathComponent)，停止写入")
    }
    if file.skipped > 0 { try backup(data, at: url) }
    try db.saveMigratedMembers(file.members, skippedCount: file.skipped)
  }

  public static func load() -> [MemberRecord] {
    do { return try loadChecked() }
    catch {
      log.error("无法读取成员名单：\(error.localizedDescription)")
      return []
    }
  }

  public static func loadChecked() throws -> [MemberRecord] {
    let db = try HaiyinDatabase.shared()
    try ensureMigrated(db: db)
    return try db.loadMembers()
  }

  /// 标签操作不触发登记。名单损坏或读不到时，向调用方报错以保住大脑分屏。
  static func loadForTab() throws -> [MemberRecord] {
    let db = try HaiyinDatabase.shared()
    try ensureMigrated(db: db)
    if db.membersMigrationSkippedCount() > 0 {
      throw HaiyinError.invalidArgument("成员名单不完整，暂停标签操作")
    }
    return try db.loadMembers()
  }

  /// 分屏关闭后按原分屏唯一 ID 删登记（仅在显式加 `--forget` 时调用）。成员若已经换到新分屏，则保留；大脑绝不删除。
  static func forgetClosedPane(_ sessionId: String) throws -> [String] {
    var list = try loadForTab()
    let shouldRemove: (MemberRecord) -> Bool = { m in
      m.sessionId == sessionId && m.role != .brain
    }
    let ids = list.filter(shouldRemove).map(\.id)
    guard !ids.isEmpty else { return [] }
    list.removeAll(where: shouldRemove)
    try save(list)
    return ids
  }

  public static func save(_ members: [MemberRecord]) throws {
    let db = try HaiyinDatabase.shared()
    // 首次保存前若仍有旧 members.json 损坏，先拦住避免静默覆盖。
    try ensureMigrated(db: db)
    try db.saveMembers(members)
  }

  /// 一对一绑定或更新分屏记录（避免同一个会话文件被重复绑到不同分屏）。
  /// 都对不上时按「工具 + 目录」自动起名登记（`autoNamed`）。`livePaneIds` 给了的话，原分屏已关的手工登记也可被接班。
  @discardableResult
  public static func bind(
    sessionId: String,
    tool: AITool,
    path: String,
    sessionFile: String? = nil,
    conversationId: String? = nil,
    preferredName: String? = nil,
    project: String? = nil,
    task: String? = nil,
    role: CollabRole? = nil,
    account: String? = nil,
    port: Int? = nil,
    livePaneIds: Set<String>? = nil
  ) throws -> MemberRecord {
    var list = try loadChecked()
    let expanded = HaiyinPaths.expand(path)

    // 先找是否已有同 sessionId，或同工具 + 同目录且尚未绑定到其他在线分屏的已登记成员
    if let idx = list.firstIndex(where: { $0.sessionId == sessionId }) {
      var item = list[idx]
      if tool != .unknown { item.tool = tool }
      if !expanded.isEmpty { item.path = expanded }
      if let sf = sessionFile, !sf.isEmpty { item.sessionFile = sf }
      if let cid = conversationId, !cid.isEmpty { item.conversationId = cid }
      if let pn = preferredName, !pn.isEmpty { item.name = pn }
      if let proj = project, !proj.isEmpty { item.project = proj }
      if let t = task?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { item.task = t }
      if let r = role { item.role = r }
      if let acc = account { item.account = acc }
      if let p = port { item.port = p }
      item.updatedAt = HaiyinTime.nowISO()
      list[idx] = item
      try save(list)
      return item
    }

    // 仅允许「刚登记、尚未绑定过任何分屏且无历史会话」的全新空槽位接班，绝不抢占离线旧成员
    if let idx = list.firstIndex(where: { m in
      m.autoNamed != true && m.tool == tool && HaiyinPaths.expand(m.path) == expanded
        && m.sessionId == nil && !m.hasRecordedSession
    }) {
      var item = list[idx]
      item.sessionId = sessionId
      item.sessionFile = nil
      item.conversationId = nil
      if let sf = sessionFile, !sf.isEmpty { item.sessionFile = sf }
      if let cid = conversationId, !cid.isEmpty { item.conversationId = cid }
      if let pn = preferredName, !pn.isEmpty { item.name = pn }
      item.updatedAt = HaiyinTime.nowISO()
      list[idx] = item
      try save(list)
      return item
    }

    let baseId = autoName(tool: tool, path: expanded, existing: list)
    let displayName = preferredName?.isEmpty == false ? preferredName! : baseId
    let inferredProject = inferProjectName(path: expanded)
    let resolvedProject: String? = {
      if let p = project, !p.isEmpty { return p }
      return inferredProject.isEmpty ? nil : inferredProject
    }()
    let cleanTask = task?.trimmingCharacters(in: .whitespacesAndNewlines)
    var record = MemberRecord(
      id: baseId,
      name: displayName,
      tool: tool,
      sessionId: sessionId,
      sessionFile: sessionFile,
      conversationId: conversationId,
      path: expanded,
      project: resolvedProject,
      task: (cleanTask?.isEmpty == false) ? cleanTask : nil,
      role: role ?? .none,
      account: account,
      port: port
    )
    record.autoNamed = true
    list.append(record)
    try save(list)
    return record
  }

  /// 在 SQLite IMMEDIATE 事务内原子完成「读 → 改 → 写」，彻底杜绝多进程并发覆写。
  public static func update(_ body: (inout [MemberRecord]) -> Void) throws {
    let db = try HaiyinDatabase.shared()
    try ensureMigrated(db: db)
    try db.updateMembers { list in
      body(&list)
    }
  }

  /// 项目名：副本 `<副本根>/<项目>/<任务>-<工具>` 归到原项目（新根 ~/Documents/海印/worktrees、改名前的 ~/Documents/haiyin/worktrees 与更早的 ~/.haiyin/worktrees 都认），
  /// 不在这两处但确实是 git 副本的，按主仓库文件夹名归；`config/`、`groups/`、历史保留目录不算项目返回空字符串；`projects/<项目>` 归到对应项目；其他取文件夹名
  public static func inferProjectName(path: String) -> String {
    let expanded = HaiyinPaths.expand(path)
    let norm = (expanded as NSString).standardizingPath
    let nonProjectRoots = [
      HaiyinPaths.configDir,
      HaiyinPaths.groupsDir,
      HaiyinPaths.documentsDir + "/海印助手",
      HaiyinPaths.documentsDir + "/global",
    ].map { ($0 as NSString).standardizingPath }
    let projectsRoot = (HaiyinPaths.projectsDir as NSString).standardizingPath
    if norm == projectsRoot || nonProjectRoots.contains(where: { norm == $0 || norm.hasPrefix($0 + "/") }) {
      return ""
    }
    if norm.hasPrefix(projectsRoot + "/") {
      let rest = norm.dropFirst(projectsRoot.count + 1)
      if let proj = rest.split(separator: "/").first.map(String.init),
         HaiyinPaths.isUsableProjectName(proj) {
        return proj
      }
      return ""
    }
    for rootDir in HaiyinPaths.worktreeRoots {
      let root = rootDir + "/"
      if expanded.hasPrefix(root) {
        let parts = expanded.dropFirst(root.count).split(separator: "/")
        if parts.count >= 2 { return String(parts[0]) }
      }
    }
    if let loc = WorktreeManager.resolveMainRepo(for: expanded), loc.isLinkedWorktree {
      return loc.project
    }
    if let ws = HaiyinPaths.matchingWorkspaceName(for: expanded) {
      return ws
    }
    return URL(fileURLWithPath: expanded).lastPathComponent
  }

  /// `haiyin start` 选成员 ID：`base` 没人用就用它，否则加 `-2`、`-3`…
  /// 同工具、同角色、同目录的旧登记可以沿用（接着用上次的名字），但**只限它已经下线**：
  /// 没有分屏、分屏就是本次新开的 `ownSession`，或分屏已不在 `livePanes` 里。
  /// `livePanes` 为 nil（读不到 iTerm 分屏列表）时一律当作在线，宁可多起一个 `-n` 也不抢在线成员的 ID。
  public static func startMemberId(
    base: String,
    tool: AITool,
    role: CollabRole,
    path: String,
    existing: [MemberRecord],
    ownSession: String? = nil,
    livePanes: Set<String>?
  ) -> String {
    let norm = WorktreeManager.normalize(path)
    func reusable(_ m: MemberRecord) -> Bool {
      guard m.tool == tool, m.role == role, WorktreeManager.normalize(m.path) == norm else { return false }
      guard let sid = m.sessionId, !sid.isEmpty else { return true }
      if let ownSession, sid == ownSession { return true }
      guard let livePanes else { return false }
      return !livePanes.contains(sid)
    }
    func taken(_ id: String) -> Bool {
      let key = id.lowercased()
      return existing.contains { m in
        (m.id.lowercased() == key || m.name.lowercased() == key) && !reusable(m)
      }
    }
    if !taken(base) { return base }
    var n = 2
    while taken("\(base)-\(n)") { n += 1 }
    return "\(base)-\(n)"
  }

  /// 按「工具 + 目录」起一个好记、不随分屏位置变化的名字：
  /// 副本 `T1-codex` 里的 Codex → `codex-t1`；`~/Code/quotlet` 里的 agy → `agy-quotlet`；重名加 `-2`、`-3`…
  public static func autoName(tool: AITool, path: String, existing: [MemberRecord]) -> String {
    let folder = URL(fileURLWithPath: HaiyinPaths.expand(path)).lastPathComponent
    var stem = folder
    // 副本文件夹形如「任务-工具」：去掉末尾的工具名，只留任务编号
    for t in [AITool.claude, .codex, .agy, .opencode] {
      let suffix = "-" + t.rawValue
      if stem.lowercased().hasSuffix(suffix), stem.count > suffix.count {
        stem = String(stem.dropLast(suffix.count))
        break
      }
    }
    stem = stem.lowercased()
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: "-")
    if stem == "/" { stem = "" }

    let base: String
    if tool == .unknown {
      base = stem.isEmpty ? "pane" : stem
    } else {
      base = stem.isEmpty ? tool.rawValue : "\(tool.rawValue)-\(stem)"
    }
    let used = Set(existing.flatMap { [$0.id.lowercased(), $0.name.lowercased()] })
    if !used.contains(base) { return base }
    var n = 2
    while used.contains("\(base)-\(n)") { n += 1 }
    return "\(base)-\(n)"
  }
}
