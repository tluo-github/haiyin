import Foundation

/// T166：`haiyin send <成员> "<内容>"`——原文直投某一个成员的分屏（不加群前缀、不写 AI 群与 chats）。
/// - 对方 idle / done / error：立即投递并确认送达；
/// - 对方 working / waiting：写一条 MQ `input` 事件入队，对方 Stop 时由 `MQHookBridge` 补推；
///   `force`（`--now`，T179）时不看状态直接投递，成功后可把已排队的那条 ack 掉；
/// - 对方离线 / 没分屏：报错。
extension HaiyinCoordinator {

  public struct DirectSendOutcome: Codable, Hashable, Sendable {
    public enum Status: String, Codable, Sendable {
      case delivered
      case queued
    }

    public var target: String
    public var name: String
    public var status: Status
    public var state: SessionState
    public var note: String?
    public var mqSeq: UInt64?

    public init(target: String, name: String, status: Status, state: SessionState, note: String? = nil, mqSeq: UInt64? = nil) {
      self.target = target
      self.name = name
      self.status = status
      self.state = state
      self.note = note
      self.mqSeq = mqSeq
    }

    /// 给人看的一句话结果
    public var message: String {
      switch status {
      case .delivered:
        return "已送达 \(name)" + (note.map { "（\($0)）" } ?? "")
      case .queued:
        return "已排队，对方停下后送达（\(name) 当前\(state.label)）"
      }
    }
  }

  /// 立即投递钩子：返回投递回执（单测注入，默认走 iTerm2）
  typealias DirectDeliver = (_ target: AgentPresence, _ paneId: String, _ text: String, _ deadline: Date) -> DeliveryReport

  /// 单行投递钩子（单测注入，默认走 ITermBridge.sendLine）
  typealias LineSender = (_ paneId: String, _ text: String, _ timeout: TimeInterval) throws -> Void

  /// 括号粘贴投递钩子（单测注入，默认走 ITermBridge.pasteText）
  typealias TextPaster = (_ paneId: String, _ text: String, _ timeout: TimeInterval) throws -> Void

  /// 发送一次 Esc 钩子（单测注入，默认走 ITermBridge.pressEscape）
  typealias EscapePresser = (_ paneId: String, _ timeout: TimeInterval) throws -> Void

  /// 发送一次 Ctrl+C 钩子（单测注入，默认走 ITermBridge.pressCtrlC）
  typealias CtrlCPresser = (_ paneId: String, _ timeout: TimeInterval) throws -> Void

  /// 定位 agy 进程日志文件路径钩子（单测注入）
  typealias AgyLogFinder = (_ target: AgentPresence, _ paneId: String) -> String?

  /// agy 重置斜杠命令通过日志确认新会话的等待上限与轮询间隔（秒）
  static let agyResetWaitLimit: TimeInterval = 3.0
  static let agyResetPollInterval: TimeInterval = 0.1

  /// 清空 Claude 输入框残留后短等时长（秒）
  static let pendingLineClearDelay: TimeInterval = 0.12

  /// 等待询问弹窗关闭的探测钩子：在单轮等待窗口内检查是否收到关闭信号（单测注入）
  typealias PromptDismissWaiter = (_ target: AgentPresence, _ paneId: String, _ deadline: Date) -> Bool

  /// 方案 B 取消终端询问弹窗的参数：最多按 6 次 Esc、间隔 0.35s、总等待上限 4s、取消后短等 0.3s 回到输入态
  static let cancelPromptMaxEscapes = 6
  static let cancelPromptEscapeInterval: TimeInterval = 0.35
  static let cancelPromptTimeout: TimeInterval = 4.0
  static let cancelPromptPostDelay: TimeInterval = 0.3
  static let cancelPromptTimeoutError = "未能取消终端里的询问弹窗，请点「去 iTerm」直接作答"

  /// 超过这个字数或含换行的排队正文落盘，事件只带摘要与 `file`
  static let inputInlineMaxChars = 500

