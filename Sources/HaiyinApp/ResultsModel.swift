import HaiyinCore
import Foundation
import SwiftUI

// MARK: - 成果页数据结构（纯只读聚合：events.jsonl + members.json + 三家本地会话文件）

/// 一条可展示的工作量条目：既涵盖已合并的任务，也涵盖大脑调度、投产发版、验收会话。
struct WorkEntry: Identifiable, Equatable, Sendable {
  enum Category: String, Equatable, Sendable {
    case task     // 已合并的正式任务
    case brain    // 大脑会话
    case deploy   // 投产发版会话
    case qa       // 验收员会话
  }

  var id: String
  var category: Category
  var project: String
  var projectDisplayName: String
  /// 与「完成时间线」对齐的色盘序号
  var projectColorIndex: Int
  /// 任务号（如 T62b），大脑/投产可为空或版本号
  var taskCode: String?
  /// 一句话短标题
  var title: String
  /// 成员 ID（如 claude-t59 / claude-haiyin）
  var agentId: String
  /// 成员展示名
  var agentDisplayName: String
  var tool: AITool
  var role: CollabRole
  var account: String?
  /// 完成时刻（或会话最近活跃时刻）
  var date: Date
  /// 从派活到合并的耗时（秒），无派活起点时为 nil
  var durationSeconds: TimeInterval?
  /// 真实读到的 token 消耗；读不到为 nil（界面显示「—」，绝不估算）
  var usage: SessionTokenUsage?
  /// 读不到或归并到大脑时的原因提示（悬停展示）
  var tokenNote: String?
  /// 是否为大脑直接完成（token 已归在大脑会话条目中，不重复计入总计）
  var countedInBrain: Bool = false
  /// 对应会话文件路径（供去重与悬停参考）
  var sessionFile: String?

  /// 单任务耗时是否超过 3 小时（视为挂起/过夜异常值，不计入平均与中位耗时）
  var isDurationOutlier: Bool {
    guard category == .task, let d = durationSeconds else { return false }
    return d > ResultsAggregator.durationOutlierThreshold
  }
}

/// 按项目汇总的成果与 token
struct ProjectResult: Identifiable, Equatable, Sendable {
  var id: String { project }
  var project: String
  var displayName: String
  var colorIndex: Int
  var taskCount: Int
  var deployCount: Int
  var usage: SessionTokenUsage
  var knownEntryCount: Int
  var missingEntryCount: Int
  /// 参与耗时统计的有效正式任务数（不含无耗时与超 3 小时异常值）
  var validDurationTaskCount: Int = 0
  /// 有效正式任务总耗时（秒）
  var totalDurationSeconds: TimeInterval = 0
  /// 有效正式任务平均耗时（秒）
  var averageDurationSeconds: TimeInterval? = nil

  var hasKnownToken: Bool { knownEntryCount > 0 && usage.totalTokens > 0 }
}

/// 按 AI 工具汇总的成果与 token
struct ToolResult: Identifiable, Equatable, Sendable {
  var id: String { tool.rawValue }
  var tool: AITool
  var taskCount: Int
  var sessionCount: Int
  var usage: SessionTokenUsage
  var knownCount: Int
  var missingCount: Int

  var hasKnownToken: Bool { knownCount > 0 && usage.totalTokens > 0 }
}

/// 按协作角色分类（开发工人 / 大脑 / 投产 / 验收）
struct RoleResult: Identifiable, Equatable, Sendable {
  var id: String { category.rawValue }
  var category: WorkEntry.Category
  var label: String
  var count: Int
  var usage: SessionTokenUsage
}

/// 按账号汇总（仅当记录到多个不同账号时在页面展示）
struct AccountResult: Identifiable, Equatable, Sendable {
  var id: String { account }
  var account: String
  var tool: AITool
  var sessionCount: Int
  var usage: SessionTokenUsage
}

/// 5 档任务耗时分布桶（剔除超 3 小时异常值后的正式开发任务）
struct DurationBucket: Identifiable, Equatable, Sendable {
  enum Kind: String, CaseIterable, Equatable, Sendable {
    case under5m
    case m5to15
    case m15to30
    case m30to60
    case over60m

    var label: String {
      switch self {
      case .under5m: return "<5分"
      case .m5to15: return "5-15分"
      case .m15to30: return "15-30分"
      case .m30to60: return "30-60分"
      case .over60m: return ">60分"
      }
    }

    static func classify(_ seconds: TimeInterval) -> Kind {
      if seconds < 5 * 60 { return .under5m }
      if seconds < 15 * 60 { return .m5to15 }
      if seconds < 30 * 60 { return .m15to30 }
      if seconds < 60 * 60 { return .m30to60 }
      return .over60m
    }
  }

  var id: String { kind.rawValue }
  var kind: Kind
  var count: Int

  static var emptyBuckets: [DurationBucket] {
    Kind.allCases.map { DurationBucket(kind: $0, count: 0) }
  }
}

/// 整体任务耗时摘要（仅正式开发任务，已剔除超 3 小时异常值）
struct DurationSummary: Equatable, Sendable {
  var validCount: Int
  var outlierCount: Int
  var totalSeconds: TimeInterval
  var averageSeconds: TimeInterval?
  var medianSeconds: TimeInterval?
  var minSeconds: TimeInterval?
  var maxSeconds: TimeInterval?
  var previousValidCount: Int
  var previousAverageSeconds: TimeInterval?
  /// 环比百分比：(本期均值 - 上期均值) / 上期均值 * 100；无上期或本期样本时为 nil
  var changePercent: Double?

  static let empty = DurationSummary(
    validCount: 0,
    outlierCount: 0,
    totalSeconds: 0,
    averageSeconds: nil,
    medianSeconds: nil,
    minSeconds: nil,
    maxSeconds: nil,
    previousValidCount: 0,
    previousAverageSeconds: nil,
    changePercent: nil
  )
}

/// 按项目汇总的正式任务耗时与环比
struct ProjectDurationResult: Identifiable, Equatable, Sendable {
  var id: String { project }
  var project: String
  var displayName: String
  var colorIndex: Int
  var validCount: Int
  var outlierCount: Int
  var totalSeconds: TimeInterval
  var averageSeconds: TimeInterval
  var medianSeconds: TimeInterval
  var previousAverageSeconds: TimeInterval?
  var changePercent: Double?
}

/// 按 AI 工具汇总的正式任务耗时与环比
struct ToolDurationResult: Identifiable, Equatable, Sendable {
  var id: String { tool.rawValue }
  var tool: AITool
  var validCount: Int
  var outlierCount: Int
  var totalSeconds: TimeInterval
  var averageSeconds: TimeInterval
  var medianSeconds: TimeInterval
  var previousAverageSeconds: TimeInterval?
  var changePercent: Double?
}

/// 多日每日统计数据点（每日任务数量 / 每日任务耗时 / 每日 Token 消耗）
struct DailyDurationPoint: Identifiable, Equatable, Sendable {
  /// yyyy-MM-dd
  var id: String
  var date: Date
  /// 短标签：如 "12/08" 或 "今天"
  var label: String
  var validCount: Int
  var outlierCount: Int
  var averageSeconds: TimeInterval?
  var medianSeconds: TimeInterval?
  /// 当日有效正式任务累计耗时（秒）
  var totalDurationSeconds: TimeInterval = 0
  /// 当日完成的正式任务总数（含无派活起点或超 3h 的任务）
  var taskCount: Int = 0
  /// 当日发版次数
  var deployCount: Int = 0
  /// 当日消耗 Token（与知量一致，含缓存读写）
  var tokenUsage: SessionTokenUsage = .zero

  var totalTokens: Int { tokenUsage.totalTokens }
}

/// 已完成任务卡片的排序维度（默认完成时刻倒序）
enum CompletedTaskSort: String, CaseIterable, Identifiable, Sendable {
  case completedAt
  case duration
  case tokens

  var id: String { rawValue }

  var title: String {
    switch self {
    case .completedAt: "最新完成"
    case .duration: "耗时最长"
    case .tokens: "消耗最多"
    }
  }
}

/// 已完成任务卡片中的单次完成事件记录（详情弹窗展示历次合并/发版）
struct CompletedTaskEventRecord: Identifiable, Equatable, Sendable {
  var id: String
  var kind: String
  var date: Date
  var startedAt: Date?
  var durationSeconds: TimeInterval?
  var agentId: String?
  var agentDisplayName: String
  var tool: AITool
  var by: String?
  var commit: String?
  var rawText: String
}

/// 已完成任务卡片（仅由真实 merge / deploy 完成事件派生，与原排行/图表隔离）
struct CompletedTaskCard: Identifiable, Equatable, Sendable {
  enum Kind: String, Equatable, Sendable {
    case task
    case deploy
  }

  enum TitleSource: String, Equatable, Sendable {
    case todo
    case dispatch
    case merge
    case fallback

    var label: String {
      switch self {
      case .todo: "TODO 原名"
      case .dispatch: "派活标题"
      case .merge: "合并记录"
      case .fallback: "默认标题"
      }
    }
  }

  var id: String
  var kind: Kind
  var project: String
  var projectDisplayName: String
  var projectIcon: String
  var projectColorName: String?
  var projectColorIndex: Int
  /// 完整任务号（保留后缀如 T62b）；发版或无编号任务为 nil
  var taskCode: String?
  /// 主标题（优先级：TODO 原名 > 有效派活标题 > 清理后合并文本 > 兜底）
  var title: String
  var titleSource: TitleSource
  /// 可信派活时间（缺失为 nil，界面显示「—」，绝不猜测）
  var startedAt: Date?
  /// 最后一次完成时间（跨天归属与排序依据）
  var completedAt: Date
  /// 可信累计耗时（秒）；缺失为 nil，界面显示「—」
  var durationSeconds: TimeInterval?
  var tool: AITool
  var role: CollabRole
  var agentId: String
  var agentDisplayName: String
  /// 执行人是否已不在当前 members.json 中
  var isDeletedMember: Bool
  /// 去重后的全部参与执行人展示名（返工接力时记录）
  var participants: [String]
  /// 合并次数（>= 1；返工合并时 > 1）
  var mergeCount: Int
  /// 去重后的单任务 Token 消耗（不把大脑整段会话消耗记为单任务）
  var usage: SessionTokenUsage?
  var tokenNote: String?
  var countedInBrain: Bool
  var sessionFiles: [String]
  /// 按时间升序排列的历次完成事件
  var records: [CompletedTaskEventRecord]

  var isDeploy: Bool { kind == .deploy }
  var reworkCount: Int { max(0, mergeCount - 1) }

  var isDurationOutlier: Bool {
    guard kind == .task, let d = durationSeconds else { return false }
    return d > ResultsAggregator.durationOutlierThreshold
  }

  func isCrossDay(in timeZone: TimeZone = .current) -> Bool {
    guard let start = startedAt else { return false }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    return !cal.isDate(start, inSameDayAs: completedAt)
  }
}

/// 卡片区项目筛选胶囊（全部 + 各涉及项目带数量）
struct CompletedProjectFilterItem: Identifiable, Equatable, Sendable {
  var id: String { project ?? "__all__" }
  var project: String?
  var displayName: String
  var icon: String?
  var colorName: String?
  var colorIndex: Int?
  var count: Int
}

/// 按天分组后的已完成任务区块（默认按完成时间倒序时使用）
struct CompletedTaskDayGroup: Identifiable, Equatable, Sendable {
  /// yyyy-MM-dd
  var id: String
  /// 当日零点
  var date: Date
  /// 日期标签：「今天」「昨天」「12-13 周六」
  var dayLabel: String
  /// 当天任务总数（不受当前分页截断影响）
  var totalCount: Int
  /// 本组展示的任务卡片
  var cards: [CompletedTaskCard]

