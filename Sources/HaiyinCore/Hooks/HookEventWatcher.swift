import Foundation

/// 增量监听 `~/.haiyin/hooks/events-*.jsonl` 新增行并产出 `StatusChange`（供 `haiyin watch` 使用）：
/// - 不轮询任何三家会话文件；
/// - 收到 `Stop` 且为 Codex / agy 时，若 hook 本身未带报错信息，读取该条记录的 `transcriptPath` 尾部只判「是否报错 / 额度用尽」并补齐缺失回复摘录；
/// - 支持可选游标文件持久化，重启监听不丢空档期内的停下与报错事件。
public final class HookEventWatcher {

  private struct CursorData: Codable {
    var offsets: [String: UInt64]
    var states: [String: SessionState]
    var paneBindings: [String: HookPaneSessionPolicy.PaneBinding]?
  }

  private struct ResolvedMember {
    var id: String
    var name: String
    var role: CollabRole
    var tool: AITool
  }

  private let hooksDir: String
  private let cursorFile: String?
  private let membersProvider: () -> [MemberRecord]
  private let store = HookStore()

  private var offsets: [String: UInt64] = [:]
  private var lastStates: [String: SessionState] = [:]
  private var activePanes: [String: ResolvedMember] = [:]
  private var paneBindings: [String: HookPaneSessionPolicy.PaneBinding] = [:]

  public init(
    hooksDir: String = HaiyinPaths.hooksDir,
    cursorFile: String? = nil,
    fromNow: Bool = false,
    now: Date = Date(),
    membersProvider: @escaping () -> [MemberRecord] = { MemberStore.load() }
  ) {
    self.hooksDir = hooksDir
    self.cursorFile = cursorFile
    self.membersProvider = membersProvider

    let savedCursor = !fromNow ? loadCursor() : nil
    if let savedBindings = savedCursor?.paneBindings {
      paneBindings = savedBindings
    }

    // 先用 members.json 里已记录的分屏与会话 ID 预填初始绑定
    let members = membersProvider()
    for m in members {
      guard let paneId = m.sessionId, !paneId.isEmpty,
            let cid = m.conversationId, !cid.isEmpty,
            paneBindings[paneId] == nil else { continue }
      let ts = HaiyinTime.parse(m.updatedAt)?.timeIntervalSince1970 ?? 0
      paneBindings[paneId] = HookPaneSessionPolicy.PaneBinding(
        tool: m.tool,
        sessionId: cid,
        state: .idle,
        updatedAtEpoch: ts
      )
    }

    // 用当前 hooks/state 快照按时间顺序预填初始状态（跳过已标为 nested 的套开记录）
    let sortedStates = store.loadStates(hooksDir: hooksDir)
      .filter { $0.nested != true }
      .sorted { $0.updatedAtEpoch < $1.updatedAtEpoch }
    for rec in sortedStates {
      if let pid = rec.paneId, !pid.isEmpty {
        let paneMember = members.first(where: { $0.sessionId == pid })
        let regTool: AITool? = (paneMember?.autoNamed == true) ? nil : paneMember?.tool
        let decision = HookPaneSessionPolicy.evaluate(
          binding: paneBindings[pid],
          tool: rec.tool,
          sessionId: rec.sessionId,
          event: rec.event,
          state: rec.state,
          sessionSource: rec.sessionSource,
          updatedAtEpoch: rec.updatedAtEpoch,
          registeredTool: regTool
        )
        if let updated = decision.updatedBinding {
          paneBindings[pid] = updated
        }
        guard decision.accepted else { continue }
      }
      let m = resolveMember(paneId: rec.paneId, sessionId: rec.sessionId, tool: rec.tool, cwd: rec.cwd, members: members)
      lastStates[m.id] = rec.state
      if rec.state != .off, let pid = rec.paneId, !pid.isEmpty {
        activePanes[pid] = m
      }
    }

    if let saved = savedCursor {
      offsets = saved.offsets
      for (k, v) in saved.states {
        lastStates[k] = v
      }
    } else {
      let todayPath = HookStore.eventsFilePath(date: now, hooksDir: hooksDir)
      offsets[todayPath] = DeliveryProbe.completeLineEndOffset(of: todayPath)
      saveCursor()
    }
  }

  /// 增量读取 `events-*.jsonl` 新增完整行，状态变化时回调 `onChange`（与旧 `StatusChange` 输出格式完全一致）。
  public func poll(now: Date = Date(), onChange: (StatusChange) throws -> Void) throws {
    let members = membersProvider()
    let files = candidateEventFiles(now: now)
    let decoder = JSONDecoder()

    for path in files {
      guard let handle = FileHandle(forReadingAtPath: path) else { continue }
      defer { try? handle.close() }
      guard let size = try? handle.seekToEnd() else { continue }
      let savedOffset = offsets[path] ?? 0
      let start = size < savedOffset ? 0 : savedOffset
      guard size > start else { continue }

      let length = Int(min(size - start, 8 * 1024 * 1024))
      try handle.seek(toOffset: start)
      guard let data = try handle.read(upToCount: length),
            let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else { continue }

      var cursorAdvanced = false
      for raw in data[..<lastNewline].split(separator: UInt8(ascii: "\n")) {
        let nextOffset = start + UInt64(raw.endIndex + 1)
        if let line = try? decoder.decode(HookEventLine.self, from: Data(raw)) {
          try processLine(line, members: members, onChange: onChange)
        }
        offsets[path] = nextOffset
        cursorAdvanced = true
        saveCursor()
      }
      let finalOffset = start + UInt64(lastNewline + 1)
      if offsets[path] != finalOffset {
        offsets[path] = finalOffset
        cursorAdvanced = true
      }
      if cursorAdvanced {
        saveCursor()
      }
    }
  }