  /// 排队正文落盘目录
  static func inputsDir(store: MQStore) -> String { store.baseDir + "/inputs" }

  public static func send(
    member: String,
    body: String,
    force: Bool = false,
    dropQueuedSeq: UInt64? = nil,
    cancelPrompt: Bool = false
  ) throws -> DirectSendOutcome {
    let presences = try who()
    return try sendWithPresences(
      member: member,
      body: body,
      presences: presences,
      force: force,
      dropQueuedSeq: dropQueuedSeq,
      cancelPrompt: cancelPrompt
    )
  }

  /// 便于单测注入在线快照、MQ 目录与投递钩子（不依赖真实 iTerm2）。
  static func sendWithPresences(
    member: String,
    body: String,
    presences: [AgentPresence],
    from: String = "user",
    force: Bool = false,
    dropQueuedSeq: UInt64? = nil,
    cancelPrompt: Bool = false,
    store: MQStore = .shared,
    topic: String = MQStore.defaultTopic,
    hooksDir: String = HaiyinPaths.hooksDir,
    pendingClearDir: String = PendingLineClearStore.defaultDir,
    now: Date = Date(),
    pressEscape: EscapePresser? = nil,
    pressCtrlC: CtrlCPresser? = nil,
    waitPromptDismissed: PromptDismissWaiter? = nil,
    deliver: DirectDeliver? = nil
  ) throws -> DirectSendOutcome {
    let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else {
      throw HaiyinError.invalidArgument("发送内容不能为空")
    }
    let query = member.hasPrefix("@") ? String(member.dropFirst()) : member
    guard let target = matchPresence(query: query, in: presences) else {
      throw HaiyinError.targetNotFound(member)
    }
    guard target.state != .off, let pane = target.pane, !pane.sessionId.isEmpty else {
      throw HaiyinError.invalidArgument("对方已离线（\(target.name) 没有分屏），未投递")
    }

    if cancelPrompt {
      return try cancelPromptAndDeliver(
        target: target,
        paneId: pane.sessionId,
        text: text,
        dropQueuedSeq: dropQueuedSeq,
        store: store,
        topic: topic,
        hooksDir: hooksDir,
        pendingClearDir: pendingClearDir,
        now: now,
        pressEscape: pressEscape,
        pressCtrlC: pressCtrlC,
        waitPromptDismissed: waitPromptDismissed,
        deliver: deliver
      )
    }

    switch target.state {
    case .working where !force, .waiting where !force:
      let event = try enqueueInput(target: target, paneId: pane.sessionId, text: text, from: from, store: store, topic: topic, now: now)
      return DirectSendOutcome(target: target.id, name: target.name, status: .queued, state: target.state, mqSeq: event.seq)
    case .working, .waiting, .idle, .done, .error, .off:
      let deadline = now.addingTimeInterval(sayTimeLimit)
      clearPendingInputLineIfNeeded(
        paneId: pane.sessionId,
        timeout: min(5, max(1, deadline.timeIntervalSinceNow)),
        pendingClearDir: pendingClearDir,
        now: now,
        pressCtrlC: pressCtrlC
      )
      let report = deliver?(target, pane.sessionId, text, deadline)
        ?? deliverDirect(
          target: target,
          paneId: pane.sessionId,
          text: text,
          deadline: deadline,
          hooksDir: hooksDir,
          pendingClearDir: pendingClearDir
        )
      guard report.delivered else {
        throw HaiyinError.invalidArgument("投递失败（\(target.name)）：\(report.error ?? "未确认送达")")
      }
      if let dropQueuedSeq {
        dropQueuedInput(seq: dropQueuedSeq, target: target, store: store, topic: topic, now: now)
      }
      return DirectSendOutcome(target: target.id, name: target.name, status: .delivered, state: target.state, note: report.note)
    }
  }

