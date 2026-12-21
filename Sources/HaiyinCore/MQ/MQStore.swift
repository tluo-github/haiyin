import CryptoKit
import Darwin
import Foundation

/// 海印通用本地文件 MQ 存储引擎（At-Least-Once，零第三方依赖）：
/// - Topic 日志只增不改：`topics/<topic>/log.jsonl`，独占 `flock(LOCK_EX)` + 单调 `seq` + 完整行写入 + `fsync` 落盘；
/// - 消费状态原子持久化：`consumers/<consumerId>.json`，独立消费者锁 + 写临时文件 + `fsync` + 原子 `rename`；
/// - 租约与显式 ack：领走只进 `inflight` 不推进 `committedSeq`，崩溃或超时自动重投；
/// - 幂等去重：近期窗口内同 `dedupeKey` 直接返回已有事件，绝不重复入队也不误吞新事件。
public final class MQStore: @unchecked Sendable {
  public static let defaultTopic = "event"
  public static let defaultLeaseSeconds = 180
  public static let defaultMaxPushRetries = 10
  public static let dedupeWindowSize = 1000
  /// 工人 `Stop -> done` 状态事件的默认降噪延迟（90 秒内回 `working` 或已向大脑发 `mention` 则不推）
  public static let defaultDoneDebounceSeconds: TimeInterval = 90

  /// 默认共享实例：动态读取 `HaiyinPaths.mqDir`，隔离自测改 `HAIYIN_BASE_DIR` 时自动生效。
  public static let shared = MQStore(baseDir: nil)

  private let explicitBaseDir: String?

  public var baseDir: String {
    explicitBaseDir ?? HaiyinPaths.mqDir
  }

  public init(baseDir: String? = nil) {
    self.explicitBaseDir = baseDir.map { HaiyinPaths.normalizePath($0) }
  }

  // MARK: - 路径规则

  public func topicDir(_ topic: String = MQStore.defaultTopic) -> String {
    baseDir + "/topics/" + safeTopicName(topic)
  }

  public func topicLogPath(_ topic: String = MQStore.defaultTopic) -> String {
    topicDir(topic) + "/log.jsonl"
  }

  public func topicLockPath(_ topic: String = MQStore.defaultTopic) -> String {
    topicDir(topic) + "/.publish.lock"
  }

  public var consumersDir: String {
    baseDir + "/consumers"
  }

  public var liveDir: String {
    baseDir + "/live"
  }

  public func liveRecordPath(memberId: String) -> String {
    liveDir + "/" + safeLiveKey(memberId) + ".json"
  }

  public var pendingDoneRootDir: String {
    baseDir + "/pending-done"
  }

  public func pendingDoneDir(_ topic: String = MQStore.defaultTopic) -> String {
    pendingDoneRootDir + "/" + safeTopicName(topic)
  }

  public func pendingDoneLockPath(_ topic: String = MQStore.defaultTopic) -> String {
    pendingDoneDir(topic) + "/.lock"
  }

  public func pendingDonePath(topic: String = MQStore.defaultTopic, agentId: String) -> String {
    pendingDoneDir(topic) + "/" + safeLiveKey(agentId) + ".json"
  }

  public func consumerStatePath(topic: String = MQStore.defaultTopic, consumerId: String) -> String {
    consumersDir + "/" + safeConsumerKey(topic: topic, consumerId: consumerId) + ".json"
  }

  public func consumerLockPath(topic: String = MQStore.defaultTopic, consumerId: String) -> String {
    consumersDir + "/" + safeConsumerKey(topic: topic, consumerId: consumerId) + ".lock"
  }

  private func safeTopicName(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let base = trimmed.isEmpty ? Self.defaultTopic : HaiyinPaths.sanitizeFileName(trimmed)
    return base.hasPrefix(".") ? "_" + base : base
  }

  /// 默认 `event` Topic 沿用简洁文件名 `<consumerId>.json`；其他 Topic 带 `<topic>__<consumerId>.json` 隔离。
  private func safeConsumerKey(topic: String, consumerId: String) -> String {
    let cleanTopic = safeTopicName(topic)
    let trimmed = consumerId.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawKey = cleanTopic == Self.defaultTopic ? trimmed : "\(cleanTopic)__\(trimmed)"
    if !rawKey.isEmpty,
       !rawKey.hasPrefix("."),
       rawKey.utf8.count <= 120,
       rawKey.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil {
      return rawKey
    }
    let prefix = HaiyinPaths.sanitizeFileName(rawKey).prefix(32)
    let hash = SHA256.hash(data: Data((cleanTopic + "|" + trimmed).utf8))
      .prefix(8)
      .map { String(format: "%02x", $0) }
      .joined()
    let safePrefix = prefix.hasPrefix(".") ? "_" + prefix : String(prefix)
    return safePrefix.isEmpty ? "c-\(hash)" : "\(safePrefix)-\(hash)"
  }

  private func safeLiveKey(_ memberId: String) -> String {
    let trimmed = memberId.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty,
       !trimmed.hasPrefix("."),
       trimmed.utf8.count <= 120,
       trimmed.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil {
      return trimmed
    }
    let prefix = HaiyinPaths.sanitizeFileName(trimmed).prefix(32)
    let hash = SHA256.hash(data: Data(trimmed.utf8))
      .prefix(8)
      .map { String(format: "%02x", $0) }
      .joined()
    let safePrefix = prefix.hasPrefix(".") ? "_" + prefix : String(prefix)
    return safePrefix.isEmpty ? "live-\(hash)" : "\(safePrefix)-\(hash)"
  }

  // MARK: - 1. 发布事件（flock + 递增 seq + dedupeKey 幂等 + fsync）

  @discardableResult
  public func publish(
    topic rawTopic: String = MQStore.defaultTopic,
    eventInput: MQEventInput
  ) throws -> MQEvent {
    let topic = safeTopicName(rawTopic)
    let lockPath = topicLockPath(topic)
    let logPath = topicLogPath(topic)

    let event: MQEvent = try Self.withExclusiveLock(lockPath: lockPath) {
      try HaiyinPaths.ensureDir(topicDir(topic))

      let existing = Self.readCompleteEvents(at: logPath)
      let dedupeKey = eventInput.dedupeKey?.trimmingCharacters(in: .whitespacesAndNewlines)
      if let key = dedupeKey, !key.isEmpty {
        let window = existing.suffix(Self.dedupeWindowSize)
        if let duplicate = window.last(where: { $0.dedupeKey == key }) {
          return duplicate
        }
      }

      let lastSeq = existing.last?.seq ?? 0
      let nextSeq = lastSeq + 1
      let event = MQEvent(
        seq: nextSeq,
        id: MQEvent.makeId(topic: topic, seq: nextSeq),
        topic: topic,
        ts: eventInput.ts ?? HaiyinTime.nowISO(),
        kind: eventInput.kind,
        priority: eventInput.priority,
        from: eventInput.from,
        to: eventInput.to,
        project: eventInput.project,
        room: eventInput.room,
        summary: eventInput.summary,
        file: eventInput.file,
        payload: eventInput.payload,
        dedupeKey: (dedupeKey?.isEmpty == false) ? dedupeKey : nil
      )

      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      var lineData = try encoder.encode(event)
      lineData.append(UInt8(ascii: "\n"))

      try Self.appendDurableLine(lineData, to: logPath)
      if topic == Self.defaultTopic, event.kind == .live,
         let liveRecord = Self.makeLiveRecord(from: event) {
        try saveLiveRecord(liveRecord)
      }
      return event
    }

    // 释放 topic 发布锁后再清理关联的待发 done 暂存，避免锁嵌套
    cancelPendingDoneIfTriggered(topic: topic, by: event)
    return event
  }

