import HaiyinCore
import Foundation
import SwiftUI

/// 群聊列表的共用数据源（12-14 站长定：「AI 讨论」并进「会话」页）。
/// 会话左栏要列各项目群、未读数和最后一句，右侧群聊要用同一份时间线缓存，所以读盘只在这里做一次：
/// 1 秒看一次目录签名，有变化才在后台解析。只读文件，不往任何分屏打字。
@MainActor @Observable final class ChatThreadsModel {
  static let shared = ChatThreadsModel()

  /// 有消息的群（项目群 + 跨项目群 + 私聊）
  var threads: [ChatStore.ChatThread] = []
  /// 群 ID → 最后一句（「谁：说了什么」）
  var previews: [String: String] = [:]
  /// 群 ID → 未读条数
  var unread: [String: Int] = [:]
  /// members.json 里的成员登记
  var registered: [MemberRecord] = []
  /// 群 ID → 完整时间线（切群时直接用，不再读盘）
  var timelines: [String: [ChatStore.TimelineItem]] = [:]
  var asks: [HaiyinAsk] = []
  var pendingAsks: [HaiyinAsk] { asks.filter { $0.status == .open } }
  var lastLoadedAt: Date?
  /// 第一次读盘还没回来
  var isLoading = true
  /// 每读到一次新内容 +1，右侧群聊靠它知道要重画
  var version = 0

  @ObservationIgnored private var lastSignature = ""
  @ObservationIgnored private var polling = false
  @ObservationIgnored private var memberNamesCache: [String: [String]] = [:]
  @ObservationIgnored private var speakerNamesCache: [String: [String]] = [:]
  @ObservationIgnored private var registeredByExact: [String: MemberRecord] = [:]

  static let lastSeenKey = "collabChatLastSeen"
  static let seenInitKey = "collabChatLastSeenInitialized"

  /// 全局 AI 群（room == "ai"）
  var globalThread: ChatStore.ChatThread? {
    threads.first { $0.isGlobal }
  }

  /// 独立保留的微信流群
  var wechatflowThread: ChatStore.ChatThread? {
    threads.first { $0.isWechatflow }
  }

  /// 左栏顶部「AI 群」展示的活跃群：只列全局「AI 群」和「微信流」
  var activeThreads: [ChatStore.ChatThread] {
    [globalThread, wechatflowThread].compactMap { $0 }
  }

  /// 只读归档旧群（旧项目群、旧跨项目群、旧私聊）
  var archivedThreads: [ChatStore.ChatThread] {
    threads.filter { $0.isArchived }
  }

  /// 项目群（按项目名找）
  func projectThread(_ project: String) -> ChatStore.ChatThread? {
    threads.first { $0.isProjectGroup && $0.project == project }
  }

  /// 每秒看一次目录有没有变化；同一时间只跑一个
  func pollLoop() async {
    guard !polling else { return }
    polling = true
    defer { polling = false }
    await refresh(force: true)
    while !Task.isCancelled {
      try? await Task.sleep(for: .seconds(1))
      await refresh(force: false)
    }
  }

  private struct Loaded: Sendable {
    var asks: [HaiyinAsk]
    var threads: [ChatStore.ChatThread]
    var members: [MemberRecord]
    var previews: [String: String]
    var unread: [String: Int]
    var latest: [String: String]
    var timelines: [String: [ChatStore.TimelineItem]]
  }

