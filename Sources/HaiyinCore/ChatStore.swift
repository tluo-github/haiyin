import CryptoKit
import Darwin
import Foundation

/// 群聊持久化仓库（T102 起：全局一个 AI 群 `groups/ai/`，消息带 `project` 标签；微信流独立保留在 `projects/wechatflow/chats/`；
/// 旧项目群 `projects/<项目>/chats/`、旧跨项目群 `groups/<群名>/`、旧私聊 `projects/<项目>/chats/dm-archive/` 均为只读归档，不迁移不改原文件）。
/// 所有写入均原子操作或逐行追加；长消息（超过 300 字或含换行）正文自动落盘为 `<seq>.md`。
public enum ChatStore {
  public static let maxInlineChars = 300
  public static let defaultRateLimitWindowSeconds = 60
  public static let defaultRateLimitMaxMessages = 4
  /// 全局 AI 群的房间名与显示名（T102）
  public static let globalRoomName = "ai"
  public static let globalRoomTitle = "AI 群"
  /// 微信流独立群名（保留原有行为，不并入全局 AI 群）
  public static let wechatflowRoomName = "wechatflow"

  private static func ensureChatsMigrated() {
    guard let db = try? HaiyinDatabase.shared(), !db.isChatsMigrated() else { return }
    let fm = FileManager.default
    var folders = HaiyinPaths.groupFolders()
    // 首次启动时也接管旧版文稿根的群聊布局；测试路径由 HAIYIN_DOCS_DIR 隔离，不越界扫描真实目录。
    if ProcessInfo.processInfo.environment["HAIYIN_DOCS_DIR"] == nil,
       ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"] == nil {
      folders += [HaiyinPaths.home + "/Documents/海印/groups"]
      let oldProjects = HaiyinPaths.home + "/Documents/海印/projects"
      for name in (try? fm.contentsOfDirectory(atPath: oldProjects)) ?? [] {
        folders.append(oldProjects + "/\(name)/chats")
      }
    }
    var metas: [ChatMeta] = []
    var stored: [StoredChatMessage] = []
    let decoder = JSONDecoder()
    for root in folders {
      let isContainer = root.hasSuffix("/chats") || root.hasSuffix("/groups")
      let dirs = fm.fileExists(atPath: root + "/meta.json") || !isContainer
        ? [root]
        : ((try? fm.contentsOfDirectory(atPath: root)) ?? []).filter { !$0.hasPrefix(".") }.map { root + "/\($0)" }
      for dir in dirs {
        let metaPath = dir + "/meta.json"
        guard let data = fm.contents(atPath: metaPath), let meta = try? decoder.decode(ChatMeta.self, from: data) else { continue }
        if !metas.contains(where: { $0.room == meta.room && $0.kind == meta.kind }) { metas.append(meta) }
        let log = dir + "/" + HaiyinPaths.groupLogName
        guard let text = try? String(contentsOfFile: log, encoding: .utf8) else { continue }
        for line in text.split(separator: "\n") {
          guard let msg = try? decoder.decode(ChatMessage.self, from: Data(line.utf8)) else { continue }
          let body = msg.file.flatMap { rel -> String? in
            return try? String(contentsOfFile: bodyFilePath(rel), encoding: .utf8)
          }
          stored.append(StoredChatMessage(room: meta.room, kind: meta.kind, seq: msg.seq, message: msg, bodyText: body))
        }
      }
    }
    // 旧私聊归档也需纳入数据包；它们仅展示，不开放写入。
    var archives = HaiyinPaths.dmArchiveDirs()
    if ProcessInfo.processInfo.environment["HAIYIN_DOCS_DIR"] == nil,
       ProcessInfo.processInfo.environment["HAIYIN_BASE_DIR"] == nil {
      let oldProjects = HaiyinPaths.home + "/Documents/海印/projects"
      for project in (try? fm.contentsOfDirectory(atPath: oldProjects)) ?? [] {
        let archive = oldProjects + "/\(project)/chats/dm-archive"
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: archive, isDirectory: &isDirectory), isDirectory.boolValue { archives.append(archive) }
      }
    }
    for archive in archives {
      for name in (try? fm.contentsOfDirectory(atPath: archive)) ?? [] where !name.hasSuffix(".jsonl") {
        let dir = archive + "/" + name
        guard let data = fm.contents(atPath: dir + "/meta.json"), let meta = try? decoder.decode(ChatMeta.self, from: data) else { continue }
        if !metas.contains(where: { $0.room == meta.room && $0.kind == meta.kind }) { metas.append(meta) }
        if let text = try? String(contentsOfFile: archive + "/\(name).jsonl", encoding: .utf8) {
          for line in text.split(separator: "\n") {
            guard let msg = try? decoder.decode(ChatMessage.self, from: Data(line.utf8)) else { continue }
            let body = msg.file.flatMap { try? String(contentsOfFile: bodyFilePath($0), encoding: .utf8) }
            stored.append(StoredChatMessage(room: meta.room, kind: meta.kind, seq: msg.seq, message: msg, bodyText: body))
          }
        }
      }
    }
    db.migrateChatsIfNeeded(rooms: metas, messages: stored)
  }

  public static func isGlobalRoom(_ name: String) -> Bool {
    name.trimmingCharacters(in: .whitespacesAndNewlines) == globalRoomName
  }

  public static func isGlobalRoomAlias(_ name: String) -> Bool {
    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let low = clean.lowercased()
    return low == globalRoomName || clean == globalRoomTitle || clean == "AI群" || low == "ai群"
  }

  public static func isWechatflowRoom(_ name: String) -> Bool {
    let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return clean.lowercased() == wechatflowRoomName || clean == "微信流"
  }

  /// 发言速率限制配置（从 `~/.haiyin/config.json` 读取，缺省为 60 秒内最多 4 条）
  public struct RateLimitConfig: Hashable, Sendable {
    public var windowSeconds: Int
    public var maxMessages: Int

    public init(
      windowSeconds: Int = ChatStore.defaultRateLimitWindowSeconds,
      maxMessages: Int = ChatStore.defaultRateLimitMaxMessages
    ) {
      self.windowSeconds = max(1, windowSeconds)
      self.maxMessages = max(1, maxMessages)
    }
  }

  private struct RateLimitConfigFile: Decodable {
    var chatRateLimitWindowSeconds: Int?
    var chatRateLimitMaxMessages: Int?
  }

  public static func loadRateLimitConfig(from path: String = HaiyinPaths.configFile) -> RateLimitConfig {
    guard let data = FileManager.default.contents(atPath: path),
          let parsed = try? JSONDecoder().decode(RateLimitConfigFile.self, from: data) else {
      return RateLimitConfig()
    }
    let window = (parsed.chatRateLimitWindowSeconds ?? 0) > 0
      ? parsed.chatRateLimitWindowSeconds!
      : defaultRateLimitWindowSeconds
    let limit = (parsed.chatRateLimitMaxMessages ?? 0) > 0
      ? parsed.chatRateLimitMaxMessages!
      : defaultRateLimitMaxMessages
    return RateLimitConfig(windowSeconds: window, maxMessages: limit)
  }

  public struct RoomSummary: Codable, Hashable, Sendable {
    public var meta: ChatMeta
    public var messageCount: Int
    public var lastMessage: ChatMessage?

    public init(meta: ChatMeta, messageCount: Int, lastMessage: ChatMessage?) {
      self.meta = meta
      self.messageCount = messageCount
      self.lastMessage = lastMessage
    }
  }

  // MARK: - 路径定位（T81：项目群 `projects/<项目>/chats/`，跨项目群 `groups/<群名>/`，旧私聊只读归档 `projects/<项目>/chats/dm-archive/`）

  /// 在全部项目的 `chats/dm-archive/` 中按房间名找已归档的旧私聊（只读）
  private static func dmArchiveLocation(room: String) -> (dir: String, jsonl: String)? {
    let fm = FileManager.default
    let safe = HaiyinPaths.sanitizeFileName(room)
    for archiveDir in HaiyinPaths.dmArchiveDirs() {
      let folder = archiveDir + "/" + safe
      let jsonl = archiveDir + "/" + safe + ".jsonl"
      if fm.fileExists(atPath: folder + "/meta.json") || fm.fileExists(atPath: jsonl) {
        return (folder, jsonl)
      }
      // 兼容房间名与净化后目录名不同时按 meta.room 匹配
      for name in ((try? fm.contentsOfDirectory(atPath: archiveDir)) ?? []) where !name.hasPrefix(".") && !name.hasSuffix(".jsonl") {
        let candDir = archiveDir + "/" + name
        if let data = fm.contents(atPath: candDir + "/meta.json"),
           (try? JSONDecoder().decode(ChatMeta.self, from: data))?.room == room {
          return (candDir, archiveDir + "/" + name + ".jsonl")
        }
      }
    }
    return nil
  }

  /// 消息记录文件：群是群文件夹里的 `chat.jsonl`，旧私聊归档在 `projects/<项目>/chats/dm-archive/<房间>.jsonl`
  public static func jsonlPath(room: String, kind: ChatKind) -> String {
    if kind == .group {
      return groupDir(room: room) + "/" + HaiyinPaths.groupLogName
    }
    if let hit = dmArchiveLocation(room: room) {
      return hit.jsonl
    }
    return HaiyinPaths.projectDMArchiveDir(HaiyinPaths.miscProject) + "/" + HaiyinPaths.sanitizeFileName(room) + ".jsonl"
  }

  /// 长消息、meta.json 所在文件夹：群是群文件夹，旧私聊归档在 `projects/<项目>/chats/dm-archive/<房间>/`
  public static func roomDir(room: String, kind: ChatKind) -> String {
    if kind == .group {
      return groupDir(room: room)
    }
    if let hit = dmArchiveLocation(room: room) {
      return hit.dir
    }
    return HaiyinPaths.projectDMArchiveDir(HaiyinPaths.miscProject) + "/" + HaiyinPaths.sanitizeFileName(room)
  }

  public static func metaPath(room: String, kind: ChatKind) -> String {
    roomDir(room: room, kind: kind) + "/meta.json"
  }

  public static func messageBodyPath(room: String, kind: ChatKind, seq: Int) -> String {
    roomDir(room: room, kind: kind) + "/\(seq).md"
  }

  /// 新群放哪的规则（迁移和建群共用）：标了项目（`meta.project`），或群名就是已知项目名 → `<项目>/chats/`；
  /// 其余是跨项目群 → `groups/<群名>/`。项目名撞上 dm、groups、misc 等固定目录的、以及「其他」群也放 `groups/`
  public static func groupHome(room: String, project: String?, knownProjects: Set<String>) -> String {
    if isGlobalRoom(room) {
      return HaiyinPaths.crossGroupDir(globalRoomName)
    }
    let marked = project.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    if let p = marked ?? (knownProjects.contains(room) ? room : nil), isProjectFolderName(p) {
      return HaiyinPaths.projectChatsDir(p)
    }
    return HaiyinPaths.crossGroupDir(room)
  }

  /// 这个项目能不能有自己的项目文件夹：「其他」是收容旧私聊的群，不是真项目，放 `groups/`（子文件夹也不用中文名）
  static func isProjectFolderName(_ project: String) -> Bool {
    project != otherProjectName && HaiyinPaths.isUsableProjectName(project)
  }

  /// 判断「群名是不是项目名」用的项目清单：members.json 成员的项目 + config.json 工作区名
  public static func placementProjects(members: [MemberRecord]? = nil) -> Set<String> {
    var set = Set<String>()
    for m in members ?? MemberStore.load() where !m.isAutoOnly {
      if let p = m.project, !p.isEmpty { set.insert(p) }
    }
    set.formUnion(configuredWorkspaceNames())
    return set
  }

  private static let groupDirLock = NSLock()
  nonisolated(unsafe) private static var groupDirCache: [String: String] = [:]

  /// 群文件夹：先找磁盘上已有的（项目群看 `<群名>/chats/`、`<项目>·项目群` 看 `<项目>/chats/`，再看 `groups/`），
  /// 都没有就是新群，按 `groupHome` 的规则定（建群时可带项目提示）。找到的结果按文稿目录缓存，文件被挪走会重新找
  public static func groupDir(room: String, projectHint: String? = nil) -> String {
    if isGlobalRoom(room) {
      return HaiyinPaths.crossGroupDir(globalRoomName)
    }
    let cacheKey = HaiyinPaths.documentsDir + "|" + room
    groupDirLock.lock()
    let cached = groupDirCache[cacheKey]
    groupDirLock.unlock()
    if let cached, holdsRoom(cached, room: room) { return cached }

    var guesses: [String] = []
    let suffix = "·项目群"
    for p in [projectHint, room, room.hasSuffix(suffix) ? String(room.dropLast(suffix.count)) : nil]
    where p.map(isProjectFolderName) == true {
      guesses.append(HaiyinPaths.projectChatsDir(p!))
    }
    guesses.append(HaiyinPaths.crossGroupDir(room))
    if let found = guesses.first(where: { holdsRoom($0, room: room) }) {
      groupDirLock.lock()
      groupDirCache[cacheKey] = found
      groupDirLock.unlock()
      return found
    }
    // 新群：还没落盘，不进缓存（建好之后下次按文件就能找到）。
    // 项目文件夹已被别的群占了（极少见：同名跨项目群），新群改放 groups/
    let home = groupHome(room: room, project: projectHint, knownProjects: placementProjects())
    if home != HaiyinPaths.crossGroupDir(room), occupiedByOtherRoom(home, room: room) {
      return HaiyinPaths.crossGroupDir(room)
    }
    return home
  }

  /// 这个文件夹里存的是不是这个群：有 meta.json 就看 room 字段，没有 meta 只要有 chat.jsonl 也算
  private static func holdsRoom(_ dir: String, room: String) -> Bool {
    let fm = FileManager.default
    if let data = fm.contents(atPath: dir + "/meta.json") {
      return (try? JSONDecoder().decode(ChatMeta.self, from: data))?.room == room
    }
    return fm.fileExists(atPath: dir + "/" + HaiyinPaths.groupLogName)
  }

  private static func occupiedByOtherRoom(_ dir: String, room: String) -> Bool {
    let fm = FileManager.default
    guard fm.fileExists(atPath: dir + "/meta.json") || fm.fileExists(atPath: dir + "/" + HaiyinPaths.groupLogName) else {
      return false
    }
    return !holdsRoom(dir, room: room)
  }

  /// 群文件夹没有 meta.json 时用的群名：项目群文件夹 `projects/<项目>/chats` 取项目名，跨项目群取文件夹名
  static func fallbackRoomName(folder: String) -> String {
    let url = URL(fileURLWithPath: folder)
    return url.lastPathComponent == "chats" && url.deletingLastPathComponent().deletingLastPathComponent().path
      == URL(fileURLWithPath: HaiyinPaths.projectsDir).path
      ? url.deletingLastPathComponent().lastPathComponent
      : url.lastPathComponent
  }

  /// 消息 `file` 字段里记的长文路径：相对文稿目录 `~/Documents/海印/`（如 `projects/<项目>/chats/N.md`、`groups/<群>/N.md`），
  /// 新旧写法都交给 `bodyFilePath` 解析
  public static func relativeBodyPath(room: String, kind: ChatKind, seq: Int) -> String {
    let abs = messageBodyPath(room: room, kind: kind, seq: seq)
    let root = HaiyinPaths.documentsDir + "/"
    return abs.hasPrefix(root) ? String(abs.dropFirst(root.count)) : abs
  }

  /// 消息 `file` 字段 → 长文绝对路径（历史消息里的旧路径由 `HistoryPaths.resolveBodyFile` 统一映射）
  public static func bodyFilePath(_ rel: String) -> String {
    HistoryPaths.resolveBodyFile(rel)
  }

  /// 全部群的消息记录文件（群文件夹里的 `chat.jsonl`），只列存在的，带上房间名和类型。
  /// 旧私聊已归档为只读，不再作为活跃收件箱监听源。
  public static func roomLogFiles() -> [(path: String, room: String, kind: ChatKind)] {
    let fm = FileManager.default
    var out: [(String, String, ChatKind)] = []
    func roomName(metaFile: String, fallback: String) -> String {
      fm.contents(atPath: metaFile).flatMap { try? JSONDecoder().decode(ChatMeta.self, from: $0) }?.room ?? fallback
    }
    for dir in HaiyinPaths.groupFolders() {
      let log = dir + "/" + HaiyinPaths.groupLogName
      guard fm.fileExists(atPath: log) else { continue }
      out.append((log, roomName(metaFile: dir + "/meta.json", fallback: fallbackRoomName(folder: dir)), .group))
    }
    return out
  }

  /// 生成两人私聊的标准房间名（按「工作区 + 排序后的两人名」，确保双向私聊落入同一文件且不与其他工人串频）
  public static func dmRoomName(workspace: String, memberA: String, memberB: String) -> String {
    let pair = [memberA, memberB]
      .map { HaiyinPaths.sanitizeFileName($0) }
      .sorted()
      .joined(separator: "-")
    let ws = HaiyinPaths.sanitizeFileName(workspace.isEmpty ? "dm" : workspace)
    return "\(ws)-\(pair)"
  }

  // MARK: - 查找与列表

  public static func loadMeta(room: String, kind: ChatKind) -> ChatMeta? {
    ensureChatsMigrated()
    return (try? HaiyinDatabase.shared())?.loadChatRoom(room: room, kind: kind)
  }

  /// 先按群聊找，再按私聊找
  public static func findRoom(_ name: String) -> ChatMeta? {
    if let g = loadMeta(room: name, kind: .group) { return g }
    if let d = loadMeta(room: name, kind: .dm) { return d }
    return nil
  }

  public static func saveMeta(_ meta: ChatMeta) throws {
    guard meta.kind == .group else {
      throw HaiyinError.invalidArgument("旧私聊已转为只读归档，不能修改，请改在项目群里 @ 对方")
    }
    ensureChatsMigrated()
    try HaiyinDatabase.shared().upsertChatRoom(meta)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(meta)
    try HaiyinPaths.atomicWrite(data, to: metaPath(room: meta.room, kind: meta.kind))
  }

  /// 列出全部群聊和私聊（按最后更新时间倒序）
  public static func listAllRooms() -> [RoomSummary] {
    ensureChatsMigrated()
    return ((try? HaiyinDatabase.shared())?.loadChatRooms() ?? []).map { meta in
      let messages = readMessages(room: meta.room, kind: meta.kind)
      return RoomSummary(meta: meta, messageCount: messages.count, lastMessage: messages.last)
    }.sorted { $0.meta.updatedAt > $1.meta.updatedAt }
  }

  /// 房间消息缓存的键：`<kind>|<room>`
  private static func roomKey(room: String, kind: ChatKind) -> String { "\(kind.rawValue)|\(room)" }

  /// 扫一遍所有房间：每个 .jsonl 只读一次，顺手把读到的消息按房间留下来，给时间线复用（T26）
  private static func scanRooms() -> (rooms: [RoomSummary], messages: [String: [ChatMessage]]) {
    ensureChatsMigrated()
    var results: [RoomSummary] = []
    var cache: [String: [ChatMessage]] = [:]
    for meta in (try? HaiyinDatabase.shared())?.loadChatRooms() ?? [] {
      let msgs = readMessages(room: meta.room, kind: meta.kind)
      cache[roomKey(room: meta.room, kind: meta.kind)] = msgs
      results.append(RoomSummary(meta: meta, messageCount: msgs.count, lastMessage: msgs.last))
    }
    return (results.sorted { $0.meta.updatedAt > $1.meta.updatedAt }, cache)
  }

  /// App 群聊页一次读盘拿齐（T26）：所有房间只读一遍，同时给出左栏群列表和每个群的完整时间线，
  /// 不再「先列群读一遍、再逐群拼时间线又读一遍、再给选中的群读第三遍」。只读，不改任何文件。
  public struct Snapshot: Sendable {
    public var threads: [ChatThread]
    /// 键是 `ChatThread.id`
    public var timelines: [String: [TimelineItem]]
  }

  public static func loadSnapshot(members: [MemberRecord]? = nil) -> Snapshot {
    let scan = scanRooms()
    let threads = listThreads(rooms: scan.rooms, members: members ?? MemberStore.load())
    var timelines: [String: [TimelineItem]] = [:]
    for t in threads {
      timelines[t.id] = buildTimeline(of: t) { meta in
        scan.messages[roomKey(room: meta.room, kind: meta.kind)] ?? readMessages(room: meta.room, kind: meta.kind)
      }
    }
    return Snapshot(threads: threads, timelines: timelines)
  }

  // MARK: - 创建

  public static func createRoom(
    room: String,
    kind: ChatKind,
    topic: String,
    creator: String,
    members: [String],
    workspace: String? = nil,
    memberProjects: [String: String]? = nil,
    project: String? = nil
  ) throws -> ChatMeta {
    guard kind == .group else {
      throw HaiyinError.invalidArgument("已取消新建点对点私聊，请改在全局 AI 群里 @ 对方")
    }
    if loadMeta(room: room, kind: kind) != nil {
      throw HaiyinError.roomAlreadyExists(room)
    }
    var uniqueMembers: [String] = []
    for m in ([creator] + members) {
      let clean = m.trimmingCharacters(in: .whitespacesAndNewlines)
      if !clean.isEmpty && !uniqueMembers.contains(clean) {
        uniqueMembers.append(clean)
      }
    }
    let meta = ChatMeta(
      room: room,
      kind: kind,
      topic: topic,
      creator: creator,
      members: uniqueMembers,
      workspace: workspace,
      project: project,
      memberProjects: memberProjects
    )
    // 项目群按项目提示落到 `<项目>/chats/`（项目还没登记进 members / config 时也不会误进 groups/）
    let dir = kind == .group ? groupDir(room: room, projectHint: project) : roomDir(room: room, kind: kind)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try HaiyinPaths.atomicWrite(try encoder.encode(meta), to: dir + "/meta.json")
    try HaiyinDatabase.shared().upsertChatRoom(meta)
    return meta
  }

  // MARK: - 读写消息与防刷屏统计

  public static func readMessages(room: String, kind: ChatKind, limit: Int? = nil) -> [ChatMessage] {
    ensureChatsMigrated()
    let base = (try? HaiyinDatabase.shared())?.loadChatMessages(room: room, kind: kind, limit: limit) ?? []
    let receipts = readReceipts(room: room, kind: kind)
    var list: [ChatMessage] = []
    for var msg in base {
        if let pending = msg.inbox, !pending.isEmpty,
           let readers = receipts[msg.seq], !readers.isEmpty {
          let readLower = Set(readers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
          let remaining = pending.filter { !readLower.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
          msg.inbox = remaining.isEmpty ? nil : remaining
        }
      list.append(msg)
    }
    if let limit, limit > 0, list.count > limit {
      return Array(list.suffix(limit))
    }
    return list
  }

  // MARK: - 群消息逐条已读回执（T100：不改写只增不改的 chat.jsonl，运行态落在 ~/.haiyin/state/chat-reads/）

  private static func readReceiptKey(room: String, kind: ChatKind) -> String {
    let raw = "\(kind.rawValue)__\(room.trimmingCharacters(in: .whitespacesAndNewlines))"
    if !raw.isEmpty,
       !raw.hasPrefix("."),
       raw.utf8.count <= 120,
       raw.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil {
      return raw
    }
    let prefix = HaiyinPaths.sanitizeFileName(raw).prefix(32)
    let hash = SHA256.hash(data: Data(raw.utf8))
      .prefix(8)
      .map { String(format: "%02x", $0) }
      .joined()
    let safePrefix = prefix.hasPrefix(".") ? "_" + prefix : String(prefix)
    return safePrefix.isEmpty ? "room-\(hash)" : "\(safePrefix)-\(hash)"
  }

  public static func readReceiptPath(room: String, kind: ChatKind = .group) -> String {
    HaiyinPaths.chatReadsDir + "/" + readReceiptKey(room: room, kind: kind) + ".json"
  }

  /// 为指定房间与序号记录已读成员（幂等追加、原子落盘，不影响其他成员）。
  public static func markMessageRead(
    room: String,
    kind: ChatKind = .group,
    seq: Int,
    readers: [String]
  ) throws {
    guard seq > 0 else { return }
    let cleanReaders = readers
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    guard !cleanReaders.isEmpty else { return }

    try HaiyinPaths.ensureDir(HaiyinPaths.chatReadsDir)
    let path = readReceiptPath(room: room, kind: kind)
    try withReadReceiptLock(path) {
      var map = loadRawReadReceipts(at: path)
      let key = String(seq)
      var existing = map[key] ?? []
      var seen = Set(existing.map { $0.lowercased() })
      var changed = false
      for r in cleanReaders {
        let low = r.lowercased()
        if seen.insert(low).inserted {
          existing.append(r)
          changed = true
        }
      }
      guard changed else { return }
      map[key] = existing.sorted()
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      let data = try encoder.encode(map)
      try HaiyinPaths.atomicWrite(data, to: path)
    }
  }

  /// 读取某房间的逐条已读回执映射（seq -> 已读成员标识列表）。
  public static func readReceipts(room: String, kind: ChatKind = .group) -> [Int: [String]] {
    let raw = loadRawReadReceipts(at: readReceiptPath(room: room, kind: kind))
    guard !raw.isEmpty else { return [:] }
    var out: [Int: [String]] = [:]
    out.reserveCapacity(raw.count)
    for (k, v) in raw {
      if let seq = Int(k), !v.isEmpty {
        out[seq] = v
      }
    }
    return out
  }

  /// 判断单条群消息是否已对指定成员（或成员别名集合中任意一个）标已读。
  public static func isMessageRead(room: String, kind: ChatKind = .group, seq: Int, by reader: String) -> Bool {
    let clean = reader.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return false }
    return isMessageRead(room: room, kind: kind, seq: seq, byAnyOf: [clean])
  }

  public static func isMessageRead(room: String, kind: ChatKind = .group, seq: Int, byAnyOf readers: Set<String>) -> Bool {
    guard seq > 0, !readers.isEmpty else { return false }
    guard let recorded = readReceipts(room: room, kind: kind)[seq], !recorded.isEmpty else { return false }
    let want = Set(readers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
    return recorded.contains { want.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
  }

  /// 清理某房间的已读回执文件（移入回收站后避免同名新建房间沿用旧序号回执）。
  public static func clearReadReceipts(room: String, kind: ChatKind = .group) {
    let path = readReceiptPath(room: room, kind: kind)
    try? FileManager.default.removeItem(atPath: path)
    try? FileManager.default.removeItem(atPath: path + ".lock")
  }

  private static func loadRawReadReceipts(at path: String) -> [String: [String]] {
    guard let data = FileManager.default.contents(atPath: path),
          let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else {
      return [:]
    }
    return decoded
  }

  private static func withReadReceiptLock(_ path: String, _ work: () throws -> Void) throws {
    let fd = open(path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer {
      flock(fd, LOCK_UN)
      close(fd)
    }
    while flock(fd, LOCK_EX) != 0 {
      if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    try work()
  }

  /// 读取单条消息的完整正文（如果落盘到 `<seq>.md`，自动读取磁盘内容）
  public static func fullText(of message: ChatMessage) -> String {
    ensureChatsMigrated()
    let stored = (try? HaiyinDatabase.shared())?.loadAllStoredChatMessages().first(where: {
      $0.seq == message.seq && $0.message.ts == message.ts && $0.message.from == message.from && $0.message.text == message.text
    })?.bodyText
    return stored ?? bodyFileText(of: message) ?? message.text
  }

  private static func bodyFileText(of message: ChatMessage) -> String? {
    guard let rel = message.file, !rel.isEmpty else { return nil }
    let fullPath = bodyFilePath(rel)
    if let body = try? String(contentsOfFile: fullPath, encoding: .utf8), !body.isEmpty {
      return body
    }
    return nil
  }

  /// 追加一条消息（正文含换行或超 300 字自动落盘到 `<seq>.md`）
  public static func appendMessage(
    room: String,
    kind: ChatKind,
    from: String,
    to: [String],
    body: String,
    delivered: Bool,
    error: String? = nil,
    project: String? = nil,
    inbox: [String]? = nil,
    mentions: [String]? = nil,
    ask: AskReference? = nil
  ) throws -> (message: ChatMessage, bodyAbsolutePath: String?) {
    guard kind == .group else {
      throw HaiyinError.invalidArgument("旧私聊已转为只读归档，不能继续发言，请改在全局 AI 群里 @ 对方")
    }
    let resolvedProject: String? = {
      if let explicit = project?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
        return explicit
      }
      let low = from.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if low.isEmpty || low == "system" || low == "user" || low == "站长" || low == "haiyin" {
        return nil
      }
      if let hit = MemberStore.load().first(where: { $0.id.lowercased() == low || $0.name.lowercased() == low }),
         let p = hit.project?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
        return p
      }
      return nil
    }()
    // App 回答与命令行发言可能同时发生，取号和追加必须在同一把锁内。
    let dir = roomDir(room: room, kind: kind)
    try HaiyinPaths.ensureDir(dir)
    var roomProject: String?
    let (msg, absFile): (ChatMessage, String?) = try {
      let lock = open(dir + "/.append.lock", O_CREAT | O_RDWR, 0o600)
      guard lock >= 0 else { throw POSIXError(.EIO) }
      defer { close(lock) }
      guard flock(lock, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
      ensureChatsMigrated()
      let database = try HaiyinDatabase.shared()
      let nextSeq = database.maxChatSeq(room: room, kind: kind) + 1
      let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)

      var storedText = trimmed
      var relFile: String?
      var absFile: String?

      let needsFile = trimmed.count > maxInlineChars || trimmed.contains("\n") || trimmed.contains("\r")
      if needsFile && from != "system" {
        let abs = messageBodyPath(room: room, kind: kind, seq: nextSeq)
        let rel = relativeBodyPath(room: room, kind: kind, seq: nextSeq)
        try HaiyinPaths.atomicWrite(Data(trimmed.utf8), to: abs)
        relFile = rel
        absFile = abs
        let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? trimmed
        storedText = firstLine.count > 120 ? String(firstLine.prefix(120)) + "…" : firstLine
      }

      var msg = ChatMessage(
        seq: nextSeq,
        ts: HaiyinTime.nowISO(),
        from: from,
        to: to,
        text: storedText,
        file: relFile,
        delivered: delivered,
        error: error,
        project: resolvedProject,
        inbox: (inbox?.isEmpty == false) ? inbox : nil,
        mentions: (mentions?.isEmpty == false) ? mentions : nil
      )

      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      msg.ask = ask
      let lineData = try encoder.encode(msg)
      guard let line = String(data: lineData, encoding: .utf8) else {
        throw HaiyinError.invalidArgument("消息编码失败")
      }
      try HaiyinPaths.appendLine(line, to: jsonlPath(room: room, kind: kind))
      try database.insertChatMessage(room: room, kind: kind, message: msg, bodyText: trimmed)

      if var meta = loadMeta(room: room, kind: kind) {
        roomProject = meta.project
        if from != "system" && !meta.members.contains(from) {
          meta.members.append(from)
        }
        for target in to where target != "system" && !meta.members.contains(target) {
          meta.members.append(target)
        }
        meta.updatedAt = msg.ts
        try? saveMeta(meta)
      }
      return (msg, absFile)
    }()

    // 释放群聊文件锁后再发布到 MQ，避免嵌套锁顺序冲突；带 mentions 的非系统消息一律入 event Topic。
    if from != "system", let mentionList = msg.mentions, !mentionList.isEmpty {
      publishMentionToMQ(
        room: room,
        kind: kind,
        roomProject: roomProject,
        message: msg,
        bodyAbsolutePath: absFile,
        mentions: mentionList
      )
    }

    return (msg, absFile)
  }

  /// 将群聊 `@` 消息发布到统一 `event` Topic（幂等 key：`chat:<room>:<seq>`）。
  /// `brain:<项目>` 路由目标优先取房间项目与发言人项目（全局 AI 群下 `meta.project` 为空，由消息/发言人项目算出）。
  private static func publishMentionToMQ(
    room: String,
    kind: ChatKind,
    roomProject: String?,
    message: ChatMessage,
    bodyAbsolutePath: String?,
    mentions: [String]
  ) {
    let members = MemberStore.load()
    let senderLow = message.from.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let senderProject = members
      .first(where: { $0.id.lowercased() == senderLow || $0.name.lowercased() == senderLow })?
      .project?.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanRoomProject = roomProject?.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanMessageProject = message.project?.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectiveProject = [cleanMessageProject, cleanRoomProject, senderProject]
      .compactMap { $0 }
      .first(where: { !$0.isEmpty })

    var targets: [String] = []
    func addTarget(_ value: String?) {
      guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return }
      if !targets.contains(v) { targets.append(v) }
    }

    for raw in mentions {
      let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty else { continue }
      let low = clean.lowercased()
      if let hit = members.first(where: { $0.id.lowercased() == low || $0.name.lowercased() == low }) {
        addTarget(hit.id)
        if hit.name != hit.id { addTarget(hit.name) }
        if hit.role != .none {
          addTarget("role:\(hit.role.rawValue)")
        }
        if RoleStore.isBrain(hit.role) {
          addTarget("role:brain")
          if let rp = cleanRoomProject, !rp.isEmpty { addTarget("brain:\(rp)") }
          if let ep = effectiveProject, !ep.isEmpty { addTarget("brain:\(ep)") }
          if let mp = hit.project, !mp.isEmpty { addTarget("brain:\(mp)") }
        }
      } else {
        addTarget(clean)
      }
    }
    guard !targets.isEmpty else { return }

    let flat = message.text
      .split(whereSeparator: \.isNewline)
      .joined(separator: " ")
    let summary = flat.count > 160 ? String(flat.prefix(160)) + "…" : flat
    var payload: [String: String] = [
      "room": room,
      "seq": String(message.seq),
      "kind": kind.rawValue,
      "mentions": mentions.joined(separator: ","),
    ]
    if let ep = effectiveProject, !ep.isEmpty {
      payload["project"] = ep
    }

    let input = MQEventInput(
      kind: .mention,
      priority: .urgent,
      from: message.from,
      to: targets,
      project: effectiveProject,
      room: room,
      summary: summary,
      file: bodyAbsolutePath,
      payload: payload,
      dedupeKey: "chat:\(room):\(message.seq)",
      ts: message.ts
    )
    _ = try? MQStore.shared.publish(topic: MQStore.defaultTopic, eventInput: input)
  }

  /// 把一条已写入的消息原地改成「已投递」（T14：发言先记成未投递，确认送到后再改）。
  ///
  /// 不整份重写 jsonl（别的 haiyin 可能同时在追加），只在这一行里把 `"delivered":false`
  /// 原地覆盖成等长的 `"delivered":true `（JSON 允许多一个空格），对并发追加完全无影响。
  /// 返回 true 表示改成功；找不到这一行（被人改过等）返回 false，不报错。
  @discardableResult
  public static func markDelivered(room: String, kind: ChatKind, message: ChatMessage) throws -> Bool {
    guard !message.delivered else { return true }
    ensureChatsMigrated()
    var deliveredMessage = message
    deliveredMessage.delivered = true
    try HaiyinDatabase.shared().updateChatMessage(room: room, kind: kind, message: deliveredMessage)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let lineData = try encoder.encode(message)
    let oldField = Data(#""delivered":false"#.utf8)
    let newField = Data(#""delivered":true "#.utf8)
    guard oldField.count == newField.count,
          let fieldInLine = lineData.range(of: oldField) else { return false }

    let path = jsonlPath(room: room, kind: kind)
    guard let fileData = FileManager.default.contents(atPath: path),
          let lineRange = fileData.range(of: lineData, options: .backwards) else { return true }
    let offset = lineRange.lowerBound + (fieldInLine.lowerBound - lineData.startIndex)

    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seek(toOffset: UInt64(offset - fileData.startIndex))
    try handle.write(contentsOf: newField)
    return true
  }

  /// 计算某成员在当前滑动时间窗口内是否超过发言速率上限（不含 system 消息，不看对方有没有回复）。
  /// 未超限返回 nil；超限返回需要等待的秒数（向上取整，至少 1 秒）。
  public static func rateLimitWaitSeconds(
    messages: [ChatMessage],
    sender: String,
    now: Date = Date(),
    config: RateLimitConfig = loadRateLimitConfig()
  ) -> Int? {
    let window = TimeInterval(max(1, config.windowSeconds))
    let limit = max(1, config.maxMessages)
    let cutoff = now.addingTimeInterval(-window)

    var recentTimes: [Date] = []
    for msg in messages where msg.from == sender {
      guard let ts = HaiyinTime.parse(msg.ts) else { continue }
      if ts > cutoff {
        recentTimes.append(ts)
      }
    }

    guard recentTimes.count >= limit else { return nil }
    recentTimes.sort()
    // 窗口内已有 >= limit 条，要等最老的那条滚出窗口后才空出名额
    let pivot = recentTimes[recentTimes.count - limit]
    let expireAt = pivot.addingTimeInterval(window)
    let remaining = expireAt.timeIntervalSince(now)
    return max(1, Int(ceil(remaining)))
  }

  /// 从正文中解析 `@名字`（仅匹配群成员中真实存在的名字或 id）。
  /// 名字后面紧跟字母、数字、`-`、`_`、`.` 的不算（免得 `@claude-haiyin-2` 把 `claude-haiyin` 也算进去）
  public static func parseMentions(in text: String, validNames: [String]) -> [String] {
    var matched: [String] = []
    // 长名字先匹配，同一处 @ 只算最长的那个
    let names = validNames.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
    var claimed: [Range<String.Index>] = []
    for name in names where !matched.contains(name) {
      var searchFrom = text.startIndex
      while let r = text.range(of: "@" + name, range: searchFrom..<text.endIndex) {
        searchFrom = r.upperBound
        if claimed.contains(where: { $0.overlaps(r) }) { continue }
        if r.upperBound < text.endIndex {
          let next = text[r.upperBound]
          if next.isLetter || next.isNumber || next == "-" || next == "_" || (next == "." && text.index(after: r.upperBound) < text.endIndex && !text[text.index(after: r.upperBound)].isWhitespace) {
            continue
          }
        }
        claimed.append(r)
        matched.append(name)
        break
      }
    }
    // 按在正文里出现的先后排
    return matched.sorted { a, b in
      (text.range(of: "@" + a)?.lowerBound ?? text.endIndex) < (text.range(of: "@" + b)?.lowerBound ?? text.endIndex)
    }
  }

  // MARK: - 项目群（T19：每个项目默认一个群，旧私聊只读并入）

  /// 不属于任何已知项目、或跨项目的旧私聊归到这个群
  public static let otherProjectName = "其他"

  /// 已知的项目名：members.json 里登记的项目 + config.json 的工作区 + 已有的项目群
  public static func knownProjects(rooms: [RoomSummary]? = nil, members: [MemberRecord]? = nil) -> Set<String> {
    var set = Set<String>()
    for m in members ?? MemberStore.load() where !m.isAutoOnly {
      if let p = m.project, !p.isEmpty { set.insert(p) }
    }
    set.formUnion(configuredWorkspaceNames())
    for r in rooms ?? listAllRooms() {
      if let p = r.meta.project, !p.isEmpty { set.insert(p) }
    }
    return set
  }

  private struct WorkspaceNamesFile: Decodable {
    struct Item: Decodable { var name: String? }
    var workspaces: [Item]?
  }

  /// config.json 里配置的工作区名字（只读）
  public static func configuredWorkspaceNames() -> [String] {
    guard let data = FileManager.default.contents(atPath: HaiyinPaths.configFile),
          let parsed = try? JSONDecoder().decode(WorkspaceNamesFile.self, from: data) else { return [] }
    return (parsed.workspaces ?? []).compactMap { $0.name }.filter { !$0.isEmpty }
  }

  /// 全局 AI 群（T102）：不存在时在 `~/Documents/海印/groups/ai/` 自动创建，所有跨项目 AI 对话统一落这里。
  public static func ensureGlobalRoom() throws -> ChatMeta {
    if let existing = loadMeta(room: globalRoomName, kind: .group) { return existing }
    let members = MemberStore.load()
      .filter { !$0.isAutoOnly && !($0.project.map(isWechatflowRoom) == true) }
      .map(\.name)
    do {
      var meta = try createRoom(
        room: globalRoomName,
        kind: .group,
        topic: "全局 AI 群",
        creator: "system",
        members: members
      )
      meta.members.removeAll { $0 == "system" }
      try saveMeta(meta)
      return meta
    } catch HaiyinError.roomAlreadyExists {
      if let existing = loadMeta(room: globalRoomName, kind: .group) { return existing }
      throw HaiyinError.roomAlreadyExists(globalRoomName)
    }
  }

  /// 项目群的房间（没有就建一个，群名=项目名）。T102 起主要给独立保留的微信流群及历史兼容使用。
  public static func ensureProjectRoom(project rawProject: String) throws -> ChatMeta {
    let project = rawProject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? otherProjectName
      : rawProject.trimmingCharacters(in: .whitespacesAndNewlines)
    if let existing = projectRoom(project: project) { return existing }
    let room = projectRoomName(project: project)
    let members = MemberStore.load()
      .filter { !$0.isAutoOnly && $0.project == project }
      .map(\.name)
    do {
      var meta = try createRoom(
        room: room,
        kind: .group,
        topic: project == otherProjectName ? "不属于具体项目的讨论" : "\(project) 项目群",
        creator: "system",
        members: members,
        workspace: project,
        project: project
      )
      meta.members.removeAll { $0 == "system" }
      try saveMeta(meta)
      return meta
    } catch HaiyinError.roomAlreadyExists {
      // 别的 haiyin 刚好同时建好了
      if let existing = projectRoom(project: project) { return existing }
      throw HaiyinError.roomAlreadyExists(room)
    }
  }

  /// 已有的项目群（没人说过话时可能还没有）
  public static func projectRoom(project: String) -> ChatMeta? {
    for name in [project, project + "·项目群"] {
      if let meta = loadMeta(room: name, kind: .group), meta.project == project { return meta }
    }
    return nil
  }

  private static func projectRoomName(project: String) -> String {
    if let taken = loadMeta(room: project, kind: .group), taken.project != project {
      return project + "·项目群"
    }
    return project
  }

  /// 旧私聊归哪个项目群：按当时记的 workspace（=收件人所在项目），是已知项目就归它，否则归「其他」
  public static func legacyProject(of meta: ChatMeta, known: Set<String>) -> String {
    if let ws = meta.workspace, known.contains(ws) { return ws }
    return otherProjectName
  }

  /// 左栏一项：项目群（含并进来的旧私聊）或跨项目群
  public struct ChatThread: Hashable, Sendable, Identifiable {
    /// `project|<项目>` 或 `group|<群名>`
    public var id: String
    public var title: String
    /// 项目群才有
    public var project: String?
    /// 项目群房间（还没人发言时为 nil）或跨项目群
    public var meta: ChatMeta?
    /// 并进来的旧私聊（只读显示，原文件不动）
    public var legacyRooms: [ChatMeta]
    public var messageCount: Int
    public var lastMessage: ChatMessage?

    public init(
      id: String, title: String, project: String?, meta: ChatMeta?, legacyRooms: [ChatMeta],
      messageCount: Int, lastMessage: ChatMessage?
    ) {
      self.id = id
      self.title = title
      self.project = project
      self.meta = meta
      self.legacyRooms = legacyRooms
      self.messageCount = messageCount
      self.lastMessage = lastMessage
    }

    public var isProjectGroup: Bool { project != nil }
    public var isGlobal: Bool { !isProjectGroup && meta?.room == ChatStore.globalRoomName }
    public var isWechatflow: Bool {
      project.map(ChatStore.isWechatflowRoom) == true
        || meta.map { ChatStore.isWechatflowRoom($0.room) } == true
    }
    /// 旧项目群、旧跨项目群及仅含旧私聊的群均为只读归档
    public var isArchived: Bool { !isGlobal && !isWechatflow }
    public var lastDate: Date? { HaiyinTime.parse(lastMessage?.ts) ?? HaiyinTime.parse(meta?.updatedAt) }
  }

  /// 时间线里的一条：带上它来自哪个文件（项目群本身 / 旧私聊）
  public struct TimelineItem: Hashable, Sendable, Identifiable {
    public var room: String
    public var kind: ChatKind
    public var message: ChatMessage
    /// 来自旧私聊时：那段私聊的标题（如「claude-haiyin ↔ Claude · T19」）
    public var legacyTopic: String?

    public var id: String { "\(kind.rawValue)|\(room)|\(message.seq)" }
    public var isLegacy: Bool { kind == .dm }
  }

  /// 列出 App 左栏要显示的全部群：全局 AI 群、微信流群，以及磁盘上已有的只读归档旧群（含并入的旧私聊）。
  /// 排序：全局 AI 群第一、微信流第二、其余归档群按最后发言时间倒序。只读，不改任何文件。
  public static func listThreads(rooms: [RoomSummary]? = nil, members: [MemberRecord]? = nil) -> [ChatThread] {
    let allRooms = rooms ?? listAllRooms()
    let memberList = members ?? MemberStore.load()
    let known = knownProjects(rooms: allRooms, members: memberList)

    var projectNames = Set<String>()
    var projectMeta: [String: RoomSummary] = [:]
    var legacy: [String: [RoomSummary]] = [:]
    var crossProjectRooms: [RoomSummary] = []
    for r in allRooms {
      if r.meta.kind == .dm {
        let p = legacyProject(of: r.meta, known: known)
        legacy[p, default: []].append(r)
        projectNames.insert(p)
      } else if let p = r.meta.project {
        projectMeta[p] = r
        projectNames.insert(p)
      } else {
        crossProjectRooms.append(r)
      }
    }

    var threads: [ChatThread] = []
    for p in projectNames {
      let main = projectMeta[p]
      let olds = legacy[p] ?? []
      var last: ChatMessage? = main?.lastMessage
      for o in olds {
        guard let m = o.lastMessage else { continue }
        if last == nil || (HaiyinTime.parse(m.ts) ?? .distantPast) > (HaiyinTime.parse(last!.ts) ?? .distantPast) {
          last = m
        }
      }
      threads.append(ChatThread(
        id: "project|" + p,
        title: main?.meta.room ?? p,
        project: p,
        meta: main?.meta,
        legacyRooms: olds.map(\.meta).sorted { $0.createdAt < $1.createdAt },
        messageCount: (main?.messageCount ?? 0) + olds.reduce(0) { $0 + $1.messageCount },
        lastMessage: last
      ))
    }
    for t in crossProjectRooms {
      let displayTitle = isGlobalRoom(t.meta.room) ? globalRoomTitle : t.meta.room
      threads.append(ChatThread(
        id: "group|" + t.meta.room,
        title: displayTitle,
        project: nil,
        meta: t.meta,
        legacyRooms: [],
        messageCount: t.messageCount,
        lastMessage: t.lastMessage
      ))
    }
    func priority(_ t: ChatThread) -> Int {
      if t.isGlobal { return 0 }
      if t.isWechatflow { return 1 }
      return 2
    }
    return threads.sorted { a, b in
      let pa = priority(a)
      let pb = priority(b)
      if pa != pb { return pa < pb }
      switch (a.lastDate, b.lastDate) {
      case let (x?, y?) where x != y: return x > y
      case (.some, nil): return true
      case (nil, .some): return false
      default:
        // 都没消息：「其他」排最后，其余按名字
        if (a.project == otherProjectName) != (b.project == otherProjectName) { return b.project == otherProjectName }
        return a.title.localizedStandardCompare(b.title) == .orderedAscending
      }
    }
  }

  /// 某个项目的群：旧项目群房间 + 并进来的旧私聊（只读拼起来显示）
  public static func projectThread(project: String) -> ChatThread? {
    listThreads().first { $0.project == project }
  }

  /// 某个项目的完整时间线：合并历史项目群（含旧私聊）与全局 AI 群中带该项目标签的消息（供全景协作时间线使用）。
  public static func projectTimeline(project: String) -> [TimelineItem] {
    var items: [(Date, Int, TimelineItem)] = []
    var order = 0
    if let oldThread = projectThread(project: project) {
      for item in timeline(of: oldThread) {
        items.append((HaiyinTime.parse(item.message.ts) ?? .distantPast, order, item))
        order += 1
      }
    }
    if let globalMeta = loadMeta(room: globalRoomName, kind: .group) {
      for msg in readMessages(room: globalMeta.room, kind: .group) where msg.project == project {
        let item = TimelineItem(room: globalMeta.room, kind: .group, message: msg, legacyTopic: nil)
        items.append((HaiyinTime.parse(msg.ts) ?? .distantPast, order, item))
        order += 1
      }
    }
    return items.sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }.map(\.2)
  }

  /// 一个群的完整时间线：项目群把旧私聊按时间穿插进去（只读，不迁移、不改原文件）
  public static func timeline(of thread: ChatThread, limit: Int? = nil) -> [TimelineItem] {
    let sorted = buildTimeline(of: thread) { readMessages(room: $0.room, kind: $0.kind) }
    if let limit, limit > 0, sorted.count > limit { return Array(sorted.suffix(limit)) }
    return sorted
  }

  private static func buildTimeline(of thread: ChatThread, messages: (ChatMeta) -> [ChatMessage]) -> [TimelineItem] {
    var items: [(Date, Int, TimelineItem)] = []
    var order = 0
    func add(_ meta: ChatMeta, legacy: Bool) {
      for m in messages(meta) {
        let item = TimelineItem(room: meta.room, kind: meta.kind, message: m, legacyTopic: legacy ? meta.topic : nil)
        items.append((HaiyinTime.parse(m.ts) ?? .distantPast, order, item))
        order += 1
      }
    }
    for old in thread.legacyRooms { add(old, legacy: true) }
    if let meta = thread.meta { add(meta, legacy: false) }
    return items.sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }.map(\.2)
  }

  /// 按名字找群：全局 AI 群 / 微信流 / 旧跨项目群名 / 旧项目群房间名 / 项目名
  public static func findThread(_ name: String, in threads: [ChatThread]? = nil) -> ChatThread? {
    let list = threads ?? listThreads()
    if isGlobalRoomAlias(name), let hit = list.first(where: \.isGlobal) { return hit }
    if isWechatflowRoom(name), let hit = list.first(where: \.isWechatflow) { return hit }
    if let hit = list.first(where: { $0.meta?.room == name && $0.meta?.kind == .group }) { return hit }
    if let hit = list.first(where: { $0.project == name }) { return hit }
    return list.first { $0.title == name }
  }

  // MARK: - 导出 Markdown

  public struct ExportResult: Codable, Sendable {
    public let path: String
    public let messageCount: Int
  }

  /// 按群名、项目名或房间名导出；用旧私聊房间名可单独导出那段私聊。
  public static func exportMarkdown(_ name: String, outputDirectory: String? = nil) throws -> ExportResult {
    let members = MemberStore.load()
    if let thread = findThread(name, in: listThreads(members: members)) {
      return try writeMarkdown(of: thread, members: members, outputDirectory: outputDirectory)
    }
    guard let dm = loadMeta(room: name, kind: .dm) else {
      throw HaiyinError.roomNotFound(name)
    }
    let thread = ChatThread(
      id: "dm|" + dm.room, title: dm.room, project: nil, meta: dm, legacyRooms: [],
      messageCount: 0, lastMessage: nil
    )
    return try writeMarkdown(of: thread, members: members, outputDirectory: outputDirectory)
  }

  /// 界面按选中项的 ID 导出，复读磁盘以纳入刚并进来的旧私聊。
  public static func exportMarkdown(threadID: String) throws -> ExportResult {
    let members = MemberStore.load()
    guard let thread = listThreads(members: members).first(where: { $0.id == threadID }) else {
      throw HaiyinError.roomNotFound(String(threadID.split(separator: "|", maxSplits: 1).last ?? ""))
    }
    return try writeMarkdown(of: thread, members: members, outputDirectory: nil)
  }

  private static func writeMarkdown(
    of thread: ChatThread, members: [MemberRecord], outputDirectory: String?
  ) throws -> ExportResult {
    let directory = URL(fileURLWithPath: HaiyinPaths.expand(
      outputDirectory ?? HaiyinPaths.chatsExportDir
    ), isDirectory: true).standardizedFileURL
    // 各群文件夹、projects/chats、groups/、回收站和旧聊天目录都不许导出进去
    let chatsPaths = (HaiyinPaths.groupFolders() + HaiyinPaths.dmArchiveDirs() + [HaiyinPaths.groupsDir, HaiyinPaths.trashDir]).map {
      URL(fileURLWithPath: $0).resolvingSymlinksInPath().path.lowercased()
    }
    // 检查上级目录，连指向 chats 的软链接下尚未创建的子目录也要拦住。
    var parent = directory
    while true {
      let path = parent.resolvingSymlinksInPath().path.lowercased()
      guard !chatsPaths.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else {
        throw HaiyinError.invalidArgument("请选择聊天记录目录以外的导出位置")
      }
      let next = parent.deletingLastPathComponent()
      if parent.path == next.path || next.path.isEmpty { break }
      parent = next
    }

    let now = HaiyinTime.nowISO()
    let items = timeline(of: thread)
    let data = Data(markdown(of: thread, items: items, members: members, exportedAt: now).utf8)
    try HaiyinPaths.ensureDir(directory.path)
    var nameBytes = 0
    let safeName = HaiyinPaths.sanitizeFileName(thread.title).prefix { character in
      nameBytes += String(character).utf8.count
      return nameBytes <= 220
    }
    let stem = "\(now.prefix(10))-\(safeName.isEmpty ? "unnamed" : String(safeName))"
    var number = 1
    while true {
      let suffix = number == 1 ? "" : "-\(number)"
      let file = directory.appendingPathComponent(stem + suffix + ".md")
      do {
        try data.write(to: file, options: .withoutOverwriting)
        return ExportResult(path: file.path, messageCount: items.count)
      } catch let error as CocoaError where error.code == .fileWriteFileExists {
        number += 1
      }
    }
  }

  private static func markdown(
    of thread: ChatThread, items: [TimelineItem], members: [MemberRecord], exportedAt: String
  ) -> String {
    let meta = thread.meta
    let kind = thread.isGlobal ? "全局 AI 群" : (thread.isWechatflow ? "微信流" : (thread.isProjectGroup ? "归档项目群" : (meta?.kind == .dm ? "私聊" : "归档跨项目群")))
    let projectMembers = members.filter { !$0.isAutoOnly && $0.project == thread.project && thread.isProjectGroup }
    let rooms = [meta].compactMap { $0 } + thread.legacyRooms
    let names = Set(rooms.flatMap(\.members) + projectMembers.map(\.name)).subtracting(["system"])
    let validMentions = Array(names) + projectMembers.map(\.id)
    var lines = ["# " + markdownInline(thread.title), "", "- **类型** \(kind)"]
    if let project = thread.project ?? meta?.workspace {
      lines.append("- **项目** " + markdownInline(project))
    }
    if let meta {
      if !meta.topic.isEmpty { lines.append("- **话题** " + markdownInline(meta.topic)) }
      lines.append("- **发起人** " + markdownInline(meta.creator))
      lines.append("- **创建时间** " + markdownInline(meta.createdAt))
      lines.append("- **房间更新时间** " + markdownInline(meta.updatedAt))
    }
    if !names.isEmpty {
      lines.append("- **成员** " + names.sorted().map(markdownInline).joined(separator: "、"))
    }
    if !thread.legacyRooms.isEmpty {
      lines.append("- **并入旧私聊** \(thread.legacyRooms.count) 段")
    }
    lines += ["- **导出时间** \(exportedAt)", "- **消息条数** \(items.count)", ""]
    if items.isEmpty { lines += ["暂无消息。", ""] }

    for (index, item) in items.enumerated() {
      let message = item.message
      let sender = message.from == "system" ? "系统" : markdownInline(message.from)
      let fileText = bodyFileText(of: message)
      let body = fileText ?? message.text
      lines += [
        "## \(index + 1). \(sender)",
        "",
        "- **时间** " + markdownInline(message.ts),
        "- **房间内序号** \(message.seq)"
      ]
      if let msgProj = message.project, !msgProj.isEmpty {
        lines.append("- **项目** " + markdownInline(msgProj))
      }
      if thread.isProjectGroup && item.isLegacy {
        let source = item.legacyTopic.flatMap { $0.isEmpty ? nil : $0 } ?? item.room
        lines.append("- **旧私聊** " + markdownInline(source))
      }
      let mentions = mentionedNames(of: message, kind: item.kind, members: validMentions, body: body)
      let targets = mentions.isEmpty ? message.to : mentions
      if !targets.isEmpty {
        lines.append("- **@对象** " + targets.map { "@" + markdownInline($0) }.joined(separator: "、"))
      }
      if !message.delivered {
        if let error = message.error, !error.isEmpty {
          lines.append("- **投递失败** " + markdownInline(error))
        } else {
          lines.append("- **未送达**")
        }
      }
      if let inbox = message.inbox, !inbox.isEmpty {
        lines.append("- **已存，待大脑读取** " + inbox.map(markdownInline).joined(separator: "、"))
      }
      if message.file?.isEmpty == false && fileText == nil {
        lines.append("- **长文文件读不到，以下是留存的摘要**")
      }
      lines.append("")
      // 引用块保留正文的 Markdown，避免一条消息里未闭合的代码块吞掉后续记录。
      for line in body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
        lines.append(line.isEmpty ? ">" : "> " + line)
      }
      lines.append("")
    }
    return lines.joined(separator: "\n")
  }

  private static func markdownInline(_ value: String) -> String {
    let punctuation = "\\`*_[]<>~&#"
    let singleLine = value.split(whereSeparator: \.isNewline).joined(separator: " ")
    return singleLine.map { punctuation.contains($0) ? "\\" + String($0) : String($0) }.joined()
  }

  // MARK: - 删除群（T20 追加：移到回收站，不硬删）

  /// 回收站：`~/Documents/海印/.trash/<日期时间>-<群名>/`，里面保持原来相对文稿目录的路径（如 `haiyin/chats`、
  /// `dm/<房间>.jsonl`），按原相对路径挪回文稿目录就能找回
  public static var trashDir: String { HaiyinPaths.trashDir }

  public struct TrashResult: Codable, Hashable, Sendable {
    /// 群名
    public var title: String
    /// 这次挪进的回收站目录（绝对路径）
    public var trashDir: String
    /// 挪走的文件和目录（相对文稿目录 ~/Documents/海印/ 的路径）
    public var moved: [String]
  }

  /// 把一个群的全部记录（群本身的 jsonl、meta 与长文目录，加上并进来的旧私聊）**移动**进回收站，不删除任何文件。
  /// 之后再有人往这个项目发言，会建一个全新的空群。
  public static func trashThread(_ thread: ChatThread, now: Date = Date()) throws -> TrashResult {
    let fm = FileManager.default
    let docsRoot = HaiyinPaths.documentsDir + "/"
    let metas = [thread.meta].compactMap({ $0 }) + thread.legacyRooms
    let database = try HaiyinDatabase.shared()
    var sources: [String] = []
    for meta in metas {
      // 群的 chat.jsonl（含其内 dm-archive/）都在群文件夹里，挪文件夹就够了；
      // 归档在别的项目（如 misc）下的旧私聊再单独补挪
      let paths = meta.kind == .group
        ? [roomDir(room: meta.room, kind: meta.kind)]
        : [jsonlPath(room: meta.room, kind: meta.kind), roomDir(room: meta.room, kind: meta.kind)]
      for p in paths where fm.fileExists(atPath: p) && !sources.contains(p) {
        let alreadyCovered = sources.contains { parent in p.hasPrefix(parent + "/") }
        if !alreadyCovered { sources.append(p) }
      }
    }
    guard !sources.isEmpty || metas.contains(where: { database.loadChatRoom(room: $0.room, kind: $0.kind) != nil }) else {
      throw HaiyinError.invalidArgument("「\(thread.title)」没有聊天记录可删")
    }

    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.dateFormat = "yyyyMMdd-HHmmss"
    let baseName = fmt.string(from: now) + "-" + HaiyinPaths.sanitizeFileName(thread.title)
    var dest = trashDir + "/" + baseName
    var n = 2
    while fm.fileExists(atPath: dest) {
      dest = trashDir + "/" + baseName + "-\(n)"
      n += 1
    }
    try HaiyinPaths.ensureDir(dest)

    var moved: [String] = []
    for src in sources {
      let rel = src.hasPrefix(docsRoot) ? String(src.dropFirst(docsRoot.count)) : URL(fileURLWithPath: src).lastPathComponent
      let target = dest + "/" + rel
      try HaiyinPaths.ensureDir(URL(fileURLWithPath: target).deletingLastPathComponent().path)
      try fm.moveItem(atPath: src, toPath: target)
      moved.append(rel)
    }
    for meta in metas {
      try database.deleteChatRoom(room: meta.room, kind: meta.kind)
      clearReadReceipts(room: meta.room, kind: meta.kind)
    }
    return TrashResult(title: thread.title, trashDir: dest, moved: moved)
  }

  /// 这条消息 @ 了谁：新消息看 mentions；旧私聊看收件人；旧群消息从正文里解析
  public static func mentionedNames(
    of message: ChatMessage, kind: ChatKind, members: [String], body: String? = nil
  ) -> [String] {
    if let m = message.mentions, !m.isEmpty { return m }
    if kind == .dm { return message.to }
    return parseMentions(in: body ?? fullText(of: message), validNames: members)
  }
}

