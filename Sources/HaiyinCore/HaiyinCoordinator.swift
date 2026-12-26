import Foundation

/// 协作总编排器：把分屏发现、只读文件状态、成员一对一绑定、群聊/私聊记录、单行投递与协作事件串联成统一接口。
public enum HaiyinCoordinator {

  public struct DeliveryReport: Codable, Hashable, Sendable {
    public var target: String
    public var delivered: Bool
    public var state: SessionState
    public var error: String?
    /// 补充说明（如「补按了 1 次回车」「对方是普通终端，没法核对」）
    public var note: String?
    /// 对方（Claude Code）正忙：消息已进它的排队、还没进对话。此时 delivered 为 false，但不要重发
    public var queued: Bool
    /// 对方是大脑：没往它的分屏打字，消息「已存，待大脑读取」（它用 `haiyin watch --inbox` 收）。不算投递失败
    public var inbox: Bool

    public init(
      target: String,
      delivered: Bool,
      state: SessionState,
      error: String? = nil,
      note: String? = nil,
      queued: Bool = false,
      inbox: Bool = false
    ) {
      self.target = target
      self.delivered = delivered
      self.state = state
      self.error = error
      self.note = note
      self.queued = queued
      self.inbox = inbox
    }

    /// 算不算没送到：已投递、已存待大脑读取都不算失败
    public var isFailure: Bool { !delivered && !inbox }
  }

  /// 一次 say / 拉群从开始到退出的总时限（T14：以前对方忙时会一直等到 600 秒，调用方等不及只好 kill）
  public static let sayTimeLimit: TimeInterval = 30
  /// 对方正忙时等空闲的上限（--wait-timeout 只能更短，不能更长）
  static let otherBusyWaitCap: TimeInterval = 12
  /// 打字前至少要留给「打字 + 等 hook 事件确认」的时间
  static let minConfirmBudget: TimeInterval = 8

  public struct SayOutcome: Codable, Hashable, Sendable {
    public var room: String
    public var kind: ChatKind
    public var message: ChatMessage
    public var deliveries: [DeliveryReport]
    /// 写了旧群名/项目名被落到全局 AI 群时的提示（未重定向为 nil）
    public var redirectNote: String?

    public init(
      room: String,
      kind: ChatKind,
      message: ChatMessage,
      deliveries: [DeliveryReport],
      redirectNote: String? = nil
    ) {
      self.room = room
      self.kind = kind
      self.message = message
      self.deliveries = deliveries
      self.redirectNote = redirectNote
    }
  }

  // MARK: - 1. 在线状态扫描（who）

  /// 启动首屏极速预览（纯只读、零 AppleScript、不写文件）：
  /// 直接合并 `members.json` + 内核 AI 进程表（按 ITERM_SESSION_ID）+ hooks 状态 + live 报到快照，
  /// 让 App 在 1 秒内先画出工作区和会话列表，iTerm 分屏在后台读完后再无缝刷新。
  public static func quickPresenceSnapshot(
    includeOfflineMembers: Bool = true,
    members overrideMembers: [MemberRecord]? = nil,
    hookRecords overrideHooks: [HookStateRecord]? = nil,
    liveProcesses overrideProcs: [String: RunningProcess]? = nil,
    liveRecords overrideLiveRecords: [MQLiveRecord]? = nil,
    processStartDate: (Int32) -> Date? = { ProcessScanner.startDate(pid: $0) }
  ) -> [AgentPresence] {
    let members = overrideMembers ?? MemberStore.load()
    let hookRecords = overrideHooks ?? HookStore.shared.loadStates()
    let liveProcs = overrideProcs ?? ProcessScanner.liveAIProcessesBySessionId()
    let liveRecords = overrideLiveRecords ?? MQStore.shared.loadLiveRecords()

    var matchedSessionIds = Set<String>()
    var presences: [AgentPresence] = []
    presences.reserveCapacity(members.count + liveProcs.count)

    for m in members {
      if let sid = m.sessionId, !sid.isEmpty, let proc = liveProcs[sid] {
        // 自动登记的分屏换了另一种 AI 工具时先不复用旧自动名，交给后续完整 who() 清理
        if m.autoNamed == true && m.tool != proc.tool { continue }
        matchedSessionIds.insert(sid)
        let effectiveTool = proc.tool != .unknown ? proc.tool : m.tool
        let cwd = (proc.cwd?.isEmpty == false) ? proc.cwd! : m.path
        let procStart = processStartDate(proc.pid)
        let resolved = resolveOnlineState(
          memberId: m.id,
          paneId: sid,
          tool: effectiveTool,
          processStartDate: procStart,
          hookRecords: hookRecords,
          liveRecords: liveRecords,
          agyFatalError: effectiveTool == .agy
            ? AgyLog.fatalStartupError(pid: proc.pid, startDate: procStart)
            : nil
        )
        let inspection = resolved.inspection
        let stateSource: String? = resolved.stateSource
        presences.append(AgentPresence(
          id: m.id,
          name: m.name,
          tool: effectiveTool,
          role: m.role,
          account: m.account,
          model: m.model,
          port: m.port,
          project: m.project ?? (cwd.isEmpty ? nil : MemberStore.inferProjectName(path: cwd)),
          task: m.task,
          path: cwd,
          pane: nil,
          pid: proc.pid,
          state: inspection.state,
          delivered: inspection.delivered,
          unrecognized: inspection.unrecognized,
          sessionFile: inspection.sessionFile ?? m.sessionFile,
          conversationId: inspection.conversationId ?? m.conversationId,
          waitingDetail: inspection.waitingDetail,
          errorDetail: inspection.errorDetail,
          lastReply: inspection.lastReply,
          lastPrompt: inspection.lastPrompt,
          stateSource: stateSource
        ))
      } else if includeOfflineMembers && (m.autoNamed != true || m.hasRecordedSession) {
        presences.append(AgentPresence(
          id: m.id,
          name: m.name,
          tool: m.tool,
          role: m.role,
          account: m.account,
          model: m.model,
          port: m.port,
          project: m.project,
          task: m.task,
          path: m.path,
          pane: nil,
          pid: nil,
          state: .off,
          delivered: false,
          unrecognized: false,
          sessionFile: m.sessionFile,
          conversationId: m.conversationId
        ))
      }
    }

    // 还没记进 members.json 的在线 AI 分屏也立刻展示出来（按 sessionId 稳定排序）
    for sid in liveProcs.keys.sorted() where !matchedSessionIds.contains(sid) {
      guard let proc = liveProcs[sid] else { continue }
      let cwd = proc.cwd ?? ""
      let procStart = processStartDate(proc.pid)
      let resolved = resolveOnlineState(
        memberId: nil,
        paneId: sid,
        tool: proc.tool,
        processStartDate: procStart,
        hookRecords: hookRecords,
        liveRecords: liveRecords,
        agyFatalError: proc.tool == .agy
          ? AgyLog.fatalStartupError(pid: proc.pid, startDate: procStart)
          : nil
      )
      let inspection = resolved.inspection
      let stateSource: String? = resolved.stateSource
      let folder = cwd.isEmpty ? "" : URL(fileURLWithPath: cwd).lastPathComponent
      let displayName = folder.isEmpty ? proc.tool.displayName : "\(proc.tool.displayName) · \(folder)"
      let project = cwd.isEmpty ? nil : MemberStore.inferProjectName(path: cwd)
      presences.append(AgentPresence(
        id: "pane-\(sid.prefix(8).lowercased())",
        name: displayName,
        tool: proc.tool,
        role: .none,
        project: project,
        path: cwd,
        pane: nil,
        pid: proc.pid,
        state: inspection.state,
        delivered: inspection.delivered,
        unrecognized: inspection.unrecognized,
        sessionFile: inspection.sessionFile,
        conversationId: inspection.conversationId,
        waitingDetail: inspection.waitingDetail,
        errorDetail: inspection.errorDetail,
        lastReply: inspection.lastReply,
        lastPrompt: inspection.lastPrompt,
        stateSource: stateSource
      ))
    }

    return presences
  }

  /// 读取全部 iTerm 分屏 + 内核进程表 + 只读会话文件状态 + 成员登记 + 所在群。
  public static func who(includeOfflineMembers: Bool = true, paneTimeout: TimeInterval = 15, requireStatusLog: Bool = false) throws -> [AgentPresence] {
    let started = Date()
    let result = try scanMembers(includeOfflineMembers: includeOfflineMembers, paneTimeout: paneTimeout)
    // 只用完整名单作比较。日志故障不能让 App、派活等原有功能停摆。
    if includeOfflineMembers {
      do { try StatusJournal.record(result, started: started) }
      catch { if requireStatusLog { throw error } }
    }
    return result
  }

