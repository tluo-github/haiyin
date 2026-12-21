import AppKit
import Foundation
import HaiyinCore
import SwiftUI

// MARK: - 数据模型与纯快照构建（可单元测试，零 AppKit 耦合）

/// 成员信息提示（用于把 `live` 报到与消费者 ID 映射为中文显示名、项目与工具角标）
struct MQMemberHint: Hashable, Sendable {
  var id: String
  var displayName: String
  var project: String?
  var tool: String?
  var isOnline: Bool

  init(
    id: String,
    displayName: String,
    project: String? = nil,
    tool: String? = nil,
    isOnline: Bool = false
  ) {
    self.id = id
    self.displayName = displayName
    self.project = project
    self.tool = tool
    self.isOnline = isOnline
  }
}

/// 单个 Topic 的只读汇总
struct MQTopicSummary: Identifiable, Hashable, Sendable {
  var id: String { name }
  var name: String
  var totalEvents: Int
  var latestSeq: UInt64
  var lastWriteDate: Date?
  var directoryPath: String
  var logPath: String
}

/// 整理后的在线 `live` 报到条目
struct MQLiveItem: Identifiable, Hashable, Sendable {
  var id: String { memberId }
  var memberId: String
  var displayName: String
  var project: String?
  var tool: String?
  var detail: String?
  var state: SessionState
  var updatedDate: Date
  var paneId: String?
  var isOnlineProcess: Bool
}

/// 整理后的消费者进度行
struct MQConsumerRow: Identifiable, Hashable, Sendable {
  var id: String { "\(topic)|\(consumerId)" }
  var consumerId: String
  var displayName: String
  var topic: String
  var committedSeq: UInt64
  var unreadCount: Int
  var inflightCount: Int
  var expiredInflightCount: Int
  var deadLetterCount: Int
  var deadLetters: [MQDeadLetter]
  var updatedAtEpoch: Double
}

/// 事件流 `kind` 筛选枚举
enum MQEventFilterKind: String, CaseIterable, Identifiable, Sendable {
  case all
  case mention
  case state
  case ask
  case live
  case system
  case input

  var id: String { rawValue }

  var title: String {
    switch self {
    case .all: "全部"
    case .mention: "@提及 mention"
    case .state: "状态 state"
    case .ask: "拍板 ask"
    case .live: "报到 live"
    case .system: "系统 system"
    case .input: "直发 input"
    }
  }

  var mqKind: MQEventKind? {
    switch self {
    case .all: nil
    case .mention: .mention
    case .state: .state
    case .ask: .ask
    case .live: .live
    case .system: .system
    case .input: .input
    }
  }
}

/// 消息队列积压清理计划（纯计算结果，供 UI 确认框、单测验证与后台执行复用）
struct MQBacklogCleanupPlan: Equatable, Sendable {
  var remove: [MQConsumerRow] = []
  var seekToLatest: [MQConsumerRow] = []
  var skip: [MQConsumerRow] = []

  /// 可清理的未读消息总数（仅计入待删除与待推进消费组的未读数，不含在线非大脑成员）
  var cleanableUnreadCount: Int {
    remove.reduce(0) { $0 + $1.unreadCount }
      + seekToLatest.reduce(0) { $0 + $1.unreadCount }
  }
}

/// MQ 监控页的完整只读快照（后台线程构建、主线程无闪烁差量更新）
struct MQMonitorSnapshot: Equatable, Sendable {
  var baseDir: String
  var topics: [MQTopicSummary]
  var selectedTopic: String
  var liveItems: [MQLiveItem]
  var consumers: [MQConsumerRow]
  /// 当前 Topic 的积压清理计划（与快照同步在后台计算，避免视图层读盘）
  var backlogPlan: MQBacklogCleanupPlan
  /// 倒序排列的最近事件（最新在最前，默认最多 100 条）
  var recentEvents: [MQEvent]
  var capturedAt: Date

  static let empty = MQMonitorSnapshot(
    baseDir: MQStore.shared.baseDir,
    topics: [],
    selectedTopic: MQStore.defaultTopic,
    liveItems: [],
    consumers: [],
    backlogPlan: MQBacklogCleanupPlan(),
    recentEvents: [],
    capturedAt: .distantPast
  )

  var currentTopicSummary: MQTopicSummary? {
    topics.first(where: { $0.name == selectedTopic }) ?? topics.first
  }

  var totalDeadLetters: Int {
    consumers.reduce(0) { $0 + $1.deadLetterCount }
  }

  var totalUnread: Int {
    consumers.reduce(0) { $0 + $1.unreadCount }
  }

  var totalInflight: Int {
    consumers.reduce(0) { $0 + $1.inflightCount }
  }

  /// 比较除 `capturedAt` 外的所有业务字段，供后台轮询判定是否需要刷新 UI
  func hasSameData(as other: MQMonitorSnapshot) -> Bool {
    baseDir == other.baseDir
      && topics == other.topics
      && selectedTopic == other.selectedTopic
      && liveItems == other.liveItems
      && consumers == other.consumers
      && backlogPlan == other.backlogPlan
      && recentEvents == other.recentEvents
  }

  func count(for filter: MQEventFilterKind) -> Int {
    MQEventStream(recentEvents: recentEvents).count(for: filter)
  }

  func filteredEvents(kind: MQEventFilterKind, query: String) -> [MQEvent] {
    MQEventStream(recentEvents: recentEvents).filteredEvents(kind: kind, query: query)
  }