  func refresh(force: Bool, slow: Bool = false) async {
    let sig = await Task.detached(priority: .utility) { Self.computeChatsSignature() }.value
    guard force || sig != lastSignature else { return }

    var seen = (UserDefaults.standard.dictionary(forKey: Self.lastSeenKey) as? [String: String]) ?? [:]
    let initialized = UserDefaults.standard.bool(forKey: Self.seenInitKey)
    let seenSnapshot = seen
    let loaded = await Task.detached(priority: .userInitiated) { () -> Loaded in
      if slow { try? await Task.sleep(for: .seconds(3)) }
      let members = MemberStore.load()
      // 所有房间只读一遍：群列表和各群时间线一次拿齐（T26）
      let snap = ChatStore.loadSnapshot(members: members)
      // T20 追加：一条记录都没有（含并入的旧私聊）的群不显示，有了第一条消息再自动出现
      let list = snap.threads.filter { $0.messageCount > 0 }
      var previews: [String: String] = [:]
      var unread: [String: Int] = [:]
      var latest: [String: String] = [:]
      for t in list {
        if let last = t.lastMessage {
          let text = ChatMarkdown.plainPreview(ChatBodyCache.shared.fullText(of: last))
          previews[t.id] = last.from == "system" ? text : "\(last.from)：\(text)"
        }
        let timeline = snap.timelines[t.id] ?? []
        latest[t.id] = timeline.last?.message.ts
        if t.isArchived {
          unread[t.id] = 0
        } else {
          let cutoff = HaiyinTime.parse(seenSnapshot[t.id]) ?? .distantPast
          unread[t.id] = timeline.filter {
            $0.message.from != "system" && (HaiyinTime.parse($0.message.ts) ?? .distantPast) > cutoff
          }.count
        }
      }
      return Loaded(asks: AskStore.list(), threads: list, members: members, previews: previews, unread: unread,
                    latest: latest, timelines: snap.timelines)
    }.value

    // 第一次打开：把已有的全部当成已读，免得一上来满屏未读
    let nextUnread: [String: Int]
    if !initialized {
      for (k, v) in loaded.latest { seen[k] = v }
      UserDefaults.standard.set(seen, forKey: Self.lastSeenKey)
      UserDefaults.standard.set(true, forKey: Self.seenInitKey)
      nextUnread = [:]
    } else {
      nextUnread = loaded.unread
    }

    lastSignature = sig
    let firstLoad = isLoading
    var contentChanged = firstLoad
    if unread != nextUnread { unread = nextUnread }
    if asks != loaded.asks {
      asks = loaded.asks
      contentChanged = true
    }
    if registered != loaded.members {
      registered = loaded.members
      contentChanged = true
    }
    if previews != loaded.previews { previews = loaded.previews }
    if threads != loaded.threads {
      threads = loaded.threads
      contentChanged = true
    }
    if timelines != loaded.timelines {
      timelines = loaded.timelines
      contentChanged = true
    }
    if isLoading { isLoading = false }
    if contentChanged {
      rebuildDerivedCaches()
      lastLoadedAt = Date()
      version += 1
    }
  }

  private func rebuildDerivedCaches() {
    var byExact: [String: MemberRecord] = [:]
    byExact.reserveCapacity(registered.count * 2)
    for m in registered {
      if byExact[m.name] == nil { byExact[m.name] = m }
      if byExact[m.id] == nil { byExact[m.id] = m }
    }
    registeredByExact = byExact

    var mCache: [String: [String]] = [:]
    var sCache: [String: [String]] = [:]
    mCache.reserveCapacity(threads.count)
    sCache.reserveCapacity(threads.count)
    for t in threads {
      mCache[t.id] = computeMemberNames(of: t)
      sCache[t.id] = Self.speakerNames(in: timelines[t.id] ?? [], registered: registered)
    }
    memberNamesCache = mCache
    speakerNamesCache = sCache
  }

  /// 看到了就算已读
  func markRead(_ threadId: String, upTo ts: String) {
    var seen = (UserDefaults.standard.dictionary(forKey: Self.lastSeenKey) as? [String: String]) ?? [:]
    if seen[threadId] != ts {
      seen[threadId] = ts
      UserDefaults.standard.set(seen, forKey: Self.lastSeenKey)
    }
    if unread[threadId] != 0 { unread[threadId] = 0 }
  }

  func forgetSeen(_ threadId: String) {
    var seen = (UserDefaults.standard.dictionary(forKey: Self.lastSeenKey) as? [String: String]) ?? [:]
    seen.removeValue(forKey: threadId)
    UserDefaults.standard.set(seen, forKey: Self.lastSeenKey)
  }

  // MARK: - 群成员、导出、删群（会话左栏右键和群聊顶栏共用）

  /// 群成员（名单以 members.json 为准，和 haiyin group list 同一套）：
  /// 全局 AI 群取所有非微信流正式成员 + 群记录成员；项目群取所属项目的正式成员和群记录里的成员；跨项目群取 meta 里的成员
  func memberNames(of thread: ChatStore.ChatThread) -> [String] {
    if let cached = memberNamesCache[thread.id] { return cached }
    return computeMemberNames(of: thread)
  }

  private func computeMemberNames(of thread: ChatStore.ChatThread) -> [String] {
    var names: [String] = []
    var seen = Set<String>()
    if thread.isGlobal {
      let list = registered
        .filter { !$0.isAutoOnly && !($0.project.map(ChatStore.isWechatflowRoom) == true) }
        .sorted { ($0.role == .brain ? 0 : 1, $0.name) < ($1.role == .brain ? 0 : 1, $1.name) }
      for m in list where seen.insert(m.name).inserted { names.append(m.name) }
    } else if let p = thread.project {
      let list = registered
        .filter { !$0.isAutoOnly && $0.project == p }
        .sorted { ($0.role == .brain ? 0 : 1, $0.name) < ($1.role == .brain ? 0 : 1, $1.name) }
      for m in list where seen.insert(m.name).inserted { names.append(m.name) }
    }
    for n in thread.meta?.members ?? [] where n != "system" && seen.insert(n).inserted {
      names.append(n)
    }
    if thread.isGlobal {
      for item in timelines[thread.id] ?? [] {
        let f = item.message.from
        if f != "system" && f != "user" && f != "站长" && seen.insert(f).inserted {
          names.append(f)
        }
      }
    }
    return names
  }