  /// 吸顶小标题：「今天 · N 个」「昨天 · N 个」「12-13 周六 · N 个」
  var headerTitle: String {
    "\(dayLabel) · \(totalCount) 个"
  }
}

/// 已完成任务卡片的纯函数筛选、排序、分页与时间展示工具
enum CompletedTasksQuery {
  static let pageSize = 60

  static func projectFilters(for cards: [CompletedTaskCard]) -> [CompletedProjectFilterItem] {
    guard !cards.isEmpty else { return [] }
    struct Acc {
      var displayName: String
      var icon: String
      var colorName: String?
      var colorIndex: Int
      var count: Int
      var latestAt: Date
    }
    var map: [String: Acc] = [:]
    for card in cards {
      if var cur = map[card.project] {
        cur.count += 1
        if card.completedAt > cur.latestAt { cur.latestAt = card.completedAt }
        map[card.project] = cur
      } else {
        map[card.project] = Acc(
          displayName: card.projectDisplayName,
          icon: card.projectIcon,
          colorName: card.projectColorName,
          colorIndex: card.projectColorIndex,
          count: 1,
          latestAt: card.completedAt
        )
      }
    }

    let projectItems: [CompletedProjectFilterItem] = map.map { key, v in
      CompletedProjectFilterItem(
        project: key,
        displayName: v.displayName,
        icon: v.icon,
        colorName: v.colorName,
        colorIndex: v.colorIndex,
        count: v.count
      )
    }.sorted { a, b in
      if a.count != b.count { return a.count > b.count }
      let la = map[a.project ?? ""]?.latestAt ?? .distantPast
      let lb = map[b.project ?? ""]?.latestAt ?? .distantPast
      if la != lb { return la > lb }
      return a.displayName < b.displayName
    }

    let allItem = CompletedProjectFilterItem(
      project: nil,
      displayName: "全部",
      icon: nil,
      colorName: nil,
      colorIndex: nil,
      count: cards.count
    )
    return [allItem] + projectItems
  }

  static func filteredAndSorted(
    _ cards: [CompletedTaskCard],
    project: String?,
    sort: CompletedTaskSort
  ) -> [CompletedTaskCard] {
    var list = project.map { p in cards.filter { $0.project == p } } ?? cards
    switch sort {
    case .completedAt:
      list.sort { a, b in
        if a.completedAt != b.completedAt { return a.completedAt > b.completedAt }
        return a.id > b.id
      }
    case .duration:
      list.sort { a, b in
        let da = a.durationSeconds ?? -1
        let db = b.durationSeconds ?? -1
        if da != db { return da > db }
        if a.completedAt != b.completedAt { return a.completedAt > b.completedAt }
        return a.id > b.id
      }
    case .tokens:
      list.sort { a, b in
        let ta = a.usage?.totalTokens ?? -1
        let tb = b.usage?.totalTokens ?? -1
        if ta != tb { return ta > tb }
        if a.completedAt != b.completedAt { return a.completedAt > b.completedAt }
        return a.id > b.id
      }
    }
    return list
  }

  static func paginate(
    _ cards: [CompletedTaskCard],
    limit: Int
  ) -> (items: [CompletedTaskCard], remaining: Int, hasMore: Bool) {
    let clamped = max(pageSize, limit)
    if cards.count <= clamped {
      return (cards, 0, false)
    }
    let slice = Array(cards.prefix(clamped))
    let remaining = cards.count - slice.count
    return (slice, remaining, remaining > 0)
  }

  /// 计算指定日期的日键（yyyy-MM-dd）
  static func dayKey(for date: Date, timeZone: TimeZone = .current) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let c = cal.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
  }

  /// 统计每一天的完整任务总数（分页展示时保持吸顶标题的数字准确）
  static func dayCounts(
    for cards: [CompletedTaskCard],
    timeZone: TimeZone = .current
  ) -> [String: Int] {
    var counts: [String: Int] = [:]
    for card in cards {
      counts[dayKey(for: card.completedAt, timeZone: timeZone), default: 0] += 1
    }
    return counts
  }

  /// 按完成日期分组（假定输入已按完成时间倒序排列），标题为「今天」「昨天」「MM-dd 周X」
  static func groupByDay(
    _ cards: [CompletedTaskCard],
    totalCountsByDay: [String: Int]? = nil,
    now: Date = Date(),
    timeZone: TimeZone = .current
  ) -> [CompletedTaskDayGroup] {
    guard !cards.isEmpty else { return [] }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let todayStart = cal.startOfDay(for: now)
    let yesterdayStart = cal.date(byAdding: .day, value: -1, to: todayStart)
    let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

    func label(for dayStart: Date) -> String {
      if cal.isDate(dayStart, inSameDayAs: todayStart) { return "今天" }
      if let y = yesterdayStart, cal.isDate(dayStart, inSameDayAs: y) { return "昨天" }
      let c = cal.dateComponents([.month, .day, .weekday], from: dayStart)
      let mmdd = String(format: "%02d-%02d", c.month ?? 0, c.day ?? 0)
      let wdIdx = max(0, min(6, (c.weekday ?? 1) - 1))
      return "\(mmdd) \(weekdays[wdIdx])"
    }

    var groups: [CompletedTaskDayGroup] = []
    var indexById: [String: Int] = [:]

    for card in cards {
      let dayStart = cal.startOfDay(for: card.completedAt)
      let key = dayKey(for: dayStart, timeZone: timeZone)
      if let idx = indexById[key] {
        groups[idx].cards.append(card)
        if totalCountsByDay == nil {
          groups[idx].totalCount = groups[idx].cards.count
        }
      } else {
        indexById[key] = groups.count
        groups.append(CompletedTaskDayGroup(
          id: key,
          date: dayStart,
          dayLabel: label(for: dayStart),
          totalCount: totalCountsByDay?[key] ?? 1,
          cards: [card]
        ))
      }
    }
    return groups
  }

  /// 紧凑卡片右侧完成时间：今天显示 HH:mm，否则 MM-dd HH:mm
  static func completedTimeText(
    _ completedAt: Date,
    now: Date = Date(),
    timeZone: TimeZone = .current
  ) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let f = DateFormatter()
    f.calendar = cal
    f.timeZone = timeZone
    f.dateFormat = cal.isDate(completedAt, inSameDayAs: now) ? "HH:mm" : "MM-dd HH:mm"
    return f.string(from: completedAt)
  }

  /// 格式化卡片「开始 → 完成」区间：跨日显示双边 MM-dd HH:mm，缺失开始显示「— → 完成时刻」
  static func timeRangeText(
    startedAt: Date?,
    completedAt: Date,
    range: AssistantTimelineRange,
    now: Date = Date(),
    timeZone: TimeZone = .current
  ) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone

    let hm = DateFormatter()
    hm.calendar = cal
    hm.timeZone = timeZone
    hm.dateFormat = "HH:mm"

    let mdhm = DateFormatter()
    mdhm.calendar = cal
    mdhm.timeZone = timeZone
    mdhm.dateFormat = "MM-dd HH:mm"

    let interval = range.dateInterval(now: now, calendar: cal)
    let matchesSingleDay = range.isSingleDay(calendar: cal) && completedAt >= interval.start && completedAt < interval.end
    guard let start = startedAt else {
      let endStr = matchesSingleDay ? hm.string(from: completedAt) : mdhm.string(from: completedAt)
      return "— → \(endStr)"
    }

    if !cal.isDate(start, inSameDayAs: completedAt) {
      return "\(mdhm.string(from: start)) → \(mdhm.string(from: completedAt))"
    }
    if matchesSingleDay {
      return "\(hm.string(from: start)) → \(hm.string(from: completedAt))"
    }
    return "\(mdhm.string(from: start)) → \(hm.string(from: completedAt))"
  }

  /// 详情弹窗使用的完整日期时间格式
  static func fullDateTime(_ date: Date?, timeZone: TimeZone = .current) -> String {
    guard let date else { return "—" }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let f = DateFormatter()
    f.calendar = cal
    f.timeZone = timeZone
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f.string(from: date)
  }
}

/// 一次「今天 / 近 7 天」成果页的完整快照
struct ResultsSnapshot: Equatable, Sendable {
  var range: AssistantTimelineRange
  var generatedAt: Date
  var completedTasks: Int
  var deployCount: Int
  var deployLabels: [String]
  var activeAgentCount: Int
  var totalUsage: SessionTokenUsage
  var projects: [ProjectResult]
  var tools: [ToolResult]
  var roles: [RoleResult]
  var accounts: [AccountResult]
  var entries: [WorkEntry]
  /// 拿不到 token 数的条目数量（不含「已计入大脑」的任务）
  var missingTokenEntries: Int
  /// 哪些工具存在「完全拿不到 token 数」的情况（供口径角落注明）
  var unavailableTools: [AITool]
  /// 整体任务耗时摘要（含上期环比）
  var durationSummary: DurationSummary
  /// 按项目任务耗时分布（按平均耗时降序）
  var projectDurations: [ProjectDurationResult]
  /// 按工具任务耗时分布（Claude / Codex / agy，按平均耗时降序）
  var toolDurations: [ToolDurationResult]
  /// 5 档耗时分桶分布
  var durationBuckets: [DurationBucket]
  /// 近 7 天每日平均耗时序列（含今天共 7 天）
  var dailyDurations: [DailyDurationPoint]
  /// 已完成任务卡片（真实 merge/deploy 合并返工后，默认按完成时间倒序）
  var completedCards: [CompletedTaskCard] = []
  /// 本次快照的 Token 汇总是否直接来自「知量」（Quotlet）本地导出接口
  var usesZhiliangTokens: Bool = false

  static func empty(range: AssistantTimelineRange) -> ResultsSnapshot {
    ResultsSnapshot(
      range: range,
      generatedAt: Date(),
      completedTasks: 0,
      deployCount: 0,
      deployLabels: [],
      activeAgentCount: 0,
      totalUsage: .zero,
      projects: [],
      tools: [],
      roles: [],
      accounts: [],
      entries: [],
      missingTokenEntries: 0,
      unavailableTools: [],
      durationSummary: .empty,
      projectDurations: [],
      toolDurations: [],
      durationBuckets: DurationBucket.emptyBuckets,
      dailyDurations: [],
      completedCards: []
    )
  }

  var isEmpty: Bool {
    completedTasks == 0 && deployCount == 0 && entries.isEmpty && completedCards.isEmpty
  }

  /// 独立完成任务数（已完成任务卡片中不含发版）
  var completedUniqueTaskCount: Int {
    completedCards.filter { !$0.isDeploy }.count
  }

  /// 完成卡片涉及的项目数（无完成卡片时回退到有成果/会话的项目数）
  var involvedProjectCount: Int {
    let cardProjects = Set(completedCards.map(\.project))
    return cardProjects.isEmpty ? projects.count : cardProjects.count
  }

  /// 合并返工的额外次数总计
  var totalReworkCount: Int {
    completedCards.reduce(0) { $0 + $1.reworkCount }
  }
}

// MARK: - 成果聚合器（纯函数逻辑，方便在后台线程运行与单测）

enum ResultsAggregator {

  /// 单任务耗时异常值阈值：超过 3 小时（10800 秒）视为挂起或过夜任务，不计入平均与中位耗时
  static let durationOutlierThreshold: TimeInterval = 10_800