  /// 扫描指定 `MQStore` 构建完整快照（纯读盘，不产生写操作）
  static func load(
    store: MQStore = .shared,
    preferredTopic: String? = nil,
    memberHints: [String: MQMemberHint] = [:],
    members: [MemberRecord] = [],
    eventLimit: Int = 100,
    now: Date = Date()
  ) -> MQMonitorSnapshot {
    let topicNames = MQEventStream.topicNames(in: store)
    let chosenTopic: String
    if let pref = preferredTopic?.trimmingCharacters(in: .whitespacesAndNewlines),
       !pref.isEmpty,
       topicNames.contains(pref) {
      chosenTopic = pref
    } else if topicNames.contains(MQStore.defaultTopic) {
      chosenTopic = MQStore.defaultTopic
    } else {
      chosenTopic = topicNames[0]
    }

    var eventsByTopic: [String: [MQEvent]] = [:]
    var summaries: [MQTopicSummary] = []
    summaries.reserveCapacity(topicNames.count)

    for name in topicNames {
      let events = store.readEvents(topic: name)
      eventsByTopic[name] = events
      let logPath = store.topicLogPath(name)
      let dirPath = store.topicDir(name)
      let fileModDate = HaiyinPaths.modifiedDate(of: logPath)
      let lastEventDate = events.last.flatMap { HaiyinTime.parse($0.ts) }
      let lastWriteDate = fileModDate ?? lastEventDate

      summaries.append(MQTopicSummary(
        name: name,
        totalEvents: events.count,
        latestSeq: events.last?.seq ?? 0,
        lastWriteDate: lastWriteDate,
        directoryPath: dirPath,
        logPath: logPath
      ))
    }

    // 整理 live 报到列表
    let normalizedHints = Dictionary(
      uniqueKeysWithValues: memberHints.map { ($0.key.lowercased(), $0.value) }
    )
    let liveRecords = store.loadLiveRecords()
    let liveItems: [MQLiveItem] = liveRecords.map { rec in
      let hint = normalizedHints[rec.memberId.lowercased()]
      let cleanDisplay = hint?.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
      let displayName = (cleanDisplay?.isEmpty == false) ? cleanDisplay! : rec.memberId
      let project = nonEmpty(rec.project) ?? nonEmpty(hint?.project)
      let tool = nonEmpty(rec.tool) ?? nonEmpty(hint?.tool)
      return MQLiveItem(
        memberId: rec.memberId,
        displayName: displayName,
        project: project,
        tool: tool,
        detail: nonEmpty(rec.detail),
        state: rec.effectiveState,
        updatedDate: rec.updatedDate,
        paneId: nonEmpty(rec.paneId),
        isOnlineProcess: hint?.isOnline ?? false
      )
    }

    // 消费者进度表（复用 MQStore.status 权威口径，并补读死信明细）
    let status = store.status(topic: chosenTopic, now: now)
    let consumers: [MQConsumerRow] = status.consumers.map { item in
      let hint = normalizedHints[item.consumerId.lowercased()]
      let fullState = try? store.loadConsumer(topic: chosenTopic, consumerId: item.consumerId)
      let cleanDisplay = hint?.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
      let displayName = (cleanDisplay?.isEmpty == false) ? cleanDisplay! : item.consumerId
      return MQConsumerRow(
        consumerId: item.consumerId,
        displayName: displayName,
        topic: item.topic,
        committedSeq: item.committedSeq,
        unreadCount: item.unreadCount,
        inflightCount: item.inflightCount,
        expiredInflightCount: item.expiredInflightCount,
        deadLetterCount: item.deadLetterCount,
        deadLetters: fullState?.deadLetters ?? [],
        updatedAtEpoch: fullState?.updatedAtEpoch ?? 0
      )
    }

    // 最近事件流（倒序，最多 eventLimit 条）
    let allChosenEvents = eventsByTopic[chosenTopic] ?? []
    let recent = MQEventStream.recent(allChosenEvents, limit: eventLimit)
    let backlogPlan = backlogCleanupPlan(
      consumers: consumers,
      memberHints: memberHints,
      members: members
    )

    return MQMonitorSnapshot(
      baseDir: store.baseDir,
      topics: summaries,
      selectedTopic: chosenTopic,
      liveItems: liveItems,
      consumers: consumers,
      backlogPlan: backlogPlan,
      recentEvents: recent,
      capturedAt: now
    )
  }

  /// 按规则算出「删 / 推进 / 跳过」消费组名单（纯函数，便于单测）
  /// - 角色消费组（`TabManager.isRoleConsumerId`）与 `role == .brain` 的大脑个人组：有未读积压时推进到最新，无未读时跳过；
  /// - 其余成员：已不在线或查不到登记的删除消费组，在线非大脑成员不动（跳过）。
  static func backlogCleanupPlan(
    consumers: [MQConsumerRow],
    memberHints: [String: MQMemberHint],
    members: [MemberRecord]
  ) -> MQBacklogCleanupPlan {
    var onlineByKey: [String: Bool] = [:]
    for (rawKey, hint) in memberHints {
      let k1 = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let k2 = hint.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if !k1.isEmpty {
        onlineByKey[k1] = (onlineByKey[k1] ?? false) || hint.isOnline
      }
      if !k2.isEmpty {
        onlineByKey[k2] = (onlineByKey[k2] ?? false) || hint.isOnline
      }
    }

    var membersById: [String: MemberRecord] = [:]
    for member in members {
      let key = member.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if !key.isEmpty {
        membersById[key] = member
      }
    }

    var plan = MQBacklogCleanupPlan()
    for row in consumers {
      let cleanId = row.consumerId.trimmingCharacters(in: .whitespacesAndNewlines)
      let key = cleanId.lowercased()

      if TabManager.isRoleConsumerId(cleanId) {
        if row.unreadCount > 0 {
          plan.seekToLatest.append(row)
        } else {
          plan.skip.append(row)
        }
        continue
      }

      let member = membersById[key]
      if member?.role == .brain {
        if row.unreadCount > 0 {
          plan.seekToLatest.append(row)
        } else {
          plan.skip.append(row)
        }
        continue
      }

      let isOnline = onlineByKey[key] ?? false
      if member != nil && isOnline {
        plan.skip.append(row)
      } else {
        plan.remove.append(row)
      }
    }
    return plan
  }

  /// 一键清理积压并立即返回刷新后的最新快照
  @discardableResult
  static func cleanupBacklogAndReload(
    store: MQStore = .shared,
    topic: String,
    memberHints: [String: MQMemberHint] = [:],
    members: [MemberRecord] = [],
    eventLimit: Int = 100,
    now: Date = Date()
  ) throws -> (removed: Int, sought: Int, snapshot: MQMonitorSnapshot) {
    let before = load(
      store: store,
      preferredTopic: topic,
      memberHints: memberHints,
      members: members,
      eventLimit: eventLimit,
      now: now
    )
    let plan = backlogCleanupPlan(
      consumers: before.consumers,
      memberHints: memberHints,
      members: members
    )

    var removed = 0
    for row in plan.remove {
      try store.removeConsumer(topic: row.topic, consumerId: row.consumerId)
      removed += 1
    }

    var sought = 0
    for row in plan.seekToLatest {
      _ = try store.seekToLatest(topic: row.topic, consumerId: row.consumerId, now: now)
      sought += 1
    }

    let refreshed = load(
      store: store,
      preferredTopic: topic,
      memberHints: memberHints,
      members: members,
      eventLimit: eventLimit,
      now: now
    )
    return (removed, sought, refreshed)
  }