  /// T211 方案 B：发 Esc 取消终端询问弹窗，通过 hooks 事件流确认关闭后再原文投递回答；
  /// 超时未收到取消信号时返回明确中文错误，绝不盲发文本。
  static func cancelPromptAndDeliver(
    target: AgentPresence,
    paneId: String,
    text: String,
    dropQueuedSeq: UInt64? = nil,
    store: MQStore = .shared,
    topic: String = MQStore.defaultTopic,
    hooksDir: String = HaiyinPaths.hooksDir,
    pendingClearDir: String = PendingLineClearStore.defaultDir,
    now: Date = Date(),
    maxEscapes: Int = cancelPromptMaxEscapes,
    escapeInterval: TimeInterval = cancelPromptEscapeInterval,
    cancelTimeout: TimeInterval = cancelPromptTimeout,
    postCancelDelay: TimeInterval = cancelPromptPostDelay,
    sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
    pressEscape: EscapePresser? = nil,
    pressCtrlC: CtrlCPresser? = nil,
    waitPromptDismissed: PromptDismissWaiter? = nil,
    deliver: DirectDeliver? = nil
  ) throws -> DirectSendOutcome {
    // 若终端本就处于空闲 / 完成态，无需发 Esc，直接投递即可
    if target.state != .idle && target.state != .done {
      let sendEsc: EscapePresser = pressEscape ?? { sid, timeout in
        try ITermBridge.pressEscape(sessionId: sid, timeout: timeout)
      }
      var probe = waitPromptDismissed == nil
        ? PromptDismissProbe(paneId: paneId, tool: target.tool, hooksDir: hooksDir, now: now)
        : nil

      let cancelStart = Date()
      let cancelDeadline = cancelStart.addingTimeInterval(max(0.05, cancelTimeout))
      var dismissed = false
      let attempts = max(1, maxEscapes)

      for _ in 0..<attempts {
        let remaining = cancelDeadline.timeIntervalSinceNow
        if remaining <= 0 { break }
        try sendEsc(paneId, min(5, max(1, remaining)))

        let stepDeadline = min(cancelDeadline, Date().addingTimeInterval(max(0, escapeInterval)))
        if let customWaiter = waitPromptDismissed {
          if customWaiter(target, paneId, stepDeadline) {
            dismissed = true
            break
          }
        } else if probe != nil {
          while true {
            if probe!.isDismissed(now: Date()) {
              dismissed = true
              break
            }
            let left = stepDeadline.timeIntervalSinceNow
            if left <= 0 { break }
            sleep(min(0.05, left))
          }
          if dismissed { break }
        }
      }

      // Esc 次数用尽后如离总超时还有余量，继续监听至总超时
      if !dismissed, let customWaiter = waitPromptDismissed, cancelDeadline.timeIntervalSinceNow > 0 {
        dismissed = customWaiter(target, paneId, cancelDeadline)
      } else if !dismissed, probe != nil {
        while cancelDeadline.timeIntervalSinceNow > 0 {
          if probe!.isDismissed(now: Date()) {
            dismissed = true
            break
          }
          let left = cancelDeadline.timeIntervalSinceNow
          if left <= 0 { break }
          sleep(min(0.05, left))
        }
      }

      guard dismissed else {
        throw HaiyinError.invalidArgument(cancelPromptTimeoutError)
      }
      if postCancelDelay > 0 {
        sleep(postCancelDelay)
      }
    }

    var deliveryTarget = target
    if deliveryTarget.state == .waiting {
      deliveryTarget.state = .idle
    }
    let deadline = Date().addingTimeInterval(sayTimeLimit)
    clearPendingInputLineIfNeeded(
      paneId: paneId,
      timeout: min(5, max(1, deadline.timeIntervalSinceNow)),
      pendingClearDir: pendingClearDir,
      now: now,
      sleep: sleep,
      pressCtrlC: pressCtrlC
    )
    let report = deliver?(deliveryTarget, paneId, text, deadline)
      ?? deliverDirect(
        target: deliveryTarget,
        paneId: paneId,
        text: text,
        deadline: deadline,
        hooksDir: hooksDir,
        pendingClearDir: pendingClearDir
      )
    guard report.delivered else {
      throw HaiyinError.invalidArgument("投递失败（\(target.name)）：\(report.error ?? "未确认送达")")
    }
    if let dropQueuedSeq {
      dropQueuedInput(seq: dropQueuedSeq, target: target, store: store, topic: topic, now: now)
    }
    return DirectSendOutcome(target: target.id, name: target.name, status: .delivered, state: deliveryTarget.state, note: report.note)
  }