  static func build(
    events: [HaiyinEvent],
    members: [MemberRecord],
    config: HaiyinConfig,
    range: AssistantTimelineRange,
    laneColorMap: [String: Int],
    now: Date = Date(),
    timeZone: TimeZone = .current,
    taskTitles: [String: [String: String]] = [:],
    zhiliang: ZhiliangAPIStats? = nil
  ) -> ResultsSnapshot {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let todayStart = cal.startOfDay(for: now)
    let interval = range.dateInterval(now: now, calendar: cal)
    let startDate = interval.start
    let endDate = interval.end
    let tokenSince: Date? = (range == .all) ? nil : startDate
    let tokenUntil: Date? = (range == .all) ? nil : endDate.addingTimeInterval(-0.001)

    let idFmt = DateFormatter()
    idFmt.calendar = cal
    idFmt.timeZone = timeZone
    idFmt.dateFormat = "yyyy-MM-dd"
    let rangeSinceDay: String? = (range == .all) ? nil : idFmt.string(from: startDate)
    let rangeUntilDay: String? = (range == .all) ? nil : idFmt.string(from: endDate.addingTimeInterval(-0.001))
    let resolvedZhiliang: ZhiliangAPIStats? = zhiliang ?? ZhiliangUsageReader.fetchStats(
      sinceDay: rangeSinceDay,
      untilDay: rangeUntilDay
    )

    let hidden = Set(config.hiddenProjects)
    let memberById = Dictionary(members.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
    let memberByName = Dictionary(members.map { ($0.name, $0) }, uniquingKeysWith: { _, b in b })
    let daysBack: Int = {
      switch range {
      case .today: return 2
      case .yesterday: return 3
      case .week: return 8
      case .custom:
        let span = Int(ceil(max(0, now.timeIntervalSince(startDate)) / 86_400.0)) + 2
        return min(365, max(2, span))
      case .all:
        if let earliest = events.compactMap({ $0.date ?? HaiyinTime.parse($0.ts) }).min() {
          let span = Int(ceil(now.timeIntervalSince(earliest) / 86_400.0)) + 2
          return min(365, max(30, span))
        }
        return 90
      }
    }()
    // 扫描时间窗内的会话文件，供合并后被 forget 的工人兜底定位（已走 SQLite cwd 缓存）
    let discovered = SessionFileLocator.discoverRecentSessions(since: startDate, daysBack: daysBack)
    // 一次性预加载 hooks 状态，避免循环内反复扫描 ~/.haiyin/hooks/state/
    let hookStates = HookStore.shared.loadStates()
    var resolvedFileByMemberId: [String: String?] = [:]
    func resolveSessionFile(for member: MemberRecord) -> String? {
      if let cached = resolvedFileByMemberId[member.id] {
        return cached
      }
      let resolved = SessionFileLocator.resolveFile(for: member, hookStates: hookStates)
      resolvedFileByMemberId[member.id] = resolved
      return resolved
    }

    func eventDate(_ e: HaiyinEvent) -> Date? {
      e.date ?? HaiyinTime.parse(e.ts)
    }

    // 1. 全量排序事件并建 dispatch 历史，用于精确算任务耗时（哪怕昨天派活今天合并）
    let sortedAll = events.sorted { (eventDate($0) ?? .distantPast) < (eventDate($1) ?? .distantPast) }
    var dispatchHistory: [String: [Date]] = [:]
    for e in sortedAll where e.kind == "dispatch" {
      guard let d = eventDate(e), let p = e.project, !p.isEmpty, let t = e.task, !t.isEmpty else { continue }
      let key = p + "|" + TaskID.base(t)
      if let prev = dispatchHistory[key]?.last, d.timeIntervalSince(prev) < 90 { continue }
      dispatchHistory[key, default: []].append(d)
    }

    // 2. 项目色序分配：先复用完成时间线的色序，未出现的项目顺序续编
    var colorIndexByProject = laneColorMap
    var nextColorIdx = (laneColorMap.values.max() ?? -1) + 1
    func colorIndex(for project: String) -> Int {
      if let idx = colorIndexByProject[project] { return idx }
      let idx = nextColorIdx
      nextColorIdx += 1
      colorIndexByProject[project] = idx
      return idx
    }

    var entries: [WorkEntry] = []
    var countedSessionFiles = Set<String>()
    var countedSessionToolByFile: [String: AITool] = [:]
    var activeAgentIds = Set<String>()
    var deployCount = 0
    var deployCountByProject: [String: Int] = [:]
    var deployLabels: [String] = []
    var referencedBrainIds = Set<String>()
    var referencedDeployMembers: [(member: MemberRecord, event: HaiyinEvent)] = []
    var seenDeployMemberIds = Set<String>()

    // 3. 收集时间范围内的 merge（已完成任务）与 deploy（发版）
    for e in sortedAll {
      guard let d = eventDate(e), d >= startDate, d < endDate else { continue }
      let rawProj = e.project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard !rawProj.isEmpty, HaiyinPaths.isUsableProjectName(rawProj), !hidden.contains(rawProj) else { continue }

      if e.kind == "deploy" {
        deployCount += 1
        deployCountByProject[rawProj, default: 0] += 1
        let brief = cleanTitle(e.text ?? "", task: nil)
        if !brief.isEmpty {
          deployLabels.append(brief)
        } else {
          deployLabels.append(config.projectLabel(rawProj))
        }
        if let by = e.by?.trimmingCharacters(in: .whitespacesAndNewlines), !by.isEmpty {
          if let m = memberById[by] ?? memberByName[by] {
            if m.role == .brain {
              referencedBrainIds.insert(m.id)
            } else if seenDeployMemberIds.insert(m.id).inserted {
              referencedDeployMembers.append((m, e))
            }
          }
        }
        continue
      }

      guard e.kind == "merge" else { continue }
      let taskRaw = e.task?.trimmingCharacters(in: .whitespacesAndNewlines)
      let taskCode = (taskRaw?.isEmpty == false) ? taskRaw : nil
      let agentRaw = e.agent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let byRaw = e.by?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

      if let bm = memberById[byRaw], bm.role == .brain {
        referencedBrainIds.insert(bm.id)
      }

      // 耗时
      var duration: TimeInterval? = nil
      if let t = taskCode {
        let key = rawProj + "|" + TaskID.base(t)
        if let start = dispatchHistory[key]?.last(where: { $0 <= d }) {
          duration = max(0, d.timeIntervalSince(start))
        }
      }

      // 大脑直接完成的任务（没有派工人 agent）
      if agentRaw.isEmpty {
        let brainMember = memberById[byRaw] ?? members.first(where: { $0.role == .brain && $0.project == rawProj })
        let brainId = brainMember?.id ?? (byRaw.isEmpty ? "brain-\(rawProj)" : byRaw)
        if let bm = brainMember { referencedBrainIds.insert(bm.id) }
        activeAgentIds.insert(brainId)
        entries.append(WorkEntry(
          id: "task-\(e.line)-\(e.ts)",
          category: .task,
          project: rawProj,
          projectDisplayName: config.projectLabel(rawProj),
          projectColorIndex: colorIndex(for: rawProj),
          taskCode: taskCode,
          title: cleanTitle(e.text ?? "", task: taskCode),
          agentId: brainId,
          agentDisplayName: brainMember?.name ?? (byRaw.isEmpty ? "大脑" : byRaw),
          tool: brainMember?.tool ?? inferTool(from: brainId),
          role: .brain,
          account: brainMember?.account,
          date: d,
          durationSeconds: duration,
          usage: nil,
          tokenNote: "大脑直接完成，token 已合并计入大脑会话（不重复计算）",
          countedInBrain: true,
          sessionFile: nil
        ))
        continue
      }

      let member = memberById[agentRaw] ?? memberByName[agentRaw]
      let tool = member?.tool ?? inferTool(from: agentRaw)
      let role = member?.role ?? .worker
      let displayName = member?.name ?? agentRaw
      let account = member?.account
      activeAgentIds.insert(member?.id ?? agentRaw)

      // 定位会话文件：先查成员记录，再按 worktree 路径兜底（找回已 forget 的工人）
      var sessionFile = member.flatMap { resolveSessionFile(for: $0) }
      if sessionFile == nil, let t = taskCode {
        sessionFile = SessionFileLocator.matchWorktreeSession(
          project: rawProj,
          task: t,
          toolHint: tool == .unknown ? nil : tool,
          in: discovered
        )?.file
      }

      var usage: SessionTokenUsage? = nil
      var note: String? = nil
      if let sf = sessionFile {
        let std = (sf as NSString).standardizingPath
        if countedSessionFiles.contains(std) {
          // 同一会话文件完成了多个任务时，避免总 token 被重复累加
          usage = nil
          note = "与同会话另一条目共用记录，不重复计算"
        } else {
          // 优先从知量 127.0.0.1 API 的 sessions 直接取值，未命中时回退本地 SQLite 缓存
          if let zSess = resolvedZhiliang?.matchSession(conversationId: member?.conversationId, sessionFile: std),
             zSess.usage.totalTokens > 0 {
            usage = zSess.usage
            countedSessionFiles.insert(std)
            countedSessionToolByFile[std] = tool
          } else {
            // 专职工人会话：优先统计时间窗内；若昨晚干完今早合并导致窗内为 nil，则取该任务完整会话消耗
            let inWindow = TokenStats.readUsage(file: std, tool: tool, since: tokenSince, until: tokenUntil, timeZone: timeZone)
            let resolved = inWindow ?? ((tokenSince != nil && role == .worker) ? TokenStats.readUsage(file: std, tool: tool, since: nil, until: nil, timeZone: timeZone) : nil)
            if let resolved {
              usage = resolved
              countedSessionFiles.insert(std)
              countedSessionToolByFile[std] = tool
            } else {
              note = "本地会话文件里没有可统计的 token 记录"
            }
          }
        }
      } else {
        note = "未找到该成员对应的本地会话文件"
      }

      entries.append(WorkEntry(
        id: "task-\(e.line)-\(e.ts)",
        category: .task,
        project: rawProj,
        projectDisplayName: config.projectLabel(rawProj),
        projectColorIndex: colorIndex(for: rawProj),
        taskCode: taskCode,
        title: cleanTitle(e.text ?? "", task: taskCode),
        agentId: member?.id ?? agentRaw,
        agentDisplayName: displayName,
        tool: tool,
        role: role,
        account: account,
        date: d,
        durationSeconds: duration,
        usage: usage,
        tokenNote: note,
        countedInBrain: false,
        sessionFile: sessionFile
      ))
    }

    // 4. 补入大脑会话、投产会话、验收会话（只要在时间范围内有真实活动，且会话文件未被计过）
    var extraMembers: [(member: MemberRecord, category: WorkEntry.Category, label: String, date: Date)] = []
    var seenExtraIds = Set<String>()

    // 4a. 明确参与过发版的投产会话
    for pair in referencedDeployMembers {
      let m = pair.member
      guard seenExtraIds.insert(m.id).inserted else { continue }
      let brief = cleanTitle(pair.event.text ?? "", task: nil)
      extraMembers.append((m, .deploy, brief.isEmpty ? m.name : "发版 · \(brief)", eventDate(pair.event) ?? now))
    }

    // 4b. members.json 里时间窗口内活跃的大脑、投产、验收会话
    for m in members {
      let upd = HaiyinTime.parse(m.updatedAt)
      let isReferencedBrain = referencedBrainIds.contains(m.id)
      let isInRange = (upd.map { $0 >= startDate } ?? false) || isReferencedBrain
      guard isInRange else { continue }
      guard seenExtraIds.insert(m.id).inserted else { continue }

      let isShip = m.name.contains("投产") || m.id.lowercased().contains("ship") || m.id.lowercased().contains("deploy")
      if m.role == .brain {
        let proj = (m.project?.isEmpty == false) ? m.project! : "haiyin"
        let title = "\(config.projectLabel(proj)) · 大脑调度与合并"
        extraMembers.append((m, .brain, title, upd ?? now))
      } else if isShip {
        extraMembers.append((m, .deploy, m.name, upd ?? now))
      } else if m.role == .qa {
        extraMembers.append((m, .qa, m.name, upd ?? now))
      }
    }

    for item in extraMembers {
      let m = item.member
      let proj = (m.project?.isEmpty == false && HaiyinPaths.isUsableProjectName(m.project!))
        ? m.project!
        : "haiyin"
      if hidden.contains(proj) { continue }

      let sf = resolveSessionFile(for: m)
      var usage: SessionTokenUsage? = nil
      var note: String? = nil
      if let sf {
        let std = (sf as NSString).standardizingPath
        if countedSessionFiles.contains(std) { continue }
        // 大脑与长期会话按时间窗过滤（全部范围传 nil 复用 SQLite 缓存）
        if let u = TokenStats.readUsage(file: std, tool: m.tool, since: tokenSince, until: tokenUntil, timeZone: timeZone) {
          usage = u
          countedSessionFiles.insert(std)
          countedSessionToolByFile[std] = m.tool
        } else {
          // 大脑或验收员如果在窗口内没有任何新 token，且不是本次事件直接关联的，则跳过以免干扰视图
          if item.category == .qa && !referencedBrainIds.contains(m.id) { continue }
          note = "本时间段内未读到新的本地 token 记录"
        }
      } else {
        if item.category == .qa { continue }
        note = "未找到本地会话文件"
      }

      // 没用到 token 也没参与今天发版的历史大脑跳过
      if usage == nil && item.category == .brain && !referencedBrainIds.contains(m.id) {
        continue
      }

      activeAgentIds.insert(m.id)
      let tag: String? = {
        switch item.category {
        case .brain: return "大脑"
        case .deploy: return "投产"
        case .qa: return "验收"
        case .task: return nil
        }
      }()
      entries.append(WorkEntry(
        id: "extra-\(item.category.rawValue)-\(m.id)",
        category: item.category,
        project: proj,
        projectDisplayName: config.projectLabel(proj),
        projectColorIndex: colorIndex(for: proj),
        taskCode: tag,
        title: item.label,
        agentId: m.id,
        agentDisplayName: m.name,
        tool: m.tool,
        role: m.role,
        account: m.account,
        date: item.date,
        durationSeconds: nil,
        usage: usage,
        tokenNote: note,
        countedInBrain: false,
        sessionFile: sf
      ))
    }

    // 5. 聚合汇总：总计 / 按项目 / 按工具 / 按角色 / 按账号
    var totalUsage = SessionTokenUsage.zero
    var missingTokenEntries = 0

    struct ProjAcc {
      var displayName: String
      var colorIndex: Int
      var tasks: Int = 0
      var deploys: Int = 0
      var usage: SessionTokenUsage = .zero
      var known: Int = 0
      var missing: Int = 0
      var validDurations: [TimeInterval] = []
    }
    var projMap: [String: ProjAcc] = [:]

    struct ToolAcc {
      var tasks: Int = 0
      var sessions: Set<String> = []
      var usage: SessionTokenUsage = .zero
      var known: Int = 0
      var missing: Int = 0
    }
    var toolMap: [AITool: ToolAcc] = [:]

    struct RoleAcc {
      var count: Int = 0
      var usage: SessionTokenUsage = .zero
    }
    var roleMap: [WorkEntry.Category: RoleAcc] = [:]

    struct AccountAcc {
      var tool: AITool
      var sessions: Set<String> = []
      var usage: SessionTokenUsage = .zero
    }
    var accMap: [String: AccountAcc] = [:]

    // 先把仅有发版的项目也放进 projMap
    for (p, dc) in deployCountByProject {
      projMap[p] = ProjAcc(
        displayName: config.projectLabel(p),
        colorIndex: colorIndex(for: p),
        tasks: 0,
        deploys: dc
      )
    }

    for entry in entries {
      var p = projMap[entry.project] ?? ProjAcc(
        displayName: entry.projectDisplayName,
        colorIndex: entry.projectColorIndex,
        tasks: 0,
        deploys: deployCountByProject[entry.project] ?? 0
      )
      if entry.category == .task {
        p.tasks += 1
        if let d = entry.durationSeconds, d <= durationOutlierThreshold {
          p.validDurations.append(d)
        }
      }

      var t = toolMap[entry.tool] ?? ToolAcc()
      if entry.category == .task { t.tasks += 1 }
      t.sessions.insert(entry.agentId)

      var r = roleMap[entry.category] ?? RoleAcc()
      r.count += 1

      if let u = entry.usage {
        totalUsage = totalUsage + u
        p.usage = p.usage + u
        p.known += 1
        t.usage = t.usage + u
        t.known += 1
        r.usage = r.usage + u

        if let acc = entry.account, !acc.isEmpty {
          var a = accMap[acc] ?? AccountAcc(tool: entry.tool)
          a.sessions.insert(entry.agentId)
          a.usage = a.usage + u
          accMap[acc] = a
        }
      } else if !entry.countedInBrain {
        missingTokenEntries += 1
        p.missing += 1
        t.missing += 1
      }

      projMap[entry.project] = p
      toolMap[entry.tool] = t
      roleMap[entry.category] = r
    }

    var projects: [ProjectResult] = projMap.map { key, v in
      let totalDur = v.validDurations.reduce(0, +)
      return ProjectResult(
        project: key,
        displayName: v.displayName,
        colorIndex: v.colorIndex,
        taskCount: v.tasks,
        deployCount: v.deploys,
        usage: v.usage,
        knownEntryCount: v.known,
        missingEntryCount: v.missing,
        validDurationTaskCount: v.validDurations.count,
        totalDurationSeconds: totalDur,
        averageDurationSeconds: averageDuration(v.validDurations)
      )
    }

    // 若知量 127.0.0.1 API 可用，用知量数据对齐「按项目成果」并严格聚合到已配置工作区
    let configuredWorkspaces = config.workspaces.filter { !hidden.contains($0.name) }
    let configuredSet = Set(configuredWorkspaces.map(\.name))

    if let zl = resolvedZhiliang, (!zl.byProject.isEmpty || !zl.sessions.isEmpty) {
      var projByKey = Dictionary(uniqueKeysWithValues: projects.map { ($0.project, $0) })
      for k in projByKey.keys {
        projByKey[k]?.usage = .zero
      }

      // 建立知量项目名 / 路径 → 海印工作区 key 的映射（工作区名 / 路径末段 / 中文展示名）
      var aliasToWorkspace: [String: String] = [:]
      for ws in configuredWorkspaces {
        aliasToWorkspace[ws.name.lowercased()] = ws.name
        let last = URL(fileURLWithPath: ws.fullPath).lastPathComponent.lowercased()
        if !last.isEmpty { aliasToWorkspace[last] = ws.name }
        if let dn = ws.displayName, !dn.isEmpty { aliasToWorkspace[dn.lowercased()] = ws.name }
      }
      // 兼容旧名：agent-desk → haiyin（若工作区里有 haiyin）
      if configuredSet.contains("haiyin") {
        aliasToWorkspace["agent-desk"] = "haiyin"
      }

      // 1) 从知量 sessions 的 cwd 反推 worktree 子目录名 → 真正所属工作区（如 T90-agy → haiyin）
      var worktreeDirToWorkspace: [String: String] = [:]
      for s in zl.sessions {
        guard let cwd = s.cwd, !cwd.isEmpty else { continue }
        let inferred = MemberStore.inferProjectName(path: cwd)
        guard !inferred.isEmpty, let wsKey = aliasToWorkspace[inferred.lowercased()] else { continue }
        worktreeDirToWorkspace[s.project.lowercased()] = wsKey
        let last = URL(fileURLWithPath: cwd).lastPathComponent.lowercased()
        if !last.isEmpty { worktreeDirToWorkspace[last] = wsKey }
      }

      for zp in zl.byProject where zp.total > 0 {
        let low = zp.project.lowercased()
        guard let mappedKey = aliasToWorkspace[low] ?? worktreeDirToWorkspace[low] else {
          // 非工作区项目（临时目录、散落目录等）不进入「按项目成果」
          continue
        }
        if hidden.contains(mappedKey) { continue }
        if var cur = projByKey[mappedKey] {
          cur.usage = cur.usage + zp.usage
          cur.knownEntryCount = max(cur.knownEntryCount, 1)
          projByKey[mappedKey] = cur
        } else {
          projByKey[mappedKey] = ProjectResult(
            project: mappedKey,
            displayName: config.projectLabel(mappedKey),
            colorIndex: colorIndex(for: mappedKey),
            taskCount: 0,
            deployCount: 0,
            usage: zp.usage,
            knownEntryCount: 1,
            missingEntryCount: 0
          )
        }
      }
      projects = Array(projByKey.values)
    }

    // 只要配置了工作区，「按项目成果」严格只展示已配置的工作区项目
    if !configuredSet.isEmpty {
      projects = projects.filter { configuredSet.contains($0.project) }
    }

    projects.sort { a, b in
      if a.usage.totalTokens != b.usage.totalTokens { return a.usage.totalTokens > b.usage.totalTokens }
      if a.taskCount != b.taskCount { return a.taskCount > b.taskCount }
      return a.displayName < b.displayName
    }

    let toolOrder: [AITool] = [.claude, .codex, .agy]
    var tools: [ToolResult] = []
    var unavailableTools: [AITool] = []
    for tl in toolOrder {
      guard let v = toolMap[tl] else { continue }
      let tr = ToolResult(
        tool: tl,
        taskCount: v.tasks,
        sessionCount: v.sessions.count,
        usage: v.usage,
        knownCount: v.known,
        missingCount: v.missing
      )
      tools.append(tr)
      if !tr.hasKnownToken && tr.missingCount > 0 {
        unavailableTools.append(tl)
      }
    }
    tools.sort { a, b in
      if a.usage.totalTokens != b.usage.totalTokens { return a.usage.totalTokens > b.usage.totalTokens }
      return a.sessionCount > b.sessionCount
    }

    let roleDefs: [(WorkEntry.Category, String)] = [
      (.task, "工人开发"),
      (.brain, "大脑调度"),
      (.deploy, "投产发版"),
      (.qa, "验收把关"),
    ]
    let roles: [RoleResult] = roleDefs.compactMap { cat, label in
      guard let v = roleMap[cat], v.count > 0 else { return nil }
      return RoleResult(category: cat, label: label, count: v.count, usage: v.usage)
    }

    let accounts: [AccountResult] = accMap.map { key, v in
      AccountResult(account: key, tool: v.tool, sessionCount: v.sessions.count, usage: v.usage)
    }.sorted { $0.usage.totalTokens > $1.usage.totalTokens }

    let completedTasks = entries.filter { $0.category == .task }.count

    // 6. 任务耗时分析与环比（仅正式开发任务，剔除超 3 小时挂起异常值）
    struct DurationSample {
      var project: String
      var displayName: String
      var colorIndex: Int
      var tool: AITool
      var date: Date
      var seconds: TimeInterval
    }

    // 6a. 本期正式任务耗时样本
    var curValid: [DurationSample] = []
    var curOutliersByProject: [String: Int] = [:]
    var curOutliersByTool: [AITool: Int] = [:]
    var curOutlierTotal = 0
    for entry in entries where entry.category == .task {
      guard let dur = entry.durationSeconds else { continue }
      if dur > durationOutlierThreshold {
        curOutlierTotal += 1
        curOutliersByProject[entry.project, default: 0] += 1
        curOutliersByTool[entry.tool, default: 0] += 1
      } else {
        curValid.append(DurationSample(
          project: entry.project,
          displayName: entry.projectDisplayName,
          colorIndex: entry.projectColorIndex,
          tool: entry.tool,
          date: entry.date,
          seconds: dur
        ))
      }
    }

    // 6b. 辅助：从全量事件中提取指定时间窗口 [winStart, winEnd) 内的正式任务耗时
    func extractTaskDurations(from winStart: Date, to winEnd: Date?) -> (valid: [DurationSample], outliers: [(date: Date, project: String, tool: AITool)]) {
      var validList: [DurationSample] = []
      var outlierList: [(Date, String, AITool)] = []
      for e in sortedAll where e.kind == "merge" {
        guard let d = eventDate(e), d >= winStart else { continue }
        if let end = winEnd, d >= end { continue }
        let rawProj = e.project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawProj.isEmpty, HaiyinPaths.isUsableProjectName(rawProj), !hidden.contains(rawProj) else { continue }
        let taskRaw = e.task?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let taskCode = (taskRaw?.isEmpty == false) ? taskRaw : nil else { continue }
        let key = rawProj + "|" + TaskID.base(taskCode)
        guard let start = dispatchHistory[key]?.last(where: { $0 <= d }) else { continue }
        let dur = max(0, d.timeIntervalSince(start))

        let agentRaw = e.agent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let byRaw = e.by?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTool: AITool
        if agentRaw.isEmpty {
          let brainMember = memberById[byRaw] ?? members.first(where: { $0.role == .brain && $0.project == rawProj })
          let brainId = brainMember?.id ?? (byRaw.isEmpty ? "brain-\(rawProj)" : byRaw)
          resolvedTool = brainMember?.tool ?? inferTool(from: brainId)
        } else {
          let member = memberById[agentRaw] ?? memberByName[agentRaw]
          resolvedTool = member?.tool ?? inferTool(from: agentRaw)
        }

        if dur > durationOutlierThreshold {
          outlierList.append((d, rawProj, resolvedTool))
        } else {
          validList.append(DurationSample(
            project: rawProj,
            displayName: config.projectLabel(rawProj),
            colorIndex: colorIndex(for: rawProj),
            tool: resolvedTool,
            date: d,
            seconds: dur
          ))
        }
      }
      return (validList, outlierList)
    }

    // 上期基准窗口：紧挨在当前区间之前的等长天数；「全部」无上期环比
    let prevInterval = range.previousDateInterval(now: now, calendar: cal)
    let prevValid: [DurationSample] = prevInterval.map { extractTaskDurations(from: $0.start, to: $0.end).valid } ?? []

    let curAllSeconds = curValid.map(\.seconds)
    let prevAllSeconds = prevValid.map(\.seconds)
    let curAvg = averageDuration(curAllSeconds)
    let prevAvg = averageDuration(prevAllSeconds)

    let durationSummary = DurationSummary(
      validCount: curValid.count,
      outlierCount: curOutlierTotal,
      totalSeconds: curAllSeconds.reduce(0, +),
      averageSeconds: curAvg,
      medianSeconds: medianDuration(curAllSeconds),
      minSeconds: curAllSeconds.min(),
      maxSeconds: curAllSeconds.max(),
      previousValidCount: prevValid.count,
      previousAverageSeconds: prevAvg,
      changePercent: changePercent(current: curAvg, previous: prevAvg)
    )

    // 6c. 按项目耗时分布（含环比，按平均耗时降序）
    let curByProj = Dictionary(grouping: curValid, by: \.project)
    let prevByProj = Dictionary(grouping: prevValid, by: \.project)
    let projectDurations: [ProjectDurationResult] = curByProj.compactMap { proj, list in
      let secs = list.map(\.seconds)
      guard let avg = averageDuration(secs), let med = medianDuration(secs), let first = list.first else { return nil }
      let prevAvgProj = averageDuration((prevByProj[proj] ?? []).map(\.seconds))
      return ProjectDurationResult(
        project: proj,
        displayName: first.displayName,
        colorIndex: first.colorIndex,
        validCount: list.count,
        outlierCount: curOutliersByProject[proj] ?? 0,
        totalSeconds: secs.reduce(0, +),
        averageSeconds: avg,
        medianSeconds: med,
        previousAverageSeconds: prevAvgProj,
        changePercent: changePercent(current: avg, previous: prevAvgProj)
      )
    }.sorted { a, b in
      if a.averageSeconds != b.averageSeconds { return a.averageSeconds > b.averageSeconds }
      if a.validCount != b.validCount { return a.validCount > b.validCount }
      return a.displayName < b.displayName
    }

    // 6d. 按工具耗时分布（Claude / Codex / agy，按平均耗时降序）
    let curByTool = Dictionary(grouping: curValid, by: \.tool)
    let prevByTool = Dictionary(grouping: prevValid, by: \.tool)
    let toolDurations: [ToolDurationResult] = toolOrder.compactMap { tl in
      guard let list = curByTool[tl], !list.isEmpty else { return nil }
      let secs = list.map(\.seconds)
      guard let avg = averageDuration(secs), let med = medianDuration(secs) else { return nil }
      let prevAvgTool = averageDuration((prevByTool[tl] ?? []).map(\.seconds))
      return ToolDurationResult(
        tool: tl,
        validCount: list.count,
        outlierCount: curOutliersByTool[tl] ?? 0,
        totalSeconds: secs.reduce(0, +),
        averageSeconds: avg,
        medianSeconds: med,
        previousAverageSeconds: prevAvgTool,
        changePercent: changePercent(current: avg, previous: prevAvgTool)
      )
    }.sorted { a, b in
      if a.averageSeconds != b.averageSeconds { return a.averageSeconds > b.averageSeconds }
      return a.validCount > b.validCount
    }

    // 6e. 5 档耗时分桶
    var bucketCounts: [DurationBucket.Kind: Int] = [:]
    for s in curValid {
      bucketCounts[DurationBucket.Kind.classify(s.seconds), default: 0] += 1
    }
    let durationBuckets: [DurationBucket] = DurationBucket.Kind.allCases.map { kind in
      DurationBucket(kind: kind, count: bucketCounts[kind] ?? 0)
    }

    // 6f. 每日三指标序列（任务数量 / 任务耗时 / Token 消耗）：近 7 天固定 7 天；自定义多日最多展示 31 天；其余回退近 7 天
    let seriesDays: [Date] = {
      if case .custom = range, let bounds = range.dayBounds(now: now, calendar: cal),
         let count = range.dayCount(now: now, calendar: cal), count > 1 {
        let span = min(count, 31)
        let first = cal.date(byAdding: .day, value: -(span - 1), to: bounds.end) ?? bounds.start
        return (0..<span).compactMap { cal.date(byAdding: .day, value: $0, to: first) }
      }
      if range == .all {
        return (-13...0).compactMap { cal.date(byAdding: .day, value: $0, to: todayStart) }
      }
      return (-6...0).compactMap { cal.date(byAdding: .day, value: $0, to: todayStart) }
    }()
    let seriesStart = seriesDays.first ?? todayStart
    let seriesEndExclusive = seriesDays.last.flatMap { cal.date(byAdding: .day, value: 1, to: $0) }
    let seriesExtracted: (valid: [DurationSample], outliers: [(date: Date, project: String, tool: AITool)]) = {
      if range == .week || (range.isCustom && seriesStart == startDate && seriesEndExclusive == endDate) {
        // 与本期范围完全一致时，直接复用本期样本
        var outList: [(Date, String, AITool)] = []
        for entry in entries where entry.category == .task && entry.isDurationOutlier {
          outList.append((entry.date, entry.project, entry.tool))
        }
        return (curValid, outList)
      } else {
        return extractTaskDurations(from: seriesStart, to: seriesEndExclusive)
      }
    }()

    let usesZhiliang = (resolvedZhiliang != nil && !(resolvedZhiliang?.isEmpty ?? true))

    if let zl = resolvedZhiliang, !zl.isEmpty {
      // 总 Token 与按工具 Token 直接以知量 127.0.0.1 API 为准，100% 保持一致
      if zl.total.total > 0 {
        totalUsage = zl.total.usage
      }
      if !zl.bySource.isEmpty {
        var existingByTool = Dictionary(uniqueKeysWithValues: tools.map { ($0.tool, $0) })
        for zs in zl.bySource where zs.total > 0 {
          let tl = zs.tool
          guard tl != .unknown else { continue }
          if var cur = existingByTool[tl] {
            cur.usage = zs.usage
            cur.knownCount = max(cur.knownCount, 1)
            existingByTool[tl] = cur
          } else {
            existingByTool[tl] = ToolResult(
              tool: tl,
              taskCount: 0,
              sessionCount: max(1, zs.requests > 0 ? 1 : 0),
              usage: zs.usage,
              knownCount: 1,
              missingCount: 0
            )
          }
        }
        tools = Array(existingByTool.values).sorted { a, b in
          if a.usage.totalTokens != b.usage.totalTokens { return a.usage.totalTokens > b.usage.totalTokens }
          return a.sessionCount > b.sessionCount
        }
        unavailableTools = tools.filter { !$0.hasKnownToken && $0.missingCount > 0 }.map(\.tool)
      }
    }

    let labelFmt = DateFormatter()
    labelFmt.calendar = cal
    labelFmt.timeZone = timeZone
    labelFmt.dateFormat = "MM/dd"

    var dayValidMap: [String: [TimeInterval]] = [:]
    for s in seriesExtracted.valid {
      let dayKey = idFmt.string(from: cal.startOfDay(for: s.date))
      dayValidMap[dayKey, default: []].append(s.seconds)
    }
    var dayOutlierMap: [String: Int] = [:]
    for o in seriesExtracted.outliers {
      let dayKey = idFmt.string(from: cal.startOfDay(for: o.date))
      dayOutlierMap[dayKey, default: 0] += 1
    }

    // 每日完成任务总数与发版数
    var dayTaskCountMap: [String: Int] = [:]
    var dayDeployCountMap: [String: Int] = [:]
    for e in sortedAll {
      guard e.kind == "merge" || e.kind == "deploy",
            let d = eventDate(e), d >= seriesStart else { continue }
      if let end = seriesEndExclusive, d >= end { continue }
      let rawProj = e.project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard !rawProj.isEmpty, HaiyinPaths.isUsableProjectName(rawProj), !hidden.contains(rawProj) else { continue }
      let dayKey = idFmt.string(from: cal.startOfDay(for: d))
      if e.kind == "merge" {
        dayTaskCountMap[dayKey, default: 0] += 1
      } else {
        dayDeployCountMap[dayKey, default: 0] += 1
      }
    }

    // 每日 Token 消耗：优先直接读取知量 127.0.0.1 API 的每日汇总，否则回退 SQLite 切片
    var dayTokenMap: [String: SessionTokenUsage] = [:]
    let sinceDayStr = seriesDays.first.map { idFmt.string(from: $0) }
    let untilDayStr = seriesDays.last.map { idFmt.string(from: $0) }
    if let zl = resolvedZhiliang, !zl.daily.isEmpty {
      for item in zl.daily {
        dayTokenMap[item.day] = item.usage
      }
    } else {
      for (filePath, fileTool) in countedSessionToolByFile {
        let dailyRows = TokenStats.readDailyUsage(
          file: filePath,
          tool: fileTool,
          sinceDay: sinceDayStr,
          untilDay: untilDayStr,
          timeZone: timeZone
        )
        for row in dailyRows {
          let u = SessionTokenUsage(
            inputTokens: row.inputTokens,
            outputTokens: row.outputTokens,
            cacheReadTokens: row.cacheReadTokens,
            cacheWriteTokens: row.cacheWriteTokens,
            turns: row.turns
          )
          dayTokenMap[row.day] = (dayTokenMap[row.day] ?? .zero) + u
        }
      }
    }

    var dailyDurations: [DailyDurationPoint] = []
    for dayDate in seriesDays {
      let dayId = idFmt.string(from: dayDate)
      let secs = dayValidMap[dayId] ?? []
      dailyDurations.append(DailyDurationPoint(
        id: dayId,
        date: dayDate,
        label: cal.isDate(dayDate, inSameDayAs: todayStart) ? "今天" : labelFmt.string(from: dayDate),
        validCount: secs.count,
        outlierCount: dayOutlierMap[dayId] ?? 0,
        averageSeconds: averageDuration(secs),
        medianSeconds: medianDuration(secs),
        totalDurationSeconds: secs.reduce(0, +),
        taskCount: dayTaskCountMap[dayId] ?? 0,
        deployCount: dayDeployCountMap[dayId] ?? 0,
        tokenUsage: dayTokenMap[dayId] ?? .zero
      ))
    }

    // 7. 派生「已完成任务」卡片（仅真实 merge / deploy，合并返工，独立去重 Token，不污染原排行/图表）
    let completedCards = buildCompletedCards(
      sortedAll: sortedAll,
      startDate: startDate,
      endDate: endDate,
      tokenSince: tokenSince,
      tokenUntil: tokenUntil,
      timeZone: timeZone,
      members: members,
      memberById: memberById,
      memberByName: memberByName,
      config: config,
      hidden: hidden,
      discovered: discovered,
      resolveSessionFile: resolveSessionFile,
      taskTitles: taskTitles,
      colorIndexForProject: { colorIndex(for: $0) },
      eventDate: eventDate
    )

    return ResultsSnapshot(
      range: range,
      generatedAt: now,
      completedTasks: completedTasks,
      deployCount: deployCount,
      deployLabels: deployLabels,
      activeAgentCount: activeAgentIds.count,
      totalUsage: totalUsage,
      projects: projects,
      tools: tools,
      roles: roles,
      accounts: accounts,
      entries: entries,
      missingTokenEntries: missingTokenEntries,
      unavailableTools: unavailableTools,
      durationSummary: durationSummary,
      projectDurations: projectDurations,
      toolDurations: toolDurations,
      durationBuckets: durationBuckets,
      dailyDurations: dailyDurations,
      completedCards: completedCards,
      usesZhiliangTokens: usesZhiliang
    )
  }

  // MARK: - 已完成任务卡片聚合（独立于原排行/图表）

  private struct DispatchSlot {
    var date: Date
    var agent: String?
    var texts: [String]
  }

  private static func workspaceMeta(for project: String, config: HaiyinConfig) -> (icon: String, colorName: String?) {
    if let ws = config.workspaces.first(where: {
      $0.name == project || URL(fileURLWithPath: $0.fullPath).lastPathComponent == project
    }) {
      let icon = (ws.icon?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "folder.fill"
      let color = ws.color?.trimmingCharacters(in: .whitespacesAndNewlines)
      return (icon, (color?.isEmpty == false) ? color : nil)
    }
    return ("folder.fill", nil)
  }

  private static func lookupTodoTitle(
    project: String,
    taskCode: String?,
    taskTitles: [String: [String: String]]
  ) -> String? {
    guard let code = taskCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty,
          let projMap = taskTitles[project] else { return nil }
    if let exact = projMap[code]?.trimmingCharacters(in: .whitespacesAndNewlines), !exact.isEmpty {
      return exact
    }
    let upper = code.uppercased()
    for (k, v) in projMap where k.uppercased() == upper {
      let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty { return trimmed }
    }
    return nil
  }

  private static func buildCompletedCards(
    sortedAll: [HaiyinEvent],
    startDate: Date,
    endDate: Date,
    tokenSince: Date?,
    tokenUntil: Date?,
    timeZone: TimeZone,
    members: [MemberRecord],
    memberById: [String: MemberRecord],
    memberByName: [String: MemberRecord],
    config: HaiyinConfig,
    hidden: Set<String>,
    discovered: [SessionFileLocator.DiscoveredSession],
    resolveSessionFile: (MemberRecord) -> String?,
    taskTitles: [String: [String: String]],
    colorIndexForProject: (String) -> Int,
    eventDate: (HaiyinEvent) -> Date?
  ) -> [CompletedTaskCard] {
    // 7a. 建立「项目 + 完整任务号」的可信派活索引（不归并不同后缀，90 秒内重复派活保最早时刻并合并候选标题）
    var dispatchByFullTask: [String: [DispatchSlot]] = [:]
    for e in sortedAll where e.kind == "dispatch" {
      guard let d = eventDate(e),
            let rawProj = e.project?.trimmingCharacters(in: .whitespacesAndNewlines), !rawProj.isEmpty,
            let rawTask = e.task?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTask.isEmpty else { continue }
      let key = rawProj + "|" + rawTask.uppercased()
      let agentTrimmed = e.agent?.trimmingCharacters(in: .whitespacesAndNewlines)
      let agentVal = (agentTrimmed?.isEmpty == false) ? agentTrimmed : nil
      let textVal = e.text ?? ""
      if var list = dispatchByFullTask[key], var last = list.last,
         d.timeIntervalSince(last.date) < 90,
         (last.agent == agentVal || agentVal == nil || last.agent == nil) {
        if last.agent == nil { last.agent = agentVal }
        if !textVal.isEmpty { last.texts.append(textVal) }
        list[list.count - 1] = last
        dispatchByFullTask[key] = list
      } else {
        dispatchByFullTask[key, default: []].append(
          DispatchSlot(date: d, agent: agentVal, texts: textVal.isEmpty ? [] : [textVal])
        )
      }
    }

    func matchDispatch(
      project: String,
      taskCode: String?,
      agent: String?,
      after lowerBound: Date?,
      upTo upperBound: Date
    ) -> DispatchSlot? {
      guard let code = taskCode, !code.isEmpty else { return nil }
      let key = project + "|" + code.uppercased()
      guard let slots = dispatchByFullTask[key], !slots.isEmpty else { return nil }
      let eligible = slots.filter { slot in
        guard slot.date <= upperBound else { return false }
        if let lb = lowerBound, slot.date <= lb { return false }
        return true
      }
      guard !eligible.isEmpty else { return nil }
      if let a = agent, !a.isEmpty {
        if let sameAgent = eligible.last(where: { $0.agent == a }) {
          return sameAgent
        }
      }
      return eligible.last
    }

    // 7b. 将全量有效 merge 按「项目 + 完整任务号」分组（无编号独立事件不合并），按最后完成归属范围
    struct MergeGroup {
      var groupKey: String
      var project: String
      var taskCode: String?
      var events: [(event: HaiyinEvent, date: Date)]
    }
    var mergeGroups: [MergeGroup] = []
    var groupIdxByKey: [String: Int] = [:]

    for e in sortedAll where e.kind == "merge" {
      guard let d = eventDate(e) else { continue }
      let rawProj = e.project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard !rawProj.isEmpty, HaiyinPaths.isUsableProjectName(rawProj), !hidden.contains(rawProj) else { continue }
      let taskTrimmed = e.task?.trimmingCharacters(in: .whitespacesAndNewlines)
      let taskCode = (taskTrimmed?.isEmpty == false) ? taskTrimmed : nil
      let key = taskCode.map { "\(rawProj)|\($0.uppercased())" } ?? "__unnumbered__|\(e.line)|\(e.ts)"
      if let idx = groupIdxByKey[key] {
        mergeGroups[idx].events.append((e, d))
        if mergeGroups[idx].taskCode == nil, let tc = taskCode {
          mergeGroups[idx].taskCode = tc
        }
      } else {
        groupIdxByKey[key] = mergeGroups.count
        mergeGroups.append(MergeGroup(groupKey: key, project: rawProj, taskCode: taskCode, events: [(e, d)]))
      }
    }

    // 仅保留最后一次完成落在时间范围 [startDate, endDate) 内的任务分组
    let activeGroups = mergeGroups.filter {
      guard let lastDate = $0.events.last?.date else { return false }
      return lastDate >= startDate && lastDate < endDate
    }

    // 收集范围内的真实 deploy 完成事件
    let activeDeploys: [(event: HaiyinEvent, date: Date, project: String)] = sortedAll.compactMap { e in
      guard e.kind == "deploy", let d = eventDate(e), d >= startDate, d < endDate else { return nil }
      let rawProj = e.project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard !rawProj.isEmpty, HaiyinPaths.isUsableProjectName(rawProj), !hidden.contains(rawProj) else { return nil }
      return (e, d, rawProj)
    }

    // 按完成时间升序处理 Token 去重，避免顺序漂移
    var countedCardSessionFiles = Set<String>()
    var cards: [CompletedTaskCard] = []

    func resolveExecutor(for e: HaiyinEvent, project: String, isDeploy: Bool) -> (
      agentId: String,
      displayName: String,
      tool: AITool,
      role: CollabRole,
      member: MemberRecord?,
      isDeleted: Bool,
      isBrainSession: Bool
    ) {
      let agentRaw = e.agent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let byRaw = e.by?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

      if isDeploy {
        let primary = !agentRaw.isEmpty ? agentRaw : byRaw
        if primary.isEmpty {
          return ("deploy-\(project)", "投产", .unknown, .worker, nil, false, false)
        }
        let m = memberById[primary] ?? memberByName[primary]
        let role = m?.role ?? (primary.lowercased().contains("brain") ? .brain : .worker)
        let isBrain = RoleStore.isBrain(role)
        return (
          m?.id ?? primary,
          m?.name ?? primary,
          m?.tool ?? inferTool(from: primary),
          role,
          m,
          m == nil,
          isBrain
        )
      }

      if agentRaw.isEmpty {
        let brainMember = memberById[byRaw]
          ?? memberByName[byRaw]
          ?? members.first(where: { RoleStore.isBrain($0.role) && $0.project == project })
        let brainId = brainMember?.id ?? (byRaw.isEmpty ? "brain-\(project)" : byRaw)
        let display = brainMember?.name ?? (byRaw.isEmpty ? "大脑" : byRaw)
        let tool = brainMember?.tool ?? inferTool(from: brainId)
        return (brainId, display, tool, .brain, brainMember, brainMember == nil && !byRaw.isEmpty, true)
      }

      let m = memberById[agentRaw] ?? memberByName[agentRaw]
      let role = m?.role ?? .worker
      let isBrain = RoleStore.isBrain(role)
      return (
        m?.id ?? agentRaw,
        m?.name ?? agentRaw,
        m?.tool ?? inferTool(from: agentRaw),
        role,
        m,
        m == nil,
        isBrain
      )
    }

    // 处理任务分组（merge）
    let sortedGroups = activeGroups.sorted {
      ($0.events.last?.date ?? .distantPast) < ($1.events.last?.date ?? .distantPast)
    }
    for group in sortedGroups {
      guard let lastItem = group.events.last else { continue }
      let rawProj = group.project
      let taskCode = group.taskCode
      let meta = workspaceMeta(for: rawProj, config: config)

      // 逐轮匹配可信派活时间、计算每轮耗时与总耗时
      var records: [CompletedTaskEventRecord] = []
      var dispatchTexts: [String] = []
      var roundStarts: [Date?] = []
      var participants: [String] = []
      var seenParticipants = Set<String>()

      // 收集本卡涉及的非大脑会话文件以计算去重 Token
      var cardUsage: SessionTokenUsage? = nil
      var cardSessionFiles: [String] = []
      var seenCardFiles = Set<String>()
      var hadSharedSession = false
      var hadAnyWorkerFile = false
      var allRoundsAreBrain = true

      for (idx, item) in group.events.enumerated() {
        let e = item.event
        let d = item.date
        let lowerBound = idx == 0 ? nil : group.events[idx - 1].date
        let exec = resolveExecutor(for: e, project: rawProj, isDeploy: false)
        if !exec.isBrainSession { allRoundsAreBrain = false }

        let slot = matchDispatch(
          project: rawProj,
          taskCode: taskCode,
          agent: e.agent?.trimmingCharacters(in: .whitespacesAndNewlines),
          after: lowerBound,
          upTo: d
        )
        if let slot {
          dispatchTexts.append(contentsOf: slot.texts)
        }
        roundStarts.append(slot?.date)
        let roundDur = slot.map { max(0, d.timeIntervalSince($0.date)) }

        if seenParticipants.insert(exec.displayName).inserted {
          participants.append(exec.displayName)
        }

        records.append(CompletedTaskEventRecord(
          id: "rec-\(e.line)-\(e.ts)",
          kind: e.kind,
          date: d,
          startedAt: slot?.date,
          durationSeconds: roundDur,
          agentId: e.agent,
          agentDisplayName: exec.displayName,
          tool: exec.tool,
          by: e.by,
          commit: e.commit,
          rawText: e.text ?? ""
        ))

        // Token 读取（绝不把大脑整段会话消耗记到单任务卡片上）
        if !exec.isBrainSession {
          var sf = exec.member.flatMap { resolveSessionFile($0) }
          if sf == nil, let code = taskCode {
            sf = SessionFileLocator.matchWorktreeSession(
              project: rawProj,
              task: code,
              toolHint: exec.tool == .unknown ? nil : exec.tool,
              in: discovered
            )?.file
          }
          if let sf {
            hadAnyWorkerFile = true
            let std = (sf as NSString).standardizingPath
            if seenCardFiles.insert(std).inserted {
              cardSessionFiles.append(std)
              if countedCardSessionFiles.contains(std) {
                hadSharedSession = true
              } else {
                let inWindow = TokenStats.readUsage(file: std, tool: exec.tool, since: tokenSince, until: tokenUntil, timeZone: timeZone)
                let resolved = inWindow ?? ((tokenSince != nil && exec.role == .worker) ? TokenStats.readUsage(file: std, tool: exec.tool, since: nil, until: nil, timeZone: timeZone) : nil)
                if let resolved {
                  countedCardSessionFiles.insert(std)
                  cardUsage = (cardUsage ?? .zero) + resolved
                }
              }
            }
          }
        }
      }

      // 若本组 dispatch 没有按轮次命中（例如早先同任务派活在某次 merge 前），仍补充全部 <= lastDate 的 dispatch 文本用于候选标题
      if dispatchTexts.isEmpty, let code = taskCode {
        let key = rawProj + "|" + code.uppercased()
        if let slots = dispatchByFullTask[key] {
          for slot in slots where slot.date <= lastItem.date {
            dispatchTexts.append(contentsOf: slot.texts)
          }
        }
      }

      // 计算卡片可信开始时间与累计耗时：
      // 首轮无派活时间则起点不可知（startedAt = nil，durationSeconds = nil，不可猜）；
      // 若返工轮有各自新派活，则分段累加（避免跨天返工把中间休眠算成耗时）；若返工轮无新派活，沿用当前段起点延续到该轮完成。
      let cardStartedAt: Date? = roundStarts.first ?? nil
      let cardDurationSeconds: TimeInterval? = {
        guard let firstStart = cardStartedAt else { return nil }
        var total: TimeInterval = 0
        var segStart = firstStart
        var segEnd = group.events[0].date
        for idx in 1..<group.events.count {
          if let newStart = roundStarts[idx] {
            total += max(0, segEnd.timeIntervalSince(segStart))
            segStart = newStart
            segEnd = group.events[idx].date
          } else {
            segEnd = group.events[idx].date
          }
        }
        total += max(0, segEnd.timeIntervalSince(segStart))
        return total
      }()

      // 标题优先级：1) TODO 原始任务短标题  2) 有效派活标题（过滤开场白） 3) 兜底清理合并文本  4) 任务号/默认
      let (resolvedTitle, titleSource): (String, CompletedTaskCard.TitleSource) = {
        if let todoTitle = lookupTodoTitle(project: rawProj, taskCode: taskCode, taskTitles: taskTitles) {
          return (todoTitle, .todo)
        }
        for raw in dispatchTexts.reversed() {
          if let cleaned = cleanCandidateTitle(raw, task: taskCode, stripDispatchPrefix: true) {
            return (cleaned, .dispatch)
          }
        }
        for item in group.events.reversed() {
          if let cleaned = cleanCandidateTitle(item.event.text ?? "", task: taskCode, stripDispatchPrefix: false) {
            return (cleaned, .merge)
          }
        }
        return (taskCode ?? "完成任务", .fallback)
      }()

      // 主执行人取最后一次完成的执行人
      let lastExec = resolveExecutor(for: lastItem.event, project: rawProj, isDeploy: false)
      let tokenNote: String? = {
        if cardUsage != nil { return nil }
        if allRoundsAreBrain {
          return "由大脑会话完成，不把整段大脑消耗记为单任务"
        }
        if hadSharedSession {
          return "与同会话另一任务共用记录，不重复计算"
        }
        if !hadAnyWorkerFile {
          return "未找到该执行人对应的本地会话文件"
        }
        return "本地会话文件里没有可统计的 token 记录"
      }()

      let cardId = taskCode.map { "card-task-\(rawProj)-\($0.uppercased())" }
        ?? "card-task-\(rawProj)-line-\(lastItem.event.line)-\(lastItem.event.ts)"

      cards.append(CompletedTaskCard(
        id: cardId,
        kind: .task,
        project: rawProj,
        projectDisplayName: config.projectLabel(rawProj),
        projectIcon: meta.icon,
        projectColorName: meta.colorName,
        projectColorIndex: colorIndexForProject(rawProj),
        taskCode: taskCode,
        title: resolvedTitle,
        titleSource: titleSource,
        startedAt: cardStartedAt,
        completedAt: lastItem.date,
        durationSeconds: cardDurationSeconds,
        tool: lastExec.tool,
        role: lastExec.role,
        agentId: lastExec.agentId,
        agentDisplayName: lastExec.displayName,
        isDeletedMember: lastExec.isDeleted,
        participants: participants,
        mergeCount: group.events.count,
        usage: cardUsage,
        tokenNote: tokenNote,
        countedInBrain: allRoundsAreBrain,
        sessionFiles: cardSessionFiles,
        records: records
      ))
    }

    // 处理发版事件（deploy）
    for item in activeDeploys {
      let e = item.event
      let d = item.date
      let rawProj = item.project
      let meta = workspaceMeta(for: rawProj, config: config)
      let taskTrimmed = e.task?.trimmingCharacters(in: .whitespacesAndNewlines)
      let taskCode = (taskTrimmed?.isEmpty == false) ? taskTrimmed : nil
      let exec = resolveExecutor(for: e, project: rawProj, isDeploy: true)

      let slot = matchDispatch(
        project: rawProj,
        taskCode: taskCode,
        agent: e.agent?.trimmingCharacters(in: .whitespacesAndNewlines),
        after: nil,
        upTo: d
      )
      let startedAt = slot?.date
      let durationSeconds = startedAt.map { max(0, d.timeIntervalSince($0)) }

      var usage: SessionTokenUsage? = nil
      var tokenNote: String? = nil
      var cardFiles: [String] = []
      if exec.isBrainSession {
        tokenNote = "由大脑会话执行发版，不把整段大脑消耗记为单次发版"
      } else if let sf = exec.member.flatMap({ resolveSessionFile($0) }) {
        let std = (sf as NSString).standardizingPath
        cardFiles.append(std)
        if countedCardSessionFiles.contains(std) {
          tokenNote = "与同会话另一任务共用记录，不重复计算"
        } else if let u = TokenStats.readUsage(file: std, tool: exec.tool, since: tokenSince, until: tokenUntil, timeZone: timeZone) {
          countedCardSessionFiles.insert(std)
          usage = u
        } else {
          tokenNote = "本地会话文件里没有可统计的 token 记录"
        }
      } else {
        tokenNote = "未找到该执行人对应的本地会话文件"
      }

      let (title, source): (String, CompletedTaskCard.TitleSource) = {
        if let todoTitle = lookupTodoTitle(project: rawProj, taskCode: taskCode, taskTitles: taskTitles) {
          return (todoTitle, .todo)
        }
        if let slot {
          for raw in slot.texts.reversed() {
            if let cleaned = cleanCandidateTitle(raw, task: taskCode, stripDispatchPrefix: true) {
              return (cleaned, .dispatch)
            }
          }
        }
        if let cleaned = cleanCandidateTitle(e.text ?? "", task: taskCode, stripDispatchPrefix: false) {
          return (cleaned, .merge)
        }
        return ("\(config.projectLabel(rawProj)) 发版", .fallback)
      }()

      let rec = CompletedTaskEventRecord(
        id: "rec-deploy-\(e.line)-\(e.ts)",
        kind: e.kind,
        date: d,
        startedAt: startedAt,
        durationSeconds: durationSeconds,
        agentId: e.agent ?? e.by,
        agentDisplayName: exec.displayName,
        tool: exec.tool,
        by: e.by,
        commit: e.commit,
        rawText: e.text ?? ""
      )

      cards.append(CompletedTaskCard(
        id: "card-deploy-\(rawProj)-\(e.line)-\(e.ts)",
        kind: .deploy,
        project: rawProj,
        projectDisplayName: config.projectLabel(rawProj),
        projectIcon: meta.icon,
        projectColorName: meta.colorName,
        projectColorIndex: colorIndexForProject(rawProj),
        taskCode: taskCode,
        title: title,
        titleSource: source,
        startedAt: startedAt,
        completedAt: d,
        durationSeconds: durationSeconds,
        tool: exec.tool,
        role: exec.role,
        agentId: exec.agentId,
        agentDisplayName: exec.displayName,
        isDeletedMember: exec.isDeleted,
        participants: [exec.displayName],
        mergeCount: 1,
        usage: usage,
        tokenNote: tokenNote,
        countedInBrain: exec.isBrainSession,
        sessionFiles: cardFiles,
        records: [rec]
      ))
    }

    // 默认按完成时间倒序输出
    return CompletedTasksQuery.filteredAndSorted(cards, project: nil, sort: .completedAt)
  }

  /// 计算算术平均耗时
  static func averageDuration(_ values: [TimeInterval]) -> TimeInterval? {
    guard !values.isEmpty else { return nil }
    return values.reduce(0, +) / Double(values.count)
  }

  /// 计算中位耗时
  static func medianDuration(_ values: [TimeInterval]) -> TimeInterval? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let mid = sorted.count / 2
    if sorted.count % 2 == 1 {
      return sorted[mid]
    }
    return (sorted[mid - 1] + sorted[mid]) / 2.0
  }

  /// 计算环比变化百分比：(本期 - 上期) / 上期 * 100；上期或本期无有效样本时为 nil
  static func changePercent(current: TimeInterval?, previous: TimeInterval?) -> Double? {
    guard let cur = current, let prev = previous, prev > 0 else { return nil }
    return (cur - prev) / prev * 100.0
  }

  /// 从成员 ID 前缀推断 AI 工具（兜底用）
  static func inferTool(from agentId: String) -> AITool {
    let low = agentId.lowercased()
    if low.hasPrefix("claude") { return .claude }
    if low.hasPrefix("codex") { return .codex }
    if low.hasPrefix("agy") { return .agy }
    return .unknown
  }

  /// 判断一行文本是否为自动开场白（如 WORKER.md / BRAIN.md 指令、工人开场模板等）
  static func isAutomatedOpening(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return true }
    let leadingPattern = #"^(你是\s*[^\n。]*?(工人|大脑|验收员|助手)|请按\s*[^\s]*\.md|请?先读\s|请先阅读|请处理以下文件|启动\s*(工人|大脑|验收员))"#
    if trimmed.range(of: leadingPattern, options: .regularExpression) != nil {
      return true
    }
    if (trimmed.contains("WORKER.md") || trimmed.contains("BRAIN.md")),
       trimmed.range(of: #"开场|先读|汇报|haiyin\s+say"#, options: .regularExpression) != nil {
      return true
    }
    if trimmed.range(of: #"haiyin\s+say\s+@"#, options: .regularExpression) != nil,
       trimmed.contains("汇报") {
      return true
    }
    return false
  }

  /// 清理单条候选标题；若是空、纯任务号或自动开场白，返回 nil 便于调用方按优先级回退
  static func cleanCandidateTitle(_ raw: String, task: String?, stripDispatchPrefix: Bool) -> String? {
    let lines = raw
      .replacingOccurrences(of: "haiyin start 开工：", with: "")
      .components(separatedBy: .newlines)
      .map {
        $0.trimmingCharacters(in: CharacterSet(charactersIn: "#* >"))
          .replacingOccurrences(of: "`", with: "")
          .replacingOccurrences(of: "**", with: "")
          .trimmingCharacters(in: .whitespaces)
      }
      .filter { !$0.isEmpty }

    for line in lines {
      if isAutomatedOpening(line) { continue }
      var s = line

      if stripDispatchPrefix {
        for p in ["派活 ", "派活：", "派活:", "开工 ", "开工：", "开工:"] {
          if s.hasPrefix(p) {
            s = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
            break
          }
        }
      } else {
        for p in ["已合并 ", "合并 ", "已合 ", "完成 ", "merge ", "Merge "] {
          if s.hasPrefix(p) {
            s = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
            break
          }
        }
      }

      if let t = task, !t.isEmpty {
        // 去掉括号包裹任务号，如 [T109] / （T109）
        for wrap in ["[\(t)]", "(\(t))", "（\(t)）"] {
          if s.lowercased().hasPrefix(wrap.lowercased()) {
            s = String(s.dropFirst(wrap.count)).trimmingCharacters(in: CharacterSet(charactersIn: " ：:·-"))
            break
          }
        }
        for sep in ["：", ":", " · ", " - ", " "] {
          let prefix = t + sep
          if s.lowercased().hasPrefix(prefix.lowercased()) {
            s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            break
          }
        }
        // 清理后只剩任务号本身或「派活/合并」占位词
        if s.caseInsensitiveCompare(t) == .orderedSame { continue }
      }

      // 去掉末尾冗余括号署名如「（claude-t59 实现）」「(agy dev)」
      if let range = s.range(of: #"\s*([（(][^）)]*(实现|验收|大脑|合并|返工)[^）)]*[）)]|[（(]\s*(claude|codex|agy)\b[^）)]*[）)])$"#, options: [.regularExpression, .caseInsensitive]) {
        s.removeSubrange(range)
        s = s.trimmingCharacters(in: .whitespaces)
      }
      if isAutomatedOpening(s) { continue }
      if ["派活", "开工", "合并", "已合并", "完成"].contains(s) { continue }
      if !s.isEmpty { return s }
    }
    return nil
  }

  /// 精炼任务一句话：去掉「合并 T62c：」「T57 」这类重复前缀，让卡片清爽少字
  static func cleanTitle(_ raw: String, task: String?) -> String {
    if let cleaned = cleanCandidateTitle(raw, task: task, stripDispatchPrefix: false) {
      return cleaned
    }
    return task ?? "完成任务"
  }
}

// MARK: - 成果页异步加载与缓存控制器

@MainActor @Observable final class ResultsStore {
  var snapshot: ResultsSnapshot = .empty(range: .today)
  var isLoading = false

