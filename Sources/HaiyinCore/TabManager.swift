import Foundation

/// iTerm2 标签管理。目标只接受完整分屏 ID、成员 ID 或成员名。
public enum TabManager {
  public struct TabPane: Encodable {
    public struct Member: Encodable {
      public let id: String
      public let name: String
      public let role: CollabRole
    }

    public let window: Int
    public let windowId: Int?
    public let tab: Int?
    public let pane: Int?
    public let sessionId: String?
    public let tabTitle: String
    public let name: String
    public let cwd: String
    public let member: Member?
    public let state: SessionState?

    public func encode(to encoder: Encoder) throws {
      var fields = encoder.container(keyedBy: CodingKeys.self)
      try fields.encode(window, forKey: .window)
      try fields.encode(windowId, forKey: .windowId)
      try fields.encode(tab, forKey: .tab)
      try fields.encode(pane, forKey: .pane)
      try fields.encode(sessionId, forKey: .sessionId)
      try fields.encode(tabTitle, forKey: .tabTitle)
      try fields.encode(name, forKey: .name)
      try fields.encode(cwd, forKey: .cwd)
      try fields.encode(member, forKey: .member)
      try fields.encode(state, forKey: .state)
    }

    private enum CodingKeys: String, CodingKey {
      case window, windowId, tab, pane, sessionId, tabTitle, name, cwd, member, state
    }
  }

  public static func list() throws -> [TabPane] {
    let snapshot = try Snapshot(includeEmptySlots: true)
    return snapshot.panes.map { pane in
      let process = snapshot.processes[pane.sessionId]
      let member = snapshot.members.first { $0.sessionId == pane.sessionId }
      let isEmptySlot = !pane.isHostedPty && pane.pane == 0
      let state: SessionState? = isEmptySlot ? nil
        : (process.map { snapshot.inspect($0, in: pane).state } ?? (member == nil ? .idle : .off))
      return TabPane(
        window: pane.window, windowId: pane.windowId, tab: pane.tab > 0 ? pane.tab : nil,
        pane: pane.pane > 0 ? pane.pane : nil, sessionId: pane.sessionId.isEmpty ? nil : pane.sessionId,
        tabTitle: pane.tabTitle ?? "", name: pane.name,
        cwd: process?.cwd ?? pane.path,
        member: member.map { TabPane.Member(id: $0.id, name: $0.name, role: $0.role) },
        state: state
      )
    }
  }

  public static func focus(_ query: String) throws -> ITermPane {
    let pane = try Snapshot().resolve(query)
    try ITermBridge.focus(sessionId: pane.sessionId)
    return pane
  }