  /// 清空死信并立即返回刷新后的最新快照
  @discardableResult
  static func clearDeadLettersAndReload(
    store: MQStore = .shared,
    topic: String,
    consumerId: String? = nil,
    memberHints: [String: MQMemberHint] = [:],
    members: [MemberRecord] = [],
    eventLimit: Int = 100,
    now: Date = Date()
  ) throws -> (cleared: Int, snapshot: MQMonitorSnapshot) {
    let cleared = try store.clearDeadLetters(topic: topic, consumerId: consumerId, now: now)
    let refreshed = load(
      store: store,
      preferredTopic: topic,
      memberHints: memberHints,
      members: members,
      eventLimit: eventLimit,
      now: now
    )
    return (cleared, refreshed)
  }

  private static func nonEmpty(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
  }
}

// MARK: - 时间格式化辅助

enum MQTimeFormat {
  private static let timeOnlyFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "HH:mm:ss"
    return f
  }()

  private static let crossDayFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "MM-dd HH:mm:ss"
    return f
  }()

  static func clock(_ date: Date, now: Date = Date()) -> String {
    if Calendar.current.isDate(date, inSameDayAs: now) {
      return timeOnlyFormatter.string(from: date)
    }
    return crossDayFormatter.string(from: date)
  }

  static func relative(_ date: Date, now: Date = Date()) -> String {
    let delta = Int(now.timeIntervalSince(date))
    if delta < 5 { return "刚刚" }
    if delta < 60 { return "\(delta) 秒前" }
    if delta < 3600 { return "\(delta / 60) 分钟前" }
    if delta < 86_400 { return "\(delta / 3600) 小时前" }
    return "\(delta / 86_400) 天前"
  }
}

// MARK: - 页面状态模型（保留筛选/展开状态，静默刷新不闪烁）

@MainActor
@Observable
final class MQMonitorModel {
  var snapshot: MQMonitorSnapshot = .empty
  var hasLoadedOnce = false
  var isRefreshing = false
  var selectedTopic: String = MQStore.defaultTopic
  var autoRefresh = true
  var selectedKind: MQEventFilterKind = .all
  var searchText = ""
  var expandedEventIds: Set<String> = []
  var relativeNow: Date = Date()
  var actionNotice: String? = nil
  var actionError: String? = nil

  private var refreshTask: Task<Void, Never>?
  private var noticeClearTask: Task<Void, Never>?

  var filteredEvents: [MQEvent] {
    snapshot.filteredEvents(kind: selectedKind, query: searchText)
  }

  func toggleExpanded(_ eventId: String) {
    if expandedEventIds.contains(eventId) {
      expandedEventIds.remove(eventId)
    } else {
      expandedEventIds.insert(eventId)
    }
  }

  func selectTopic(_ topic: String, memberHints: [String: MQMemberHint]) {
    guard selectedTopic != topic else { return }
    selectedTopic = topic
    refresh(memberHints: memberHints, showSpinner: false)
  }

  /// 立即发起一次后台静默刷新；如上一次未完成会合并避免并发风暴
  func refresh(memberHints: [String: MQMemberHint], showSpinner: Bool = false) {
    refreshTask?.cancel()
    let topic = selectedTopic
    if showSpinner { isRefreshing = true }

    refreshTask = Task { [weak self] in
      let built = await Task.detached(priority: .utility) { () -> MQMonitorSnapshot in
        let members = MemberStore.load()
        let merged = Self.mergeMemberHintsWithStore(memberHints, members: members)
        return MQMonitorSnapshot.load(
          store: .shared,
          preferredTopic: topic,
          memberHints: merged,
          members: members,
          eventLimit: 100,
          now: Date()
        )
      }.value

      guard !Task.isCancelled, let self else { return }
      self.applySnapshot(built)
      self.isRefreshing = false
    }
  }

  /// 供 `.task` 轮询调用的异步刷新（串行等待，保证单次最多一条后台读盘任务）
  func refreshAsync(memberHints: [String: MQMemberHint]) async {
    let topic = selectedTopic
    let built = await Task.detached(priority: .utility) { () -> MQMonitorSnapshot in
      let members = MemberStore.load()
      let merged = Self.mergeMemberHintsWithStore(memberHints, members: members)
      return MQMonitorSnapshot.load(
        store: .shared,
        preferredTopic: topic,
        memberHints: merged,
        members: members,
        eventLimit: 100,
        now: Date()
      )
    }.value

    guard !Task.isCancelled else { return }
    applySnapshot(built)
  }

  /// 清空死信（二次确认后调用，只操作本地 MQ 消费者状态文件）
  func clearDeadLetters(topic: String, consumerId: String?, memberHints: [String: MQMemberHint]) {
    actionError = nil
    isRefreshing = true
    Task { [weak self] in
      let result: Result<(Int, MQMonitorSnapshot), Error> = await Task.detached(priority: .userInitiated) {
        do {
          let members = MemberStore.load()
          let merged = Self.mergeMemberHintsWithStore(memberHints, members: members)
          let outcome = try MQMonitorSnapshot.clearDeadLettersAndReload(
            store: .shared,
            topic: topic,
            consumerId: consumerId,
            memberHints: merged,
            members: members,
            eventLimit: 100,
            now: Date()
          )
          return .success(outcome)
        } catch {
          return .failure(error)
        }
      }.value

      guard let self else { return }
      self.isRefreshing = false
      switch result {
      case .success(let (cleared, refreshed)):
        self.applySnapshot(refreshed)
        let scope = consumerId.map { "消费者 \($0)" } ?? "Topic \(topic)"
        self.showNotice(cleared > 0 ? "已清空 \(scope) 的 \(cleared) 条死信" : "\(scope) 当前无死信")
      case .failure(let error):
        self.actionError = "清空死信失败：\(error.localizedDescription)"
      }
    }
  }

  /// 一键清理积压（二次确认后调用，只操作本地 MQ 消费者状态文件）
  func cleanupBacklog(topic: String, memberHints: [String: MQMemberHint]) {
    actionError = nil
    isRefreshing = true
    Task { [weak self] in
      let result: Result<(Int, Int, MQMonitorSnapshot), Error> = await Task.detached(priority: .userInitiated) {
        do {
          let members = MemberStore.load()
          let merged = Self.mergeMemberHintsWithStore(memberHints, members: members)
          let outcome = try MQMonitorSnapshot.cleanupBacklogAndReload(
            store: .shared,
            topic: topic,
            memberHints: merged,
            members: members,
            eventLimit: 100,
            now: Date()
          )
          return .success(outcome)
        } catch {
          return .failure(error)
        }
      }.value

      guard let self else { return }
      self.isRefreshing = false
      switch result {
      case .success(let (removed, sought, refreshed)):
        self.applySnapshot(refreshed)
        var parts: [String] = []
        if removed > 0 { parts.append("删除 \(removed) 个离线消费组") }
        if sought > 0 { parts.append("推进 \(sought) 个消费组到最新") }
        if parts.isEmpty {
          self.showNotice("Topic \(topic) 当前无可清理的积压")
        } else {
          self.showNotice("已清理 Topic \(topic) 积压：\(parts.joined(separator: "，"))")
        }
      case .failure(let error):
        self.actionError = "清理积压失败：\(error.localizedDescription)"
        self.refresh(memberHints: memberHints, showSpinner: false)
      }
    }
  }