  @ObservationIgnored private var lastKey: String = ""
  @ObservationIgnored private var loadTask: Task<Void, Never>?
  @ObservationIgnored private var cachedSnapshots: [String: ResultsSnapshot] = [:]

  func loadIfNeeded(
    events: [HaiyinEvent],
    config: HaiyinConfig,
    range: AssistantTimelineRange,
    laneColorMap: [String: Int],
    allowedProjects: Set<String>? = nil,
    force: Bool = false
  ) {
    let sig = "\(range.cacheKey)|ev:\(events.count)|last:\(events.last?.ts ?? "")|hidden:\(config.hiddenProjects.joined(separator: ","))"
    if !force && sig == lastKey && !isLoading { return }
    if !force, let cached = cachedSnapshots[sig] {
      loadTask?.cancel()
      lastKey = sig
      snapshot = cached
      isLoading = false
      return
    }
    lastKey = sig

    loadTask?.cancel()
    isLoading = true
    let eventsCopy = events
    let configCopy = config
    let colorMapCopy = laneColorMap
    let allowedProjectsCopy = allowedProjects

    loadTask = Task {
      if force {
        self.cachedSnapshots.removeAll()
        TokenStats.clearCache()
      }
      let built = await Task.detached(priority: .userInitiated) {
        let members = MemberStore.load()
        // App 刚启动时 Collab 首轮扫描可能尚未结束，直接只读 events.jsonl 兜底，保证秒开出数
        let effectiveEvents = eventsCopy.isEmpty ? Self.loadEventsFromDisk() : eventsCopy
        let effectiveColors: [String: Int]
        if !colorMapCopy.isEmpty {
          effectiveColors = colorMapCopy
        } else {
          let done = AssistantTimelineData.build(
            events: effectiveEvents,
            range: range,
            allowedProjects: allowedProjectsCopy,
            hiddenProjects: Set(configCopy.hiddenProjects)
          ).onlyCompleted()
          effectiveColors = Dictionary(uniqueKeysWithValues: done.lanes.map { ($0.name, $0.laneIndex) })
        }
        let todoTitles = Self.loadTodoTitles(workspaces: configCopy.workspaces, hiddenProjects: Set(configCopy.hiddenProjects))
        return ResultsAggregator.build(
          events: effectiveEvents,
          members: members,
          config: configCopy,
          range: range,
          laneColorMap: effectiveColors,
          taskTitles: todoTitles
        )
      }.value
      guard !Task.isCancelled else { return }
      if self.cachedSnapshots.count >= 6 {
        self.cachedSnapshots.removeAll()
      }
      self.cachedSnapshots[sig] = built
      self.snapshot = built
      self.isLoading = false
    }
  }