  private static func scanMembers(includeOfflineMembers: Bool, paneTimeout: TimeInterval) throws -> [AgentPresence] {
    let panes: [ITermPane]
    do {
      panes = try ITermBridge.listAllPanes(timeout: paneTimeout)
    } catch HaiyinError.itermNotRunning {
      if includeOfflineMembers {
        return try offlineMembersOnly()
      }
      return []
    }

    if panes.isEmpty && !ProcessScanner.isITermRunning() {
      return includeOfflineMembers ? try offlineMembersOnly() : []
    }

    // AI 进程归哪个分屏：以进程环境变量 ITERM_SESSION_ID 为准（直接对 iTerm unique ID），tty 只作兜底。
    // 两边对不上（AppleScript 快照过时）时，这一轮只显示、不改 members.json，免得把登记接班给错的分屏。
    let scan = ProcessScanner.aiProcessesByPane(panes)
    let procsByPane = scan.byPane
    let canWriteMembers = scan.consistent
    let attachPaneIds = scan.attachPaneIds
    // 跳过运行 `haiyin host attach` 的外层 iTerm2 附着影子分屏（pty-* 后台托管会话本身绝不过滤）
    let visiblePanes = panes.filter { $0.isHostedPty || !attachPaneIds.contains($0.sessionId) }
    let livePaneIds = Set(visiblePanes.map(\.sessionId))
    let rooms = ChatStore.listAllRooms().filter {
      $0.meta.kind == .group && (ChatStore.isGlobalRoom($0.meta.room) || ChatStore.isWechatflowRoom($0.meta.room))
    }
    let hookRecords = HookStore.shared.loadStates()
    let liveRecords = MQStore.shared.loadLiveRecords()

    // 自动用当前环境变量锁定自身（如果正在从 AI 分屏里调用 haiyin）
    if canWriteMembers, let envSid = ITermBridge.currentSessionIdFromEnv(),
       let pane = visiblePanes.first(where: { $0.sessionId == envSid }) {
      let proc = procsByPane[pane.sessionId]
      let tool = proc?.tool ?? inferToolFromPaneName(pane.name)
      let cwd = proc?.cwd ?? (pane.path.isEmpty ? (ProcessScanner.cwdForTTY(pane.tty) ?? "") : pane.path)
      // 只登记分屏身份，不再用环境变量 CLAUDE_CODE_SESSION_ID 锁会话文件：
      // 长期运行的 haiyin watch 里这个变量还是 /clear 之前的旧 ID，会把成员锁回旧会话。会话一律在下面按进程信息认。
      if tool != .unknown && !cwd.isEmpty {
        try MemberStore.bind(
          sessionId: envSid,
          tool: tool,
          path: cwd,
          livePaneIds: livePaneIds
        )
      }
    }

    var members = try MemberStore.loadChecked()
    var changedIds = Set<String>()   // 本轮新增或改动的成员 id（最后按 id 合并写回）
    var removedIds = Set<String>()   // 本轮作废的自动登记 id

    // 分屏关掉：未产生过真实对话记录的空自动登记随分屏作废；
    // 已有真实会话记录（sessionFile / conversationId）或手工登记的成员一律保留为离线历史，随时可回看或恢复。
    members.removeAll { m in
      guard m.autoNamed == true, !m.hasRecordedSession, let sid = m.sessionId, !livePaneIds.contains(sid) else { return false }
      removedIds.insert(m.id)
      return true
    }
    for idx in members.indices {
      if members[idx].autoNamed == true, members[idx].hasRecordedSession,
         let sid = members[idx].sessionId, !livePaneIds.contains(sid) {
        members[idx].sessionId = nil
        members[idx].updatedAt = HaiyinTime.nowISO()
        changedIds.insert(members[idx].id)
      }
    }

    var paneInfo: [(pane: ITermPane, tool: AITool, pid: Int32?, cwd: String)] = []
    for pane in visiblePanes {
      let proc = procsByPane[pane.sessionId]
      let tool = proc?.tool ?? inferToolFromPaneName(pane.name)
      let cwd = proc?.cwd ?? (pane.path.isEmpty ? (ProcessScanner.cwdForTTY(pane.tty) ?? "") : pane.path)
      paneInfo.append((pane, tool, proc?.pid, cwd))
    }

    var matchedMemberIds = Set<String>()
    var presences: [AgentPresence] = []

    for entry in paneInfo {
      let pane = entry.pane
      let tool = entry.tool
      let cwd = entry.cwd

      // 1) 一律先按 iTerm 会话 unique ID 认人（分屏位置变了也不影响）
      var memberIdx = members.firstIndex(where: { $0.sessionId == pane.sessionId })

      // 自动登记的分屏里换了 AI：退出后只剩 shell 就先不认（名字保留到分屏关掉）；换成另一种 AI 就作废重起名
      if let idx = memberIdx, members[idx].autoNamed == true, members[idx].tool != tool {
        if tool == .unknown {
          memberIdx = nil
        } else {
          removedIds.insert(members[idx].id)
          changedIds.remove(members[idx].id)
          members.remove(at: idx)
          memberIdx = nil
        }
      }

      if memberIdx == nil && tool != .unknown && !cwd.isEmpty {
        // 2) 只让「刚登记、尚未绑定过任何分屏也无历史会话」的全新空槽位接班（优先手工登记，其次新建自由对话的待绑槽位），
        // 绝不抢占已有历史记录的离线旧成员（如旧「投产 · 知量」），避免串名、串账号和覆写旧记录。
        let pendingSlotIdx = members.firstIndex(where: { m in
          m.autoNamed != true
            && !m.id.hasPrefix(m.tool.rawValue + "-inbox-")
            && !matchedMemberIds.contains(m.id)
            && m.tool == tool
            && HaiyinPaths.expand(m.path) == HaiyinPaths.expand(cwd)
            && m.sessionId == nil
            && !m.hasRecordedSession
        }) ?? members.firstIndex(where: { m in
          m.autoNamed == true
            && !matchedMemberIds.contains(m.id)
            && m.tool == tool
            && HaiyinPaths.expand(m.path) == HaiyinPaths.expand(cwd)
            && m.sessionId == nil
            && !m.hasRecordedSession
        })
        if let idx = pendingSlotIdx {
          members[idx].sessionId = pane.sessionId
          members[idx].updatedAt = HaiyinTime.nowISO()
          changedIds.insert(members[idx].id)
          memberIdx = idx
        } else {
          // 3) 第一次看到的新分屏：按「工具 + 目录」起个好记的名字，连同会话 ID 登记，此后不变
          let name = MemberStore.autoName(tool: tool, path: cwd, existing: members)
          let record = MemberRecord(
            id: name,
            name: name,
            tool: tool,
            sessionId: pane.sessionId,
            path: HaiyinPaths.expand(cwd),
            project: MemberStore.inferProjectName(path: cwd),
            role: .none,
            autoNamed: true
          )
          members.append(record)
          removedIds.remove(name)
          changedIds.insert(name)
          memberIdx = members.count - 1
        }
      }

      let member = memberIdx.map { members[$0] }
      if let m = member { matchedMemberIds.insert(m.id) }

      let effectiveTool = tool != .unknown ? tool : (member?.tool ?? .unknown)

      let inspection: SessionInspection
      let stateSource: String?
      if effectiveTool == .unknown {
        inspection = SessionInspection(state: .idle)
        stateSource = nil
      } else if entry.pid == nil {
        // AI 进程已退出或偶发未扫到 pid：若该分屏近期（5 分钟内）刚通过 hook 上报过 error，保留该报错，
        // 避免把刚报出的「额度已用完」等异常直接盖成 off；其余情况报 off，不再翻旧会话文件猜状态。
        if let hookRec = HookStore.recentErrorRecord(
          paneId: pane.sessionId,
          tool: effectiveTool,
          boundSessionId: member?.conversationId,
          in: hookRecords
        ) {
          inspection = inspectionFromHook(hookRec)
          stateSource = "hook"
        } else {
          inspection = SessionInspection(
            state: .off,
            sessionFile: member?.sessionFile,
            conversationId: member?.conversationId
          )
          stateSource = nil
        }
      } else {
        let procStart = entry.pid.flatMap { ProcessScanner.startDate(pid: $0) }
        let resolved = resolveOnlineState(
          memberId: member?.id,
          paneId: pane.sessionId,
          tool: effectiveTool,
          processStartDate: procStart,
          hookRecords: hookRecords,
          liveRecords: liveRecords,
          agyFatalError: (effectiveTool == .agy && entry.pid != nil)
            ? AgyLog.fatalStartupError(pid: entry.pid!, startDate: procStart)
            : nil
        )
        inspection = resolved.inspection
        stateSource = resolved.stateSource
      }

      // 在线 AI 进程已接入 hooks 时，把 hook 绑定的会话 ID / 文件同步进 members（含自由对话，关闭终端后可保留历史），
      // /clear、/new 换新会话后 SessionStart 会自动覆盖。
      if let idx = memberIdx,
         entry.pid != nil, effectiveTool != .unknown,
         stateSource == "hook" {
        var updated = members[idx]
        var dirty = false
        let sf = (inspection.sessionFile?.isEmpty == false) ? inspection.sessionFile : nil
        let cid = (inspection.conversationId?.isEmpty == false) ? inspection.conversationId : nil
        if updated.sessionFile != sf {
          updated.sessionFile = sf
          dirty = true
        }
        if updated.conversationId != cid {
          updated.conversationId = cid
          dirty = true
        }
        if dirty {
          updated.updatedAt = HaiyinTime.nowISO()
          members[idx] = updated
          changedIds.insert(updated.id)
        }
      }

      let id = member?.id ?? "pane-\(pane.sessionId.prefix(8).lowercased())"
      let displayName = member?.name ?? defaultDisplayName(pane: pane, tool: effectiveTool, cwd: cwd)
      let project = member?.project ?? (cwd.isEmpty ? nil : MemberStore.inferProjectName(path: cwd))
      let activeGroups = groupNames(rooms: rooms, project: project, names: [displayName, id])

      presences.append(AgentPresence(
        id: id,
        name: displayName,
        tool: effectiveTool,
        role: member?.role ?? .none,
        account: member?.account,
        model: member?.model,
        port: member?.port,
        project: project,
        task: member?.task,
        path: cwd,
        pane: pane,
        pid: entry.pid,
        state: inspection.state,
        delivered: inspection.delivered,
        unrecognized: inspection.unrecognized,
        sessionFile: inspection.sessionFile,
        conversationId: inspection.conversationId,
        waitingDetail: inspection.waitingDetail,
        errorDetail: inspection.errorDetail,
        lastReply: inspection.lastReply,
        lastPrompt: inspection.lastPrompt,
        groups: activeGroups,
        stateSource: stateSource
      ))
    }

    // 只把本轮的改动按 id 合并进最新的 members.json，不用整份旧名单覆盖别人刚写的内容；
    // 进程与分屏对不上的一轮一律不写
    if canWriteMembers && (!changedIds.isEmpty || !removedIds.isEmpty) {
      let changed = members.filter { changedIds.contains($0.id) }
      try MemberStore.update { list in
        list.removeAll { removedIds.contains($0.id) }
        for rec in changed {
          if let i = list.firstIndex(where: { $0.id == rec.id }) {
            list[i] = rec
          } else {
            list.append(rec)
          }
        }
      }
    }

    if includeOfflineMembers {
      // 未产生过对话记录的自动登记不作为离线成员；已有真实会话记录的自由对话与手工登记成员均保留为离线历史
      for m in members where !matchedMemberIds.contains(m.id) && (m.autoNamed != true || m.hasRecordedSession) {
        let activeGroups = groupNames(rooms: rooms, project: m.project, names: [m.name, m.id])
        presences.append(AgentPresence(
          id: m.id,
          name: m.name,
          tool: m.tool,
          role: m.role,
          account: m.account,
          model: m.model,
          port: m.port,
          project: m.project,
          task: m.task,
          path: m.path,
          pane: nil,
          pid: nil,
          state: .off,
          delivered: false,
          unrecognized: false,
          sessionFile: m.sessionFile,
          conversationId: m.conversationId,
          groups: activeGroups
        ))
      }
    }

    return presences
  }