  private func applySnapshot(_ built: MQMonitorSnapshot) {
    let now = built.capturedAt
    // 仅在首次加载或业务数据真正变化时替换 snapshot，彻底杜绝周期轮询导致的界面闪烁
    if !hasLoadedOnce || !snapshot.hasSameData(as: built) {
      snapshot = built
      selectedTopic = built.selectedTopic
      hasLoadedOnce = true
    }
    // 若有 live 报到或最近写入时间，以低频率同步相对时间基准（每 5 秒以上或数据刚变）
    if abs(now.timeIntervalSince(relativeNow)) >= 5 || !hasLoadedOnce {
      relativeNow = now
    }
  }

  private func showNotice(_ text: String) {
    actionNotice = text
    noticeClearTask?.cancel()
    noticeClearTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(3.5))
      guard !Task.isCancelled else { return }
      self?.actionNotice = nil
    }
  }

  nonisolated private static func mergeMemberHintsWithStore(
    _ runtimeHints: [String: MQMemberHint],
    members: [MemberRecord]? = nil
  ) -> [String: MQMemberHint] {
    var result: [String: MQMemberHint] = [:]
    for rec in (members ?? MemberStore.load()) {
      let key = rec.id.lowercased()
      result[key] = MQMemberHint(
        id: rec.id,
        displayName: rec.name.isEmpty ? rec.id : rec.name,
        project: rec.project,
        tool: rec.tool.rawValue,
        isOnline: false
      )
    }
    for (_, hint) in runtimeHints {
      let key = hint.id.lowercased()
      if let existing = result[key] {
        result[key] = MQMemberHint(
          id: hint.id,
          displayName: hint.displayName.isEmpty ? existing.displayName : hint.displayName,
          project: hint.project ?? existing.project,
          tool: hint.tool ?? existing.tool,
          isOnline: hint.isOnline || existing.isOnline
        )
      } else {
        result[key] = hint
      }
    }
    return result
  }

  /// 从 `Collab.rows` 构建运行时成员提示字典
  static func runtimeMemberHints(from rows: [AgentRow]) -> [String: MQMemberHint] {
    var map: [String: MQMemberHint] = [:]
    for row in rows {
      let hint = MQMemberHint(
        id: row.id,
        displayName: row.title,
        project: row.project.isEmpty ? nil : row.project,
        tool: row.tool.isEmpty ? nil : row.tool,
        isOnline: row.state != .missing
      )
      map[row.id.lowercased()] = hint
      if let confId = row.conf?.id, !confId.isEmpty {
        map[confId.lowercased()] = hint
      }
    }
    return map
  }
}

// MARK: - 顶部操作栏（嵌在全景页 tabBar 右侧）

struct MQMonitorToolbarControls: View {
  @Bindable var model: MQMonitorModel
  var onRefresh: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      // 多 Topic 时在顶栏提供快捷切换菜单
      if model.snapshot.topics.count > 1 {
        Menu {
          ForEach(model.snapshot.topics) { topic in
            Button {
              model.selectedTopic = topic.name
              onRefresh()
            } label: {
              HStack {
                Text(topic.name)
                if topic.name == model.selectedTopic {
                  Image(systemName: "checkmark")
                }
              }
            }
          }
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "tray.2")
              .font(.system(size: 10.5, weight: .medium))
            Text(model.selectedTopic)
              .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            Image(systemName: "chevron.down")
              .font(.system(size: 9, weight: .semibold))
              .foregroundStyle(.secondary)
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 3.5)
          .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.subtleFill))
          .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .help("切换监控的 Topic")
      }

      // 自动刷新开关
      Button {
        model.autoRefresh.toggle()
      } label: {
        HStack(spacing: 5) {
          Circle()
            .fill(model.autoRefresh ? DS.quotaNormal : DS.roleNone)
            .frame(width: 6.5, height: 6.5)
          Text(model.autoRefresh ? "自动刷新" : "已暂停")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(model.autoRefresh ? .primary : .secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
          Capsule().fill(model.autoRefresh ? DS.quotaNormal.opacity(0.12) : DS.subtleFill)
        )
        .overlay(
          Capsule().strokeBorder(model.autoRefresh ? DS.quotaNormal.opacity(0.28) : DS.border, lineWidth: 0.75)
        )
      }
      .buttonStyle(.plain)
      .help(model.autoRefresh ? "每 2.5 秒后台静默刷新，点击暂停" : "自动刷新已暂停，点击开启")

      // 手动刷新
      Button {
        onRefresh()
      } label: {
        Image(systemName: "arrow.clockwise")
          .font(.system(size: 11, weight: .medium))
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .disabled(model.isRefreshing)
      .help("立即刷新消息队列状态")

      // 打开 ~/.haiyin/mq/ 目录
      Button {
        let dir = MQStore.shared.baseDir
        try? HaiyinPaths.ensureDir(dir)
        Terminal.open(dir)
      } label: {
        Label("MQ 目录", systemImage: "folder")
          .font(.system(size: 11, weight: .medium))
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .help("在 Finder 中打开 \(Paths.pretty(MQStore.shared.baseDir))")
    }
  }
}

// MARK: - 主视图：消息队列监控

struct MQMonitorView: View {
  @Environment(Collab.self) private var collab
  @Bindable var model: MQMonitorModel

  private enum PendingConsumerAction: Identifiable {
    case clearDeadLettersSingle(topic: String, consumerId: String, count: Int)
    case clearDeadLettersAll(topic: String, count: Int)
    case cleanupBacklog(topic: String, removeCount: Int, seekCount: Int, unreadCount: Int)

    var id: String {
      switch self {
      case .clearDeadLettersSingle(let t, let c, _): "single|\(t)|\(c)"
      case .clearDeadLettersAll(let t, _): "all|\(t)"
      case .cleanupBacklog(let t, _, _, _): "backlog|\(t)"
      }
    }

    var title: String {
      switch self {
      case .clearDeadLettersSingle(_, let c, let count):
        "清空 \(c) 的 \(count) 条死信？"
      case .clearDeadLettersAll(let t, let count):
        "清空 \(t) 下全部 \(count) 条死信？"
      case .cleanupBacklog(let t, _, _, let unreadCount):
        "一键清理 \(t) 的 \(unreadCount) 条积压？"
      }
    }