  /// 后台轻量读取各已配工作区的 TODO.md 原始任务短标题（仅后台线程执行，不阻塞 UI）
  nonisolated private static func loadTodoTitles(
    workspaces: [HaiyinProject],
    hiddenProjects: Set<String>
  ) -> [String: [String: String]] {
    let fm = FileManager.default
    var result: [String: [String: String]] = [:]
    for ws in workspaces {
      let project = ws.name
      guard !project.isEmpty, !hiddenProjects.contains(project) else { continue }
      let file = ws.fullPath + "/TODO.md"
      guard fm.fileExists(atPath: file),
            let text = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
      let board = TodoBoard.parse(project: project, file: file, text: text)
      var map: [String: String] = [:]
      for item in board.items {
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
          map[item.id] = title
        }
      }
      if !map.isEmpty {
        result[project] = map
      }
    }
    return result
  }

  /// 直接只读 SQLite `events` 表，避免刚打开页面时受 Collab 首轮扫描延迟影响
  nonisolated private static func loadEventsFromDisk() -> [HaiyinEvent] {
    guard let db = try? HaiyinDatabase.shared() else { return [] }
    return db.loadEvents().map { row in
      var ev = HaiyinEvent(
        ts: row.ts,
        kind: row.kind,
        project: row.project,
        task: row.task,
        agent: row.agent,
        by: row.by,
        commit: row.commit,
        text: row.text
      )
      ev.line = row.id
      ev.date = row.tsEpoch > 0 ? Date(timeIntervalSince1970: row.tsEpoch) : HaiyinTime.parse(row.ts)
      return ev
    }
  }
}

