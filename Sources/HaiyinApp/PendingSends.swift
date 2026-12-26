import Foundation
import HaiyinCore
import Observation

/// T176：输入框回车后立刻显示的「待送达」消息，真实消息进会话文件后移除
struct PendingSend: Identifiable, Equatable {
  enum Status: Equatable {
    /// T237：AI CLI 启动中，就绪后自动送达开场消息
    case starting
    case sending
    case delivered
    case queued
    case failed(String)
  }

  var id = UUID()
  var memberId: String
  var text: String
  var attachments: [String] = []
  var sentAt = Date()
  var status: Status = .sending
  /// 确认送达的时间，60 秒兜底移除从这里算
  var deliveredAt: Date?
  /// 排队时的 MQ 序号，「立即发送」成功后靠它销掉排队事件
  var mqSeq: UInt64?
  /// T237：实际送给 AI 的完整提示词（含技能模板等），仅用于与真实会话消息去重匹配；气泡 UI 仍展示简洁 `text`
  var matchText: String? = nil

  /// 能否「立即发送」：没有序号就没法销掉排队事件，会重复送达；
  /// 对方等批准时投递自带的回车会进批准弹窗，可能误选
  func canSendNow(memberState: AgentState) -> Bool {
    status == .queued && mqSeq != nil && memberState != .waiting
  }
}

/// 待送达列表：只在内存里，按成员 ID 存，切会话不丢，App 重启丢失
@MainActor
@Observable
final class PendingSendStore {
  static let shared = PendingSendStore()

  /// 会话文件时间允许比发送时间早这么多
  nonisolated static let clockSlack: TimeInterval = 5
  nonisolated static let deliveredTimeout: TimeInterval = 60
  nonisolated static let matchPrefixLength = 40
  nonisolated static let queuedPollInterval: TimeInterval = 3

  private var pending: [String: [PendingSend]] = [:]
  /// 点了「重新编辑」、等输入框取走的内容
  private(set) var editRequests: [String: PendingSend] = [:]
  /// 已经对应过待送达的真实消息：连发两条相同内容时，后一条不会误对到前一条
  @ObservationIgnored private var consumed: [String: Set<String>] = [:]
  /// 每个成员最后一次发送：连续发时排队执行，保证顺序、不会同时往一个终端投
  @ObservationIgnored private var tails: [String: Task<Void, Never>] = [:]
  /// 排队气泡对应的只读 MQ 状态轮询：事件已补推或销掉时自动转为 .delivered 走 60 秒兜底移除
  @ObservationIgnored private var queueWatchers: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private let isQueuedSettled: @Sendable (String, UInt64) -> Bool
  @ObservationIgnored private let queuedPollInterval: TimeInterval
  @ObservationIgnored private let sendHandler: @Sendable (String, String, Bool, UInt64?) async -> DirectSendRunner.Outcome
  @ObservationIgnored private let onResetDelivered: @MainActor () -> Void

  init(
    isQueuedSettled: @escaping @Sendable (String, UInt64) -> Bool = { memberId, seq in
      PendingSendStore.isMQSeqSettled(memberId: memberId, seq: seq)
    },
    queuedPollInterval: TimeInterval = PendingSendStore.queuedPollInterval,
    sendHandler: @escaping @Sendable (String, String, Bool, UInt64?) async -> DirectSendRunner.Outcome = { memberId, text, force, dropQueuedSeq in
      await DirectSendRunner.send(memberId: memberId, text: text, force: force, dropQueuedSeq: dropQueuedSeq)
    },
    onResetDelivered: @escaping @MainActor () -> Void = {
      Task { await Collab.shared.refresh() }
    }
  ) {
    self.isQueuedSettled = isQueuedSettled
    self.queuedPollInterval = queuedPollInterval
    self.sendHandler = sendHandler
    self.onResetDelivered = onResetDelivered
  }

  /// 只读检查某成员的排队 MQ 事件（consumerId = memberId）是否已投递或销掉（已 ack / 已推进 committedSeq / 已进死信）
  nonisolated static func isMQSeqSettled(
    memberId: String,
    seq: UInt64,
    store: MQStore = .shared,
    topic: String = MQStore.defaultTopic
  ) -> Bool {
    let path = store.consumerStatePath(topic: topic, consumerId: memberId)
    guard let data = FileManager.default.contents(atPath: path),
          let state = try? JSONDecoder().decode(MQConsumerState.self, from: data) else {
      return false
    }
    return seq <= state.committedSeq
      || state.ackedSeqs.contains(seq)
      || state.deadLetters.contains(where: { $0.seq == seq })
  }