// MARK: - 收件箱（大脑不被打字打断，改由 `haiyin watch --inbox` 收新消息）

/// 按成员保存群聊和私聊的读取位置，重新挂上监听时接着读。
public struct ChatInbox {
  public struct Item: Codable, Hashable, Sendable {
    public var room: String
    public var kind: ChatKind
    public var message: ChatMessage
    /// 正文所在文件（长文是 `<seq>.md`，短消息是房间的 jsonl）
    public var bodyPath: String
  }

  private struct Position: Codable, Equatable {
    let device: Int32
    let inode: UInt64
    let createdAt: TimeInterval
    var offset: UInt64 = 0

    func sameFile(as other: Position) -> Bool {
      device == other.device && inode == other.inode && createdAt == other.createdAt
    }

    init(_ info: stat) {
      device = info.st_dev
      inode = info.st_ino
      createdAt = Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9
    }
  }

  private let names: Set<String>
  private let cursorPath: String

  /// 游标文件（T47 起在 `~/.haiyin/state/`，运行状态不算项目数据）；里面按消息记录文件的绝对路径记读到哪
  static func cursorPath(key: String) -> String {
    HaiyinPaths.stateDir + "/.inbox-cursor-\(key).json"
  }

  /// 用成员 ID 找游标，同时匹配消息中的 ID 和显示名。
  public init(memberID: String, memberNames: Set<String>, fromNow: Bool = false) throws {
    names = memberNames.union([memberID])
    // 常用 ID 保留原样。特殊字符或过长的 ID 用摘要，避免文件名冲突或被当成路径。
    let key: String
    if memberID.utf8.count <= 120, memberID.range(of: "^[a-z0-9_-]+$", options: .regularExpression) != nil {
      key = memberID
    } else {
      key = "." + SHA256.hash(data: Data(memberID.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    cursorPath = Self.cursorPath(key: key)

    try HaiyinPaths.ensureDir(HaiyinPaths.stateDir)
    try Self.withCursorLock(cursorPath) {
      if !fromNow, try Self.loadPositions(cursorPath) != nil { return }
      var positions: [String: Position] = [:]
      for file in try Self.roomFiles() {
        guard let handle = try Self.openRoom(file.path) else { continue }
        defer { try? handle.close() }
        let info = try Self.fileInfo(handle)
        var position = Position(info)
        var end = UInt64(info.st_size)
        // 正在追加的半行等写完再读。首次启动和 --from-now 只跳过完整的历史消息。
        while end > 0 {
          let start = end > 4096 ? end - 4096 : 0
          try handle.seek(toOffset: start)
          if let data = try handle.read(upToCount: Int(end - start)),
             let newline = data.lastIndex(of: UInt8(ascii: "\n")) {
            position.offset = start + UInt64(newline + 1)
            break
          }
          end = start
        }
        positions[file.path] = position
      }
      try savePositions(positions)
    }
  }

  /// 每条消息输出成功后才推进游标。两次监听短暂重叠时，下一轮接着读上一轮保存的位置。
  public func poll(onStatus: (StatusChange) throws -> Void = { _ in }, report: (Item) throws -> Void) throws {
    try Self.withCursorLock(cursorPath) {
      var saved = try Self.loadPositions(cursorPath) ?? [:]
      let files = try Self.roomFiles()
      let present = Set(files.map(\.path))
      var positions = saved
      let missing = Dictionary(grouping: positions.filter { !present.contains($0.key) }, by: { $0.value.inode })
      let decoder = JSONDecoder()
      let statusPath = StatusJournal.path
      for file in files {
        guard let handle = try Self.openRoom(file.path) else { continue }
        defer { try? handle.close() }
        let info = try Self.fileInfo(handle)
        let size = UInt64(info.st_size)
        var position = Position(info)
        // 同名房间删掉再建、或者现有文件被截短时，从文件开头读。
        if let previous = positions[file.path], position.sameFile(as: previous), previous.offset <= size {
          position.offset = previous.offset
        }
        // 路径规则无法还原的改名也能接着读，仍检查出生时间，防止文件编号被回收复用。
        for (path, old) in missing[position.inode] ?? [] where position.sameFile(as: old) {
          if old.offset <= size { position.offset = max(position.offset, old.offset) }
          positions.removeValue(forKey: path)
        }
        let start = position.offset
        positions[file.path] = position
        guard size > start else { continue }

        try handle.seek(toOffset: start)
        guard let data = try handle.read(upToCount: Int(size - start)),
              let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else { continue }
        for line in data[..<lastNewline].split(separator: UInt8(ascii: "\n")) {
          if file.path == statusPath {
            try onStatus(decoder.decode(StatusChange.self, from: Data(line)))
          } else {
            guard let msg = try? decoder.decode(ChatMessage.self, from: Data(line)),
                  msg.from != "system", !names.contains(msg.from),
                  msg.to.contains(where: { names.contains($0) }),
                  !ChatStore.isMessageRead(room: file.room, kind: file.kind, seq: msg.seq, byAnyOf: names) else { continue }
            let body: String
            if let rel = msg.file, !rel.isEmpty {
              body = ChatStore.bodyFilePath(rel)
            } else {
              body = file.path
            }
            try report(Item(room: file.room, kind: file.kind, message: msg, bodyPath: body))
          }
          position.offset = start + UInt64(line.endIndex + 1)
          positions[file.path] = position
          try savePositions(positions)
          saved = positions
        }
        position.offset = start + UInt64(lastNewline + 1)
        positions[file.path] = position
      }
      if positions != saved { try savePositions(positions) }
    }
  }

  private static func loadPositions(_ cursorPath: String) throws -> [String: Position]? {
    do {
      let data = try Data(contentsOf: URL(fileURLWithPath: cursorPath))
      return try JSONDecoder().decode([String: Position].self, from: data)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    }
  }

  private func savePositions(_ positions: [String: Position]) throws {
    try HaiyinPaths.atomicWrite(JSONEncoder().encode(positions), to: cursorPath)
  }

  private static func withCursorLock(_ cursorPath: String, _ work: () throws -> Void) throws {
    // 游标通过原子替换写入，锁单独放在一个固定文件上。
    let fd = open(cursorPath + ".lock", O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    while flock(fd, LOCK_EX) != 0 {
      if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    try work()
  }

  private static func openRoom(_ path: String) throws -> FileHandle? {
    do {
      return try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
      return nil
    }
  }

  private static func fileInfo(_ handle: FileHandle) throws -> stat {
    var info = stat()
    guard fstat(handle.fileDescriptor, &info) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return info
  }

  private static func roomFiles() throws -> [(path: String, room: String, kind: ChatKind)] {
    [(StatusJournal.path, "", .group)] + ChatStore.roomLogFiles()
  }
}