  /// 探测目标分屏的询问弹窗是否已关闭（基于 hooks 事件流与最新状态快照，绝不读屏幕）。
  struct PromptDismissProbe {
    private let paneId: String
    private let tool: AITool
    private let hooksDir: String
    private let startDate: Date
    private var offsets: [String: UInt64] = [:]
    private let initialStateEpoch: Double

    init(paneId: String, tool: AITool, hooksDir: String = HaiyinPaths.hooksDir, now: Date = Date()) {
      self.paneId = paneId
      self.tool = tool
      self.hooksDir = hooksDir
      self.startDate = now
      let todayPath = HookStore.eventsFilePath(date: now, hooksDir: hooksDir)
      offsets[todayPath] = DeliveryProbe.completeLineEndOffset(of: todayPath)
      let states = HookStore().loadStates(hooksDir: hooksDir)
      let latest = HookStore.matchRecord(paneId: paneId, tool: tool, processStartDate: nil, in: states)
      initialStateEpoch = latest?.updatedAtEpoch ?? 0
    }

    /// 收到本分屏的 PostToolUse / Stop 或状态切离 waiting，即确认询问弹窗已关闭。
    mutating func isDismissed(now: Date = Date()) -> Bool {
      guard !paneId.isEmpty else { return false }
      for path in DeliveryProbe.eventFilesToScan(since: startDate, now: now, hooksDir: hooksDir) {
        let from = offsets[path] ?? 0
        let (lines, newOffset) = DeliveryProbe.readNewLines(of: path, from: from)
        offsets[path] = newOffset
        for line in lines {
          guard line.nested != true, line.paneId == paneId else { continue }
          if tool != .unknown && line.tool != tool { continue }
          if line.event == "PostToolUse" || line.event == "Stop" || line.state != .waiting {
            return true
          }
        }
      }
      // 兜底检查 state 快照（防止事件文件与快照写入存在跨天边界）
      let states = HookStore().loadStates(hooksDir: hooksDir)
      if let latest = HookStore.matchRecord(paneId: paneId, tool: tool, processStartDate: nil, in: states),
         latest.updatedAtEpoch > initialStateEpoch,
         (latest.event == "PostToolUse" || latest.event == "Stop" || latest.state != .waiting) {
        return true
      }
      return false
    }
  }

  /// 已直接投递的排队消息：对该成员的补推消费组 ack 掉，免得 Stop 时再推一遍。
  /// 只认发给该成员的 `input` 事件，序号传错时不会误吞别的通知。
  private static func dropQueuedInput(seq: UInt64, target: AgentPresence, store: MQStore, topic: String, now: Date) {
    guard store.readEvents(topic: topic).contains(where: {
      $0.seq == seq && $0.kind == .input && $0.to.contains(target.id)
    }) else { return }
    var matchTargets = [target.id]
    if target.name != target.id {
      matchTargets.append(target.name)
    }
    _ = try? store.ack(topic: topic, consumerId: target.id, seqs: [seq], matchTargets: matchTargets, now: now)
  }

