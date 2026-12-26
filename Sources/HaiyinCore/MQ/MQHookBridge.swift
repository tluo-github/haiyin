import Foundation

/// Hook 状态变化与空闲补推桥接器（不改动 `Hooks/HookStore.swift`，由 `HookCommand` 调用）：
/// 1. 收到 `Stop`（`done` / `error`）、`waiting`、`SessionEnd`（`off`）或 `error` 且状态确有变化（或为 `error`）时，
///    向 `event` Topic 发布 `kind: state` 事件；
/// 2. 非大脑成员收到 `Stop`（进入 `done` / `idle`）时，检查 `event` Topic 中发给自己的未 `ack` `mention` 事件，
///    若有则限时快速尝试投递到该成员分屏，成功立刻 `ack`，失败计入推终端失败次数。
/// 3. 任何成员（含大脑）收到 `Stop`（进入 `done` / `idle`）时，先把站长经 `haiyin send` 排队的 `input` 原文全部补推，再走第 2 条。
public enum MQHookBridge {

  public struct ResolvedAgent: Hashable, Sendable {
    public var id: String
    public var name: String
    public var role: CollabRole
    public var project: String?
    public var tool: AITool
    public var dispatched: Bool

    public init(
      id: String,
      name: String,
      role: CollabRole,
      project: String?,
      tool: AITool,
      dispatched: Bool = false
    ) {
      self.id = id
      self.name = name
      self.role = role
      self.project = project
      self.tool = tool
      self.dispatched = dispatched
    }
  }

  /// 是否为经 `haiyin start` 开出的非大脑派活成员（投产员等 `role == .none` 且非自动命名、非收件会话也算）。
  public static func isDispatched(_ m: MemberRecord) -> Bool {
    m.autoNamed != true
      && !RoleStore.isBrain(m.role)
      && !m.id.hasPrefix(m.tool.rawValue + "-inbox-")
  }

  public static let defaultDoneDebounceSeconds: TimeInterval = MQStore.defaultDoneDebounceSeconds

  public struct Result: Sendable {
    public var publishedStateEvent: MQEvent?
    public var pendingDoneStaged: Bool
    public var autoPushedSeqs: [UInt64]
    public var failedPushSeqs: [UInt64]

    public init(
      publishedStateEvent: MQEvent? = nil,
      pendingDoneStaged: Bool = false,
      autoPushedSeqs: [UInt64] = [],
      failedPushSeqs: [UInt64] = []
    ) {
      self.publishedStateEvent = publishedStateEvent
      self.pendingDoneStaged = pendingDoneStaged
      self.autoPushedSeqs = autoPushedSeqs
      self.failedPushSeqs = failedPushSeqs
    }
  }

  /// 在 `HookStore.ingest` 之前读取同一会话上次落盘的状态（用于判断状态是否确有变化）。
  public static func readPreviousState(
    tool: AITool,
    stdinData: Data,
    env: [String: String] = ProcessInfo.processInfo.environment,
    now: Date = Date(),
    hooksDir: String = HaiyinPaths.hooksDir
  ) -> SessionState? {
    guard let parsed = HookParser.parse(tool: tool, data: stdinData, env: env, now: now) else {
      return nil
    }
    let statePath = HookStore.stateFilePath(tool: tool, sessionId: parsed.sessionId, hooksDir: hooksDir)
    guard let data = FileManager.default.contents(atPath: statePath),
          let prev = try? JSONDecoder().decode(HookStateRecord.self, from: data) else {
      return nil
    }
    return prev.state
  }

