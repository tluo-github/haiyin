import Foundation

/// T166：`haiyin send <成员> "<内容>"`——原文直投某一个成员的分屏（不加群前缀、不写 AI 群与 chats）。
/// - 对方 idle / done / error：立即投递并确认送达；
/// - 对方 working / waiting：写一条 MQ `input` 事件入队，对方 Stop 时由 `MQHookBridge` 补推；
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

  /// 超过这个字数或含换行的排队正文落盘，事件只带摘要与 `file`
  static let inputInlineMaxChars = 500

  /// 排队正文落盘目录
  static func inputsDir(store: MQStore) -> String { store.baseDir + "/inputs" }

  public static func send(member: String, body: String) throws -> DirectSendOutcome {
    let presences = try who()
    return try sendWithPresences(member: member, body: body, presences: presences)
  }

  /// 便于单测注入在线快照、MQ 目录与投递钩子（不依赖真实 iTerm2）。
  static func sendWithPresences(
    member: String,
    body: String,
    presences: [AgentPresence],
    from: String = "user",
    store: MQStore = .shared,
    topic: String = MQStore.defaultTopic,
    now: Date = Date(),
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

    switch target.state {
    case .working, .waiting:
      let event = try enqueueInput(target: target, paneId: pane.sessionId, text: text, from: from, store: store, topic: topic, now: now)
      return DirectSendOutcome(target: target.id, name: target.name, status: .queued, state: target.state, mqSeq: event.seq)
    case .idle, .done, .error, .off:
      let deadline = now.addingTimeInterval(sayTimeLimit)
      let report = (deliver ?? deliverDirect)(target, pane.sessionId, text, deadline)
      guard report.delivered else {
        throw HaiyinError.invalidArgument("投递失败（\(target.name)）：\(report.error ?? "未确认送达")")
      }
      return DirectSendOutcome(target: target.id, name: target.name, status: .delivered, state: target.state, note: report.note)
    }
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

  /// 默认立即投递：
  /// - agy：复用 `AgyStartupDelivery.deliverOpeningTask`（直打 / 括号粘贴 / 超长落盘，读启动日志确认，没送达重投同一份全文）；
  /// - Claude / Codex：单行 ≤ 500 字直打，否则括号粘贴保留换行；再按 hooks `UserPromptSubmit` 确认（同 say，不整段重投以免重复）。
  static func deliverDirect(target: AgentPresence, paneId: String, text: String, deadline: Date) -> DeliveryReport {
    if target.tool == .agy {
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

    let timeout = max(2, min(15, deadline.timeIntervalSinceNow))
    var probe = DeliveryProbe(paneId: paneId, tool: target.tool)
    do {
      if text.contains(where: \.isNewline) || text.count > AgyStartupDelivery.inlineMaxChars {
        try ITermBridge.pasteText(sessionId: paneId, text: text, timeout: timeout)
      } else {
        try ITermBridge.sendLine(sessionId: paneId, text: text, timeout: timeout)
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
      allowEnterRetry: target.stateSource == "hook",
      deadline: deadline
    )
  }
}