  /// 成员所在的活跃群（全局 AI 群与独立微信流群，不含已归档旧群）。
  private static func groupNames(rooms: [ChatStore.RoomSummary], project: String?, names: [String]) -> [String] {
    var out: [String] = []
    for r in rooms where r.meta.kind == .group {
      if ChatStore.isWechatflowRoom(r.meta.room) || r.meta.project.map(ChatStore.isWechatflowRoom) == true {
        if project.map(ChatStore.isWechatflowRoom) == true || names.contains(where: { r.meta.members.contains($0) }) {
          out.append(r.meta.room)
        }
      } else if ChatStore.isGlobalRoom(r.meta.room) {
        if project.map(ChatStore.isWechatflowRoom) != true || names.contains(where: { r.meta.members.contains($0) }) {
          out.append(r.meta.room)
        }
      }
    }
    return out
  }

  private static func offlineMembersOnly() throws -> [AgentPresence] {
    let members = try MemberStore.loadChecked()
    return members.map { m in
      AgentPresence(
        id: m.id,
        name: m.name,
        tool: m.tool,
        role: m.role,
        account: m.account,
        model: m.model,
        port: m.port,
        project: m.project,
        task: m.task,
        path: m.path,
        pane: nil,
        pid: nil,
        state: .off,
        sessionFile: m.sessionFile,
        conversationId: m.conversationId
      )
    }
  }

  // MARK: - 2. 识别调用方身份

  public static func resolveSender(explicitFrom: String?, presences: [AgentPresence]) -> (name: String, presence: AgentPresence?) {
    (try? messageSender(explicitFrom: explicitFrom, presences: presences)) ?? ("haiyin", nil)
  }

  static func messageSender(
    explicitFrom: String?, presences: [AgentPresence],
    environment: [String: String] = ProcessInfo.processInfo.environment,
    cwd: String = FileManager.default.currentDirectoryPath
  ) throws -> (name: String, presence: AgentPresence?) {
    if let f = explicitFrom?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty {
      let hit = matchPresence(query: f, in: presences)
      return (hit?.name ?? f, hit)
    }
    var sender = ITermBridge.currentSessionIdFromEnv(environment).flatMap { sid in
      presences.first { $0.pane?.sessionId == sid }
    }

    // Codex 后台执行命令时可能没有分屏变量，或继承了别的分屏。切到截图目录后会话 ID 仍然有效。
    if let id = nonEmpty(environment["CODEX_THREAD_ID"]) ?? nonEmpty(environment["CODEX_SESSION_ID"]) {
      let codex = presences.filter { $0.tool == .codex }
      let sessions = codex.filter { $0.conversationId == id }
      let online = sessions.filter { $0.pane != nil }
      let known = online.isEmpty ? sessions : online
      if known.count == 1, let hit = known.first {
        return (hit.name, hit)
      }

      // 新会话可能还没登记 ID。按实际目录找唯一在线成员，主仓库和非 Git 目录也适用。
      let directory = WorktreeManager.normalize(cwd)
      let candidates = codex.filter { $0.pane != nil && !$0.path.isEmpty }
      var matches = candidates.filter { WorktreeManager.normalize($0.path) == directory }
      if matches.isEmpty, let repo = WorktreeManager.resolveMainRepo(for: cwd) {
        let root = WorktreeManager.normalize(repo.worktreeRoot)
        matches = candidates.filter { WorktreeManager.normalize($0.path) == root }
      }
      // 切到其他工人的目录时，不能借用对方已经绑定的会话。
      if matches.count == 1, let hit = matches.first, hit.conversationId == nil || hit.conversationId == id {
        return (hit.name, hit)
      }
      if let sender, sender.tool == .codex, sender.conversationId == nil,
         matches.isEmpty || matches.contains(sender) {
        return (sender.name, sender)
      }
      throw HaiyinError.invalidArgument("无法确定 Codex 发言人，请用 --from 指定成员")
    }

    // 没有 Codex 会话变量时，保留原来的分屏和副本判断。
    if sender?.tool != .codex,
       let repo = WorktreeManager.resolveMainRepo(for: cwd),
       repo.isLinkedWorktree {
      let worktree = WorktreeManager.normalize(repo.worktreeRoot)
      let matches = presences.filter {
        $0.pane != nil && $0.tool != .unknown && !$0.path.isEmpty
          && WorktreeManager.normalize($0.path) == worktree
      }
      if matches.count == 1 { sender = matches[0] }
    }
    return (sender?.name ?? "user", sender)
  }

  /// 按 id、显示名、分屏 sessionId、坐标（如 1.7.1）、目录路径或工具名查找成员
  public static func matchPresence(query: String, in presences: [AgentPresence]) -> AgentPresence? {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return nil }
    let low = q.lowercased()

    // 1. 精确匹配 id / name / sessionId / coordinate / 展开后路径
    if let hit = presences.first(where: { $0.id.lowercased() == low }) { return hit }
    if let hit = presences.first(where: { $0.name.lowercased() == low }) { return hit }
    if let hit = presences.first(where: { $0.pane?.sessionId.lowercased() == low }) { return hit }
    if let hit = presences.first(where: { $0.pane?.coordinate == q }) { return hit }
    let expanded = HaiyinPaths.expand(q)
    if let hit = presences.first(where: { !$0.path.isEmpty && $0.path == expanded }) { return hit }

    // 2. 在线成员里按工具名唯一匹配（如传 "agy" 或 "claude" 且当前只有一个在线该工具或名字前缀匹配）
    let online = presences.filter { $0.pane != nil }
    let toolMatches = online.filter { $0.tool.rawValue == low }
    if toolMatches.count == 1 { return toolMatches[0] }

    let partial = online.filter {
      $0.name.lowercased().contains(low) || $0.id.lowercased().contains(low)
    }
    if partial.count == 1 { return partial[0] }