  /// 写一条 `input` 事件：短正文直接放 summary，长正文或多行落盘并带 `file`。
  static func enqueueInput(
    target: AgentPresence,
    paneId: String,
    text: String,
    from: String,
    store: MQStore,
    topic: String,
    now: Date
  ) throws -> MQEvent {
    var summary = text
    var file: String?
    if text.count > inputInlineMaxChars || text.contains(where: \.isNewline) {
      let millis = Int64(now.timeIntervalSince1970 * 1000)
      let path = inputsDir(store: store) + "/\(HaiyinPaths.sanitizeFileName(target.id))-\(millis).md"
      try HaiyinPaths.ensureDir(inputsDir(store: store))
      try HaiyinPaths.atomicWrite(Data(text.utf8), to: path)
      file = path
      let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
      summary = String(firstLine.prefix(80)) + "…"
    }
    var payload = ["paneId": paneId, "name": target.name]
    if file != nil { payload["chars"] = String(text.count) }
    return try store.publish(topic: topic, eventInput: MQEventInput(
      kind: .input,
      priority: .normal,
      from: from,
      to: [target.id],
      project: target.project,
      summary: summary,
      file: file,
      payload: payload,
      ts: HaiyinTime.iso(now)
    ))
  }

  /// 补推时还原 `input` 事件原文：有文件读文件，否则用 summary。
  public static func inputText(of event: MQEvent) -> String {
    if let file = event.file, !file.isEmpty,
       let data = FileManager.default.contents(atPath: file),
       let s = String(data: data, encoding: .utf8) {
      return s
    }
    return event.summary
  }

  /// 若目标分屏存在未过期的待清行标记（Claude Code 未输出被 Esc 撤回回输入框），
  /// 原子消耗该标记、发送一次 Ctrl+C 并等待 0.12s；
  /// 若旧版 `haiyin host` 不认识 `pressCtrlC` 或发键失败，静默忽略并继续正常投递，绝不阻断发送。
  @discardableResult
  static func clearPendingInputLineIfNeeded(
    paneId: String,
    timeout: TimeInterval = 5,
    pendingClearDir: String = PendingLineClearStore.defaultDir,
    now: Date = Date(),
    delay: TimeInterval = pendingLineClearDelay,
    sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
    pressCtrlC: CtrlCPresser? = nil
  ) -> Bool {
    guard PendingLineClearStore.consume(paneId: paneId, dir: pendingClearDir, now: now) else {
      return false
    }
    let sendCtrlC: CtrlCPresser = pressCtrlC ?? { sid, t in
      try ITermBridge.pressCtrlC(sessionId: sid, timeout: t)
    }
    do {
      try sendCtrlC(paneId, min(5, max(1, timeout)))
      if delay > 0 {
        sleep(delay)
      }
    } catch {
      // 旧版 haiyin host 不认识 pressCtrlC 等失败静默忽略，绝不阻断发送
    }
    return true
  }

