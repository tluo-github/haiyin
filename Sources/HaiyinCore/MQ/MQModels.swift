import Foundation

/// MQ 事件类型（统一 `event` Topic 承载全站通知与路由）
public enum MQEventKind: String, Codable, CaseIterable, Sendable {
  case mention
  case state
  case ask
  case live
  case system
  /// 站长经 `haiyin send` 发给某成员的原文（对方忙时入队，Stop 时补推；`mq wait/watch` 默认不输出）
  case input
}

/// MQ 事件优先级：`urgent` 立即唤醒返回，`normal` 可经短防抖窗口合并同批
public enum MQPriority: String, Codable, CaseIterable, Sendable {
  case urgent
  case normal
}

/// 发布事件入参（`seq`、`id`、`topic` 由 MQStore 在文件锁内严格单调分配）
public struct MQEventInput: Codable, Hashable, Sendable {
  public var kind: MQEventKind
  public var priority: MQPriority
  public var from: String
  public var to: [String]
  public var project: String?
  public var room: String?
  public var summary: String
  public var file: String?
  public var payload: [String: String]?
  public var dedupeKey: String?
  public var ts: String?

  public init(
    kind: MQEventKind,
    priority: MQPriority = .normal,
    from: String,
    to: [String],
    project: String? = nil,
    room: String? = nil,
    summary: String,
    file: String? = nil,
    payload: [String: String]? = nil,
    dedupeKey: String? = nil,
    ts: String? = nil
  ) {
    self.kind = kind
    self.priority = priority
    self.from = from
    self.to = to
    self.project = project
    self.room = room
    self.summary = summary
    self.file = file
    self.payload = payload
    self.dedupeKey = dedupeKey
    self.ts = ts
  }
}

/// 已落盘的 MQ 标准事件（只增不改地写入 `~/.haiyin/mq/topics/<topic>/log.jsonl`）
public struct MQEvent: Codable, Hashable, Identifiable, Sendable {
  public var seq: UInt64
  public var id: String
  public var topic: String
  public var ts: String
  public var kind: MQEventKind
  public var priority: MQPriority
  public var from: String
  public var to: [String]
  public var project: String?
  public var room: String?
  public var summary: String
  public var file: String?
  public var payload: [String: String]?
  public var dedupeKey: String?

  public init(
    seq: UInt64,
    id: String? = nil,
    topic: String = MQStore.defaultTopic,
    ts: String = HaiyinTime.nowISO(),
    kind: MQEventKind,
    priority: MQPriority = .normal,
    from: String,
    to: [String],
    project: String? = nil,
    room: String? = nil,
    summary: String,
    file: String? = nil,
    payload: [String: String]? = nil,
    dedupeKey: String? = nil
  ) {
    self.seq = seq
    self.id = id ?? Self.makeId(topic: topic, seq: seq)
    self.topic = topic
    self.ts = ts
    self.kind = kind
    self.priority = priority
    self.from = from
    self.to = to
    self.project = project
    self.room = room
    self.summary = summary
    self.file = file
    self.payload = payload
    self.dedupeKey = dedupeKey
  }

  public static func makeId(topic: String, seq: UInt64) -> String {
    let padded = String(format: "%06llu", seq)
    return "\(topic)-\(padded)"
  }