  func list(_ memberId: String) -> [PendingSend] { pending[memberId] ?? [] }

  func add(_ send: PendingSend) {
    pending[send.memberId, default: []].append(send)
  }

  /// T237：新会话带开场白启动时立刻挂起一条 `.starting` 开场气泡，消除 CLI 就绪前的空白期
  @discardableResult
  func addOpening(
    memberId: String,
    displayText: String,
    attachments: [String] = [],
    matchText: String? = nil,
    now: Date = Date()
  ) -> UUID {
    let trimmedMatch = matchText?.trimmingCharacters(in: .whitespacesAndNewlines)
    let item = PendingSend(
      memberId: memberId,
      text: displayText,
      attachments: attachments,
      sentAt: now,
      status: .starting,
      matchText: (trimmedMatch?.isEmpty == false) ? trimmedMatch : nil
    )
    add(item)
    return item.id
  }

  /// T237：二次刷新后会话行 ID 从临时 `paneSessionId` 升级为正式成员 ID 时，将挂起记录迁移至新 ID
  func migrate(from oldMemberId: String, to newMemberId: String) {
    guard !oldMemberId.isEmpty, !newMemberId.isEmpty, oldMemberId != newMemberId else { return }
    guard var moved = pending.removeValue(forKey: oldMemberId), !moved.isEmpty else { return }
    for i in moved.indices {
      moved[i].memberId = newMemberId
    }
    pending[newMemberId, default: []].append(contentsOf: moved)
    if let oldConsumed = consumed.removeValue(forKey: oldMemberId), !oldConsumed.isEmpty {
      consumed[newMemberId, default: []].formUnion(oldConsumed)
    }
  }