  /// 默认立即投递：
  /// - agy 普通消息（非斜杠命令）：复用 `AgyStartupDelivery.deliverOpeningTask`（直打 / 括号粘贴 / 超长落盘，读启动日志确认，没送达重投同一份全文）；
  /// - agy 重置斜杠命令（`/clear`、`/new`、`/reset`）：由 agy TUI 本地拦截且切空会话时不立即触发 `SessionStart` hook；走 `sendLine` 后轮询 agy 日志确认新会话 ID，并同步写入海印 `HookStore` 的 `SessionStart(source: "clear")` 换绑；
  /// - agy 其他斜杠命令（如 `/compact`、`/model`）：走 `sendLine` + `confirmDelivery`（`confirmSlashDelivery` 短等待）；
  /// - Claude / Codex：单行 ≤ 500 字直打，否则括号粘贴保留换行；再按 hooks `UserPromptSubmit` 确认（同 say，不整段重投以免重复）。
  static func deliverDirect(
    target: AgentPresence,
    paneId: String,
    text: String,
    deadline: Date,
    hooksDir: String = HaiyinPaths.hooksDir,
    pendingClearDir: String = PendingLineClearStore.defaultDir,
    agyDeliver: DirectDeliver? = nil,
    sendLine: LineSender? = nil,
    pasteText: TextPaster? = nil,
    findAgyLog: AgyLogFinder? = nil,
    slashWaitLimit: TimeInterval? = nil,
    slashPollInterval: TimeInterval? = nil
  ) -> DeliveryReport {
    clearPendingInputLineIfNeeded(
      paneId: paneId,
      timeout: max(1, min(5, deadline.timeIntervalSinceNow)),
      pendingClearDir: pendingClearDir
    )
    if target.tool == .agy && !DeliveryProbe.isSlashCommand(text) {
      if let agyDeliver {
        return agyDeliver(target, paneId, text, deadline)
      }
      let env = AgyStartupDelivery.Environment(openingsDir: HaiyinPaths.stateDir + "/sends")
      let out = AgyStartupDelivery.deliverOpeningTask(
        paneId: paneId,
        memberId: target.id,
        openingTask: text,
        deadline: deadline,
        label: "消息",
        env: env
      )
      let note: String? = out.resent ? "重投过" : (out.enterRetried ? "补按了回车" : nil)
      return DeliveryReport(
        target: target.name,
        delivered: out.delivered,
        state: target.state,
        error: out.delivered ? nil : (out.warning ?? "未确认送达"),
        note: note
      )
    }

    if target.tool == .agy && DeliveryProbe.isResetSlashCommand(text) {
      return deliverAgyResetSlashCommand(
        target: target,
        paneId: paneId,
        text: text,
        deadline: deadline,
        hooksDir: hooksDir,
        sendLine: sendLine,
        findAgyLog: findAgyLog,
        waitLimit: slashWaitLimit ?? agyResetWaitLimit,
        pollInterval: slashPollInterval ?? agyResetPollInterval
      )
    }

    let timeout = max(2, min(15, deadline.timeIntervalSinceNow))
    var probe = DeliveryProbe(paneId: paneId, tool: target.tool, hooksDir: hooksDir)
    do {
      if text.contains(where: \.isNewline) || text.count > AgyStartupDelivery.inlineMaxChars {
        if let pasteText {
          try pasteText(paneId, text, timeout)
        } else {
          try ITermBridge.pasteText(sessionId: paneId, text: text, timeout: timeout)
        }
      } else {
        if let sendLine {
          try sendLine(paneId, text, timeout)
        } else {
          try ITermBridge.sendLine(sessionId: paneId, text: text, timeout: timeout)
        }
      }
    } catch {
      return DeliveryReport(target: target.name, delivered: false, state: target.state, error: error.localizedDescription)
    }
    return confirmDelivery(
      target: target,
      sessionId: paneId,
      line: text,
      probe: &probe,
      state: target.state,
      // 强制投递到等批准的会话时不补按回车，免得误点批准弹窗
      allowEnterRetry: target.stateSource == "hook" && target.state != .waiting,
      deadline: deadline,
      slashWaitLimit: slashWaitLimit,
      slashPollInterval: slashPollInterval ?? 0.25
    )
  }