  /// 按目标列表过滤路由：支持精确/大小写无关匹配成员 ID、显示名、`role:brain`、`brain:<project>` 以及通配符 `*`。
  public func matches(targets: [String]) -> Bool {
    let cleanTargets = targets
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    if cleanTargets.isEmpty || cleanTargets.contains("*") {
      return true
    }
    if to.contains("*") {
      return true
    }
    let want = Set(cleanTargets.map { $0.lowercased() })
    return to.contains { item in
      want.contains(item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
  }
}

/// 消费者已领走、尚未 ack 的单条租约记录
public struct MQInflightEntry: Codable, Hashable, Sendable {
  public var claimedAtEpoch: Double
  public var leaseSeconds: Int
  public var deliveryCount: Int
  /// 仅对「自动推终端失败」计次；正常大脑未 ack 超时重领不增加此计数，避免误进死信。
  public var pushFailureCount: Int

  public init(
    claimedAtEpoch: Double,
    leaseSeconds: Int,
    deliveryCount: Int = 1,
    pushFailureCount: Int = 0
  ) {
    self.claimedAtEpoch = claimedAtEpoch
    self.leaseSeconds = max(1, leaseSeconds)
    self.deliveryCount = max(1, deliveryCount)
    self.pushFailureCount = max(0, pushFailureCount)
  }

  enum CodingKeys: String, CodingKey {
    case claimedAtEpoch, leaseSeconds, deliveryCount, pushFailureCount
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    claimedAtEpoch = try c.decode(Double.self, forKey: .claimedAtEpoch)
    leaseSeconds = try c.decode(Int.self, forKey: .leaseSeconds)
    deliveryCount = try c.decodeIfPresent(Int.self, forKey: .deliveryCount) ?? 1
    pushFailureCount = try c.decodeIfPresent(Int.self, forKey: .pushFailureCount) ?? 0
  }

  public var expiresAtEpoch: Double {
    claimedAtEpoch + Double(max(1, leaseSeconds))
  }

  public func isExpired(at now: Date) -> Bool {
    now.timeIntervalSince1970 >= expiresAtEpoch
  }
}

/// 超过最大自动推终端重试次数的死信记录
public struct MQDeadLetter: Codable, Hashable, Sendable {
  public var seq: UInt64
  public var movedAtEpoch: Double
  public var deliveryCount: Int
  public var pushFailureCount: Int
  public var reason: String

  public init(
    seq: UInt64,
    movedAtEpoch: Double,
    deliveryCount: Int,
    pushFailureCount: Int,
    reason: String
  ) {
    self.seq = seq
    self.movedAtEpoch = movedAtEpoch
    self.deliveryCount = deliveryCount
    self.pushFailureCount = pushFailureCount
    self.reason = reason
  }
}

/// 消费者持久化状态（原子写入 `~/.haiyin/mq/consumers/<consumerId>.json`）
public struct MQConsumerState: Codable, Hashable, Sendable {
  public var consumerId: String
  public var topic: String
  /// 所有 `seq <= committedSeq` 的事件对该消费者均已完结（已 ack / 已跳过无关 / 已进死信）
  public var committedSeq: UInt64
  /// `seq > committedSeq` 且已显式 ack 的乱序确认集合
  public var ackedSeqs: [UInt64]
  /// `seq > committedSeq` 且已扫描确认与本消费者无关的序号（待前置未确认事件 ack 后一并压缩推进 `committedSeq`）
  public var skippedSeqs: [UInt64]
  /// `seq > committedSeq` 且已领出待 ack 的租约映射（key 为十进制 seq 字符串）
  public var inflight: [String: MQInflightEntry]
  /// 自动推终端失败超限的死信记录
  public var deadLetters: [MQDeadLetter]
  /// 最近一次 `claim` 时该消费组使用的 `--for` 订阅目标（供后续 `mq ack` 同步群消息已读回执）
  public var matchTargets: [String]?
  public var updatedAtEpoch: Double

  public init(
    consumerId: String,
    topic: String = MQStore.defaultTopic,
    committedSeq: UInt64 = 0,
    ackedSeqs: [UInt64] = [],
    skippedSeqs: [UInt64] = [],
    inflight: [String: MQInflightEntry] = [:],
    deadLetters: [MQDeadLetter] = [],
    matchTargets: [String]? = nil,
    updatedAtEpoch: Double = Date().timeIntervalSince1970
  ) {
    self.consumerId = consumerId
    self.topic = topic
    self.committedSeq = committedSeq
    self.ackedSeqs = ackedSeqs
    self.skippedSeqs = skippedSeqs
    self.inflight = inflight
    self.deadLetters = deadLetters
    self.matchTargets = matchTargets
    self.updatedAtEpoch = updatedAtEpoch
  }

  enum CodingKeys: String, CodingKey {
    case consumerId, topic, committedSeq, ackedSeqs, skippedSeqs, inflight, deadLetters, matchTargets, updatedAtEpoch
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    consumerId = try c.decode(String.self, forKey: .consumerId)
    topic = try c.decodeIfPresent(String.self, forKey: .topic) ?? MQStore.defaultTopic
    committedSeq = try c.decodeIfPresent(UInt64.self, forKey: .committedSeq) ?? 0
    ackedSeqs = try c.decodeIfPresent([UInt64].self, forKey: .ackedSeqs) ?? []
    skippedSeqs = try c.decodeIfPresent([UInt64].self, forKey: .skippedSeqs) ?? []
    inflight = try c.decodeIfPresent([String: MQInflightEntry].self, forKey: .inflight) ?? [:]
    deadLetters = try c.decodeIfPresent([MQDeadLetter].self, forKey: .deadLetters) ?? []
    matchTargets = try c.decodeIfPresent([String].self, forKey: .matchTargets)
    updatedAtEpoch = try c.decodeIfPresent(Double.self, forKey: .updatedAtEpoch) ?? 0
  }

  public func inflightEntry(for seq: UInt64) -> MQInflightEntry? {
    inflight[String(seq)]
  }

  public mutating func setInflight(_ entry: MQInflightEntry?, for seq: UInt64) {
    if let entry {
      inflight[String(seq)] = entry
    } else {
      inflight.removeValue(forKey: String(seq))
    }
  }
}

/// 工人开工主动报到快照（原子写入 `~/.haiyin/mq/live/<memberId>.json`），
/// 供海印状态层毫秒级识别无 hooks 在线会话，通吃现有与未来所有 AI CLI。
public struct MQLiveRecord: Codable, Hashable, Identifiable, Sendable {
  public var id: String { memberId }
  public var memberId: String
  public var paneId: String?
  public var tool: String?
  public var project: String?
  public var detail: String?
  /// 可选状态覆盖（缺省为 `.working`；若报到时显式带 `done` 等可切换对应状态）
  public var state: SessionState?
  public var ts: String
  public var updatedAtEpoch: Double
  public var processStartEpoch: Double?

  public init(
    memberId: String,
    paneId: String? = nil,
    tool: String? = nil,
    project: String? = nil,
    detail: String? = nil,
    state: SessionState? = nil,
    ts: String = HaiyinTime.nowISO(),
    updatedAtEpoch: Double = Date().timeIntervalSince1970,
    processStartEpoch: Double? = nil
  ) {
    self.memberId = memberId
    self.paneId = paneId
    self.tool = tool
    self.project = project
    self.detail = detail
    self.state = state
    self.ts = ts
    self.updatedAtEpoch = updatedAtEpoch
    self.processStartEpoch = processStartEpoch
  }

  enum CodingKeys: String, CodingKey {
    case memberId, paneId, tool, project, detail, state, ts, updatedAtEpoch, processStartEpoch
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    memberId = try c.decode(String.self, forKey: .memberId)
    paneId = try c.decodeIfPresent(String.self, forKey: .paneId)
    tool = try c.decodeIfPresent(String.self, forKey: .tool)
    project = try c.decodeIfPresent(String.self, forKey: .project)
    detail = try c.decodeIfPresent(String.self, forKey: .detail)
    if let rawState = try c.decodeIfPresent(String.self, forKey: .state) {
      state = SessionState(rawValue: rawState.lowercased())
    } else {
      state = nil
    }
    ts = try c.decodeIfPresent(String.self, forKey: .ts) ?? HaiyinTime.nowISO()
    updatedAtEpoch = try c.decodeIfPresent(Double.self, forKey: .updatedAtEpoch)
      ?? HaiyinTime.parse(ts)?.timeIntervalSince1970
      ?? 0
    processStartEpoch = try c.decodeIfPresent(Double.self, forKey: .processStartEpoch)
  }

  public var updatedDate: Date {
    Date(timeIntervalSince1970: updatedAtEpoch)
  }

  public var effectiveState: SessionState {
    state ?? .working
  }
}

/// 工人 `Stop -> done` 延迟发布暂存记录（T100：默认 90 秒降噪窗口内若恢复 `working` 或向大脑发 `mention` 汇报则取消，满窗才落盘 `log.jsonl`）
public struct MQPendingDone: Codable, Hashable, Sendable {
  public var agentId: String
  public var agentName: String
  public var paneId: String?
  public var topic: String
  public var stoppedAtEpoch: Double
  public var dueAtEpoch: Double
  public var windowSeconds: Double
  public var eventInput: MQEventInput

  public init(
    agentId: String,
    agentName: String,
    paneId: String? = nil,
    topic: String = MQStore.defaultTopic,
    stoppedAtEpoch: Double,
    dueAtEpoch: Double,
    windowSeconds: Double,
    eventInput: MQEventInput
  ) {
    self.agentId = agentId
    self.agentName = agentName
    self.paneId = paneId
    self.topic = topic
    self.stoppedAtEpoch = stoppedAtEpoch
    self.dueAtEpoch = dueAtEpoch
    self.windowSeconds = max(0, windowSeconds)
    self.eventInput = eventInput
  }

  public var agentAliases: [String] {
    var out: [String] = []
    for item in [agentId, agentName] {
      let clean = item.trimmingCharacters(in: .whitespacesAndNewlines)
      if !clean.isEmpty && !out.contains(clean) {
        out.append(clean)
      }
    }
    return out
  }
}

/// `haiyin mq status` 返回的队列与消费者健康快照
public struct MQStatus: Codable, Hashable, Sendable {
  public struct ConsumerSummary: Codable, Hashable, Sendable {
    public var consumerId: String
    public var topic: String
    public var committedSeq: UInt64
    public var unreadCount: Int
    public var inflightCount: Int
    public var expiredInflightCount: Int
    public var deadLetterCount: Int

    public init(
      consumerId: String,
      topic: String,
      committedSeq: UInt64,
      unreadCount: Int,
      inflightCount: Int,
      expiredInflightCount: Int,
      deadLetterCount: Int
    ) {
      self.consumerId = consumerId
      self.topic = topic
      self.committedSeq = committedSeq
      self.unreadCount = unreadCount
      self.inflightCount = inflightCount
      self.expiredInflightCount = expiredInflightCount
      self.deadLetterCount = deadLetterCount
    }
  }

  public var topic: String
  public var totalEvents: Int
  public var latestSeq: UInt64
  public var consumers: [ConsumerSummary]

  public init(
    topic: String,
    totalEvents: Int,
    latestSeq: UInt64,
    consumers: [ConsumerSummary]
  ) {
    self.topic = topic
    self.totalEvents = totalEvents
    self.latestSeq = latestSeq
    self.consumers = consumers
  }
}