  /// 统计时间线里发过言的不同成员（排除 system / 站长 / user；
  /// 同一个已登记成员分别用 ID 和显示名发过言时去重并统一到登记显示名）。
  nonisolated static func speakerNames(
    in items: [ChatStore.TimelineItem],
    registered: [MemberRecord]
  ) -> [String] {
    var byID: [String: MemberRecord] = [:]
    var byName: [String: MemberRecord] = [:]
    for m in registered {
      byID[m.id.lowercased()] = m
      byName[m.name.lowercased()] = m
    }
    var seenKeys = Set<String>()
    var seenNames = Set<String>()
    var result: [String] = []
    for item in items {
      let raw = item.message.from.trimmingCharacters(in: .whitespacesAndNewlines)
      let low = raw.lowercased()
      guard !raw.isEmpty, low != "system", low != "user", low != "站长" else { continue }
      let canonicalKey: String
      let displayName: String
      if let m = byID[low] ?? byName[low] {
        canonicalKey = "id:" + m.id.lowercased()
        displayName = m.name
      } else {
        canonicalKey = "raw:" + low
        displayName = raw
      }
      if seenKeys.insert(canonicalKey).inserted && seenNames.insert(displayName).inserted {
        result.append(displayName)
      }
    }
    return result
  }

  /// 当前群里发过言的不同成员（用于群头人数与右栏「群成员」）
  func speakerNames(of thread: ChatStore.ChatThread) -> [String] {
    if let cached = speakerNamesCache[thread.id] { return cached }
    return Self.speakerNames(in: timelines[thread.id] ?? [], registered: registered)
  }

  /// 群成员对上的会话行（members.json 登记过的按 ID 精确对，没登记的按名字对）
  func memberRows(of thread: ChatStore.ChatThread, in rows: [AgentRow]) -> [AgentRow] {
    let names = memberNames(of: thread)
    guard !names.isEmpty, !rows.isEmpty else { return [] }
    var byId: [String: Int] = [:]
    var byTitle: [String: Int] = [:]
    var byLower: [String: Int] = [:]
    byId.reserveCapacity(rows.count)
    byTitle.reserveCapacity(rows.count)
    byLower.reserveCapacity(rows.count * 2)
    for (i, r) in rows.enumerated() {
      if byId[r.id] == nil { byId[r.id] = i }
      if byTitle[r.title] == nil { byTitle[r.title] = i }
      let lt = r.title.lowercased()
      let li = r.id.lowercased()
      if byLower[lt] == nil { byLower[lt] = i }
      if byLower[li] == nil { byLower[li] = i }
    }
    return names.compactMap { name in
      if let m = registeredByExact[name] ?? registered.first(where: { $0.name == name || $0.id == name }) {
        if let idx = byId[m.id] ?? byTitle[m.name] { return rows[idx] }
        return nil
      }
      if let idx = byLower[name.lowercased()] { return rows[idx] }
      return nil
    }
  }

  /// 左栏群条目状态指示：利用 Collab 预建字典索引 O(M) 检查是否有 error / waiting，避免构造中间数组
  func threadAlertFlags(of thread: ChatStore.ChatThread, in collab: Collab) -> (hasError: Bool, hasWaiting: Bool) {
    let rows = collab.rows
    guard !rows.isEmpty else { return (false, false) }
    var hasError = false
    var hasWaiting = false
    for name in memberNames(of: thread) {
      let idx: Int?
      if let m = registeredByExact[name] ?? registered.first(where: { $0.name == name || $0.id == name }) {
        idx = collab.rowIndexById[m.id] ?? collab.rowIndexByTitle[m.name]
      } else {
        idx = collab.rowIndexByLowerKey[name.lowercased()]
      }
      guard let idx, idx < rows.count else { continue }
      let state = rows[idx].state
      if state == .error { hasError = true }
      else if state == .waiting { hasWaiting = true }
      if hasError && hasWaiting { break }
    }
    return (hasError, hasWaiting)
  }

  var exporting = false
  var exportNotice: Result<ChatStore.ExportResult, Error>?

  func export(_ thread: ChatStore.ChatThread) {
    guard !exporting else { return }
    exporting = true
    exportNotice = nil
    let id = thread.id
    Task {
      exportNotice = await Task.detached(priority: .userInitiated) {
        Result { try ChatStore.exportMarkdown(threadID: id) }
      }.value
      exporting = false
    }
  }