  public static func rename(_ query: String, title: String) throws {
    guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw HaiyinError.invalidArgument("请输入标签标题")
    }
    let pane = try Snapshot().resolve(query)
    try ITermBridge.rename(sessionId: pane.sessionId, title: title)
  }

  public static func close(
    _ query: String,
    force: Bool,
    forget: Bool,
    allowBrain: Bool = false,
    allowOwnPane: Bool = false
  ) throws -> [String] {
    let snapshot = try Snapshot()
    let pane = try snapshot.resolve(query)
    let termination = try ProcessScanner.tabTermination(for: pane)
    let closedMembers = snapshot.members.filter { $0.sessionId == pane.sessionId }
    let directMember = closedMembers.first
    let process = termination.roots.first ?? snapshot.processes[pane.sessionId]
    let envId = ITermBridge.currentSessionIdFromEnv()
    let cwd = process?.cwd ?? directMember?.path ?? pane.path
    let tool = process?.tool ?? directMember?.tool
    let ownsPane = envId == pane.sessionId || termination.callerUsesTTY
      || (!termination.callerHasTTY && tool == .codex && isCallerDirectory(cwd))
    let liveIds = Set(snapshot.panes.map(\.sessionId))

    func checkProtection() throws {
      let brain = try MemberStore.loadForTab().contains { member in
        isProtectedBrain(member, paneSessionId: pane.sessionId, paneMember: directMember,
                         tool: tool, cwd: cwd, liveIds: liveIds)
      }
      try validateClose(
        ownsPane: ownsPane,
        brain: brain,
        state: .idle,
        force: force,
        allowBrain: allowBrain,
        allowOwnPane: allowOwnPane
      )
    }

    try checkProtection()
    if !force {
      for root in termination.roots {
        let inspection = snapshot.inspect(root, in: pane)
        try validateClose(ownsPane: false, brain: false, state: inspection.state, force: false)
        if inspection.unrecognized {
          throw HaiyinError.invalidArgument("目标 AI 尚未接入 hooks（未接入），确认后可加 --force 关闭")
        }
      }
    }
    try checkProtection()
    try termination.terminate()
    try checkProtection()

    // 有些分屏会在 AI 退出时自动关闭。以重新列出的唯一 ID 为准，确认关闭之后才删登记。
    if pane.isHostedPty {
      if PtyHostClient.listIfRunning().contains(where: { $0.sessionId == pane.sessionId }) {
        do {
          try PtyHostClient.stop(sessionId: pane.sessionId)
        } catch {
          if PtyHostClient.listIfRunning().contains(where: { $0.sessionId == pane.sessionId }) { throw error }
        }
        if PtyHostClient.listIfRunning().contains(where: { $0.sessionId == pane.sessionId }) {
          throw HaiyinError.itermError("后台 PTY 会话仍处于活跃状态，未能关闭")
        }
      }
    } else if try ITermBridge.listPanes().contains(where: { $0.sessionId == pane.sessionId }) {
      do {
        try ITermBridge.closeSession(sessionId: pane.sessionId)
      } catch {
        if try ITermBridge.listPanes().contains(where: { $0.sessionId == pane.sessionId }) { throw error }
      }
      if try ITermBridge.listPanes().contains(where: { $0.sessionId == pane.sessionId }) {
        throw HaiyinError.itermError("分屏仍开着，请检查 iTerm2 是否在等待关闭确认")
      }
    }
    cleanupClosedMemberMQ(memberIds: closedMembers.map(\.id))
    guard forget else { return [] }
    do {
      return try MemberStore.forgetClosedPane(pane.sessionId)
    } catch {
      throw HaiyinError.invalidArgument("分屏已关闭，删除成员登记失败：\(error.localizedDescription)")
    }
  }

  /// 角色消费组（`brain`、`worker`、`qa`、`role:*`、`brain:*` 等）属于共享角色队列，关分屏时绝不删除。
  public static func isRoleConsumerId(_ consumerId: String) -> Bool {
    let lower = consumerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !lower.isEmpty else { return false }
    if lower == "brain" || lower == "worker" || lower == "qa" {
      return true
    }
    return lower.hasPrefix("role:") || lower.hasPrefix("brain:")
  }

  /// 分屏关闭成功后清理对应成员的 MQ 消费组与 live 报到快照。
  /// - 只删以成员 ID 命名的消费组；`brain` 等角色消费组绝不删除（即使被关的是大脑）。
  /// - 删失败只打一行提示，不影响关标签的结果。
  static func cleanupClosedMemberMQ(
    memberIds: [String],
    store: MQStore = .shared,
    onWarning: (String) -> Void = { message in
      FileHandle.standardError.write(Data((message + "\n").utf8))
    }
  ) {
    var seen = Set<String>()
    for rawId in memberIds {
      let memberId = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !memberId.isEmpty, seen.insert(memberId).inserted else { continue }

      if !isRoleConsumerId(memberId) {
        do {
          try store.removeConsumer(consumerId: memberId)
        } catch {
          onWarning("提示：分屏已关闭，清理 MQ 消费组「\(memberId)」失败：\(error.localizedDescription)")
        }
      }

      do {
        try store.clearLiveRecord(memberId: memberId)
      } catch {
        onWarning("提示：分屏已关闭，清理 live 报到快照「\(memberId)」失败：\(error.localizedDescription)")
      }
    }
  }

  /// 这个分屏算不算要保护的大脑分屏。
  /// - 名单里登记的大脑分屏本身：保护。
  /// - 尚未接班的大脑（旧大脑分屏已不在线）：同工具、同目录的分屏先当大脑保护。
  ///   但分屏已经登记成别的非大脑成员（工人、验收员、投产……）时不算——
  ///   12-14 两个验收员开在主仓库目录里，被老大脑记录误当成大脑，关不掉。
  static func isProtectedBrain(_ member: MemberRecord, paneSessionId: String, paneMember: MemberRecord?,
                               tool: AITool?, cwd: String, liveIds: Set<String>) -> Bool {
    guard RoleStore.isBrain(member.role) else { return false }
    if member.sessionId == paneSessionId { return true }
    if let paneMember, paneMember.id != member.id, !RoleStore.isBrain(paneMember.role) { return false }
    return member.tool == tool && !cwd.isEmpty && !member.path.isEmpty
      && (member.sessionId.map(liveIds.contains) != true)
      && WorktreeManager.normalize(member.path) == WorktreeManager.normalize(cwd)
  }

  static func validateClose(
    ownsPane: Bool,
    brain: Bool,
    state: SessionState,
    force: Bool,
    allowBrain: Bool = false,
    allowOwnPane: Bool = false
  ) throws {
    if ownsPane && !allowOwnPane {
      throw HaiyinError.invalidArgument("不能关闭当前命令所在分屏，--force 也不允许")
    }
    if brain && !(allowBrain && force) {
      if allowBrain {
        throw HaiyinError.invalidArgument("关闭大脑分屏需要确认后强制关闭")
      }
      throw HaiyinError.invalidArgument("不能关闭大脑分屏，--force 也不允许")
    }
    // error（报错/额度用尽）与 done/idle/off 一样允许正常关闭，仅 working/waiting 需要 --force
    if !force && (state == .working || state == .waiting) {
      throw HaiyinError.invalidArgument("目标 AI 当前是 \(state.rawValue)，确认后可加 --force 关闭")
    }
  }

  private static func isCallerDirectory(_ path: String) -> Bool {
    guard !path.isEmpty else { return false }
    let cwd = FileManager.default.currentDirectoryPath
    // Codex 的共用后台进程可能没有控制终端，且继承的是别的标签的环境变量。
    let repo = WorktreeManager.resolveMainRepo(for: cwd)
    let worktree = repo?.isLinkedWorktree == true ? repo?.worktreeRoot : nil
    let target = WorktreeManager.normalize(path)
    if target == WorktreeManager.normalize(cwd) { return true }
    guard let worktree else { return false }
    let root = WorktreeManager.normalize(worktree)
    return target == root || target.hasPrefix(root + "/")
  }

  private struct Snapshot {
    let panes: [ITermPane]
    let members: [MemberRecord]
    let processes: [String: RunningProcess]
    let hookRecords: [HookStateRecord]

    init(includeEmptySlots: Bool = false) throws {
      panes = try includeEmptySlots ? ITermBridge.allTabLayout() : ITermBridge.listAllPanes()
      members = try MemberStore.loadForTab()
      processes = ProcessScanner.aiProcessesByPane(panes).byPane
      hookRecords = HookStore.shared.loadStates()
    }

    func resolve(_ query: String) throws -> ITermPane {
      let key = query.lowercased()
      if let pane = panes.first(where: { $0.sessionId.lowercased() == key }) { return pane }
      let ids = members.filter { $0.id.lowercased() == key }
      let matches = ids.isEmpty ? members.filter { $0.name.lowercased() == key } : ids
      if matches.count > 1 {
        throw HaiyinError.invalidArgument("成员「\(query)」有多个匹配，请使用完整分屏 ID")
      }
      guard let sessionId = matches.first?.sessionId,
            let pane = panes.first(where: { $0.sessionId == sessionId }) else {
        throw HaiyinError.invalidArgument("找不到「\(query)」对应的在线分屏")
      }
      return pane
    }

    func inspect(_ process: RunningProcess, in pane: ITermPane) -> SessionInspection {
      let procStart = ProcessScanner.startDate(pid: process.pid)
      if let hookRec = HookStore.matchRecord(
        paneId: pane.sessionId,
        tool: process.tool,
        processStartDate: procStart,
        in: hookRecords
      ) {
        return HaiyinCoordinator.inspectionFromHook(hookRec)
      }
      return SessionInspection(state: .idle, unrecognized: true)
    }
  }
}