    var confirmButtonTitle: String {
      switch self {
      case .clearDeadLettersSingle, .clearDeadLettersAll:
        "确认清空"
      case .cleanupBacklog:
        "确认清理"
      }
    }

    var message: String {
      switch self {
      case .clearDeadLettersSingle(let t, let c, let count):
        return "将移除 Topic「\(t)」中消费者「\(c)」的 \(count) 条死信记录。仅修改本地 MQ 消费者状态文件，不会删除 Topic 历史事件日志，也不向终端输入任何内容。"
      case .clearDeadLettersAll(let t, let count):
        return "将移除 Topic「\(t)」下所有消费者的全部 \(count) 条死信记录。仅修改本地 MQ 消费者状态文件，不会删除 Topic 历史事件日志，也不向终端输入任何内容。"
      case .cleanupBacklog(let t, let removeCount, let seekCount, let unreadCount):
        var actions: [String] = []
        if removeCount > 0 {
          actions.append("删除 \(removeCount) 个已下线/未登记消费组")
        }
        if seekCount > 0 {
          actions.append("将 \(seekCount) 个角色或大脑消费组推进到最新")
        }
        let summary = actions.isEmpty ? "清理可处理消费组" : actions.joined(separator: "，并")
        return "在 Topic「\(t)」中\(summary)，共清理 \(unreadCount) 条未读积压。在线非大脑成员的消费组将保持不动。仅修改本地 MQ 消费者状态文件，不会删除 Topic 历史事件日志，也不向终端输入任何内容。"
      }
    }
  }

  @State private var hoveredTopic: String? = nil
  @State private var hoveredEventId: String? = nil
  @State private var pendingAction: PendingConsumerAction? = nil