// MARK: - 数值与时长格式化工具

enum TokenFormat {
  /// 紧凑展示：2.09B / 1.25M / 301.7K / 8.4K / 920
  static func compact(_ count: Int?) -> String {
    guard let count else { return "—" }
    if count >= 1_000_000_000 {
      return String(format: "%.2fB", Double(count) / 1_000_000_000.0)
    }
    if count >= 1_000_000 {
      return String(format: "%.2fM", Double(count) / 1_000_000.0)
    }
    if count >= 100_000 {
      return String(format: "%.0fK", Double(count) / 1_000.0)
    }
    if count >= 1_000 {
      return String(format: "%.1fK", Double(count) / 1_000.0)
    }
    return "\(count)"
  }

  private static let fmtLock = NSLock()
  private static let decimalFmt: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return f
  }()
  private static let timeOnlyFmt: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f
  }()
  private static let dateTimeFmt: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm"
    return f
  }()

  /// 千分位精确数字（悬停详情用）
  static func exact(_ count: Int) -> String {
    fmtLock.lock()
    defer { fmtLock.unlock() }
    return decimalFmt.string(from: NSNumber(value: count)) ?? "\(count)"
  }

  /// 百分比展示
  static func percent(_ part: Int, of total: Int) -> String {
    guard total > 0, part > 0 else { return "0%" }
    let pct = Double(part) / Double(total) * 100.0
    if pct < 1 { return "<1%" }
    return "\(Int(round(pct)))%"
  }

  /// 任务耗时简写
  static func duration(_ seconds: TimeInterval?) -> String? {
    guard let seconds else { return nil }
    let mins = Int(seconds / 60)
    if mins <= 0 { return "<1 分" }
    if mins < 60 { return "\(mins) 分" }
    let h = mins / 60
    let m = mins % 60
    return m > 0 ? "\(h) 时 \(m) 分" : "\(h) 时"
  }

  /// 平均/中位耗时精细展示（分钟级保留 1 位小数，如 8.4 分；不足 1 分钟显示 <1 分；超 1 小时显示 X 时 Y 分）
  static func durationPrecise(_ seconds: TimeInterval?) -> String {
    guard let seconds else { return "—" }
    if seconds < 60 { return "<1 分" }
    if seconds < 3600 {
      let mins = seconds / 60.0
      if abs(mins.rounded() - mins) < 0.05 {
        return "\(Int(mins.rounded())) 分"
      }
      return String(format: "%.1f 分", mins)
    }
    let totalMins = Int((seconds / 60.0).rounded())
    let h = totalMins / 60
    let m = totalMins % 60
    return m > 0 ? "\(h) 时 \(m) 分" : "\(h) 时"
  }

  /// 环比百分比展示（正数变慢用 ↑，负数变快用 ↓，无上期显示 —）
  static func changePercent(_ pct: Double?) -> String {
    guard let pct else { return "—" }
    let rounded = Int(round(abs(pct)))
    if rounded == 0 { return "0%" }
    return pct > 0 ? "↑ \(rounded)%" : "↓ \(rounded)%"
  }

  /// 时刻格式（单日命中或今日显示 15:40，跨多日非今日显示 12-13 15:40）
  static func timeLabel(_ date: Date, range: AssistantTimelineRange) -> String {
    let cal = Calendar.current
    let interval = range.dateInterval(calendar: cal)
    let matchesSingleDay = range.isSingleDay(calendar: cal) && date >= interval.start && date < interval.end
    fmtLock.lock()
    defer { fmtLock.unlock() }
    if matchesSingleDay || cal.isDateInToday(date) {
      return timeOnlyFmt.string(from: date)
    }
    return dateTimeFmt.string(from: date)
  }
}