  // MARK: - 1c. 工人 done 90 秒降噪暂存与到期冲刷（T100）

  /// 暂存一条工人 `Stop -> done` 待发布事件；若停下前后 `debounceSeconds` 内已向大脑发过 `mention`，直接压制不暂存。
  /// 返回 `true` 表示已入暂存等待满窗发布；`false` 表示已被近期汇报压制。
  @discardableResult
  public func stagePendingDone(
    topic rawTopic: String = MQStore.defaultTopic,
    agentId: String,
    agentName: String,
    paneId: String? = nil,
    stoppedAt: Date = Date(),
    debounceSeconds: TimeInterval = MQStore.defaultDoneDebounceSeconds,
    eventInput: MQEventInput,
    members: [MemberRecord]? = nil
  ) throws -> Bool {
    let topic = safeTopicName(rawTopic)
    let cleanId = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanId.isEmpty else { return false }
    let cleanName = agentName.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectiveName = cleanName.isEmpty ? cleanId : cleanName
    let aliases = [cleanId, effectiveName]
    let window = max(0, debounceSeconds)

    if hasRecentBrainMention(
      topic: topic,
      fromAliases: aliases,
      around: stoppedAt,
      windowSeconds: window,
      members: members
    ) {
      _ = try? cancelPendingDone(topic: topic, agentAliases: aliases, paneId: paneId)
      return false
    }

    var input = eventInput
    if input.dedupeKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
      input.dedupeKey = "state-done:\(cleanId):\(Int64(stoppedAt.timeIntervalSince1970 * 1000))"
    }

    let pending = MQPendingDone(
      agentId: cleanId,
      agentName: effectiveName,
      paneId: paneId.flatMap { let t = $0.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t },
      topic: topic,
      stoppedAtEpoch: stoppedAt.timeIntervalSince1970,
      dueAtEpoch: stoppedAt.timeIntervalSince1970 + window,
      windowSeconds: window,
      eventInput: input
    )