  private var currentHints: [String: MQMemberHint] {
    MQMonitorModel.runtimeMemberHints(from: collab.rows)
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        if let notice = model.actionNotice {
          banner(text: notice, tint: DS.quotaNormal, symbol: "checkmark.circle.fill")
        }
        if let err = model.actionError {
          banner(text: err, tint: DS.stateError, symbol: "exclamationmark.triangle.fill")
        }

        // 1. Topic 总览区
        topicOverviewSection

        // 2. 在线 live 报到列表
        liveRecordsSection

        // 3. 消费者进度表（带清空死信）
        consumersSection

        // 4. 最近事件流（100 条，kind 筛选 + 搜索 + 原地展开）
        eventStreamSection
      }
      .padding(.horizontal, 24)
      .padding(.vertical, 14)
      .frame(maxWidth: 1140, alignment: .leading)
      .frame(maxWidth: .infinity)
    }
    .background(DS.canvas)
    // 仅在「消息队列」选项卡挂载时运行轮询，切走自动 cancel，零后台空耗
    .task(id: model.autoRefresh) {
      await model.refreshAsync(memberHints: currentHints)
      guard model.autoRefresh else { return }
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(2500))
        guard !Task.isCancelled else { break }
        await model.refreshAsync(memberHints: currentHints)
      }
    }
    .alert(
      pendingAction?.title ?? "确认操作",
      isPresented: Binding(
        get: { pendingAction != nil },
        set: { if !$0 { pendingAction = nil } }
      ),
      presenting: pendingAction
    ) { target in
      Button("取消", role: .cancel) {
        pendingAction = nil
      }
      Button(target.confirmButtonTitle, role: .destructive) {
        let hints = currentHints
        pendingAction = nil
        switch target {
        case .clearDeadLettersSingle(let topic, let consumerId, _):
          model.clearDeadLetters(topic: topic, consumerId: consumerId, memberHints: hints)
        case .clearDeadLettersAll(let topic, _):
          model.clearDeadLetters(topic: topic, consumerId: nil, memberHints: hints)
        case .cleanupBacklog(let topic, _, _, _):
          model.cleanupBacklog(topic: topic, memberHints: hints)
        }
      }
    } message: { target in
      Text(target.message)
    }
  }

  // MARK: - 轻提示横幅

  private func banner(text: String, tint: Color, symbol: String) -> some View {
    HStack(spacing: 8) {
      Image(systemName: symbol)
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(tint)
      Text(text)
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(.primary)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(tint.opacity(0.1))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(tint.opacity(0.25), lineWidth: 1)
    )
  }

  // MARK: - 1. Topic 总览区

  private var topicOverviewSection: some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        sectionHeading("Topic 总览", symbol: "tray.2.fill", tint: DS.roleAssistant)
        Chip(text: "\(model.snapshot.topics.count) 个 Topic", tint: DS.roleAssistant)
        if model.snapshot.totalUnread > 0 {
          Chip(text: "积压 \(model.snapshot.totalUnread)", tint: DS.quotaWarning)
        }
        if model.snapshot.totalDeadLetters > 0 {
          Chip(text: "死信 \(model.snapshot.totalDeadLetters)", tint: DS.stateError)
        }
        Spacer(minLength: 0)
        if model.hasLoadedOnce {
          Text("已同步 · \(MQTimeFormat.clock(model.snapshot.capturedAt, now: model.relativeNow))")
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.tertiary)
        }
      }

      if model.snapshot.topics.count <= 1, let summary = model.snapshot.currentTopicSummary {
        singleTopicCard(summary)
      } else {
        multiTopicGrid
      }
    }
  }

  private func singleTopicCard(_ summary: MQTopicSummary) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack(alignment: .center, spacing: 10) {
        IconTile(symbol: "tray.full.fill", color: DS.roleAssistant, size: 30)
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Text(summary.name)
              .font(.system(size: 15, weight: .semibold, design: .monospaced))
              .foregroundStyle(.primary)
            if summary.name == MQStore.defaultTopic {
              Chip(text: "默认队列", tint: DS.roleAssistant)
            }
          }
          Text(Paths.pretty(summary.directoryPath))
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }

        Spacer(minLength: 12)

        Button {
          try? HaiyinPaths.ensureDir(summary.directoryPath)
          Terminal.open(summary.directoryPath)
        } label: {
          Label("在 Finder 中打开", systemImage: "folder")
            .font(.system(size: 11.5, weight: .medium))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      Rectangle().fill(DS.divider).frame(height: 1)

      let cols = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
      ]
      LazyVGrid(columns: cols, spacing: 10) {
        metricTile(
          label: "总事件数",
          value: "\(summary.totalEvents)",
          sub: "条已落盘",
          tint: DS.roleAssistant
        )
        metricTile(
          label: "最新序号",
          value: summary.latestSeq > 0 ? "#\(summary.latestSeq)" : "—",
          sub: "严格单调递增",
          tint: DS.quotaTime
        )
        metricTile(
          label: "最近写入",
          value: summary.lastWriteDate.map { MQTimeFormat.clock($0, now: model.relativeNow) } ?? "—",
          sub: summary.lastWriteDate.map { MQTimeFormat.relative($0, now: model.relativeNow) } ?? "尚无写入",
          tint: DS.quotaNormal
        )
        metricTile(
          label: "待处理 / 死信",
          value: "\(model.snapshot.totalUnread) / \(model.snapshot.totalDeadLetters)",
          sub: "处理中 \(model.snapshot.totalInflight) 条",
          tint: model.snapshot.totalDeadLetters > 0
            ? DS.stateError
            : (model.snapshot.totalUnread > 0 ? DS.quotaWarning : DS.roleNone)
        )
      }
    }
    .padding(11)
    .surfaceCard(radius: 10)
  }

  private var multiTopicGrid: some View {
    VStack(alignment: .leading, spacing: 10) {
      let cols = [GridItem(.adaptive(minimum: 220, maximum: 340), spacing: 10)]
      LazyVGrid(columns: cols, spacing: 10) {
        ForEach(model.snapshot.topics) { summary in
          let selected = summary.name == model.snapshot.selectedTopic
          let hovered = hoveredTopic == summary.name
          Button {
            model.selectTopic(summary.name, memberHints: currentHints)
          } label: {
            VStack(alignment: .leading, spacing: 8) {
              HStack(spacing: 6) {
                Image(systemName: selected ? "tray.full.fill" : "tray")
                  .font(.system(size: 12, weight: .semibold))
                  .foregroundStyle(selected ? DS.roleAssistant : .secondary)
                Text(summary.name)
                  .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                  .foregroundStyle(.primary)
                  .lineLimit(1)
                Spacer(minLength: 4)
                Text(summary.latestSeq > 0 ? "#\(summary.latestSeq)" : "#0")
                  .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                  .foregroundStyle(selected ? DS.roleAssistant : .secondary)
              }

              HStack(spacing: 12) {
                Label("\(summary.totalEvents) 条", systemImage: "list.number")
                  .font(.system(size: 11).monospacedDigit())
                  .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(summary.lastWriteDate.map { MQTimeFormat.relative($0, now: model.relativeNow) } ?? "无写入")
                  .font(.system(size: 11))
                  .foregroundStyle(.tertiary)
              }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .surfaceCard(
              radius: 10,
              hovered: hovered,
              selected: selected,
              accentBorder: selected ? DS.roleAssistant.opacity(0.75) : nil
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .onHover { inside in
            hoveredTopic = inside ? summary.name : (hoveredTopic == summary.name ? nil : hoveredTopic)
          }
        }
      }

      // 选中 Topic 的路径与快捷打开条
      if let active = model.snapshot.currentTopicSummary {
        HStack(spacing: 10) {
          Image(systemName: "folder")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
          Text(Paths.pretty(active.directoryPath))
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
          Spacer(minLength: 8)
          if let lastDate = active.lastWriteDate {
            Text("最近写入 \(MQTimeFormat.clock(lastDate, now: model.relativeNow))")
              .font(.system(size: 11).monospacedDigit())
              .foregroundStyle(.tertiary)
          }
          Button {
            try? HaiyinPaths.ensureDir(active.directoryPath)
            Terminal.open(active.directoryPath)
          } label: {
            Text("在 Finder 中打开")
              .font(.system(size: 11, weight: .medium))
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))
      }
    }
  }

  private func metricTile(label: String, value: String, sub: String, tint: Color) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(label)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
      Text(value)
        .font(.system(size: 18, weight: .semibold, design: .rounded).monospacedDigit())
        .foregroundStyle(tint == DS.roleNone ? Color.primary : tint)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
      Text(sub)
        .font(.system(size: 10.5))
        .foregroundStyle(.tertiary)
        .lineLimit(1)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
  }

  // MARK: - 2. 在线 live 报到列表

  private var liveRecordsSection: some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        sectionHeading("在线 live 报到", symbol: "bolt.horizontal.circle.fill", tint: DS.quotaNormal)
        Chip(
          text: "\(model.snapshot.liveItems.count) 位",
          tint: model.snapshot.liveItems.isEmpty ? DS.roleNone : DS.quotaNormal
        )
        Spacer(minLength: 0)
        Text("来自 ~/.haiyin/mq/live/")
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(.tertiary)
      }

      if model.snapshot.liveItems.isEmpty {
        HStack(spacing: 10) {
          Image(systemName: "waveform.path.ecg")
            .font(.system(size: 13))
            .foregroundStyle(.tertiary)
          Text("当前暂无在线 live 报到记录（工人开工执行 haiyin mq live 后会立即出现在这里）")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .surfaceCard(radius: 10)
      } else {
        let cols = [GridItem(.adaptive(minimum: 340, maximum: 600), spacing: 10)]
        LazyVGrid(columns: cols, spacing: 10) {
          ForEach(model.snapshot.liveItems) { item in
            liveItemCard(item)
          }
        }
      }
    }
  }

  private func liveItemCard(_ item: MQLiveItem) -> some View {
    let stateColor = AgentState.from(item.state).color
    let toolRaw = item.tool ?? ""
    let toolTint = toolRaw.isEmpty ? DS.roleNone : MemberVisual.toolTint(toolRaw)
    let toolSymbol = MemberVisual.toolSymbol(toolRaw) ?? "terminal"
    let toolLabel = MemberVisual.toolName(toolRaw) ?? (toolRaw.isEmpty ? nil : toolRaw)

    return HStack(alignment: .top, spacing: 10) {
      // 左侧状态与工具角标
      ZStack(alignment: .bottomTrailing) {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(toolTint.opacity(0.14))
          .frame(width: 34, height: 34)
          .overlay(
            Image(systemName: toolSymbol)
              .font(.system(size: 14, weight: .semibold))
              .foregroundStyle(toolTint)
          )
        Circle()
          .fill(stateColor)
          .frame(width: 9, height: 9)
          .overlay(Circle().strokeBorder(DS.surface, lineWidth: 1.5))
          .offset(x: 2, y: 2)
      }

      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 6) {
          Text(item.displayName)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          if item.displayName != item.memberId {
            Text(item.memberId)
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.tertiary)
              .lineLimit(1)
          }

          if let toolLabel {
            Chip(text: toolLabel, tint: toolTint)
          }

          if let project = item.project {
            Chip(text: ProjectLabel.text(project), tint: DS.roleWorker)
          }

          Spacer(minLength: 4)
        }

        if let detail = item.detail {
          Text(detail)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        } else {
          Text("已开工报到（状态：\(item.state.rawValue)）")
            .font(.system(size: 12))
            .foregroundStyle(.tertiary)
        }
      }

      VStack(alignment: .trailing, spacing: 3) {
        Text(MQTimeFormat.relative(item.updatedDate, now: model.relativeNow))
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(.primary)
        Text(MQTimeFormat.clock(item.updatedDate, now: model.relativeNow))
          .font(.system(size: 10.5, design: .monospaced))
          .foregroundStyle(.tertiary)
      }
      .fixedSize()
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .frame(maxWidth: .infinity, alignment: .leading)
    .surfaceCard(radius: 10)
  }

  // MARK: - 3. 消费者进度表（含清空死信）

  private var consumersSection: some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack(alignment: .center, spacing: 8) {
        sectionHeading("消费者进度", symbol: "person.2.wave.2.fill", tint: DS.quotaTime)
        Chip(text: "Topic: \(model.snapshot.selectedTopic)", tint: DS.quotaTime)
        Chip(text: "\(model.snapshot.consumers.count) 个消费者", tint: DS.roleNone)
        Spacer(minLength: 0)

        let backlogPlan = model.snapshot.backlogPlan
        if backlogPlan.cleanableUnreadCount > 0 {
          Button {
            pendingAction = .cleanupBacklog(
              topic: model.snapshot.selectedTopic,
              removeCount: backlogPlan.remove.count,
              seekCount: backlogPlan.seekToLatest.count,
              unreadCount: backlogPlan.cleanableUnreadCount
            )
          } label: {
            Label("一键清理积压 (\(backlogPlan.cleanableUnreadCount))", systemImage: "eraser")
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(DS.quotaWarning)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(model.isRefreshing)
          .help("删除已下线/未登记消费组，并将角色与大脑消费组推进到最新（在线非大脑成员不动，需二次确认）")
        }

        if model.snapshot.totalDeadLetters > 0 {
          Button {
            pendingAction = .clearDeadLettersAll(
              topic: model.snapshot.selectedTopic,
              count: model.snapshot.totalDeadLetters
            )
          } label: {
            Label("清空死信 (\(model.snapshot.totalDeadLetters))", systemImage: "trash")
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(DS.stateError)
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .help("清空当前 Topic 下全部消费者的死信记录（需二次确认）")
        }
      }

      VStack(spacing: 0) {
        if model.snapshot.consumers.isEmpty {
          HStack(spacing: 10) {
            Image(systemName: "person.slash")
              .font(.system(size: 13))
              .foregroundStyle(.tertiary)
            Text("Topic「\(model.snapshot.selectedTopic)」暂无消费者状态记录")
              .font(.system(size: 12))
              .foregroundStyle(.secondary)
            Spacer(minLength: 0)
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 14)
        } else {
          // 表头
          HStack(spacing: 10) {
            Text("消费者 ID")
              .frame(maxWidth: .infinity, alignment: .leading)
            Text("已确认位点")
              .frame(width: 96, alignment: .trailing)
            Text("未读积压")
              .frame(width: 84, alignment: .trailing)
            Text("处理中 inflight")
              .frame(width: 112, alignment: .trailing)
            Text("死信 deadLetters")
              .frame(width: 112, alignment: .trailing)
            Text("操作")
              .frame(width: 88, alignment: .trailing)
          }
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 14)
          .padding(.vertical, 7)
          .background(DS.subtleFill)

          Rectangle().fill(DS.divider).frame(height: 1)

          ForEach(Array(model.snapshot.consumers.enumerated()), id: \.element.id) { idx, row in
            consumerTableRow(row)
            if idx < model.snapshot.consumers.count - 1 {
              Rectangle().fill(DS.divider).frame(height: 1)
            }
          }
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
      .surfaceCard(radius: 10)
    }
  }

  private func consumerTableRow(_ row: MQConsumerRow) -> some View {
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(row.consumerId)
            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(.primary)
            .lineLimit(1)
          if row.displayName != row.consumerId {
            Text(row.displayName)
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
        if let latestDL = row.deadLetters.last {
          Text("最近死信 #\(latestDL.seq)：\(latestDL.reason)")
            .font(.system(size: 11))
            .foregroundStyle(DS.stateError.opacity(0.9))
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      Text("#\(row.committedSeq)")
        .font(.system(size: 12, weight: .medium, design: .monospaced))
        .foregroundStyle(.primary)
        .frame(width: 96, alignment: .trailing)

      HStack(spacing: 0) {
        Spacer(minLength: 0)
        countPill(
          value: row.unreadCount,
          tint: row.unreadCount > 0 ? DS.quotaWarning : DS.roleNone
        )
      }
      .frame(width: 84, alignment: .trailing)

      HStack(spacing: 4) {
        Spacer(minLength: 0)
        countPill(
          value: row.inflightCount,
          tint: row.inflightCount > 0 ? DS.quotaTime : DS.roleNone
        )
        if row.expiredInflightCount > 0 {
          Text("超时\(row.expiredInflightCount)")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(DS.quotaWarning)
        }
      }
      .frame(width: 112, alignment: .trailing)

      HStack(spacing: 0) {
        Spacer(minLength: 0)
        countPill(
          value: row.deadLetterCount,
          tint: row.deadLetterCount > 0 ? DS.stateError : DS.roleNone
        )
      }
      .frame(width: 112, alignment: .trailing)
      .help(deadLetterTooltip(row))

      HStack(spacing: 0) {
        Spacer(minLength: 0)
        if row.deadLetterCount > 0 {
          Button("清空死信") {
            pendingAction = .clearDeadLettersSingle(
              topic: row.topic,
              consumerId: row.consumerId,
              count: row.deadLetterCount
            )
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .tint(DS.stateError)
        } else {
          Text("正常")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
        }
      }
      .frame(width: 88, alignment: .trailing)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
  }

  private func countPill(value: Int, tint: Color) -> some View {
    Text("\(value)")
      .font(.system(size: 11.5, weight: value > 0 ? .semibold : .regular, design: .monospaced))
      .foregroundStyle(value > 0 ? tint : .secondary)
      .padding(.horizontal, 8)
      .padding(.vertical, 2)
      .background(Capsule().fill(value > 0 ? tint.opacity(0.13) : DS.subtleFill))
  }

  private func deadLetterTooltip(_ row: MQConsumerRow) -> String {
    guard !row.deadLetters.isEmpty else { return "无死信记录" }
    let lines = row.deadLetters.prefix(5).map { "#\($0.seq)：\($0.reason)（失败 \($0.pushFailureCount) 次）" }
    return lines.joined(separator: "\n")
  }

  // MARK: - 4. 最近事件流（最近 100 条）

  private var eventStreamSection: some View {
    let items = model.filteredEvents

    return VStack(alignment: .leading, spacing: 7) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        sectionHeading("最近事件流", symbol: "list.bullet.rectangle.portrait.fill", tint: DS.roleWorker)
        Chip(
          text: items.count == model.snapshot.recentEvents.count
            ? "最近 \(model.snapshot.recentEvents.count) 条"
            : "命中 \(items.count) / \(model.snapshot.recentEvents.count) 条",
          tint: DS.roleWorker
        )
        Spacer(minLength: 0)
        Text("按序号倒序 · 点击条目展开完整字段")
          .font(.system(size: 11))
          .foregroundStyle(.tertiary)
      }

      // kind 筛选胶囊 + 搜索框
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) {
          kindFilterBar
          Spacer(minLength: 8)
          searchField.frame(width: 240)
        }
        .frame(minWidth: 740)

        VStack(alignment: .leading, spacing: 8) {
          kindFilterBar
          searchField
        }
      }

      // 事件列表卡片
      VStack(spacing: 0) {
        if items.isEmpty {
          VStack(spacing: 6) {
            Image(systemName: model.snapshot.recentEvents.isEmpty ? "tray" : "magnifyingglass")
              .font(.system(size: 18))
              .foregroundStyle(.tertiary)
            Text(model.snapshot.recentEvents.isEmpty ? "当前 Topic 还没有事件记录" : "没有匹配当前筛选条件的事件")
              .font(.system(size: 12.5, weight: .medium))
              .foregroundStyle(.secondary)
            if !model.snapshot.recentEvents.isEmpty && (model.selectedKind != .all || !model.searchText.isEmpty) {
              Button("重置筛选") {
                model.selectedKind = .all
                model.searchText = ""
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
              .padding(.top, 2)
            }
          }
          .frame(maxWidth: .infinity)
          .padding(.vertical, 28)
        } else {
          LazyVStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { idx, ev in
              eventRowView(ev)
              if idx < items.count - 1 {
                Rectangle().fill(DS.divider).frame(height: 1)
              }
            }
          }
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
      .surfaceCard(radius: 10)
    }
  }

  private var kindFilterBar: some View {
    MQFilterBar(selection: $model.selectedKind, counts: model.snapshot)
  }

  private var searchField: some View {
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
      TextField("搜索摘要 / from / to / project / #seq…", text: $model.searchText)
        .textFieldStyle(.plain)
        .font(.system(size: 12))
      if !model.searchText.isEmpty {
        Button {
          model.searchText = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 12))
            .foregroundStyle(.tertiary)
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 5)
    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.surface))
    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
  }

  private func eventRowView(_ ev: MQEvent) -> some View {
    let expanded = model.expandedEventIds.contains(ev.id)
    let hovered = hoveredEventId == ev.id
    let tint = mqKindTint(ev.kind)
    let parsedDate = HaiyinTime.parse(ev.ts)
    let timeText = parsedDate.map { MQTimeFormat.clock($0, now: model.relativeNow) } ?? ev.ts
    let toDisplay = ev.to.isEmpty ? "—" : ev.to.joined(separator: ", ")

    return VStack(alignment: .leading, spacing: 0) {
      Button {
        model.toggleExpanded(ev.id)
      } label: {
        HStack(alignment: .center, spacing: 8) {
          Image(systemName: expanded ? "chevron.down" : "chevron.right")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.tertiary)
            .frame(width: 12)

          Text("#\(ev.seq)")
            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(.secondary)
            .frame(minWidth: 42, alignment: .trailing)

          Text(timeText)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.tertiary)
            .frame(width: 62, alignment: .leading)

          mqKindBadge(ev.kind, tint: tint)

          if ev.priority == .urgent {
            Text("URGENT")
              .font(.system(size: 9.5, weight: .bold))
              .foregroundStyle(DS.stateError)
              .padding(.horizontal, 5.5)
              .padding(.vertical, 2)
              .background(Capsule().fill(DS.stateError.opacity(0.14)))
              .overlay(Capsule().strokeBorder(DS.stateError.opacity(0.35), lineWidth: 0.75))
          }

          HStack(spacing: 4) {
            Text(ev.from)
              .font(.system(size: 11.5, weight: .medium, design: .monospaced))
              .foregroundStyle(.primary)
              .lineLimit(1)
            Image(systemName: "arrow.right")
              .font(.system(size: 9))
              .foregroundStyle(.tertiary)
            Text(toDisplay)
              .font(.system(size: 11.5, design: .monospaced))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
          }
          .frame(minWidth: 140, maxWidth: 250, alignment: .leading)

          Text(ev.summary)
            .font(.system(size: 12.5))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)

          if ev.file != nil {
            Image(systemName: "paperclip")
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
              .help("包含附件文件")
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(expanded ? DS.selectedFill.opacity(0.55) : (hovered ? DS.hoverFill : Color.clear))
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .onHover { inside in
        hoveredEventId = inside ? ev.id : (hoveredEventId == ev.id ? nil : hoveredEventId)
      }

      if expanded {
        MQEventDetails(ev: ev)
      }
    }
  }

  // MARK: - 语义徽标与标题辅助

  private func sectionHeading(_ title: String, symbol: String, tint: Color) -> some View {
    HStack(spacing: 6) {
      Image(systemName: symbol)
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(tint)
      Text(title)
        .font(.system(size: 13.5, weight: .semibold))
        .foregroundStyle(.primary)
    }
  }

}