  func update(_ id: UUID, memberId: String, status: PendingSend.Status, mqSeq: UInt64? = nil, now: Date = Date()) {
    guard let i = pending[memberId]?.firstIndex(where: { $0.id == id }) else { return }
    if let mqSeq { pending[memberId]?[i].mqSeq = mqSeq }
    let effectiveSeq = pending[memberId]?[i].mqSeq
    var finalStatus = status
    if finalStatus == .queued, let seq = effectiveSeq, isQueuedSettled(memberId, seq) {
      finalStatus = .delivered
    }
    pending[memberId]?[i].status = finalStatus

    if finalStatus == .queued, let seq = effectiveSeq {
      watchQueued(id: id, memberId: memberId, seq: seq)
      return
    }
    queueWatchers.removeValue(forKey: id)?.cancel()

    guard finalStatus == .delivered else { return }
    pending[memberId]?[i].deliveredAt = now
    // 会话没有新内容时不会触发对应，到点自己清
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(Self.deliveredTimeout))
      self?.remove(id, memberId: memberId)
    }
  }

  private func watchQueued(id: UUID, memberId: String, seq: UInt64) {
    queueWatchers.removeValue(forKey: id)?.cancel()
    let interval = queuedPollInterval
    let check = isQueuedSettled
    queueWatchers[id] = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(interval))
        guard !Task.isCancelled, let self else { return }
        guard let current = self.pending[memberId]?.first(where: { $0.id == id }),
              current.status == .queued else {
          self.queueWatchers.removeValue(forKey: id)
          return
        }
        if check(memberId, seq) {
          self.update(id, memberId: memberId, status: .delivered)
          return
        }
      }
    }
  }

  func remove(_ id: UUID, memberId: String) {
    queueWatchers.removeValue(forKey: id)?.cancel()
    guard pending[memberId]?.contains(where: { $0.id == id }) == true else { return }
    pending[memberId]?.removeAll { $0.id == id }
  }

  /// 立刻加进列表，后台按顺序发送并更新状态
  func submit(memberId: String, text: String, attachments: [String]) {
    let item = PendingSend(memberId: memberId, text: text, attachments: attachments)
    add(item)
    run(item, force: false)
  }

  /// 已排队的不等对方停下，直接投递，成功后销掉排队事件
  func sendNow(_ id: UUID, memberId: String) {
    guard let item = list(memberId).first(where: { $0.id == id }), item.status == .queued else { return }
    update(id, memberId: memberId, status: .sending)
    run(item, force: true)
  }

  private func run(_ item: PendingSend, force: Bool) {
    let memberId = item.memberId
    let previous = tails[memberId]
    let send = sendHandler
    tails[memberId] = Task {
      await previous?.value
      let body = ComposerImages.compose(text: item.text, attachments: item.attachments)
      // 等前一条时排队的已被补推、对上真实消息移除了，就不再重发
      if force {
        guard list(memberId).contains(where: { $0.id == item.id }) else { return }
        if let seq = item.mqSeq, isQueuedSettled(memberId, seq) {
          if DeliveryProbe.isResetSlashCommand(body) {
            remove(item.id, memberId: memberId)
            onResetDelivered()
          } else {
            update(item.id, memberId: memberId, status: .delivered)
          }
          return
        }
      }
      switch await send(memberId, body, force, item.mqSeq) {
      case .delivered:
        if DeliveryProbe.isResetSlashCommand(body) {
          remove(item.id, memberId: memberId)
          onResetDelivered()
        } else {
          update(item.id, memberId: memberId, status: .delivered)
        }
      case .queued(let seq): update(item.id, memberId: memberId, status: .queued, mqSeq: seq)
      case .failed(let msg): update(item.id, memberId: memberId, status: .failed(msg))
      }
    }
  }

  /// 测试用：等待该成员当前发送队列执行完成
  func waitForSendTasks(memberId: String) async {
    await tails[memberId]?.value
  }

  // MARK: 重新编辑

  func requestEdit(_ send: PendingSend) {
    remove(send.id, memberId: send.memberId)
    editRequests[send.memberId] = send
  }

  func takeEditRequest(_ memberId: String) -> PendingSend? {
    editRequests.removeValue(forKey: memberId)
  }

  // MARK: 与真实消息对应

  /// 移除已对上或已超时的待送达，返回移除的 id
  @discardableResult
  func reconcile(memberId: String, items: [TimelineItem], now: Date = Date()) -> [UUID] {
    var sends = list(memberId)
    guard !sends.isEmpty else { return [] }
    // 排队气泡对应的 MQ 事件如已被补推或销掉，先转为 .delivered 走 60 秒兜底移除
    for send in sends where send.status == .queued {
      if let seq = send.mqSeq, isQueuedSettled(memberId, seq) {
        update(send.id, memberId: memberId, status: .delivered, now: now)
      }
    }
    sends = list(memberId)
    let result = Self.match(sends, items: items, consumed: consumed[memberId] ?? [], now: now)
    consumed[memberId, default: []].formUnion(result.consumed)
    if !result.removed.isEmpty {
      for id in result.removed {
        queueWatchers.removeValue(forKey: id)?.cancel()
      }
      pending[memberId]?.removeAll { result.removed.contains($0.id) }
    }
    return result.removed
  }

  /// 纯逻辑：按发送顺序逐条找对应的真实用户消息，一条真实消息只对应一条待送达
  nonisolated static func match(
    _ sends: [PendingSend], items: [TimelineItem], consumed: Set<String>, now: Date
  ) -> (removed: [UUID], consumed: Set<String>) {
    var used = consumed
    var removed: [UUID] = []
    let users = items.compactMap { item -> (key: String, date: Date, text: String)? in
      guard item.role == .user, let date = item.date else { return nil }
      let plain = ClaudeMessageText.stripPastedContentTags(item.text)
      return ("\(item.id)|\(date.timeIntervalSince1970)", date, squash(plain))
    }
    for send in sends {
      var needles: [String] = []
      let textNeedle = String(squash(send.text).prefix(matchPrefixLength))
      if !textNeedle.isEmpty {
        needles.append(textNeedle)
      }
      if let rawMatch = send.matchText {
        let matchNeedle = String(squash(rawMatch).prefix(matchPrefixLength))
        if !matchNeedle.isEmpty && !needles.contains(matchNeedle) {
          needles.append(matchNeedle)
        }
      }
      let earliest = send.sentAt.addingTimeInterval(-clockSlack)
      let hit = users.first { user in
        guard user.date >= earliest, !used.contains(user.key) else { return false }
        if needles.isEmpty {
          // 只有图片：对第一条；发送失败的不能这样猜，否则会丢掉没发出去的图
          if case .failed = send.status { return false }
          return true
        }
        return needles.contains { user.text.contains($0) }
      }
      if let hit {
        used.insert(hit.key)
        removed.append(send.id)
      } else if send.status == .delivered,
                now.timeIntervalSince(send.deliveredAt ?? send.sentAt) >= deliveredTimeout {
        removed.append(send.id)
      }
    }
    return (removed, used.subtracting(consumed))
  }

  nonisolated private static func squash(_ text: String) -> String {
    text.filter { !$0.isWhitespace }
  }
}