  /// 处理刚落盘的 hook 快照：发布 `state` 事件 + 非大脑 `Stop` 时检查并补推未读 `mention`。
  /// 铁律：内部吞掉所有非预期错误，绝不拖慢 hook 退出、绝不向 stdout/stderr 输出任何字符。
  @discardableResult
  public static func handleIngestedHook(
    record: HookStateRecord,
    previousState: SessionState?,
    store: MQStore = .shared,
    topic: String = MQStore.defaultTopic,
    members: [MemberRecord]? = nil,
    now: Date = Date(),
    doneDebounceSeconds: TimeInterval = MQHookBridge.defaultDoneDebounceSeconds,
    autoPushTimeout: TimeInterval = 3.0,
    inputPushTimeout: TimeInterval = 10.0,
    watched: () -> Set<String> = ProcessScanner.watchedInboxes,
    deliverLine: ((String, String) throws -> Void)? = nil,
    deliverText: ((String, String) throws -> Void)? = nil
  ) -> Result {
    let memberList = members ?? MemberStore.load()
    let agent = resolveAgent(record: record, members: memberList)
    let inspection = HaiyinCoordinator.inspectionFromHook(record)

    let finalState = inspection.state
    let errorDetail = inspection.errorDetail
    let waitingDetail = inspection.waitingDetail
    let lastReply = inspection.lastReply

    // 工人回到 working / idle 或进入 error / waiting / off 时，立刻取消尚未到期的 done 暂存，防止误报
    if finalState != .done {
      _ = try? store.cancelPendingDone(
        topic: topic,
        agentAliases: [agent.id, agent.name],
        paneId: record.paneId
      )
    }

    // 仅经 haiyin start 派活的非大脑成员才向 role:brain / brain:<project> 发布 state 事件，
    // 避免大脑自唤醒死循环，也避免手开会话、收件会话、未登记会话打扰大脑。
    var publishedStateEvent: MQEvent?
    var pendingDoneStaged = false
    if agent.dispatched,
       shouldPublishState(event: record.event, finalState: finalState, previousState: previousState) {
      let priority: MQPriority = (finalState == .error || finalState == .waiting) ? .urgent : .normal
      var targets = ["role:brain"]
      if let proj = agent.project, !proj.isEmpty {
        targets.append("brain:\(proj)")
      }

      var payload: [String: String] = [
        "agentId": agent.id,
        "agentName": agent.name,
        "tool": agent.tool.rawValue,
        "event": record.event,
        "state": finalState.rawValue,
      ]
      if let prev = previousState {
        payload["previousState"] = prev.rawValue
      }
      if let proj = agent.project, !proj.isEmpty {
        payload["project"] = proj
      }
      if let paneId = record.paneId, !paneId.isEmpty {
        payload["paneId"] = paneId
      }
      if let err = errorDetail, !err.isEmpty {
        payload["errorDetail"] = err
      }
      if let wd = waitingDetail, !wd.isEmpty {
        payload["waitingDetail"] = wd
      }
      if let reply = lastReply, !reply.isEmpty {
        payload["lastReply"] = String(reply.prefix(200))
      }

      let summary = buildStateSummary(
        agentId: agent.id,
        previous: previousState,
        finalState: finalState,
        errorDetail: errorDetail,
        waitingDetail: waitingDetail,
        delivered: inspection.delivered
      )

      let dedupeKey: String? = {
        if finalState == .done {
          return "state-done:\(agent.id):\(Int64(now.timeIntervalSince1970 * 1000))"
        }
        if record.event == HookStore.startupErrorEvent {
          let scope = (record.paneId?.isEmpty == false) ? record.paneId! : agent.id
          return "startup-error:\(agent.id):\(scope)"
        }
        return nil
      }()

      let input = MQEventInput(
        kind: .state,
        priority: priority,
        from: agent.id,
        to: targets,
        project: agent.project,
        summary: summary,
        payload: payload,
        dedupeKey: dedupeKey,
        ts: record.updatedAt
      )

      if finalState == .done && doneDebounceSeconds > 0 {
        pendingDoneStaged = (try? store.stagePendingDone(
          topic: topic,
          agentId: agent.id,
          agentName: agent.name,
          paneId: record.paneId,
          stoppedAt: now,
          debounceSeconds: doneDebounceSeconds,
          eventInput: input,
          members: memberList
        )) ?? false
      } else {
        publishedStateEvent = try? store.publish(topic: topic, eventInput: input)
      }
    }

    var pushed: [UInt64] = []
    var failed: [UInt64] = []

    // T166：先补推站长经 `haiyin send` 排队的原文（`input`），大脑与工人都执行
    if record.event == "Stop",
       (finalState == .done || finalState == .idle),
       let paneId = record.paneId, !paneId.isEmpty {
      let inputRes = flushPendingInputs(
        agent: agent,
        paneId: paneId,
        store: store,
        topic: topic,
        now: now,
        timeout: inputPushTimeout,
        deliverText: deliverText
      )
      pushed += inputRes.pushed
      failed += inputRes.failed
    }

    // 空闲自动补推给工人：仅非大脑成员在 Stop 进入 done/idle 且有明确 paneId 时执行；
    // 工人自己挂着监听时消息已从监听送达，只 ack 不打字（T181）
    if record.event == "Stop",
       (finalState == .done || finalState == .idle),
       !RoleStore.isBrain(agent.role),
       let paneId = record.paneId, !paneId.isEmpty {
      let active = watched()
      if active.contains(agent.id) || active.contains(agent.name) {
        ackPendingMentions(agent: agent, store: store, topic: topic, now: now)
      } else {
        let pushRes = flushPendingMentionsToWorker(
          agent: agent,
          paneId: paneId,
          store: store,
          topic: topic,
          now: now,
          timeout: autoPushTimeout,
          deliverLine: deliverLine
        )
        pushed += pushRes.pushed
        failed += pushRes.failed
      }
    }

    return Result(
      publishedStateEvent: publishedStateEvent,
      pendingDoneStaged: pendingDoneStaged,
      autoPushedSeqs: pushed,
      failedPushSeqs: failed
    )
  }