  /// agy 执行 `/clear`、`/new`、`/reset` 后，只读轮询 agy 日志确认新会话 ID，
  /// 并向海印本地 `HookStore` 写入 `SessionStart(source: "clear")` 实现即时换绑与界面清空。
  private static func deliverAgyResetSlashCommand(
    target: AgentPresence,
    paneId: String,
    text: String,
    deadline: Date,
    hooksDir: String,
    sendLine: LineSender?,
    findAgyLog: AgyLogFinder?,
    waitLimit: TimeInterval,
    pollInterval: TimeInterval
  ) -> DeliveryReport {
    let logPath = (findAgyLog ?? { t, _ in resolveAgyLogPath(target: t) })(target, paneId)
    let beforeConvId: String? = {
      let fromLog = logPath.flatMap { AgyLog.readLogTail(at: $0) }.flatMap { AgyLog.latestConversationId(logText: $0) }
      let raw = fromLog ?? target.conversationId
      let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
      return (trimmed?.isEmpty == false) ? trimmed : nil
    }()

    let timeout = max(2, min(15, deadline.timeIntervalSinceNow))
    var probe = DeliveryProbe(paneId: paneId, tool: target.tool, hooksDir: hooksDir)
    do {
      if let sendLine {
        try sendLine(paneId, text, timeout)
      } else {
        try ITermBridge.sendLine(sessionId: paneId, text: text, timeout: timeout)
      }
    } catch {
      return DeliveryReport(target: target.name, delivered: false, state: target.state, error: error.localizedDescription)
    }

    let resetDeadline = min(Date().addingTimeInterval(waitLimit), deadline)
    while true {
      if probe.checkSlash(command: text) == .found {
        return DeliveryReport(target: target.name, delivered: true, state: .idle)
      }
      if let logPath,
         let tail = AgyLog.readLogTail(at: logPath),
         let newConvId = AgyLog.latestConversationId(logText: tail),
         !newConvId.isEmpty,
         newConvId != beforeConvId {
        let newTranscriptPath = agyTranscriptPath(for: newConvId, existingSessionFile: target.sessionFile)
        var payloadObj: [String: Any] = [
          "hookEventName": "SessionStart",
          "source": "clear",
          "conversationId": newConvId,
          "transcriptPath": newTranscriptPath,
        ]
        let trimmedCwd = target.path.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCwd.isEmpty {
          payloadObj["cwd"] = trimmedCwd
        }
        if let payloadData = try? JSONSerialization.data(withJSONObject: payloadObj) {
          _ = HookStore.ingest(
            tool: .agy,
            stdinData: payloadData,
            env: ["HAIYIN_PANE_ID": paneId],
            now: Date(),
            hooksDir: hooksDir
          )
        }
        return DeliveryReport(target: target.name, delivered: true, state: .idle)
      }

      let remaining = resetDeadline.timeIntervalSinceNow
      if remaining <= 0 {
        return DeliveryReport(
          target: target.name,
          delivered: true,
          state: target.state,
          note: "斜杠命令不触发提交事件，已按回车，未核对"
        )
      }
      Thread.sleep(forTimeInterval: min(pollInterval, remaining))
    }
  }

  /// 定位目标 agy 进程的当前日志文件路径（只读）。
  private static func resolveAgyLogPath(target: AgentPresence) -> String? {
    let resolvedPid: Int32? = {
      if let pid = target.pid, pid > 0 { return pid }
      if let tty = target.pane?.tty, !tty.isEmpty,
         let proc = ProcessScanner.aiProcessesByTTY([tty])[tty],
         proc.tool == .agy, proc.pid > 0 {
        return proc.pid
      }
      return nil
    }()
    guard let pid = resolvedPid else { return nil }
    if let fdPath = ProcessScanner.openFilePath(pid: pid, fd: 1),
       fdPath.hasSuffix(AgyLog.fileSuffix),
       FileManager.default.fileExists(atPath: fdPath) {
      return fdPath
    }
    guard let startDate = ProcessScanner.startDate(pid: pid) else { return nil }
    return AgyLog.findLog(pid: pid, startDate: startDate)
  }

  /// 构造 agy 新会话记录文件路径：若旧会话路径符合 `.../brain/<oldId>/...` 则沿用其 `brain` 根目录。
  static func agyTranscriptPath(for conversationId: String, existingSessionFile: String?) -> String {
    if let existing = existingSessionFile?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
      let expanded = HaiyinPaths.expand(existing)
      if let range = expanded.range(of: "/brain/", options: .backwards) {
        let afterBrain = expanded[range.upperBound...]
        if let nextSlash = afterBrain.firstIndex(of: "/"), nextSlash > afterBrain.startIndex {
          let brainRoot = String(expanded[..<range.upperBound])
          return brainRoot + "\(conversationId)/.system_generated/logs/transcript_full.jsonl"
        }
      }
    }
    return NSHomeDirectory() + "/.gemini/antigravity-cli/brain/\(conversationId)/.system_generated/logs/transcript_full.jsonl"
  }
}