  /// 删群：整个群（含并入的旧私聊）挪进回收站（HaiyinPaths.trashDir），不硬删（站长 12-11 授权，App 唯一会挪 chats 文件的地方）
  func trash(_ t: ChatStore.ChatThread) async -> Error? {
    let result: Result<ChatStore.TrashResult, Error> = await Task.detached(priority: .userInitiated) {
      // 用磁盘上最新的样子再找一遍，免得漏掉刚并进来的旧私聊
      let fresh = ChatStore.listThreads().first { $0.id == t.id } ?? t
      return Result { try ChatStore.trashThread(fresh) }
    }.value
    var failure: Error?
    switch result {
    case .success: forgetSeen(t.id)
    case .failure(let err): failure = err
    }
    await refresh(force: true)
    return failure
  }

  /// 删除确认框里的说明：挪到哪、能找回、有几个成员在线
  func deleteMessage(_ t: ChatStore.ChatThread, onlineCount: Int) -> String {
    let trash = HaiyinPaths.pretty(HaiyinPaths.trashDir) + "/<日期时间>-\(HaiyinPaths.sanitizeFileName(t.title))/"
    let legacy = t.legacyRooms.isEmpty ? "" : "，含并入的 \(t.legacyRooms.count) 段旧私聊"
    var text = "会把这个群的全部记录（共 \(t.messageCount) 条\(legacy)）移到回收站 \(trash)，可以手动找回。不会硬删任何文件。"
    if t.isProjectGroup {
      text += "\n\n删后左栏立刻消失；之后再有人往这个项目发言，会建一个全新的空群。"
    }
    if onlineCount > 0 {
      text += "\n\n注意：这个群现在有 \(onlineCount) 个成员在线。"
    }
    return text
  }

  /// 极轻量级目录签名：只读各群文件夹、私聊目录、各消息记录文件和 meta.json 的修改时间与大小，
  /// 外加 members.json（项目成员变了也要刷新），无变化则不解析 JSON。目录位置统一由 HaiyinPaths / ChatStore 定（T47）
  nonisolated static func computeChatsSignature() -> String {
    let fm = FileManager.default
    var parts: [String] = []
    func stamp(_ path: String) {
      guard let attrs = try? fm.attributesOfItem(atPath: path) else { return }
      let m = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
      let s = (attrs[.size] as? NSNumber)?.int64Value ?? 0
      parts.append("\(path):\(Int64(m * 1000)):\(s)")
    }
    let dmFolders: [String] = HaiyinPaths.dmArchiveDirs().flatMap { archiveDir in
      ((try? fm.contentsOfDirectory(atPath: archiveDir)) ?? [])
        .filter { !$0.hasPrefix(".") && !$0.hasSuffix(".jsonl") }
        .sorted()
        .map { archiveDir + "/" + $0 }
    }
    for dir in HaiyinPaths.groupWatchDirs() {
      stamp(dir)
      stamp(dir + "/asks")
    }
    for folder in HaiyinPaths.groupFolders() + dmFolders {
      stamp(folder)
      stamp(folder + "/meta.json")
    }
    for file in ChatStore.roomLogFiles() { stamp(file.path) }
    let readsDir = HaiyinPaths.chatReadsDir
    stamp(readsDir)
    for name in ((try? fm.contentsOfDirectory(atPath: readsDir)) ?? []).sorted() where name.hasSuffix(".json") && !name.hasPrefix(".") {
      stamp(readsDir + "/" + name)
    }
    if let db = try? HaiyinDatabase.shared() {
      parts.append("members-db:\(db.membersChangeStamp())")
    } else if let m = HaiyinPaths.modifiedDate(of: HaiyinPaths.membersFile) {
      parts.append("members:\(Int64(m.timeIntervalSince1970 * 1000))")
    }
    return parts.joined(separator: "|")
  }
}

extension MemberVisual {
  /// 群的图标：全局 AI 群用气泡主色，微信流/旧项目群用对应工作区图标和颜色，其余用对话气泡
  @MainActor static func forThread(_ t: ChatStore.ChatThread) -> MemberVisual {
    if t.isGlobal {
      return MemberVisual(symbol: "bubble.left.and.bubble.right.fill", tint: .accentColor)
    }
    if t.isWechatflow {
      if let ws = ConfigStore.shared.config.workspaces.first(where: { ChatStore.isWechatflowRoom($0.name) }) {
        return MemberVisual(symbol: ws.icon ?? "message.fill", tint: Color.named(ws.color ?? "green"))
      }
      return MemberVisual(symbol: "message.fill", tint: .green)
    }
    guard let p = t.project else {
      return MemberVisual(symbol: "archivebox", tint: .secondary)
    }
    if p == ChatStore.otherProjectName {
      return MemberVisual(symbol: "tray.2.fill", tint: .gray)
    }
    if let ws = ConfigStore.shared.config.workspaces.first(where: { $0.name == p }) {
      return MemberVisual(symbol: ws.icon ?? "folder.fill", tint: Color.named(ws.color ?? "indigo"))
    }
    return MemberVisual(symbol: "folder.fill", tint: .indigo)
  }
}