  private static func shouldPublishState(
    event: String,
    finalState: SessionState,
    previousState: SessionState?
  ) -> Bool {
    if finalState == .working { return false }
    let isNotable: Bool = {
      if finalState == .error { return true }
      if finalState == .waiting { return true }
      if event == "Stop" && (finalState == .done || finalState == .error) { return true }
      if event == "SessionEnd" && finalState == .off { return true }
      return false
    }()
    guard isNotable else { return false }
    return previousState != finalState || finalState == .error
  }

  private static func buildStateSummary(
    agentId: String,
    previous: SessionState?,
    finalState: SessionState,
    errorDetail: String?,
    waitingDetail: String?,
    delivered: Bool
  ) -> String {
    let transition = previous.map { "\($0.label) -> \(finalState.label)" } ?? finalState.label
    if finalState == .error, let err = errorDetail, !err.isEmpty {
      return "\(agentId): \(transition) · 报错:\(err)"
    }
    if finalState == .waiting, let wd = waitingDetail, !wd.isEmpty {
      return "\(agentId): \(transition) · 等批准:\(wd)"
    }
    if delivered {
      return "\(agentId): \(transition) · 已交付"
    }
    return "\(agentId): \(transition)"
  }

  /// 补推发给该成员的全部未 ack `input` 事件：按 seq 顺序拼成一段（空行分隔），原文括号粘贴一次送入，成功后全部 ack。
  /// 没有待补推事件时零副作用直接返回（不碰 AppleScript）。
  static func flushPendingInputs(
    agent: ResolvedAgent,
    paneId: String,
    store: MQStore,
    topic: String,
    now: Date,
    timeout: TimeInterval,
    deliverText: ((String, String) throws -> Void)?
  ) -> (pushed: [UInt64], failed: [UInt64]) {
    var matchTargets = [agent.id]
    if agent.name != agent.id {
      matchTargets.append(agent.name)
    }
    let consumerId = agent.id

    guard let pending = try? store.claim(
      topic: topic,
      consumerId: consumerId,
      matchTargets: matchTargets,
      kinds: [.input],
      limit: 50,
      leaseSeconds: 60,
      now: now
    ), !pending.isEmpty else {
      return ([], [])
    }

    let events = pending.sorted { $0.seq < $1.seq }
    let seqs = events.map(\.seq)
    let text = events
      .map { HaiyinCoordinator.inputText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: "\n\n")

    let deadline = Date().addingTimeInterval(max(0.5, timeout))
    let sender: (String, String) throws -> Void = deliverText ?? { sid, body in
      let remain = max(0.5, deadline.timeIntervalSinceNow)
      try ITermBridge.pasteText(sessionId: sid, text: body, timeout: remain)
    }

    do {
      if !text.isEmpty {
        try sender(paneId, text)
      }
      _ = try? store.ack(
        topic: topic,
        consumerId: consumerId,
        seqs: seqs,
        matchTargets: matchTargets,
        now: Date()
      )
      return (seqs, [])
    } catch {
      for seq in seqs {
        _ = try? store.recordPushFailure(
          topic: topic,
          consumerId: consumerId,
          seq: seq,
          reason: error.localizedDescription,
          maxRetries: MQStore.defaultMaxPushRetries,
          now: Date()
        )
      }
      return ([], seqs)
    }
  }