  /// 轻量进程存活兜底（绝不读会话文件）：已在线分屏关掉或 AI 进程已退出时，补报 `-> off`。
  /// 若传入 `reverifyProcessAlive`，在判定某分屏离线前会做一次轻量复核，防止单次瞬时漏扫把活着的工人误报成 `-> off`。
  public func checkOfflineDrops(
    livePaneIds: Set<String>,
    liveProcessesByPane: [String: RunningProcess],
    now: Date = Date(),
    reverifyProcessAlive: ((String) -> Bool)? = nil,
    onChange: (StatusChange) throws -> Void
  ) throws {
    let members = membersProvider()
    // 把已知仍在线的成员分屏补充进观察表
    for m in members where m.tool != .unknown {
      if let sid = m.sessionId, !sid.isEmpty,
         let st = lastStates[m.id], st != .off,
         activePanes[sid] == nil {
        activePanes[sid] = ResolvedMember(id: m.id, name: m.name, role: m.role, tool: m.tool)
      }
    }

    var droppedPanes: [String] = []
    for (paneId, member) in activePanes {
      let alive = livePaneIds.contains(paneId) && liveProcessesByPane[paneId] != nil
      guard !alive else { continue }
      if reverifyProcessAlive?(paneId) == true { continue }
      droppedPanes.append(paneId)
      let old = lastStates[member.id] ?? .off
      guard old != .off else { continue }
      let change = StatusChange(
        id: member.id,
        name: member.name,
        role: member.role,
        tool: member.tool,
        from: old,
        state: .off,
        time: now
      )
      try onChange(change)
      lastStates[member.id] = .off
      saveCursor()
    }
    for paneId in droppedPanes {
      activePanes.removeValue(forKey: paneId)
      if var binding = paneBindings[paneId] {
        binding.state = .off
        paneBindings[paneId] = binding
      }
    }
    if !droppedPanes.isEmpty {
      saveCursor()
    }
  }

  // MARK: - 单条事件处理

  private func processLine(
    _ line: HookEventLine,
    members: [MemberRecord],
    onChange: (StatusChange) throws -> Void
  ) throws {
    // 已被 ingest 判定为同分屏内套开子会话的事件一律跳过，不改外层成员状态
    if line.nested == true { return }

    let eventTime = HaiyinTime.parse(line.ts) ?? Date()
    if let paneId = line.paneId, !paneId.isEmpty {
      let paneMember = members.first(where: { $0.sessionId == paneId })
      let registeredTool: AITool? = (paneMember?.autoNamed == true) ? nil : paneMember?.tool
      // 若 members.json 已记录该分屏的 conversationId 且 watcher 尚未建绑定，先补入初始绑定
      if paneBindings[paneId] == nil,
         let m = paneMember,
         let cid = m.conversationId, !cid.isEmpty {
        paneBindings[paneId] = HookPaneSessionPolicy.PaneBinding(
          tool: m.tool,
          sessionId: cid,
          state: lastStates[m.id] ?? .idle,
          updatedAtEpoch: HaiyinTime.parse(m.updatedAt)?.timeIntervalSince1970 ?? 0
        )
      }
      let decision = HookPaneSessionPolicy.evaluate(
        binding: paneBindings[paneId],
        tool: line.tool,
        sessionId: line.sessionId,
        event: line.event,
        state: line.state,
        sessionSource: line.sessionSource,
        updatedAtEpoch: eventTime.timeIntervalSince1970,
        registeredTool: registeredTool
      )
      if let updated = decision.updatedBinding {
        paneBindings[paneId] = updated
      }
      guard decision.accepted else { return }
    }

    let member = resolveMember(
      paneId: line.paneId,
      sessionId: line.sessionId,
      tool: line.tool,
      cwd: line.cwd,
      members: members
    )

    var finalState = line.state
    var errorDetail: String? = (finalState == .error) ? line.detail : nil
    let waitingDetail: String? = (finalState == .waiting) ? line.detail : nil
    var finalReply = line.lastReply

    // Stop 时若为 Codex / agy 且 hook 没报错误，读 transcriptPath 尾部判是否报错 / 额度用尽并补缺失回复
    if line.event == "Stop" {
      let transcriptPath = resolveTranscriptPath(for: line)
      if let path = transcriptPath, !path.isEmpty {
        let needErrorCheck = (line.tool == .codex || line.tool == .agy) && finalState != .error
        let needReply = (finalReply == nil || finalReply?.isEmpty == true)
        if needErrorCheck || needReply {
          let tail = SessionInspector.inspectStopTail(tool: line.tool, transcriptPath: path)
          if needErrorCheck, let err = tail.errorDetail {
            finalState = .error
            errorDetail = err
          }
          if needReply, let reply = tail.lastReply {
            finalReply = reply
          }
        }
      }
    }

    if let paneId = line.paneId, !paneId.isEmpty {
      if var binding = paneBindings[paneId], binding.sessionId == line.sessionId {
        binding.state = finalState
        paneBindings[paneId] = binding
      }
      if finalState == .off {
        activePanes.removeValue(forKey: paneId)
      } else {
        activePanes[paneId] = member
      }
    }

    let old = lastStates[member.id] ?? .off
    guard old != finalState else { return }

    let delivered = (finalState == .done) && SessionInspector.isDeliveredText(finalReply)
    let change = StatusChange(
      id: member.id,
      name: member.name,
      role: member.role,
      tool: member.tool,
      from: old,
      state: finalState,
      delivered: delivered,
      waitingDetail: waitingDetail,
      errorDetail: errorDetail,
      lastReply: finalReply,
      time: eventTime
    )
    try onChange(change)
    lastStates[member.id] = finalState
  }