    let dir = pendingDoneDir(topic)
    try HaiyinPaths.ensureDir(dir)
    try Self.withExclusiveLock(lockPath: pendingDoneLockPath(topic)) {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      let data = try encoder.encode(pending)
      try Self.atomicWriteFsync(data, to: pendingDonePath(topic: topic, agentId: cleanId))
    }
    return true
  }

  /// 取消指定成员（或同分屏）的待发 `done` 暂存；若传入 `mentionEpoch`，仅取消停下时间在 `windowSeconds` 内的条目。
  @discardableResult
  public func cancelPendingDone(
    topic rawTopic: String = MQStore.defaultTopic,
    agentAliases: [String],
    paneId: String? = nil,
    mentionEpoch: Double? = nil
  ) throws -> Int {
    let topic = safeTopicName(rawTopic)
    let dir = pendingDoneDir(topic)
    let fm = FileManager.default
    guard fm.fileExists(atPath: dir) else { return 0 }

    let wantAliases = Set(
      agentAliases
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        .filter { !$0.isEmpty }
    )
    let cleanPane = paneId?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !wantAliases.isEmpty || (cleanPane?.isEmpty == false) else { return 0 }

    return try Self.withExclusiveLock(lockPath: pendingDoneLockPath(topic)) {
      let files = ((try? fm.contentsOfDirectory(atPath: dir)) ?? [])
        .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
      guard !files.isEmpty else { return 0 }

      let decoder = JSONDecoder()
      var removed = 0
      for name in files {
        let full = dir + "/" + name
        guard let data = fm.contents(atPath: full),
              let entry = try? decoder.decode(MQPendingDone.self, from: data) else {
          continue
        }
        let entryAliases = Set(entry.agentAliases.map { $0.lowercased() })
        let aliasMatch = !wantAliases.isDisjoint(with: entryAliases)
        let paneMatch = (cleanPane?.isEmpty == false) && entry.paneId == cleanPane
        guard aliasMatch || paneMatch else { continue }
        if let mentionEpoch {
          guard abs(mentionEpoch - entry.stoppedAtEpoch) <= entry.windowSeconds else { continue }
        }
        try Self.removeFileIfExists(at: full)
        removed += 1
      }
      return removed
    }
  }

  /// 冲刷已到期的待发 `done` 暂存：满窗且前后窗内无给大脑的 `mention` 时真正发布进 `log.jsonl`。
  @discardableResult
  public func flushDuePendingDone(
    topic rawTopic: String = MQStore.defaultTopic,
    now: Date = Date(),
    members: [MemberRecord]? = nil
  ) throws -> [MQEvent] {
    let topic = safeTopicName(rawTopic)
    let dir = pendingDoneDir(topic)
    let fm = FileManager.default
    let quickFiles = ((try? fm.contentsOfDirectory(atPath: dir)) ?? [])
      .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
    guard !quickFiles.isEmpty else { return [] }

    return try Self.withExclusiveLock(lockPath: pendingDoneLockPath(topic)) {
      let files = ((try? fm.contentsOfDirectory(atPath: dir)) ?? [])
        .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
        .sorted()
      guard !files.isEmpty else { return [] }

      let decoder = JSONDecoder()
      let nowEpoch = now.timeIntervalSince1970
      var dueEntries: [(path: String, entry: MQPendingDone)] = []
      for name in files {
        let full = dir + "/" + name
        guard let data = fm.contents(atPath: full),
              let entry = try? decoder.decode(MQPendingDone.self, from: data) else {
          continue
        }
        if entry.dueAtEpoch <= nowEpoch {
          dueEntries.append((full, entry))
        }
      }
      guard !dueEntries.isEmpty else { return [] }

      dueEntries.sort { a, b in
        if a.entry.stoppedAtEpoch != b.entry.stoppedAtEpoch {
          return a.entry.stoppedAtEpoch < b.entry.stoppedAtEpoch
        }
        return a.entry.agentId < b.entry.agentId
      }

      let existingEvents = Self.readCompleteEvents(at: topicLogPath(topic))
      let memberList = members ?? MemberStore.load()
      var published: [MQEvent] = []

      for (path, entry) in dueEntries {
        let suppressed = Self.hasRecentBrainMention(
          in: existingEvents,
          fromAliases: entry.agentAliases,
          aroundEpoch: entry.stoppedAtEpoch,
          windowSeconds: entry.windowSeconds,
          members: memberList
        )
        if suppressed {
          try Self.removeFileIfExists(at: path)
          continue
        }
        let ev = try publish(topic: topic, eventInput: entry.eventInput)
        try Self.removeFileIfExists(at: path)
        published.append(ev)
      }
      return published
    }
  }

  /// 读取当前待发 `done` 列表（纯只读，供单测和 `MQWaiter` 查询）。
  public func loadPendingDone(topic rawTopic: String = MQStore.defaultTopic) -> [MQPendingDone] {
    let topic = safeTopicName(rawTopic)
    let dir = pendingDoneDir(topic)
    let fm = FileManager.default
    let files = ((try? fm.contentsOfDirectory(atPath: dir)) ?? [])
      .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
      .sorted()
    let decoder = JSONDecoder()
    var list: [MQPendingDone] = []
    for name in files {
      let full = dir + "/" + name
      guard let data = fm.contents(atPath: full),
            let entry = try? decoder.decode(MQPendingDone.self, from: data) else {
        continue
      }
      list.append(entry)
    }
    return list.sorted { $0.dueAtEpoch < $1.dueAtEpoch }
  }

  /// 返回最早一条待发 `done` 的到期时间（供 `MQWaiter` 精准定时唤醒，无则 nil）。
  public func nextPendingDoneDueDate(topic rawTopic: String = MQStore.defaultTopic) -> Date? {
    guard let earliest = loadPendingDone(topic: rawTopic).map(\.dueAtEpoch).min() else {
      return nil
    }
    return Date(timeIntervalSince1970: earliest)
  }

  /// 判断某成员在 `around ± windowSeconds` 窗口内是否已向大脑发过 `mention` 汇报。
  public func hasRecentBrainMention(
    topic rawTopic: String = MQStore.defaultTopic,
    fromAliases: [String],
    around: Date,
    windowSeconds: TimeInterval = MQStore.defaultDoneDebounceSeconds,
    members: [MemberRecord]? = nil
  ) -> Bool {
    let topic = safeTopicName(rawTopic)
    let events = Self.readCompleteEvents(at: topicLogPath(topic))
    return Self.hasRecentBrainMention(
      in: events,
      fromAliases: fromAliases,
      aroundEpoch: around.timeIntervalSince1970,
      windowSeconds: windowSeconds,
      members: members ?? MemberStore.load()
    )
  }

  private static func hasRecentBrainMention(
    in events: [MQEvent],
    fromAliases: [String],
    aroundEpoch: Double,
    windowSeconds: TimeInterval,
    members: [MemberRecord]
  ) -> Bool {
    guard windowSeconds >= 0 else { return false }
    let wantFrom = Set(
      fromAliases
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        .filter { !$0.isEmpty }
    )
    guard !wantFrom.isEmpty else { return false }

    let brainTargets = brainTargetSet(from: members)
    for ev in events.reversed() {
      guard ev.kind == .mention else { continue }
      let fromLow = ev.from.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard wantFrom.contains(fromLow) else { continue }
      guard isMentionToBrain(ev, brainTargets: brainTargets) else { continue }
      guard let evEpoch = HaiyinTime.parse(ev.ts)?.timeIntervalSince1970 else { continue }
      if abs(evEpoch - aroundEpoch) <= windowSeconds {
        return true
      }
    }
    return false
  }

  private static func brainTargetSet(from members: [MemberRecord]) -> Set<String> {
    let roles = RoleStore.list()
    var set: Set<String> = ["role:brain"]
    for r in roles where r.isBrain {
      set.insert("role:\(r.id)")
    }
    for m in members where RoleStore.isBrain(m.role, roles: roles) {
      let id = m.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let name = m.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if !id.isEmpty { set.insert(id) }
      if !name.isEmpty { set.insert(name) }
      set.insert("role:\(m.role.rawValue)")
    }
    return set
  }

  private static func isMentionToBrain(_ event: MQEvent, brainTargets: Set<String>) -> Bool {
    guard event.kind == .mention else { return false }
    return event.to.contains { raw in
      let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      return low == "role:brain" || low.hasPrefix("brain:") || brainTargets.contains(low)
    }
  }

  private func cancelPendingDoneIfTriggered(topic: String, by event: MQEvent) {
    let dir = pendingDoneDir(topic)
    guard FileManager.default.fileExists(atPath: dir) else { return }

    switch event.kind {
    case .state:
      let st = event.payload?["state"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard st != "done" else { return }
      let aliases = [event.from, event.payload?["agentId"], event.payload?["agentName"]].compactMap { $0 }
      _ = try? cancelPendingDone(topic: topic, agentAliases: aliases, paneId: event.payload?["paneId"])

    case .live:
      let st = event.payload?["state"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard st == nil || st == "working" else { return }
      let aliases = [event.from, event.payload?["memberId"]].compactMap { $0 }
      _ = try? cancelPendingDone(topic: topic, agentAliases: aliases, paneId: event.payload?["paneId"])

    case .mention:
      let members = MemberStore.load()
      let brainTargets = Self.brainTargetSet(from: members)
      guard Self.isMentionToBrain(event, brainTargets: brainTargets) else { return }
      var aliases = [event.from]
      let fromLow = event.from.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if let hit = members.first(where: { $0.id.lowercased() == fromLow || $0.name.lowercased() == fromLow }) {
        aliases.append(hit.id)
        aliases.append(hit.name)
      }
      let mentionEpoch = HaiyinTime.parse(event.ts)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
      _ = try? cancelPendingDone(topic: topic, agentAliases: aliases, mentionEpoch: mentionEpoch)

    case .ask, .system, .input:
      return
    }
  }

  // MARK: - 1b. 工人开工 live 报到快照（~/.haiyin/mq/live/<memberId>.json）

  /// 原子写入单条 `MQLiveRecord` 快照（临时文件 + `fsync` + 原子 `rename`）。
  public func saveLiveRecord(_ record: MQLiveRecord) throws {
    let cleanId = record.memberId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanId.isEmpty else { return }
    var copy = record
    copy.memberId = cleanId
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(copy)
    try Self.atomicWriteFsync(data, to: liveRecordPath(memberId: cleanId))
  }

  /// 读取 `~/.haiyin/mq/live/` 下全部有效报到快照（按 `updatedAtEpoch` 降序、`memberId` 升序排列）。
  public func loadLiveRecords() -> [MQLiveRecord] {
    let fm = FileManager.default
    let files = ((try? fm.contentsOfDirectory(atPath: liveDir)) ?? [])
      .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
      .sorted()
    let decoder = JSONDecoder()
    var records: [MQLiveRecord] = []
    for name in files {
      let full = liveDir + "/" + name
      guard let data = fm.contents(atPath: full),
            let rec = try? decoder.decode(MQLiveRecord.self, from: data),
            !rec.memberId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        continue
      }
      records.append(rec)
    }
    return records.sorted { a, b in
      if a.updatedAtEpoch != b.updatedAtEpoch {
        return a.updatedAtEpoch > b.updatedAtEpoch
      }
      return a.memberId < b.memberId
    }
  }

  /// 删除指定成员的 `live` 报到快照（文件不存在时静默返回）。
  public func clearLiveRecord(memberId: String) throws {
    let cleanId = memberId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanId.isEmpty else { return }
    let path = liveRecordPath(memberId: cleanId)
    guard FileManager.default.fileExists(atPath: path) else { return }
    try FileManager.default.removeItem(atPath: path)
  }

  private static func makeLiveRecord(from event: MQEvent) -> MQLiveRecord? {
    let payload = event.payload ?? [:]
    let rawMemberId = payload["memberId"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    let fallbackFrom = event.from.trimmingCharacters(in: .whitespacesAndNewlines)
    let memberId = (rawMemberId?.isEmpty == false) ? rawMemberId! : fallbackFrom
    guard !memberId.isEmpty else { return nil }

    let paneId = payload["paneId"].flatMap { s -> String? in
      let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
      return t.isEmpty ? nil : t
    }
    let tool = payload["tool"].flatMap { s -> String? in
      let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
      return t.isEmpty ? nil : t
    }
    let project = (event.project ?? payload["project"]).flatMap { s -> String? in
      let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
      return t.isEmpty ? nil : t
    }
    let detail: String? = {
      if let rawDetail = payload["detail"] {
        let t = rawDetail.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
      }
      if payload["source"] == "mq-live" {
        return nil
      }
      let t = event.summary.trimmingCharacters(in: .whitespacesAndNewlines)
      return t.isEmpty ? nil : t
    }()
    let state = payload["state"].flatMap { SessionState(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
    let updatedAtEpoch = payload["updatedAtEpoch"].flatMap(Double.init)
      ?? HaiyinTime.parse(event.ts)?.timeIntervalSince1970
      ?? Date().timeIntervalSince1970
    let processStartEpoch = payload["processStartEpoch"].flatMap(Double.init)

    return MQLiveRecord(
      memberId: memberId,
      paneId: paneId,
      tool: tool,
      project: project,
      detail: detail,
      state: state,
      ts: event.ts,
      updatedAtEpoch: updatedAtEpoch,
      processStartEpoch: processStartEpoch
    )
  }

  // MARK: - 2. 安全按行读取事件（自动忽略尾部半行）

  public func readEvents(
    topic rawTopic: String = MQStore.defaultTopic,
    afterSeq: UInt64 = 0
  ) -> [MQEvent] {
    let topic = safeTopicName(rawTopic)
    let all = Self.readCompleteEvents(at: topicLogPath(topic))
    if afterSeq == 0 { return all }
    return all.filter { $0.seq > afterSeq }
  }

  public func latestSeq(topic rawTopic: String = MQStore.defaultTopic) -> UInt64 {
    let topic = safeTopicName(rawTopic)
    return Self.readCompleteEvents(at: topicLogPath(topic)).last?.seq ?? 0
  }

  /// 读取完整 JSONL 行：仅解析到最后一个 `\n` 为止，未写完的尾部半行自动留待下次读取。
  private static func readCompleteEvents(at path: String) -> [MQEvent] {
    guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else {
      return []
    }
    guard let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else {
      return []
    }
    let decoder = JSONDecoder()
    var events: [MQEvent] = []
    for rawLine in data[..<lastNewline].split(separator: UInt8(ascii: "\n")) {
      guard !rawLine.isEmpty else { continue }
      if let event = try? decoder.decode(MQEvent.self, from: Data(rawLine)) {
        events.append(event)
      }
    }
    return events.sorted { $0.seq < $1.seq }
  }

  // MARK: - 3. 消费者状态读写（独立文件锁 + 临时文件 fsync + 原子 rename）

  public func loadConsumer(
    topic rawTopic: String = MQStore.defaultTopic,
    consumerId: String
  ) throws -> MQConsumerState {
    let topic = safeTopicName(rawTopic)
    return try Self.withExclusiveLock(lockPath: consumerLockPath(topic: topic, consumerId: consumerId)) {
      try loadConsumerUnlocked(topic: topic, consumerId: consumerId)
    }
  }

  public func saveConsumer(_ state: MQConsumerState) throws {
    let topic = safeTopicName(state.topic)
    try Self.withExclusiveLock(lockPath: consumerLockPath(topic: topic, consumerId: state.consumerId)) {
      try saveConsumerUnlocked(state, topic: topic)
    }
  }

  /// 删除指定消费组的状态文件（`.json`）与锁文件（`.lock`）；不存在时静默返回不报错。
  public func removeConsumer(
    topic rawTopic: String = MQStore.defaultTopic,
    consumerId: String
  ) throws {
    let cleanId = consumerId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanId.isEmpty else { return }
    let topic = safeTopicName(rawTopic)
    let statePath = consumerStatePath(topic: topic, consumerId: cleanId)
    let lockPath = consumerLockPath(topic: topic, consumerId: cleanId)
    let fm = FileManager.default
    guard fm.fileExists(atPath: statePath) || fm.fileExists(atPath: lockPath) else {
      return
    }
    try Self.withExclusiveLock(lockPath: lockPath) {
      try Self.removeFileIfExists(at: statePath)
      try Self.removeFileIfExists(at: lockPath)
    }
  }

  private static func removeFileIfExists(at path: String) throws {
    guard FileManager.default.fileExists(atPath: path) else { return }
    do {
      try FileManager.default.removeItem(atPath: path)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      return
    } catch let error as POSIXError where error.code == .ENOENT {
      return
    }
  }

  private func loadConsumerUnlocked(topic: String, consumerId: String) throws -> MQConsumerState {
    let path = consumerStatePath(topic: topic, consumerId: consumerId)
    guard FileManager.default.fileExists(atPath: path) else {
      return MQConsumerState(consumerId: consumerId, topic: topic)
    }
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    var decoded = try JSONDecoder().decode(MQConsumerState.self, from: data)
    decoded.consumerId = consumerId
    decoded.topic = topic
    return decoded
  }

  private func saveConsumerUnlocked(_ state: MQConsumerState, topic: String) throws {
    var copy = state
    copy.topic = topic
    copy.ackedSeqs = Array(Set(copy.ackedSeqs.filter { $0 > copy.committedSeq })).sorted()
    copy.skippedSeqs = Array(Set(copy.skippedSeqs.filter { $0 > copy.committedSeq })).sorted()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(copy)
    try Self.atomicWriteFsync(data, to: consumerStatePath(topic: topic, consumerId: copy.consumerId))
  }

  // MARK: - 4. 领取事件（租约回收 + 匹配过滤 + 安全跳过无关前缀）

  @discardableResult
  public func claim(
    topic rawTopic: String = MQStore.defaultTopic,
    consumerId: String,
    matchTargets: [String],
    kinds: Set<MQEventKind>? = nil,
    skipKinds: Set<MQEventKind> = [],
    excludeFrom: Set<String> = [],
    limit: Int = 20,
    leaseSeconds: Int = MQStore.defaultLeaseSeconds,
    now: Date = Date(),
    maxPushRetries: Int = MQStore.defaultMaxPushRetries
  ) throws -> [MQEvent] {
    let topic = safeTopicName(rawTopic)
    let clampedLimit = max(1, limit)
    let clampedLease = max(1, leaseSeconds)
    let lowerExcluded = Set(excludeFrom.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
    let normalizedTargets = matchTargets
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }

    // 领取前先冲刷已满 90 秒降噪窗口的待发 done 事件（无锁嵌套）
    _ = try? flushDuePendingDone(topic: topic, now: now)

    return try Self.withExclusiveLock(lockPath: consumerLockPath(topic: topic, consumerId: consumerId)) {
      var state = try loadConsumerUnlocked(topic: topic, consumerId: consumerId)
      let events = Self.readCompleteEvents(at: topicLogPath(topic)).filter { $0.seq > state.committedSeq }

      var ackedSet = Set(state.ackedSeqs)
      var skippedSet = Set(state.skippedSeqs)
      var deadSet = Set(state.deadLetters.map(\.seq))
      var reclaimedMeta: [UInt64: (deliveryCount: Int, pushFailureCount: Int)] = [:]
      var reclaimedEntries: [UInt64: MQInflightEntry] = [:]
      var dirty = false

      // Step 1: 回收已过期的 inflight 租约（自动推终端超限的移入 deadLetters；普通大脑重领不进死信）
      for (key, entry) in state.inflight {
        guard let seq = UInt64(key) else {
          state.inflight.removeValue(forKey: key)
          dirty = true
          continue
        }
        if seq <= state.committedSeq || ackedSet.contains(seq) || deadSet.contains(seq) {
          state.inflight.removeValue(forKey: key)
          dirty = true
          continue
        }
        if entry.isExpired(at: now) {
          state.inflight.removeValue(forKey: key)
          dirty = true
          if entry.pushFailureCount >= maxPushRetries {
            state.deadLetters.append(MQDeadLetter(
              seq: seq,
              movedAtEpoch: now.timeIntervalSince1970,
              deliveryCount: entry.deliveryCount,
              pushFailureCount: entry.pushFailureCount,
              reason: "自动推终端失败达到上限（\(entry.pushFailureCount) 次）"
            ))
            deadSet.insert(seq)
          } else {
            reclaimedMeta[seq] = (entry.deliveryCount, entry.pushFailureCount)
            reclaimedEntries[seq] = entry
          }
        }
      }

      // Step 2: 从 committedSeq + 1 起按序扫描事件
      var claimed: [MQEvent] = []
      var hasUnresolvedBefore = false

      for event in events {
        let seq = event.seq
        if ackedSet.contains(seq) || deadSet.contains(seq) {
          continue
        }
        if let active = state.inflightEntry(for: seq), !active.isExpired(at: now) {
          hasUnresolvedBefore = true
          continue
        }

        // skipKinds：这个消费者不负责的类型（如大脑 wait/watch 不管 input），按「目标不匹配」安全跳过，不卡提交进度
        let matchesTarget = event.matches(targets: matchTargets) && !skipKinds.contains(event.kind)
        let matchesKind = kinds.map { $0.contains(event.kind) } ?? true
        let isSelf = !lowerExcluded.isEmpty && lowerExcluded.contains(event.from.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())

        if !matchesTarget || !matchesKind || isSelf {
          // 目标不匹配或自发事件可安全跳过；若仅因 kinds 过滤暂未领取，则保留供后续全量消费。
          if !matchesTarget || isSelf {
            if !hasUnresolvedBefore && seq == state.committedSeq + 1 {
              state.committedSeq = seq
              dirty = true
            } else {
              if skippedSet.insert(seq).inserted {
                dirty = true
              }
            }
          } else {
            hasUnresolvedBefore = true
          }
          continue
        }

        if claimed.count < clampedLimit {
          let prev = reclaimedMeta[seq]
          let entry = MQInflightEntry(
            claimedAtEpoch: now.timeIntervalSince1970,
            leaseSeconds: clampedLease,
            deliveryCount: (prev?.deliveryCount ?? 0) + 1,
            pushFailureCount: prev?.pushFailureCount ?? 0
          )
          state.setInflight(entry, for: seq)
          claimed.append(event)
          hasUnresolvedBefore = true
          dirty = true
        } else {
          // 已达本次领取上限，停止扫描后续事件，绝不提前跳过未检查的事件
          break
        }
      }

      // Step 2b: 过期租约本次没被重新领取（kinds / 目标过滤或已达上限）：原样放回，保留推终端失败计数，
      // 免得按类型分开领取（如 input 与 mention）时互相清零对方的失败次数。
      let claimedSeqs = Set(claimed.map(\.seq))
      for (seq, entry) in reclaimedEntries where !claimedSeqs.contains(seq) {
        state.setInflight(entry, for: seq)
      }

      // Step 3: 压缩推进连续已确认/无关/死信的前缀
      let beforeCommit = state.committedSeq
      Self.compressCommittedSeq(&state, ackedSet: &ackedSet, skippedSet: &skippedSet, deadSet: deadSet)
      if state.committedSeq != beforeCommit {
        dirty = true
      }

      if !normalizedTargets.isEmpty,
         (dirty || !claimed.isEmpty || !state.inflight.isEmpty),
         state.matchTargets != normalizedTargets {
        state.matchTargets = normalizedTargets
        dirty = true
      }

      if dirty {
        state.ackedSeqs = Array(ackedSet).sorted()
        state.skippedSeqs = Array(skippedSet).sorted()
        state.updatedAtEpoch = now.timeIntervalSince1970
        try saveConsumerUnlocked(state, topic: topic)
      }

      return claimed
    }
  }

  // MARK: - 5. 显式确认（支持乱序 ack、--all-inflight、连续 committedSeq 压缩与群消息已读同步）

  @discardableResult
  public func ack(
    topic rawTopic: String = MQStore.defaultTopic,
    consumerId: String,
    seqs: [UInt64] = [],
    allInflight: Bool = false,
    matchTargets: [String]? = nil,
    now: Date = Date()
  ) throws -> (acked: [UInt64], state: MQConsumerState) {
    let topic = safeTopicName(rawTopic)
    let (actuallyAcked, updatedState, savedTargets): ([UInt64], MQConsumerState, [String]?) = try Self.withExclusiveLock(
      lockPath: consumerLockPath(topic: topic, consumerId: consumerId)
    ) {
      var state = try loadConsumerUnlocked(topic: topic, consumerId: consumerId)
      var ackedSet = Set(state.ackedSeqs)
      var skippedSet = Set(state.skippedSeqs)
      let deadSet = Set(state.deadLetters.map(\.seq))

      var targetSeqs = Set(seqs)
      if allInflight {
        for key in state.inflight.keys {
          if let seq = UInt64(key) {
            targetSeqs.insert(seq)
          }
        }
      }

      var ackedList: [UInt64] = []
      for seq in targetSeqs.sorted() {
        let wasInflight = state.inflight.removeValue(forKey: String(seq)) != nil
        if seq > state.committedSeq {
          if ackedSet.insert(seq).inserted || wasInflight {
            ackedList.append(seq)
          }
          skippedSet.remove(seq)
        } else if wasInflight {
          ackedList.append(seq)
        }
      }

      Self.compressCommittedSeq(&state, ackedSet: &ackedSet, skippedSet: &skippedSet, deadSet: deadSet)

      state.ackedSeqs = Array(ackedSet).sorted()
      state.skippedSeqs = Array(skippedSet).sorted()
      state.updatedAtEpoch = now.timeIntervalSince1970
      try saveConsumerUnlocked(state, topic: topic)
      return (ackedList, state, state.matchTargets)
    }

    // 释放消费者锁后再同步 mention 对应群消息的已读回执（不嵌套锁，只标该消费者对应成员）
    if !actuallyAcked.isEmpty {
      let explicitTargets = matchTargets?
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      let persistedTargets = savedTargets?
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      let effectiveTargets: [String]
      if let explicitTargets, !explicitTargets.isEmpty {
        effectiveTargets = explicitTargets
      } else if let persistedTargets, !persistedTargets.isEmpty {
        effectiveTargets = persistedTargets
      } else {
        effectiveTargets = [consumerId]
      }
      syncMentionReadReceipts(
        topic: topic,
        ackedSeqs: actuallyAcked,
        targets: effectiveTargets
      )
    }

    return (actuallyAcked, updatedState)
  }

  /// 将本次 ack 的 `mention` 事件同步回群消息已读回执（仅标记该消费者对应的成员，其他成员不动）。
  private func syncMentionReadReceipts(
    topic: String,
    ackedSeqs: [UInt64],
    targets: [String]
  ) {
    let ackedSet = Set(ackedSeqs)
    let mentionEvents = Self.readCompleteEvents(at: topicLogPath(topic))
      .filter { ackedSet.contains($0.seq) && $0.kind == .mention }
    guard !mentionEvents.isEmpty else { return }

    let members = MemberStore.load()
    for event in mentionEvents {
      guard let ref = Self.resolveChatMessageRef(for: event) else { continue }
      let chatPath = ChatStore.jsonlPath(room: ref.room, kind: ref.kind)
      guard FileManager.default.fileExists(atPath: chatPath) else { continue }
      let message = ChatStore.readMessages(room: ref.room, kind: ref.kind)
        .first(where: { $0.seq == ref.seq })
      let readers = Self.resolveReadReceiptMembers(
        targets: targets,
        event: event,
        message: message,
        members: members
      )
      guard !readers.isEmpty else { continue }
      try? ChatStore.markMessageRead(room: ref.room, kind: ref.kind, seq: ref.seq, readers: readers)
    }
  }

  /// 从 `mention` 事件已有字段（`room`、`payload["seq"]`、`dedupeKey`、`file`）定位群聊消息。
  private static func resolveChatMessageRef(for event: MQEvent) -> (room: String, kind: ChatKind, seq: Int)? {
    func nonEmpty(_ s: String?) -> String? {
      guard let s else { return nil }
      let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
      return t.isEmpty ? nil : t
    }

    let kind = nonEmpty(event.payload?["kind"]).flatMap { ChatKind(rawValue: $0.lowercased()) } ?? .group
    var room = nonEmpty(event.room) ?? nonEmpty(event.payload?["room"])
    var seq = nonEmpty(event.payload?["seq"]).flatMap(Int.init)
      ?? nonEmpty(event.payload?["chatSeq"]).flatMap(Int.init)

    if (room == nil || seq == nil),
       let dedupe = nonEmpty(event.dedupeKey),
       dedupe.hasPrefix("chat:") {
      let rest = dedupe.dropFirst("chat:".count)
      if let sep = rest.lastIndex(of: ":") {
        let parsedRoom = String(rest[..<sep]).trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedSeq = Int(rest[rest.index(after: sep)...].trimmingCharacters(in: .whitespacesAndNewlines))
        if room == nil, !parsedRoom.isEmpty { room = parsedRoom }
        if seq == nil, let parsedSeq { seq = parsedSeq }
      }
    }

    if seq == nil, let file = nonEmpty(event.file) {
      let stem = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
      if let parsed = Int(stem), parsed > 0 {
        seq = parsed
      }
    }

    guard let finalRoom = room, let finalSeq = seq, finalSeq > 0 else { return nil }
    return (finalRoom, kind, finalSeq)
  }

  /// 将消费者的 `--for` 目标解析为本次应标已读的成员标识列表（含 ID 与显示名别名）。
  /// 规则：
  /// - 含具体成员 ID/显示名且该成员命中本条消息收件人（`inbox` / `mentions` / `to`）时，只标具体成员，不误标其他大脑；
  /// - 若具体成员未命中（例如换大脑后新大脑经 `role:brain` 代收旧大脑消息）或仅订阅了角色（`role:brain` / `brain:<project>`），
  ///   按角色映射到的成员标已读；
  /// - 纯通配符 `*` 不主动标任何成员已读。
  private static func resolveReadReceiptMembers(
    targets: [String],
    event: MQEvent,
    message: ChatMessage?,
    members: [MemberRecord]
  ) -> [String] {
    var explicitReaders: [String] = []
    var explicitLower = Set<String>()
    var roleReaders: [String] = []
    var roleLower = Set<String>()

    func appendUnique(_ value: String, to list: inout [String], seen: inout Set<String>) {
      let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty else { return }
      let low = clean.lowercased()
      if seen.insert(low).inserted {
        list.append(clean)
      }
    }

    func appendMember(_ m: MemberRecord, to list: inout [String], seen: inout Set<String>) {
      appendUnique(m.id, to: &list, seen: &seen)
      appendUnique(m.name, to: &list, seen: &seen)
    }

    let roles = RoleStore.list()

    for raw in targets {
      let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty, clean != "*" else { continue }
      let low = clean.lowercased()

      if low.hasPrefix("role:") {
        let roleId = String(clean.dropFirst("role:".count)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if roleId == "brain" {
          for m in members where RoleStore.isBrain(m.role, roles: roles) {
            appendMember(m, to: &roleReaders, seen: &roleLower)
          }
        } else if !roleId.isEmpty {
          for m in members where m.role.rawValue == roleId {
            appendMember(m, to: &roleReaders, seen: &roleLower)
          }
        }
        continue
      }
      if low.hasPrefix("brain:") {
        let proj = String(clean.dropFirst("brain:".count)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !proj.isEmpty {
          for m in members where RoleStore.isBrain(m.role, roles: roles) && m.project?.lowercased() == proj {
            appendMember(m, to: &roleReaders, seen: &roleLower)
          }
        }
        continue
      }

      if let hit = members.first(where: { $0.id.lowercased() == low || $0.name.lowercased() == low }) {
        appendMember(hit, to: &explicitReaders, seen: &explicitLower)
      } else if low == "brain" {
        // 未经 claim 直接 `mq ack --consumer brain` 且无名为 brain 的具体成员时，视作 role:brain
        for m in members where RoleStore.isBrain(m.role, roles: roles) {
          appendMember(m, to: &roleReaders, seen: &roleLower)
        }
      } else {
        appendUnique(clean, to: &explicitReaders, seen: &explicitLower)
      }
    }

    guard !explicitReaders.isEmpty else {
      return roleReaders
    }

    var msgRecipients = Set<String>()
    if let msg = message {
      for r in (msg.inbox ?? []) + (msg.mentions ?? []) + msg.to {
        let low = r.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !low.isEmpty { msgRecipients.insert(low) }
      }
    } else {
      let rawMentions = event.payload?["mentions"]?.split(separator: ",").map(String.init) ?? []
      for r in rawMentions + event.to {
        let low = r.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !low.isEmpty && !low.hasPrefix("role:") && !low.hasPrefix("brain:") {
          msgRecipients.insert(low)
        }
      }
    }

    if !explicitLower.isDisjoint(with: msgRecipients) || roleReaders.isEmpty {
      return explicitReaders
    }

    // 换大脑场景：具体成员不在原收件人中，通过 role:brain / brain:<project> 代收
    var merged = explicitReaders
    var seen = explicitLower
    for r in roleReaders {
      appendUnique(r, to: &merged, seen: &seen)
    }
    return merged
  }

  /// 仅用于自动推终端失败计次：失败达到 `maxRetries` 时移入 `deadLetters`；未达上限时立即释放租约以便下次重试。
  @discardableResult
  public func recordPushFailure(
    topic rawTopic: String = MQStore.defaultTopic,
    consumerId: String,
    seq: UInt64,
    reason: String,
    maxRetries: Int = MQStore.defaultMaxPushRetries,
    now: Date = Date()
  ) throws -> Bool {
    let topic = safeTopicName(rawTopic)
    return try Self.withExclusiveLock(lockPath: consumerLockPath(topic: topic, consumerId: consumerId)) {
      var state = try loadConsumerUnlocked(topic: topic, consumerId: consumerId)
      var ackedSet = Set(state.ackedSeqs)
      var skippedSet = Set(state.skippedSeqs)
      var deadSet = Set(state.deadLetters.map(\.seq))

      guard seq > state.committedSeq, !ackedSet.contains(seq), !deadSet.contains(seq) else {
        return false
      }

      let current = state.inflightEntry(for: seq) ?? MQInflightEntry(
        claimedAtEpoch: now.timeIntervalSince1970,
        leaseSeconds: Self.defaultLeaseSeconds,
        deliveryCount: 1,
        pushFailureCount: 0
      )
      let nextFailures = current.pushFailureCount + 1
      var movedToDeadLetter = false
      if nextFailures >= max(1, maxRetries) {
        state.setInflight(nil, for: seq)
        state.deadLetters.append(MQDeadLetter(
          seq: seq,
          movedAtEpoch: now.timeIntervalSince1970,
          deliveryCount: current.deliveryCount,
          pushFailureCount: nextFailures,
          reason: reason
        ))
        deadSet.insert(seq)
        movedToDeadLetter = true
      } else {
        // 保留失败计数，并把租约设为已到期（claimedAtEpoch 回调到过期），方便下次空闲时立即重试
        var updated = current
        updated.pushFailureCount = nextFailures
        updated.claimedAtEpoch = now.timeIntervalSince1970 - Double(updated.leaseSeconds)
        state.setInflight(updated, for: seq)
      }

      Self.compressCommittedSeq(&state, ackedSet: &ackedSet, skippedSet: &skippedSet, deadSet: deadSet)
      state.ackedSeqs = Array(ackedSet).sorted()
      state.skippedSeqs = Array(skippedSet).sorted()
      state.updatedAtEpoch = now.timeIntervalSince1970
      try saveConsumerUnlocked(state, topic: topic)
      return movedToDeadLetter
    }
  }

  /// 清空指定消费者（或该 topic 下全部消费者）的死信记录；写盘走临时文件 + `fsync` + 原子 `rename`。
  /// 返回本次清空的死信总条数。
  @discardableResult
  public func clearDeadLetters(
    topic rawTopic: String = MQStore.defaultTopic,
    consumerId: String? = nil,
    now: Date = Date()
  ) throws -> Int {
    let topic = safeTopicName(rawTopic)
    let targetIds: [String]
    if let cid = consumerId?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty {
      targetIds = [cid]
    } else {
      let fm = FileManager.default
      let files = ((try? fm.contentsOfDirectory(atPath: consumersDir)) ?? [])
        .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
        .sorted()
      let decoder = JSONDecoder()
      var ids: [String] = []
      for name in files {
        let full = consumersDir + "/" + name
        guard let data = fm.contents(atPath: full),
              let st = try? decoder.decode(MQConsumerState.self, from: data),
              safeTopicName(st.topic) == topic,
              !st.consumerId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          continue
        }
        ids.append(st.consumerId)
      }
      targetIds = ids
    }

    var clearedTotal = 0
    for cid in targetIds {
      let cleared = try Self.withExclusiveLock(lockPath: consumerLockPath(topic: topic, consumerId: cid)) {
        let path = consumerStatePath(topic: topic, consumerId: cid)
        guard FileManager.default.fileExists(atPath: path) else { return 0 }
        var state = try loadConsumerUnlocked(topic: topic, consumerId: cid)
        guard !state.deadLetters.isEmpty else { return 0 }
        let count = state.deadLetters.count
        state.deadLetters.removeAll()
        state.updatedAtEpoch = now.timeIntervalSince1970
        try saveConsumerUnlocked(state, topic: topic)
        return count
      }
      clearedTotal += cleared
    }
    return clearedTotal
  }

  /// 仅当显式传 `--from-now` 时调用：跳过当前积压，将 `committedSeq` 对齐到最新 `seq`。
  @discardableResult
  public func seekToLatest(
    topic rawTopic: String = MQStore.defaultTopic,
    consumerId: String,
    now: Date = Date()
  ) throws -> MQConsumerState {
    let topic = safeTopicName(rawTopic)
    return try Self.withExclusiveLock(lockPath: consumerLockPath(topic: topic, consumerId: consumerId)) {
      var state = try loadConsumerUnlocked(topic: topic, consumerId: consumerId)
      let latest = Self.readCompleteEvents(at: topicLogPath(topic)).last?.seq ?? 0
      if latest > state.committedSeq {
        state.committedSeq = latest
        state.ackedSeqs.removeAll { $0 <= latest }
        state.skippedSeqs.removeAll { $0 <= latest }
        for key in Array(state.inflight.keys) {
          if let seq = UInt64(key), seq <= latest {
            state.inflight.removeValue(forKey: key)
          }
        }
      }
      state.updatedAtEpoch = now.timeIntervalSince1970
      try saveConsumerUnlocked(state, topic: topic)
      return state
    }
  }

  /// 查看某消费者当前最早的 inflight 租约过期时间（供 `MQWaiter` 精准安排下次唤醒）
  public func nextLeaseExpiry(
    topic rawTopic: String = MQStore.defaultTopic,
    consumerId: String
  ) -> Date? {
    let topic = safeTopicName(rawTopic)
    guard let state = try? loadConsumer(topic: topic, consumerId: consumerId),
          !state.inflight.isEmpty else {
      return nil
    }
    let minEpoch = state.inflight.values.map(\.expiresAtEpoch).min()
    return minEpoch.map { Date(timeIntervalSince1970: $0) }
  }

  // MARK: - 6. 状态统计（status）

  public func status(
    topic rawTopic: String = MQStore.defaultTopic,
    consumerId: String? = nil,
    now: Date = Date()
  ) -> MQStatus {
    let topic = safeTopicName(rawTopic)
    let events = Self.readCompleteEvents(at: topicLogPath(topic))
    let latest = events.last?.seq ?? 0

    var states: [MQConsumerState] = []
    if let cid = consumerId?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty {
      if let state = try? loadConsumer(topic: topic, consumerId: cid) {
        states.append(state)
      }
    } else {
      let fm = FileManager.default
      let files = ((try? fm.contentsOfDirectory(atPath: consumersDir)) ?? [])
        .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
        .sorted()
      let decoder = JSONDecoder()
      for name in files {
        let full = consumersDir + "/" + name
        guard let data = fm.contents(atPath: full),
              let state = try? decoder.decode(MQConsumerState.self, from: data),
              safeTopicName(state.topic) == topic else { continue }
        states.append(state)
      }
    }

    let summaries = states.map { state -> MQStatus.ConsumerSummary in
      let ackedSet = Set(state.ackedSeqs)
      let skippedSet = Set(state.skippedSeqs)
      let deadSet = Set(state.deadLetters.map(\.seq))
      var activeInflight = Set<UInt64>()
      var expiredCount = 0
      for (key, entry) in state.inflight {
        guard let seq = UInt64(key), seq > state.committedSeq,
              !ackedSet.contains(seq), !deadSet.contains(seq) else { continue }
        if entry.isExpired(at: now) {
          expiredCount += 1
        } else {
          activeInflight.insert(seq)
        }
      }
      let unread = events.reduce(0) { acc, ev in
        guard ev.seq > state.committedSeq else { return acc }
        if ackedSet.contains(ev.seq) || skippedSet.contains(ev.seq) || deadSet.contains(ev.seq) || activeInflight.contains(ev.seq) {
          return acc
        }
        return acc + 1
      }
      return MQStatus.ConsumerSummary(
        consumerId: state.consumerId,
        topic: topic,
        committedSeq: state.committedSeq,
        unreadCount: unread,
        inflightCount: state.inflight.count,
        expiredInflightCount: expiredCount,
        deadLetterCount: state.deadLetters.count
      )
    }.sorted { $0.consumerId < $1.consumerId }

    return MQStatus(
      topic: topic,
      totalEvents: events.count,
      latestSeq: latest,
      consumers: summaries
    )
  }

  // MARK: - 连续 committedSeq 压缩

  private static func compressCommittedSeq(
    _ state: inout MQConsumerState,
    ackedSet: inout Set<UInt64>,
    skippedSet: inout Set<UInt64>,
    deadSet: Set<UInt64>
  ) {
    while true {
      let next = state.committedSeq + 1
      if ackedSet.contains(next) || skippedSet.contains(next) || deadSet.contains(next) {
        state.committedSeq = next
        ackedSet.remove(next)
        skippedSet.remove(next)
        state.inflight.removeValue(forKey: String(next))
      } else {
        break
      }
    }
    // 清理已经落在 committedSeq 之前的历史集合元素
    ackedSet = ackedSet.filter { $0 > state.committedSeq }
    skippedSet = skippedSet.filter { $0 > state.committedSeq }
  }

  // MARK: - 底层 POSIX 锁、fsync 追加与原子替换

  private static let mutexMapLock = NSLock()
  nonisolated(unsafe) private static var pathMutexes: [String: NSLock] = [:]

  private static func inProcessLock(for path: String) -> NSLock {
    mutexMapLock.lock()
    defer { mutexMapLock.unlock() }
    if let existing = pathMutexes[path] {
      return existing
    }
    let lock = NSLock()
    pathMutexes[path] = lock
    return lock
  }

  /// 同进程内先拿每路径 NSLock（避免高并发线程打满 fd），跨进程再拿 POSIX `flock(LOCK_EX)`。
  private static func withExclusiveLock<T>(lockPath: String, _ body: () throws -> T) throws -> T {
    let dir = URL(fileURLWithPath: lockPath).deletingLastPathComponent().path
    try HaiyinPaths.ensureDir(dir)

    let threadLock = inProcessLock(for: lockPath)
    threadLock.lock()
    defer { threadLock.unlock() }

    let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    defer {
      flock(fd, LOCK_UN)
      close(fd)
    }
    while flock(fd, LOCK_EX) != 0 {
      if errno != EINTR {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }
    return try body()
  }

  /// 完整行追加 + `fsync` 落盘；若文件末尾意外缺换行符（极端掉电半行），先补 `\n` 再写新行，绝不污染新事件。
  private static func appendDurableLine(_ lineData: Data, to path: String) throws {
    let dir = URL(fileURLWithPath: path).deletingLastPathComponent().path
    try HaiyinPaths.ensureDir(dir)

    let fd = open(path, O_CREAT | O_RDWR | O_APPEND | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    defer { close(fd) }

    var st = stat()
    if fstat(fd, &st) == 0, st.st_size > 0 {
      var lastByte: UInt8 = 0
      if pread(fd, &lastByte, 1, st.st_size - 1) == 1, lastByte != UInt8(ascii: "\n") {
        try writeAll(fd: fd, data: Data([UInt8(ascii: "\n")]))
      }
    }

    try writeAll(fd: fd, data: lineData)
    try fsyncFile(fd)
  }

  /// 写临时文件 + `fsync` + 原子 `rename` + 目录 `fsync`，断电/崩溃绝不留下半份 JSON。
  public static func atomicWriteFsync(_ data: Data, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    let dir = url.deletingLastPathComponent().path
    let fileName = url.lastPathComponent
    try HaiyinPaths.ensureDir(dir)

    let tmpPath = dir + "/.\(fileName).tmp-\(getpid())-\(UUID().uuidString)"
    let fd = open(tmpPath, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    var renamed = false
    defer {
      if !renamed {
        unlink(tmpPath)
      }
    }
    do {
      try writeAll(fd: fd, data: data)
      try fsyncFile(fd)
      close(fd)
    } catch {
      close(fd)
      throw error
    }

    guard rename(tmpPath, path) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    renamed = true

    // 同步父目录项，保证 rename 元数据落盘
    let dirFd = open(dir, O_RDONLY | O_CLOEXEC)
    if dirFd >= 0 {
      _ = fsync(dirFd)
      close(dirFd)
    }
  }

  private static func writeAll(fd: Int32, data: Data) throws {
    try data.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return }
      var written = 0
      let total = rawBuf.count
      while written < total {
        let n = Darwin.write(fd, base.advanced(by: written), total - written)
        if n > 0 {
          written += n
        } else if n < 0 && errno == EINTR {
          continue
        } else {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
      }
    }
  }

  private static func fsyncFile(_ fd: Int32) throws {
    while fsync(fd) != 0 {
      if errno == EINTR { continue }
      if errno == EINVAL || errno == ENOTSUP { return }
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
  }
}