  /// 工人挂着监听时，把 Stop 补推消费组（consumerId = 成员 ID）里待补推的 mention 全部 ack 掉，免得监听停了再重复补推旧消息。
  private static func ackPendingMentions(agent: ResolvedAgent, store: MQStore, topic: String, now: Date) {
    let matchTargets = agent.name == agent.id ? [agent.id] : [agent.id, agent.name]
    // 领到的都带租约，下一轮不会重复领，领空即止
    while let pending = try? store.claim(
      topic: topic,
      consumerId: agent.id,
      matchTargets: matchTargets,
      kinds: [.mention],
      excludeFrom: Set(matchTargets),
      limit: 50,
      leaseSeconds: 60,
      now: now
    ), !pending.isEmpty {
      guard (try? store.ack(
        topic: topic,
        consumerId: agent.id,
        seqs: pending.map(\.seq),
        matchTargets: matchTargets,
        now: now
      )) != nil else { return }
    }
  }

  /// 快速补推发给该工人的未 ack `mention` 事件（默认一次最多补推 1 条，整体受短超时保护，绝不阻塞 hook 退出）。
  private static func flushPendingMentionsToWorker(
    agent: ResolvedAgent,
    paneId: String,
    store: MQStore,
    topic: String,
    now: Date,
    timeout: TimeInterval,
    deliverLine: ((String, String) throws -> Void)?
  ) -> (pushed: [UInt64], failed: [UInt64]) {
    var matchTargets = [agent.id]
    if agent.name != agent.id {
      matchTargets.append(agent.name)
    }
    let consumerId = agent.id

    // 先快速领取待补推的 mention 事件；没有时零副作用直接返回（不碰 AppleScript）
    guard let pending = try? store.claim(
      topic: topic,
      consumerId: consumerId,
      matchTargets: matchTargets,
      kinds: [.mention],
      excludeFrom: Set(matchTargets),
      limit: 1,
      leaseSeconds: 60,
      now: now
    ), !pending.isEmpty else {
      return ([], [])
    }

    let deadline = Date().addingTimeInterval(max(0.5, timeout))
    let sender: (String, String) throws -> Void = deliverLine ?? { sid, line in
      let remain = max(0.5, deadline.timeIntervalSinceNow)
      try ITermBridge.sendLine(sessionId: sid, text: line, timeout: remain)
    }

    var pushed: [UInt64] = []
    var failed: [UInt64] = []
    for event in pending {
      if Date() >= deadline { break }
      let line = buildAutoPushLine(for: event)
      do {
        try sender(paneId, line)
        _ = try? store.ack(
          topic: topic,
          consumerId: consumerId,
          seqs: [event.seq],
          matchTargets: matchTargets,
          now: Date()
        )
        pushed.append(event.seq)
      } catch {
        _ = try? store.recordPushFailure(
          topic: topic,
          consumerId: consumerId,
          seq: event.seq,
          reason: error.localizedDescription,
          maxRetries: MQStore.defaultMaxPushRetries,
          now: Date()
        )
        failed.append(event.seq)
      }
    }
    return (pushed, failed)
  }