  private func resolveTranscriptPath(for line: HookEventLine) -> String? {
    if let tp = line.transcriptPath, !tp.isEmpty { return tp }
    let stateFile = HookStore.stateFilePath(tool: line.tool, sessionId: line.sessionId, hooksDir: hooksDir)
    guard let data = FileManager.default.contents(atPath: stateFile),
          let rec = try? JSONDecoder().decode(HookStateRecord.self, from: data),
          let tp = rec.transcriptPath, !tp.isEmpty else { return nil }
    return tp
  }

  private func resolveMember(
    paneId: String?,
    sessionId: String,
    tool: AITool,
    cwd: String?,
    members: [MemberRecord]
  ) -> ResolvedMember {
    if let paneId, !paneId.isEmpty,
       let hit = members.first(where: { $0.sessionId == paneId && ($0.tool == .unknown || tool == .unknown || $0.tool == tool) }) {
      return ResolvedMember(id: hit.id, name: hit.name, role: hit.role, tool: tool == .unknown ? hit.tool : tool)
    }
    if let hit = members.first(where: { $0.conversationId == sessionId && (tool == .unknown || $0.tool == tool) }) {
      return ResolvedMember(id: hit.id, name: hit.name, role: hit.role, tool: tool == .unknown ? hit.tool : tool)
    }
    if let cwd, !cwd.isEmpty {
      let norm = HaiyinPaths.expand(cwd)
      let matches = members.filter { $0.tool == tool && HaiyinPaths.expand($0.path) == norm }
      if matches.count == 1, let hit = matches.first {
        return ResolvedMember(id: hit.id, name: hit.name, role: hit.role, tool: tool)
      }
    }
    let fallbackId: String = {
      if let paneId, !paneId.isEmpty { return "pane-\(paneId.prefix(8).lowercased())" }
      return "\(tool.rawValue)-\(sessionId.prefix(8).lowercased())"
    }()
    let fallbackName: String = {
      if let cwd, !cwd.isEmpty {
        let folder = URL(fileURLWithPath: cwd).lastPathComponent
        if !folder.isEmpty { return "\(tool.displayName) · \(folder)" }
      }
      return fallbackId
    }()
    return ResolvedMember(id: fallbackId, name: fallbackName, role: .none, tool: tool)
  }

  private func candidateEventFiles(now: Date) -> [String] {
    var paths = Set<String>(offsets.keys)
    let cal = Calendar.current
    if let yesterday = cal.date(byAdding: .day, value: -1, to: now) {
      let yp = HookStore.eventsFilePath(date: yesterday, hooksDir: hooksDir)
      if FileManager.default.fileExists(atPath: yp) { paths.insert(yp) }
    }
    let tp = HookStore.eventsFilePath(date: now, hooksDir: hooksDir)
    if FileManager.default.fileExists(atPath: tp) { paths.insert(tp) }
    // 只保留最近两天的文件，避免游标无限膨胀
    let keep = Set([
      cal.date(byAdding: .day, value: -1, to: now).map { HookStore.eventsFilePath(date: $0, hooksDir: hooksDir) },
      tp
    ].compactMap { $0 })
    for k in Array(offsets.keys) where !keep.contains(k) {
      offsets.removeValue(forKey: k)
    }
    return paths.filter { keep.contains($0) }.sorted()
  }

  private func loadCursor() -> CursorData? {
    guard let cursorFile,
          let data = FileManager.default.contents(atPath: cursorFile),
          let decoded = try? JSONDecoder().decode(CursorData.self, from: data) else { return nil }
    return decoded
  }

  private func saveCursor() {
    guard let cursorFile else { return }
    let payload = CursorData(offsets: offsets, states: lastStates, paneBindings: paneBindings)
    if let data = try? JSONEncoder().encode(payload) {
      try? HaiyinPaths.atomicWrite(data, to: cursorFile)
    }
  }
}