extension View {
  func mqKindBadge(_ kind: MQEventKind, tint: Color) -> some View {
    let label: String
    switch kind {
    case .mention: label = "@提及"
    case .state: label = "状态"
    case .ask: label = "拍板"
    case .live: label = "报到"
    case .system: label = "系统"
    case .input: label = "直发"
    }
    return Text(label)
      .font(.system(size: 10.5, weight: .semibold))
      .foregroundStyle(tint)
      .padding(.horizontal, 6.5)
      .padding(.vertical, 2)
      .background(Capsule().fill(tint.opacity(0.13)))
      .frame(width: 50)
  }

  func mqKindTint(_ kind: MQEventKind) -> Color {
    switch kind {
    case .mention: DS.quotaTime
    case .state: DS.roleWorker
    case .ask: DS.roleQA
    case .live: DS.quotaNormal
    case .system: DS.roleNone
    case .input: DS.roleAssistant
    }
  }

  func mqFilterTint(_ filter: MQEventFilterKind) -> Color {
    switch filter {
    case .all: DS.roleAssistant
    case .mention: DS.quotaTime
    case .state: DS.roleWorker
    case .ask: DS.roleQA
    case .live: DS.quotaNormal
    case .system: DS.roleNone
    case .input: DS.roleAssistant
    }
  }
}