  private static func buildAutoPushLine(for event: MQEvent) -> String {
    if let room = event.room, !room.isEmpty,
       let seqStr = event.payload?["seq"], let seq = Int(seqStr),
       let meta = ChatStore.loadMeta(room: room, kind: .group),
       let msg = ChatStore.readMessages(room: room, kind: .group).first(where: { $0.seq == seq }) {
      let absFile = event.file ?? msg.file.map { ChatStore.bodyFilePath($0) }
      return HaiyinCoordinator.buildDeliveryLine(meta: meta, message: msg, bodyAbsolutePath: absFile)
    }
    let roomTag = event.room.map { "·\($0)" } ?? ""
    let flat = event.summary
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
    if let file = event.file, !file.isEmpty {
      return "【队列补推\(roomTag)｜#\(event.seq)】\(event.from)：\(flat)（请读 \(HaiyinPaths.pretty(file))）"
    }
    return "【队列补推\(roomTag)｜#\(event.seq)】\(event.from)：\(flat)"
  }

  public static func resolveAgent(record: HookStateRecord, members: [MemberRecord]) -> ResolvedAgent {
    if let paneId = record.paneId, !paneId.isEmpty,
       let hit = members.first(where: { $0.sessionId == paneId }) {
      return ResolvedAgent(
        id: hit.id,
        name: hit.name,
        role: hit.role,
        project: hit.project ?? inferProject(record.cwd),
        tool: record.tool == .unknown ? hit.tool : record.tool,
        dispatched: isDispatched(hit)
      )
    }
    if let hit = members.first(where: { $0.conversationId == record.sessionId && (record.tool == .unknown || $0.tool == record.tool) }) {
      return ResolvedAgent(
        id: hit.id,
        name: hit.name,
        role: hit.role,
        project: hit.project ?? inferProject(record.cwd),
        tool: record.tool == .unknown ? hit.tool : record.tool,
        dispatched: isDispatched(hit)
      )
    }
    if let cwd = record.cwd, !cwd.isEmpty {
      let norm = HaiyinPaths.expand(cwd)
      let matches = members.filter { $0.tool == record.tool && HaiyinPaths.expand($0.path) == norm }
      if matches.count == 1, let hit = matches.first {
        return ResolvedAgent(
          id: hit.id,
          name: hit.name,
          role: hit.role,
          project: hit.project ?? inferProject(cwd),
          tool: record.tool,
          dispatched: isDispatched(hit)
        )
      }
    }
    let fallbackId: String = {
      if let paneId = record.paneId, !paneId.isEmpty {
        return "pane-\(paneId.prefix(8).lowercased())"
      }
      return "\(record.tool.rawValue)-\(record.sessionId.prefix(8).lowercased())"
    }()
    let fallbackName: String = {
      if let cwd = record.cwd, !cwd.isEmpty {
        let folder = URL(fileURLWithPath: cwd).lastPathComponent
        if !folder.isEmpty { return "\(record.tool.displayName) · \(folder)" }
      }
      return fallbackId
    }()
    return ResolvedAgent(
      id: fallbackId,
      name: fallbackName,
      role: .none,
      project: inferProject(record.cwd),
      tool: record.tool,
      dispatched: false
    )
  }

  private static func inferProject(_ cwd: String?) -> String? {
    guard let cwd, !cwd.isEmpty else { return nil }
    let proj = MemberStore.inferProjectName(path: cwd)
    return proj.isEmpty ? nil : proj
  }
}