    return nil
  }

  // MARK: - 3. 拉群（group new）

  public static func createGroup(
    name: String,
    memberQueries: [String],
    topic: String,
    explicitFrom: String? = nil,
    waitTimeoutSeconds: Int = 10
  ) throws -> SayOutcome {
    let deadline = Date().addingTimeInterval(sayTimeLimit)
    let presences = try who()
    let sender = try messageSender(explicitFrom: explicitFrom, presences: presences)

    var resolvedTargets: [AgentPresence] = []
    var memberNames: [String] = [sender.name]
    var memberProjects: [String: String] = [:]
    memberProjects[sender.name] = nonEmpty(sender.presence?.project)

    for q in memberQueries {
      guard let target = matchPresence(query: q, in: presences) else {
        throw HaiyinError.targetNotFound(q)
      }
      if !memberNames.contains(target.name) {
        memberNames.append(target.name)
        memberProjects[target.name] = nonEmpty(target.project)
      }
      let isSelf = (sender.presence != nil && target.id == sender.presence?.id)
        || (sender.presence?.pane != nil && target.pane?.sessionId == sender.presence?.pane?.sessionId)
        || target.name == sender.name
      if !isSelf && !resolvedTargets.contains(where: { $0.id == target.id }) {
        resolvedTargets.append(target)
      }
    }

    let meta = try ChatStore.createRoom(
      room: name,
      kind: .group,
      topic: topic,
      creator: sender.name,
      members: memberNames,
      workspace: sender.presence?.project,
      memberProjects: memberProjects
    )

    _ = try ChatStore.appendMessage(
      room: meta.room,
      kind: .group,
      from: "system",
      to: [],
      body: "\(sender.name) 创建了跨项目群「\(meta.room)」，成员：\(meta.members.joined(separator: "、"))，话题：\(topic)",
      delivered: true
    )

    // 先记成「未投递」，全部确认送到后再改成已投递（T14：以前先写死 true，say 被中途 kill 就留下假记录）
    var (msg, bodyAbsPath) = try ChatStore.appendMessage(
      room: meta.room,
      kind: .group,
      from: sender.name,
      to: resolvedTargets.map(\.name),
      body: topic,
      delivered: false,
      inbox: resolvedTargets.filter { RoleStore.isBrain($0.role) }.map(\.name),
      mentions: resolvedTargets.map(\.name)
    )

    let deliveries = deliverToTargets(
      targets: resolvedTargets,
      meta: meta,
      message: msg,
      bodyAbsolutePath: bodyAbsPath,
      waitTimeoutSeconds: waitTimeoutSeconds,
      resetBeforeSend: false,
      typeToBrain: false,
      deadline: deadline
    )
    finishRecord(meta: meta, message: &msg, deliveries: deliveries)

    return SayOutcome(
      room: meta.room,
      kind: .group,
      message: msg,
      deliveries: deliveries
    )
  }

  // MARK: - 4. 发言（say：T102 起默认进全局 AI 群，微信流独立保留）

  /// 发言（T102 起统一进全局 AI 群 `ai`，消息带发言人 `project` 标签）：
  /// - `target` 为空或 `ai` / `AI 群` → 发进全局 AI 群（微信流收件/成员保持发进微信流群）
  /// - `target` 为 `wechatflow` / `微信流` → 独立发进微信流群，不并入全局群
  /// - `target` 为旧项目名或旧群名 → 落到全局 AI 群并返回一行提示（`redirectNote`）
  /// - `target` 为成员（简写 `say <成员> "话"`）→ 在全局 AI 群里 @ 这个人（微信流成员仍在微信流群）
  /// 群里只往被 @ 的 AI 终端打字；没 @ 任何人的只存档。
  public static func say(
    target: String?,
    mentions: [String] = [],
    body: String,
    resetBeforeSend: Bool = false,
    explicitFrom: String? = nil,
    waitTimeoutSeconds: Int = 10,
    typeToBrain: Bool = false, inboxSession: InboxSession? = nil
  ) throws -> SayOutcome {
    let presences = try who()
    return try sayWithPresences(
      target: target,
      mentions: mentions,
      body: body,
      resetBeforeSend: resetBeforeSend,
      explicitFrom: explicitFrom,
      waitTimeoutSeconds: waitTimeoutSeconds,
      typeToBrain: typeToBrain,
      inboxSession: inboxSession,
      presences: presences
    )
  }

  /// 便于单测直接注入在线快照与投递钩子（不依赖真实 iTerm2）。
  static func sayWithPresences(
    target: String?,
    mentions: [String] = [],
    body: String,
    resetBeforeSend: Bool = false,
    explicitFrom: String? = nil,
    waitTimeoutSeconds: Int = 10,
    typeToBrain: Bool = false,
    inboxSession: InboxSession? = nil,
    presences: [AgentPresence],
    environment: [String: String] = ProcessInfo.processInfo.environment,
    cwd: String = FileManager.default.currentDirectoryPath,
    watchedInboxes: () -> Set<String> = ProcessScanner.watchedInboxes,
    deliver: (([AgentPresence], ChatMeta, ChatMessage, String?) -> [DeliveryReport])? = nil
  ) throws -> SayOutcome {
    let deadline = Date().addingTimeInterval(sayTimeLimit)
    let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedBody.isEmpty else {
      throw HaiyinError.invalidArgument("发言内容不能为空")
    }

    let sender = try messageSender(
      explicitFrom: explicitFrom,
      presences: presences,
      environment: environment,
      cwd: cwd
    )

    var mentionQueries = mentions
      .map { $0.hasPrefix("@") ? String($0.dropFirst()) : $0 }
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }

    var room: ChatMeta?
    var redirectNote: String?
    var explicitGlobal = false
    var explicitWechatflow = false

    if let t = target?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
      if ChatStore.isGlobalRoomAlias(t) {
        explicitGlobal = true
      } else if ChatStore.isWechatflowRoom(t) {
        explicitWechatflow = true
      } else if ChatStore.loadMeta(room: t, kind: .group) != nil
        || ChatStore.projectRoom(project: t) != nil
        || ChatStore.knownProjects().contains(t)
        || t == ChatStore.otherProjectName {
        // 旧项目名 / 旧群名：只读归档不再写入，统一落到全局 AI 群并给一行提示
        explicitGlobal = true
        redirectNote = "提示：旧群「\(t)」已归档，消息已发到全局 AI 群（以后可直接省略群名）"
      } else if matchPresence(query: t, in: presences) != nil {
        // 简写：say <成员> "话" ＝ 在群里 @ 这个人
        mentionQueries.insert(t, at: 0)
      } else {
        throw HaiyinError.targetNotFound(t)
      }
    }

    var mentionTargets: [AgentPresence] = []
    for q in mentionQueries {
      guard let hit = matchPresence(query: q, in: presences) else {
        throw HaiyinError.targetNotFound("@" + q)
      }
      if !mentionTargets.contains(where: { $0.id == hit.id }) {
        mentionTargets.append(hit)
      }
    }

    if let session = inboxSession {
      guard mentionTargets.count == 1, let hit = mentionTargets.first,
            session.matches(hit, agent: hit.tool.rawValue) else {
        throw HaiyinError.invalidArgument("原会话已变化，未投递")
      }
    }

    if explicitWechatflow {
      room = try ChatStore.ensureProjectRoom(project: ChatStore.wechatflowRoomName)
    } else if inboxSession != nil {
      let p = nonEmpty(mentionTargets.first?.project) ?? ChatStore.wechatflowRoomName
      room = try ChatStore.ensureProjectRoom(project: p)
    } else if explicitGlobal {
      room = try ChatStore.ensureGlobalRoom()
    } else {
      // 未指定群名：微信流收件会话/成员保持独立在微信流群；其余全部进全局 AI 群
      let senderIsWechatflow = sender.presence?.project.map(ChatStore.isWechatflowRoom) == true
      let targetsAllWechatflow = !mentionTargets.isEmpty
        && mentionTargets.allSatisfy { $0.project.map(ChatStore.isWechatflowRoom) == true }
      if senderIsWechatflow || (sender.presence == nil && targetsAllWechatflow) {
        room = try ChatStore.ensureProjectRoom(project: ChatStore.wechatflowRoomName)
      } else {
        room = try ChatStore.ensureGlobalRoom()
      }
    }

    return try sayInRoom(
      meta: room!,
      sender: sender,
      body: trimmedBody,
      presences: presences,
      explicitTargets: mentionTargets,
      waitTimeoutSeconds: waitTimeoutSeconds,
      resetBeforeSend: resetBeforeSend,
      typeToBrain: typeToBrain,
      deadline: deadline,
      inboxSession: inboxSession,
      redirectNote: redirectNote,
      watchedInboxes: watchedInboxes,
      deliver: deliver
    )
  }

  private static func nonEmpty(_ s: String?) -> String? {
    guard let s, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
    return s
  }

  /// 发言人归属项目标签：取成员登记的项目；站长（user/站长）与系统消息可为空。
  private static func resolvedSenderProject(_ sender: (name: String, presence: AgentPresence?)) -> String? {
    let low = sender.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if low.isEmpty || low == "user" || low == "站长" || low == "system" || low == "haiyin" {
      return nil
    }
    if let p = nonEmpty(sender.presence?.project) {
      return p
    }
    let members = MemberStore.load()
    if let id = sender.presence?.id,
       let hit = members.first(where: { $0.id == id }),
       let p = nonEmpty(hit.project) {
      return p
    }
    if let hit = members.first(where: { $0.id.lowercased() == low || $0.name.lowercased() == low }),
       let p = nonEmpty(hit.project) {
      return p
    }
    return nil
  }

  /// 挂着监听、只写 MQ 不打字的收件人：任何成员按 ID / 显示名识别，`role:` 与 `brain:<项目>` 只对大脑生效。一次发言只查一次进程，存档和实际投递共用这份名单。
  static func inboxTargets(
    _ targets: [AgentPresence], typeToBrain: Bool,
    watched: () -> Set<String> = ProcessScanner.watchedInboxes
  ) -> [String] {
    guard !typeToBrain else { return [] }
    guard !targets.isEmpty else { return [] }
    let active = watched()
    guard !active.isEmpty else { return [] }
    let roles = RoleStore.list()
    return targets.filter { target in
      if active.contains(target.id) || active.contains(target.name) { return true }
      guard RoleStore.isBrain(target.role, roles: roles) else { return false }
      if active.contains("role:brain") || active.contains("role:\(target.role.rawValue)") { return true }
      if let proj = target.project, !proj.isEmpty, active.contains("brain:\(proj)") {
        return true
      }
      return false
    }.map(\.name)
  }

  private static func sayInRoom(
    meta: ChatMeta,
    sender: (name: String, presence: AgentPresence?),
    body: String,
    presences: [AgentPresence],
    explicitTargets: [AgentPresence] = [],
    waitTimeoutSeconds: Int,
    resetBeforeSend: Bool,
    typeToBrain: Bool,
    deadline: Date,
    inboxSession: InboxSession? = nil,
    redirectNote: String? = nil,
    watchedInboxes: () -> Set<String> = ProcessScanner.watchedInboxes,
    deliver: (([AgentPresence], ChatMeta, ChatMessage, String?) -> [DeliveryReport])? = nil
  ) throws -> SayOutcome {
    // 发言速率限制：同一发言人在同一群里 60 秒内最多 4 条（可在 config.json 调），不看对方有没有回复；
    // 人类（user）与大脑（role == brain）完全不受限。
    let isRateLimitExempt = sender.name == "user" || (sender.presence.map { RoleStore.isBrain($0.role) } == true)
    if !isRateLimitExempt {
      let rateConfig = ChatStore.loadRateLimitConfig()
      if let waitSeconds = ChatStore.rateLimitWaitSeconds(
        messages: ChatStore.readMessages(room: meta.room, kind: meta.kind),
        sender: sender.name,
        config: rateConfig
      ) {
        throw HaiyinError.rateLimitReached(
          room: meta.room,
          sender: sender.name,
          retryAfterSeconds: waitSeconds
        )
      }
    }

    func isSelf(_ p: AgentPresence) -> Bool {
      (sender.presence != nil && p.id == sender.presence?.id)
        || (sender.presence?.pane != nil && p.pane?.sessionId == sender.presence?.pane?.sessionId)
        || p.name == sender.name
    }

    // 收件人：
    // - 命令行明确 @ 了谁 → 只给他们；
    // - 否则从正文里认 `@名字`；
    // - 都没有：只存档，不打扰任何人。
    var targets: [AgentPresence] = []
    var offlineNames: [String] = []
    var recipientNames: [String] = []
    if !explicitTargets.isEmpty {
      targets = explicitTargets.filter { !isSelf($0) }
      recipientNames = targets.map(\.name)
    } else {
      var valid = meta.members
      if meta.isProjectGroup || ChatStore.isGlobalRoom(meta.room) {
        for p in presences where !valid.contains(p.name) { valid.append(p.name) }
        for p in presences where !valid.contains(p.id) { valid.append(p.id) }
      } else {
        for p in presences where meta.members.contains(p.name) && !valid.contains(p.id) {
          valid.append(p.id)
        }
      }
      for name in ChatStore.parseMentions(in: body, validNames: valid) {
        if let p = matchPresence(query: name, in: presences) {
          if isSelf(p) || targets.contains(where: { $0.id == p.id }) { continue }
          targets.append(p)
          recipientNames.append(p.name)
        } else if name != sender.name && !recipientNames.contains(name) {
          offlineNames.append(name)
          recipientNames.append(name)
        }
      }
    }

    let senderProject = resolvedSenderProject(sender)

    if recipientNames.isEmpty {
      let (msg, _) = try ChatStore.appendMessage(
        room: meta.room,
        kind: meta.kind,
        from: sender.name,
        to: [],
        body: body,
        delivered: true,
        project: senderProject
      )
      return SayOutcome(
        room: meta.room,
        kind: meta.kind,
        message: msg,
        deliveries: [],
        redirectNote: redirectNote
      )
    }

    // 先记成「未投递」，全部确认送到后再改成已投递（T14：以前先写死 true，say 被中途 kill 就留下假记录）
    var (msg, bodyAbsPath) = try ChatStore.appendMessage(
      room: meta.room,
      kind: meta.kind,
      from: sender.name,
      to: recipientNames,
      body: body,
      delivered: false,
      project: senderProject,
      inbox: inboxTargets(targets, typeToBrain: typeToBrain, watched: watchedInboxes),
      mentions: recipientNames
    )

    var deliveries = deliver?(targets, meta, msg, bodyAbsPath) ?? deliverToTargets(
      targets: targets,
      meta: meta,
      message: msg,
      bodyAbsolutePath: bodyAbsPath,
      waitTimeoutSeconds: waitTimeoutSeconds,
      resetBeforeSend: resetBeforeSend,
      typeToBrain: typeToBrain,
      deadline: deadline, inboxSession: inboxSession
    )

    for off in offlineNames {
      deliveries.append(DeliveryReport(target: off, delivered: false, state: .off, error: "\(off) 不在线"))
    }

    finishRecord(meta: meta, message: &msg, deliveries: deliveries)

    return SayOutcome(
      room: meta.room,
      kind: meta.kind,
      message: msg,
      deliveries: deliveries,
      redirectNote: redirectNote
    )
  }

  // MARK: - 5. 投递逻辑（单行 + 状态检查 + 等待空闲）

  /// 投递结束后收尾聊天记录：全部确认送到 → 把这条改成已投递；有没送到的 → 追加一条系统说明，让群聊页明确可见
  private static func finishRecord(meta: ChatMeta, message: inout ChatMessage, deliveries: [DeliveryReport]) {
    let failed = deliveries.filter(\.isFailure)
    if failed.isEmpty {
      if (try? ChatStore.markDelivered(room: meta.room, kind: meta.kind, message: message)) == true {
        message.delivered = true
      }
      return
    }
    let summary = failed.map { "\($0.target)：\($0.error ?? $0.state.label)" }.joined(separator: "；")
    _ = try? ChatStore.appendMessage(
      room: meta.room,
      kind: meta.kind,
      from: "system",
      to: [],
      body: "第 \(message.seq) 条未能全部投递（\(summary)）",
      delivered: false,
      error: summary
    )
  }

  private static func deliverToTargets(
    targets: [AgentPresence],
    meta: ChatMeta,
    message: ChatMessage,
    bodyAbsolutePath: String?,
    waitTimeoutSeconds: Int,
    resetBeforeSend: Bool,
    typeToBrain: Bool,
    deadline: Date, inboxSession: InboxSession? = nil
  ) -> [DeliveryReport] {
    var reports: [DeliveryReport] = []
    func remaining() -> TimeInterval { deadline.timeIntervalSinceNow }
    /// 调 AppleScript 的超时：不超过剩余时间（至少 1 秒）
    func scriptTimeout(_ cap: TimeInterval) -> TimeInterval { max(1, min(cap, remaining())) }

    for target in targets {
      if message.inbox?.contains(target.name) == true {
        reports.append(DeliveryReport(
          target: target.name,
          delivered: false,
          state: target.state,
          note: "对方挂着 MQ 监听，已写入 MQ；要强制打字加 --type",
          inbox: true
        ))
        continue
      }

      guard let pane = target.pane else {
        reports.append(DeliveryReport(target: target.name, delivered: false, state: .off, error: "分屏已关闭"))
        continue
      }

      // 总时限快到了：不再打字，如实报没投递
      if remaining() < minConfirmBudget {
        reports.append(DeliveryReport(
          target: target.name,
          delivered: false,
          state: target.state,
          error: "总时限（约 \(Int(sayTimeLimit)) 秒）到了，没来得及投递，请稍后重发"
        ))
        continue
      }

      // 实时检查状态：waiting 立即返回；working 先短暂等空闲；off 不投
      var currentState = target.state
      var waitDetail = target.waitingDetail

      if currentState == .waiting {
        reports.append(DeliveryReport(
          target: target.name,
          delivered: false,
          state: .waiting,
          error: waitDetail.map { "正在等批准（\($0)）" } ?? "正在等批准"
        ))
        continue
      }

      if currentState == .working {
        let wantWait = min(otherBusyWaitCap, TimeInterval(max(1, waitTimeoutSeconds)))
        let waitUntil = min(Date().addingTimeInterval(wantWait), deadline.addingTimeInterval(-minConfirmBudget))
        while currentState == .working && Date() < waitUntil {
          Thread.sleep(forTimeInterval: 1.0)
          if let freshList = try? who(includeOfflineMembers: false, paneTimeout: scriptTimeout(5)),
             let fresh = freshList.first(where: { $0.pane?.sessionId == pane.sessionId }) {
            if let inboxSession, !inboxSession.matches(fresh, agent: target.tool.rawValue) {
              currentState = .off
              break
            }
            currentState = fresh.state
            waitDetail = fresh.waitingDetail
          } else {
            currentState = .off
            break
          }
        }
      }

      if currentState == .waiting {
        reports.append(DeliveryReport(
          target: target.name,
          delivered: false,
          state: .waiting,
          error: waitDetail.map { "正在等批准（\($0)）" } ?? "正在等批准"
        ))
        continue
      }
      if currentState == .off {
        reports.append(DeliveryReport(target: target.name, delivered: false, state: .off, error: "对方已离线"))
        continue
      }
      if currentState == .working {
        reports.append(DeliveryReport(
          target: target.name,
          delivered: false,
          state: .working,
          error: resetBeforeSend
            ? "对方正忙，--new 要等它空闲才能清空旧会话，未投递，请稍后重发"
            : "对方正忙（working），已入队，待对方空闲自动投递",
          queued: !resetBeforeSend
        ))
        continue
      }

      // 若该分屏存在未输出打断留下的待清行标记，先消费并按一次 Ctrl+C 清空残留输入，再继续发消息或 /clear
      clearPendingInputLineIfNeeded(paneId: pane.sessionId, timeout: scriptTimeout(5))

      // --new：先发 /clear（Claude/agy）或 /new（Codex），等对方收到新会话的 SessionStart 回到空闲再发正文
      if resetBeforeSend {
        let resetCmd = target.tool == .codex ? "/new" : "/clear"
        let resetSentAt = Date()
        do {
          try ITermBridge.sendLine(sessionId: pane.sessionId, text: resetCmd, timeout: scriptTimeout(15))
          waitIdleAfterReset(
            paneSessionId: pane.sessionId,
            tool: target.tool,
            sentAt: resetSentAt,
            until: deadline.addingTimeInterval(-minConfirmBudget)
          )
        } catch {
          reports.append(DeliveryReport(
            target: target.name,
            delivered: false,
            state: currentState,
            error: "清空旧会话失败：\(error.localizedDescription)"
          ))
          continue
        }
      }

      let line = buildDeliveryLine(meta: meta, message: message, bodyAbsolutePath: bodyAbsolutePath)
      do {
        // 发送前记下 hooks 事件流末尾偏移量，回车后只认发送之后新到的 UserPromptSubmit / PreInvocation
        var probe = DeliveryProbe(paneId: pane.sessionId, tool: target.tool)
        try ITermBridge.sendLine(sessionId: pane.sessionId, text: line, timeout: scriptTimeout(15))
        var report = confirmDelivery(
          target: target,
          sessionId: pane.sessionId,
          line: line,
          probe: &probe,
          state: currentState,
          allowEnterRetry: resetBeforeSend || target.stateSource == "hook",
          deadline: deadline
        )
        if RoleStore.isBrain(target.role) && !typeToBrain {
          let reason = "对方没挂收件箱，已改为打字投递"
          report.note = [reason, report.note].compactMap { $0 }.joined(separator: "，")
        }
        if report.delivered {
          // 已直接投递并确认：立刻 ack 该成员的 MQ mention 事件，避免对方 Stop 空闲补推时重复投递
          let dedupeKey = "chat:\(meta.room):\(message.seq)"
          if let ev = MQStore.shared.readEvents(topic: MQStore.defaultTopic).last(where: { $0.dedupeKey == dedupeKey }) {
            _ = try? MQStore.shared.ack(topic: MQStore.defaultTopic, consumerId: target.id, seqs: [ev.seq])
          }
        }
        reports.append(report)
      } catch {
        reports.append(DeliveryReport(
          target: target.name,
          delivered: false,
          state: currentState,
          error: "\(error.localizedDescription)（字可能已部分打进对方输入框，请到 iTerm 看一眼再决定是否重发）"
        ))
      }
    }

    return reports
  }

  /// `/clear`、`/new` 之后等对方收到新会话的 `SessionStart`（回到 idle）再发正文：
  /// 至少等 1.5 秒，之后每 0.3 秒看一次 hooks 状态，最多等 12 秒（且不超过总时限）；等不到也照发，由投递确认如实报结果。
  private static func waitIdleAfterReset(
    paneSessionId: String,
    tool: AITool,
    sentAt: Date,
    until hardStop: Date
  ) {
    Thread.sleep(forTimeInterval: max(0, min(1.5, hardStop.timeIntervalSinceNow)))
    let deadline = min(Date().addingTimeInterval(10.5), hardStop)
    while Date() < deadline {
      let records = HookStore.shared.loadStates()
      if let rec = HookStore.matchRecord(
        paneId: paneSessionId,
        tool: tool,
        processStartDate: sentAt,
        in: records
      ), rec.state == .idle {
        Thread.sleep(forTimeInterval: 0.5)
        return
      }
      Thread.sleep(forTimeInterval: 0.3)
    }
  }

  /// 斜杠命令确认等待上限（秒）：Claude / Codex 默认 12 秒，agy 为 2.5 秒（agy 执行 `/clear` 未必立刻建新会话并触发 `SessionStart`）。
  static let defaultSlashWaitLimit: TimeInterval = 12
  static let agySlashWaitLimit: TimeInterval = 2.5

  static func slashWaitLimit(for tool: AITool) -> TimeInterval {
    tool == .agy ? agySlashWaitLimit : defaultSlashWaitLimit
  }

  /// 回车后通过 hooks 事件流确认这条消息真的提交了（Claude/Codex 认 `UserPromptSubmit`，agy 认 `PreInvocation`）：
  /// - 斜杠命令（如 `/clear`、`/compact`）不触发提交事件且不补按回车，另走 `confirmSlashDelivery`；
  /// - 约 3 秒没收到任何新 hook 事件，就补按一次回车，最多补两次；
  /// - 收到该分屏的其他新 hook 事件但还没对上这条指纹：不再补回车，最多等 12 秒；
  /// - 未接入 hooks 的会话不补按回车（避免误点启动弹窗或 Codex `/hooks` 信任确认框）；
  /// - 一切都不超过总时限 `deadline`；没确认就绝不报已投递（不读屏幕、不截图）。
  static func confirmDelivery(
    target: AgentPresence,
    sessionId: String,
    line: String,
    probe: inout DeliveryProbe,
    state: SessionState,
    allowEnterRetry: Bool = true,
    deadline: Date,
    slashWaitLimit: TimeInterval? = nil,
    slashPollInterval: TimeInterval = 0.25
  ) -> DeliveryReport {
    guard probe.canVerify else {
      return DeliveryReport(target: target.name, delivered: true, state: state, note: "对方不是 AI 会话，没法核对")
    }

    if DeliveryProbe.isSlashCommand(line) {
      return confirmSlashDelivery(
        target: target,
        line: line,
        probe: &probe,
        state: state,
        deadline: deadline,
        waitLimit: slashWaitLimit ?? Self.slashWaitLimit(for: target.tool),
        pollInterval: slashPollInterval
      )
    }

    let fingerprint = DeliveryProbe.fingerprint(of: line)
    let sentAt = Date()
    let retryWindow: TimeInterval = 3.0
    let maxEnterRetries = 2
    let changeDeadline = min(sentAt.addingTimeInterval(12), deadline)
    var windowStart = sentAt
    var enterRetries = 0
    var sawChange = false

    func retryNote() -> String? {
      enterRetries > 0 ? "补按了 \(enterRetries) 次回车" : nil
    }

    while true {
      Thread.sleep(forTimeInterval: 0.25)
      switch probe.check(fingerprint: fingerprint) {
      case .found:
        return DeliveryReport(target: target.name, delivered: true, state: state, note: retryNote())
      case .changed:
        sawChange = true
      case .unchanged:
        break
      }

      let now = Date()
      if now >= deadline {
        return DeliveryReport(
          target: target.name,
          delivered: false,
          state: state,
          error: "总时限（约 \(Int(sayTimeLimit)) 秒）到了，仍没收到对方的 hook 投递事件：未确认，请稍后重发（重发前先看对方是否已回复，免得重复）",
          note: retryNote()
        )
      }
      if sawChange {
        if now >= changeDeadline {
          return DeliveryReport(
            target: target.name,
            delivered: false,
            state: state,
            error: "对方分屏有新 hook 活动，但 \(Int(changeDeadline.timeIntervalSince(sentAt))) 秒内没收到这条消息的提交事件：未确认，请稍后重发（重发前先看对方是否已回复，免得重复）",
            note: retryNote()
          )
        }
        continue
      }
      guard now.timeIntervalSince(windowStart) >= retryWindow else { continue }
      // 对方尚未接入 hooks（或刚启动停在信任/更新弹窗）：绝不补按回车，免得误点弹窗默认项
      if !allowEnterRetry {
        return DeliveryReport(
          target: target.name,
          delivered: false,
          state: state,
          error: "对方尚未接入 hooks 或可能停在启动弹窗，没有补按回车，请到 iTerm 看一眼（重开会话或在 Codex 里 /hooks 确认）"
        )
      }
      if enterRetries < maxEnterRetries && deadline.timeIntervalSinceNow > retryWindow {
        do {
          try ITermBridge.pressEnter(sessionId: sessionId, timeout: max(1, min(5, deadline.timeIntervalSinceNow)))
        } catch {
          return DeliveryReport(
            target: target.name,
            delivered: false,
            state: state,
            error: "补按回车失败：\(error.localizedDescription)",
            note: retryNote()
          )
        }
        enterRetries += 1
        windowStart = Date()
        continue
      }
      return DeliveryReport(
        target: target.name,
        delivered: false,
        state: state,
        error: "消息停在输入框（补按了 \(enterRetries) 次回车仍没收到 hook 提交事件），请到 iTerm 按回车"
      )
    }
  }

  /// 斜杠命令投递确认：不补按回车（免得误选命令菜单）；
  /// `/clear`、`/new`、`/reset` 认同分屏 `SessionStart`，其他斜杠命令认同分屏任意新 hook 事件；
  /// 超出等待上限（Claude / Codex 12 秒，agy 2.5 秒，且不超过总时限）没收到任何确认事件也按「已投递（未核对）」处理，不报失败。
  static func confirmSlashDelivery(
    target: AgentPresence,
    line: String,
    probe: inout DeliveryProbe,
    state: SessionState,
    deadline: Date,
    waitLimit: TimeInterval = defaultSlashWaitLimit,
    pollInterval: TimeInterval = 0.25
  ) -> DeliveryReport {
    let slashDeadline = min(Date().addingTimeInterval(waitLimit), deadline)
    while true {
      if probe.checkSlash(command: line) == .found {
        return DeliveryReport(target: target.name, delivered: true, state: state)
      }
      let remaining = slashDeadline.timeIntervalSinceNow
      if remaining <= 0 {
        return DeliveryReport(
          target: target.name,
          delivered: true,
          state: state,
          note: "斜杠命令不触发提交事件，已按回车，未核对"
        )
      }
      Thread.sleep(forTimeInterval: min(pollInterval, remaining))
    }
  }

  /// 生成严格单行的投递消息（自带回复用法，AI 零配置就会用）
  public static func buildDeliveryLine(
    meta: ChatMeta,
    message: ChatMessage,
    bodyAbsolutePath: String?
  ) -> String {
    if meta.kind == .group {
      let handle = MemberStore.load().first(where: { $0.name == message.from })?.id ?? message.from
      let address = message.from == "user" ? "" : " " + HaiyinPaths.shellQuote("@" + handle)
      let isGlobal = ChatStore.isGlobalRoom(meta.room)
      let replyHint: String
      let prefix: String
      if isGlobal {
        replyHint = "回复：~/.haiyin/bin/haiyin say\(address) \"你的话\"（只 @ 需要看的人；多行长文先写进 .md 再用 --file <文件>）"
        let projTag = message.project.flatMap { $0.isEmpty ? nil : "·\($0)" } ?? ""
        prefix = "【AI 群\(projTag)｜第 \(message.seq) 条｜\(message.from) @了你】"
      } else {
        replyHint = "回复：~/.haiyin/bin/haiyin say \(HaiyinPaths.shellQuote(meta.room))\(address) \"你的话\"（只 @ 需要看的人；多行长文先写进 .md 再用 --file <文件>）"
        let kind = meta.isProjectGroup ? "项目群" : "跨项目群"
        let mentionHint = meta.isProjectGroup ? "｜\(message.from) @了你" : ""
        prefix = "【\(kind)·\(meta.room)｜第 \(message.seq) 条\(mentionHint)】"
      }
      if let absPath = bodyAbsolutePath {
        return "\(prefix)\(message.from) 发来长消息，请读 \(HaiyinPaths.pretty(absPath)) 后回复。\(replyHint)"
      }
      let flat = message.text
        .replacingOccurrences(of: "\r\n", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
      return "\(prefix)\(message.from)：\(flat) ｜ \(replyHint)"
    }
    let replyHint = "回复：~/.haiyin/bin/haiyin say \(HaiyinPaths.shellQuote(message.from)) \"你的话\""
    let prefix = "【私聊·\(message.from)｜第 \(message.seq) 条】"

    if let absPath = bodyAbsolutePath {
      let prettyPath = HaiyinPaths.pretty(absPath)
      return "\(prefix)\(message.from) 发来第 \(message.seq) 条长消息，请读 \(prettyPath) 后回复。\(replyHint)"
    }

    let flat = message.text
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
    return "\(prefix)\(message.from)：\(flat) ｜ \(replyHint)"
  }

  // MARK: - 5b. 成员登记维护（member set / forget），取代手改 members.json

  /// 要改的字段：nil 表示不改
  public struct MemberChanges: Sendable {
    public var name: String?
    public var id: String?
    public var role: CollabRole?
    public var project: String?
    public var task: String?
    public var account: String?
    public init(name: String? = nil, id: String? = nil, role: CollabRole? = nil, project: String? = nil, task: String? = nil, account: String? = nil) {
      self.name = name
      self.id = id
      self.role = role
      self.project = project
      self.task = task
      self.account = account
    }
    var isEmpty: Bool { name == nil && id == nil && role == nil && project == nil && task == nil && account == nil }
  }

  /// 改一个成员的登记（按成员 id / 名字 / iTerm 会话 ID / 分屏位置认人）。
  /// 改过的自动登记会转成正式登记：分屏关掉后保留为离线，同工具同目录的新分屏来接班。
  /// 写文件沿用「先读最新、只改这一条再写回」，不覆盖别人刚写的内容。
  @discardableResult
  public static func setMember(query: String, changes: MemberChanges) throws -> MemberRecord {
    guard !changes.isEmpty else {
      throw HaiyinError.invalidArgument("没有要改的内容：至少给 --name / --id / --role / --project / --task / --account 之一")
    }
    // 先跑一遍 who：确保在线分屏都已登记，且拿到最新的分屏 ↔ 成员对应关系
    let presences = (try? who(includeOfflineMembers: true)) ?? []
    let hit = matchPresence(query: query, in: presences)

    var result: MemberRecord?
    var failure: HaiyinError?
    try MemberStore.update { list in
      let low = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let idx = list.firstIndex(where: { $0.id == hit?.id })
        ?? list.firstIndex(where: { hit?.pane != nil && $0.sessionId == hit?.pane?.sessionId })
        ?? list.firstIndex(where: { $0.id.lowercased() == low || $0.name.lowercased() == low || $0.sessionId?.lowercased() == low })
      guard let idx else {
        failure = .targetNotFound(query)
        return
      }
      var rec = list[idx]
      let others = list.enumerated().filter { $0.offset != idx }.map(\.element)
      func taken(_ v: String) -> Bool {
        let l = v.lowercased()
        return others.contains { $0.id.lowercased() == l || $0.name.lowercased() == l }
      }
      if let newId = changes.id?.trimmingCharacters(in: .whitespacesAndNewlines), !newId.isEmpty, newId != rec.id {
        if taken(newId) { failure = .invalidArgument("ID「\(newId)」已被别的成员占用"); return }
        // 显示名原来跟 ID 一样（自动起的名字）就一起改，免得新旧两个名字并存
        if rec.name == rec.id && changes.name == nil { rec.name = newId }
        rec.id = newId
      }
      if let newName = changes.name?.trimmingCharacters(in: .whitespacesAndNewlines), !newName.isEmpty, newName != rec.name {
        if taken(newName) { failure = .invalidArgument("名字「\(newName)」已被别的成员占用"); return }
        rec.name = newName
      }
      if let r = changes.role { rec.role = r }
      if let pj = changes.project { rec.project = pj.isEmpty ? nil : pj }
      if let t = changes.task {
        let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
        rec.task = clean.isEmpty ? nil : clean
      }
      if let acc = changes.account { rec.account = acc.isEmpty ? nil : acc }
      rec.autoNamed = nil
      rec.updatedAt = HaiyinTime.nowISO()
      list[idx] = rec
      result = rec
    }
    if let failure { throw failure }
    guard let result else { throw HaiyinError.targetNotFound(query) }
    return result
  }

  /// 删掉一个成员的登记（只删 members.json 里这一条，不碰 iTerm 分屏）。
  /// 分屏还开着的话，下次 who 会按「工具 + 目录」重新自动登记一个名字。
  @discardableResult
  public static func forgetMember(query: String) throws -> MemberRecord {
    let presences = (try? who(includeOfflineMembers: true)) ?? []
    let hit = matchPresence(query: query, in: presences)
    var removed: MemberRecord?
    try MemberStore.update { list in
      let low = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard let idx = list.firstIndex(where: { $0.id == hit?.id })
        ?? list.firstIndex(where: { $0.id.lowercased() == low || $0.name.lowercased() == low || $0.sessionId?.lowercased() == low })
      else { return }
      removed = list.remove(at: idx)
    }
    guard let removed else { throw HaiyinError.targetNotFound(query) }
    return removed
  }

  // MARK: - 6. 记协作事件（log）

  public static func logEvent(
    kind: String,
    text: String,
    project: String? = nil,
    task: String? = nil,
    agent: String? = nil,
    commit: String? = nil,
    explicitBy: String? = nil
  ) throws -> HaiyinEventRecord {
    let by: String
    if let b = explicitBy, !b.isEmpty {
      by = b
    } else if let list = try? who(includeOfflineMembers: false) {
      by = resolveSender(explicitFrom: nil, presences: list).name
    } else {
      by = "haiyin"
    }

    let record = HaiyinEventRecord(
      ts: HaiyinTime.nowISO(),
      kind: kind,
      project: project,
      task: task,
      agent: agent,
      by: by,
      commit: commit,
      text: text
    )

    let db = try HaiyinDatabase.shared()
    try db.appendEvent(record)
    return record
  }

  // MARK: - 内部小工具

  /// 统一在线 AI 会话状态判定优先级：
  /// 1. hooks 上报（最高精度：`working / done / waiting / error`）；
  /// 2. 本次进程启动后的 `live` MQ 报到（`stateSource = "mq-live"`，`unrecognized = false`）；
  /// 3. `agy` 未接入但启动日志存在致命错误（`agyFatalError` 非空）→ `.error`（`stateSource = "agy-log"`）；
  /// 4. 均未命中时显示 `unhooked`（未接入）。
  static func resolveOnlineState(
    memberId: String?,
    paneId: String,
    tool: AITool,
    processStartDate: Date?,
    hookRecords: [HookStateRecord],
    liveRecords: [MQLiveRecord],
    agyFatalError: @autoclosure () -> String? = nil
  ) -> (inspection: SessionInspection, stateSource: String) {
    if let hookRec = HookStore.matchRecord(
      paneId: paneId,
      tool: tool,
      processStartDate: processStartDate,
      in: hookRecords
    ) {
      return (inspectionFromHook(hookRec), "hook")
    }
    if let liveRec = matchLiveRecord(
      memberId: memberId,
      paneId: paneId,
      tool: tool,
      processStartDate: processStartDate,
      in: liveRecords
    ) {
      let detail = liveRec.detail.flatMap { s -> String? in
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
      }
      let inspection = SessionInspection(
        state: liveRec.effectiveState,
        delivered: false,
        unrecognized: false,
        waitingDetail: detail,
        updatedAt: liveRec.updatedDate
      )
      return (inspection, "mq-live")
    }
    if tool == .agy,
       let rawFatal = agyFatalError()?.trimmingCharacters(in: .whitespacesAndNewlines),
       !rawFatal.isEmpty {
      return (SessionInspection(state: .error, unrecognized: false, errorDetail: rawFatal), "agy-log")
    }
    return (SessionInspection(state: .idle, unrecognized: true), "unhooked")
  }

  /// 匹配当前进程有效且未过期的最新 `MQLiveRecord`：
  /// - 若 `liveRec.updatedAtEpoch` 早于当前进程启动时间 `procStart`（减 5 秒时钟容错），视为上一轮旧进程过期报到并忽略；
  /// - 优先按 `paneId` 匹配，其次按 `memberId`（且不与其他分屏冲突）匹配；
  /// - 若记录携带非空 `tool` 且当前 `tool != .unknown`，要求工具一致。
  static func matchLiveRecord(
    memberId: String?,
    paneId: String?,
    tool: AITool,
    processStartDate: Date?,
    in records: [MQLiveRecord]
  ) -> MQLiveRecord? {
    let cleanMember = memberId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let cleanPane = paneId?.trimmingCharacters(in: .whitespacesAndNewlines)
    var best: MQLiveRecord?

    for rec in records {
      if let start = processStartDate,
         rec.updatedAtEpoch < start.timeIntervalSince1970 - 5.0 {
        continue
      }
      if tool != .unknown,
         let rawTool = rec.tool?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
         !rawTool.isEmpty, rawTool != "unknown",
         rawTool != tool.rawValue {
        continue
      }

      let recPane = rec.paneId?.trimmingCharacters(in: .whitespacesAndNewlines)
      let matchedByPane = (cleanPane?.isEmpty == false) && (recPane == cleanPane)
      let matchedByMember: Bool = {
        guard let m = cleanMember, !m.isEmpty else { return false }
        guard rec.memberId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == m else {
          return false
        }
        if let cp = cleanPane, !cp.isEmpty, let rp = recPane, !rp.isEmpty, rp != cp {
          return false
        }
        return true
      }()
      guard matchedByPane || matchedByMember else { continue }

      if best == nil || rec.updatedAtEpoch > best!.updatedAtEpoch {
        best = rec
      }
    }
    return best
  }

  /// 将有效的 hook 记录转换为 `SessionInspection`：
  /// - 状态、分屏绑定、会话文件严格以 hook 为准；
  /// - `Stop` 时仅读取 hook 的 `transcriptPath` 那一个文件的尾部：
  ///   - Codex / agy 若 hook 没带报错，检查尾部是否停在报错 / 额度用尽；
  ///   - 若 hook 缺少最后回复或最近指令（例如 agy Stop 不带回复正文），补齐摘录。
  static func inspectionFromHook(_ hook: HookStateRecord) -> SessionInspection {
    let sessionFile = (hook.transcriptPath?.isEmpty == false) ? hook.transcriptPath : nil
    var finalState = hook.state
    var errorDetail: String? = (hook.state == .error) ? (hook.errorDetail ?? hook.detail) : nil
    var lastReply = hook.lastReply
    var lastPrompt = hook.lastPrompt

    if hook.event == "Stop", let file = sessionFile {
      let needErrorCheck = (hook.tool == .codex || hook.tool == .agy) && finalState != .error
      let needExcerpt = (lastReply == nil || lastPrompt == nil)
      if needErrorCheck || needExcerpt {
        let tail = SessionInspector.inspectStopTail(tool: hook.tool, transcriptPath: file)
        if needErrorCheck, let err = tail.errorDetail {
          finalState = .error
          errorDetail = err
        }
        if lastReply == nil { lastReply = tail.lastReply }
        if lastPrompt == nil { lastPrompt = tail.lastPrompt }
      }
    }

    let waitingDetail: String? = {
      switch finalState {
      case .waiting: return hook.waitingDetail ?? hook.detail
      case .working: return hook.detail
      default: return nil
      }
    }()
    let delivered = (finalState == .done) && SessionInspector.isDeliveredText(lastReply)

    let conversationId: String? = (hook.event == HookStore.startupErrorEvent) ? nil : hook.sessionId
    return SessionInspection(
      state: finalState,
      sessionFile: sessionFile,
      conversationId: conversationId,
      delivered: delivered,
      unrecognized: false,
      waitingDetail: waitingDetail,
      errorDetail: finalState == .error ? errorDetail : nil,
      lastReply: lastReply,
      lastPrompt: lastPrompt,
      updatedAt: hook.updatedDate
    )
  }

  private static func inferToolFromPaneName(_ name: String) -> AITool {
    let low = name.lowercased()
    if low.contains("(claude)") || low == "claude" { return .claude }
    if low.contains("(agy)") || low == "agy" { return .agy }
    if low.contains("(codex)") || low == "codex" { return .codex }
    return .unknown
  }

  private static func defaultDisplayName(pane: ITermPane, tool: AITool, cwd: String) -> String {
    let folder = cwd.isEmpty ? "" : URL(fileURLWithPath: cwd).lastPathComponent
    if tool != .unknown {
      return folder.isEmpty ? tool.displayName : "\(tool.displayName) · \(folder)"
    }
    return pane.name.isEmpty ? (folder.isEmpty ? "分屏 \(pane.coordinate)" : folder) : pane.name
  }
}
