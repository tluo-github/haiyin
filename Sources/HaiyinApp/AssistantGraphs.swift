import HaiyinCore
import Foundation
import SwiftUI

// MARK: - 全景与时间线共用的项目可见性过滤（T56c）

enum AssistantProjectFilter {
  /// 只展示「没被手动移除」且「在已配置工作区里，或此刻有在线成员」的项目
  static func isVisible(
    project: String,
    workspaceNames: Set<String>,
    onlineProjects: Set<String>,
    hiddenProjects: Set<String>
  ) -> Bool {
    guard !project.isEmpty, HaiyinPaths.isUsableProjectName(project) else { return false }
    if hiddenProjects.contains(project) { return false }
    return workspaceNames.contains(project) || onlineProjects.contains(project)
  }
}

// MARK: - 跨项目时间线数据模型（每个项目一条泳道，画法与 T57 DiscussionTimeline 统一）

enum AssistantTimelineRange: Equatable, Hashable, Sendable, Identifiable {
  case today
  case yesterday
  case week
  case all
  case custom(start: Date, end: Date)

  /// 两个时间线页最多查看的天数
  static let timelineMaxDays = 31

  /// 支持「全部」的页签（任务 / 成果）快捷选项
  static let quickCases: [AssistantTimelineRange] = [.today, .yesterday, .week, .all]
  /// 不支持「全部」的页签（完成时间线 / 协作时间线）快捷选项
  static let standardCases: [AssistantTimelineRange] = [.today, .yesterday, .week]

  static func quickOptions(allowsAll: Bool) -> [AssistantTimelineRange] {
    allowsAll ? quickCases : standardCases
  }

  /// 规范化构造单日自定义范围
  static func customDay(_ day: Date, calendar: Calendar = .current) -> AssistantTimelineRange {
    let d = calendar.startOfDay(for: day)
    return .custom(start: d, end: d)
  }

  /// 规范化构造日期区间（按整天并自动排序起止日）
  static func customRange(start: Date, end: Date, calendar: Calendar = .current) -> AssistantTimelineRange {
    let ds = calendar.startOfDay(for: start)
    let de = calendar.startOfDay(for: end)
    return .custom(start: min(ds, de), end: max(ds, de))
  }

  var id: String { cacheKey() }

  var isCustom: Bool {
    if case .custom = self { return true }
    return false
  }

  /// 供 SwiftUI `.task(id:)` 与缓存键使用，确保不同自定义区间能准确区分
  var cacheKey: String { cacheKey() }

  func cacheKey(calendar: Calendar = .current) -> String {
    switch self {
    case .today: return "today"
    case .yesterday: return "yesterday"
    case .week: return "week"
    case .all: return "all"
    case .custom(let s, let e):
      let lo = calendar.startOfDay(for: min(s, e))
      let hi = calendar.startOfDay(for: max(s, e))
      return "custom:\(Self.formatYMD(lo, calendar: calendar))_\(Self.formatYMD(hi, calendar: calendar))"
    }
  }

  /// 返回含首尾两天的起止日零点（`.all` 返回 nil）
  func dayBounds(now: Date = Date(), calendar: Calendar = .current) -> (start: Date, end: Date)? {
    let todayStart = calendar.startOfDay(for: now)
    switch self {
    case .today:
      return (todayStart, todayStart)
    case .yesterday:
      let y = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
      return (y, y)
    case .week:
      let s = calendar.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
      return (s, todayStart)
    case .all:
      return nil
    case .custom(let s, let e):
      let ds = calendar.startOfDay(for: s)
      let de = calendar.startOfDay(for: e)
      return (min(ds, de), max(ds, de))
    }
  }

  /// 统一筛选区间：`[start, end)`，结束是结束日次日 0 点；「全部」为 distantPast ~ distantFuture
  func dateInterval(now: Date = Date(), calendar: Calendar = .current) -> (start: Date, end: Date) {
    guard let bounds = dayBounds(now: now, calendar: calendar) else {
      return (.distantPast, .distantFuture)
    }
    let endExclusive = calendar.date(byAdding: .day, value: 1, to: bounds.end)
      ?? bounds.end.addingTimeInterval(86_400)
    return (bounds.start, endExclusive)
  }

  /// 覆盖天数（含首尾两天；`.all` 返回 nil）
  func dayCount(now: Date = Date(), calendar: Calendar = .current) -> Int? {
    guard let bounds = dayBounds(now: now, calendar: calendar) else { return nil }
    let diff = calendar.dateComponents([.day], from: bounds.start, to: bounds.end).day ?? 0
    return max(1, diff + 1)
  }

  /// 是否为单日范围（今天 / 昨天 / 起止同一天的自定义范围）
  func isSingleDay(calendar: Calendar = .current) -> Bool {
    switch self {
    case .today, .yesterday:
      return true
    case .week, .all:
      return false
    case .custom(let s, let e):
      return calendar.isDate(s, inSameDayAs: e)
    }
  }

  /// 超过 `maxDays` 天时截成「结束日往前 `maxDays` 天（含结束日）」
  func clamped(maxDays: Int, calendar: Calendar = .current) -> AssistantTimelineRange {
    guard maxDays >= 1, case .custom(let s, let e) = self else { return self }
    let ds = calendar.startOfDay(for: s)
    let de = calendar.startOfDay(for: e)
    let lo = min(ds, de)
    let hi = max(ds, de)
    let days = (calendar.dateComponents([.day], from: lo, to: hi).day ?? 0) + 1
    guard days > maxDays else {
      return .custom(start: lo, end: hi)
    }
    let clampedStart = calendar.date(byAdding: .day, value: -(maxDays - 1), to: hi) ?? lo
    return .custom(start: clampedStart, end: hi)
  }

  /// 按当前页签约束规范化范围：不允许「全部」时退回「近 7 天」，有上限天数时自动截断
  func normalized(allowsAll: Bool, maxDays: Int?, calendar: Calendar = .current) -> AssistantTimelineRange {
    var result = self
    if !allowsAll && result == .all {
      result = .week
    }
    if let limit = maxDays {
      result = result.clamped(maxDays: limit, calendar: calendar)
    }
    return result
  }

  /// 成果页环比上期区间：紧挨在当前区间之前的等长天数；「全部」返回 nil
  func previousDateInterval(now: Date = Date(), calendar: Calendar = .current) -> (start: Date, end: Date)? {
    guard let days = dayCount(now: now, calendar: calendar) else { return nil }
    let current = dateInterval(now: now, calendar: calendar)
    let prevStart = calendar.date(byAdding: .day, value: -days, to: current.start) ?? current.start
    return (prevStart, current.start)
  }

  /// 成果页环比对比文字：今天 → 昨天；近 7 天 → 前 7 天；自定义单日/昨天 → 前一天；自定义 N 天 → 前 N 天；全部 → nil
  var compareLabel: String? { compareLabel() }

  func compareLabel(calendar: Calendar = .current) -> String? {
    switch self {
    case .today:
      return "昨天"
    case .yesterday:
      return "前一天"
    case .week:
      return "前 7 天"
    case .all:
      return nil
    case .custom:
      let days = dayCount(calendar: calendar) ?? 1
      return days == 1 ? "前一天" : "前 \(days) 天"
    }
  }

  var title: String { title() }

  func title(now: Date = Date(), calendar: Calendar = .current) -> String {
    switch self {
    case .today: return "今天"
    case .yesterday: return "昨天"
    case .week: return "近 7 天"
    case .all: return "全部"
    case .custom(let s, let e):
      let ds = calendar.startOfDay(for: s)
      let de = calendar.startOfDay(for: e)
      let lo = min(ds, de)
      let hi = max(ds, de)
      let yNow = calendar.component(.year, from: now)
      let yLo = calendar.component(.year, from: lo)
      let yHi = calendar.component(.year, from: hi)
      let includeYear = (yLo != yHi) || (yLo != yNow) || (yHi != yNow)
      let startText = includeYear ? Self.formatYMD(lo, calendar: calendar) : Self.formatMD(lo, calendar: calendar)
      if calendar.isDate(lo, inSameDayAs: hi) {
        return startText
      }
      let endText = includeYear ? Self.formatYMD(hi, calendar: calendar) : Self.formatMD(hi, calendar: calendar)
      return "\(startText) ~ \(endText)"
    }
  }

  private static func formatYMD(_ date: Date, calendar: Calendar) -> String {
    let c = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
  }

  private static func formatMD(_ date: Date, calendar: Calendar) -> String {
    let c = calendar.dateComponents([.month, .day], from: date)
    return String(format: "%02d-%02d", c.month ?? 0, c.day ?? 0)
  }
}

struct AssistantTimelineLane: Identifiable, Equatable {
  var id: String { name }
  var name: String
  var laneIndex: Int
  var count: Int
  var isGlobal: Bool
}

struct AssistantTimelineNode: Identifiable, Equatable {
  enum Kind: String, Equatable {
    case dispatch
    case report
    case message
    case merge
    case verify
    case deploy
    case waitUser
  }

  var id: String
  var date: Date
  var hasClockTime: Bool
  var kind: Kind
  var project: String
  var isGlobalProject: Bool
  var lane: Int
  var task: String?
  var title: String
  var summary: String
  var status: String
  var commit: String?
  var failed: Bool = false
  var messageID: String? = nil
  var bodyFile: String? = nil
  var rawText: String = ""
  /// 合并 / 派活类事件提取出的任务名（优先级：事件文本去编号 → 看板标题；为空则退回旧标题）
  var taskName: String? = nil
  /// 合并 / 派活类事件的执行人动作副标题（如「agy-t123 合并」「派给 agy-t123」）
  var actorLine: String? = nil
}

struct AssistantTimelineData: Equatable {
  static let globalLaneName = "跨项目"

  var lanes: [AssistantTimelineLane]
  var nodes: [AssistantTimelineNode]
  var counts: [AssistantTimelineNode.Kind: Int]
  var failedCount: Int = 0

  /// 从合并 / 派活事件文本里提取任务名，去掉开头重复的任务编号与占位前缀
  static func extractTaskName(from raw: String, task: String?, isDispatch: Bool) -> String? {
    guard var s = ResultsAggregator.cleanCandidateTitle(raw, task: task, stripDispatchPrefix: isDispatch) else {
      return nil
    }
    if let t = task?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
      for sep in ["·", "-", "—"] {
        let prefix = t + sep
        if s.lowercased().hasPrefix(prefix.lowercased()) {
          s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
          break
        }
      }
      if s.caseInsensitiveCompare(t) == .orderedSame { return nil }
    }
    if ["派活", "开工", "合并", "已合并", "完成"].contains(s) { return nil }
    return s.isEmpty ? nil : s
  }

  static func build(
    events: [HaiyinEvent],
    projectDiscussions: [String: [DiscussionNode]] = [:],
    range: AssistantTimelineRange,
    allowedProjects: Set<String>? = nil,
    hiddenProjects: Set<String> = [],
    now: Date = Date(),
    timeZone: TimeZone = .current,
    taskTitleLookup: ((_ taskId: String, _ project: String) -> String?)? = nil
  ) -> Self {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let interval = range.dateInterval(now: now, calendar: cal)
    let startDate = interval.start
    let endDate = interval.end

    // 1. 建立全量 dispatch 索引，供任意 merge 计算用时（哪怕派活在昨天、今天合并也能算出；90 秒内补记不覆盖开工起点）
    let sortedAll = events.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    var dispatchHistory: [String: [Date]] = [:]
    for e in sortedAll where e.kind == "dispatch" {
      guard let d = e.date, let p = e.project, !p.isEmpty, let t = e.task, !t.isEmpty else { continue }
      let key = p + "|" + TaskID.base(t)
      if let prev = dispatchHistory[key]?.last, d.timeIntervalSince(prev) < 90 { continue }
      dispatchHistory[key, default: []].append(d)
    }

    // 2. 筛出指定时间范围内的关切事件，按 90 秒窗口去重同项目同任务重复 dispatch（对齐 T57）
    let wantedKinds: Set<String> = ["dispatch", "merge", "verify", "review", "deploy", "wait_user", "ask_user"]
    var rawNodes: [AssistantTimelineNode] = []
    var lastDispatchIndex: [String: Int] = [:]

    func cleanBrief(_ text: String) -> String {
      let cleaned = text
        .replacingOccurrences(of: "haiyin start 开工：", with: "")
        .components(separatedBy: .newlines)
        .map {
          $0.trimmingCharacters(in: CharacterSet(charactersIn: "#* >"))
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
        }
        .first { !$0.isEmpty } ?? ""
      return cleaned
    }

    for e in sortedAll {
      guard wantedKinds.contains(e.kind), let d = e.date, d >= startDate, d < endDate else { continue }
      let rawProj = e.project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let isGlobal = rawProj.isEmpty || !HaiyinPaths.isUsableProjectName(rawProj)
      let project = isGlobal ? globalLaneName : rawProj
      if !isGlobal {
        if hiddenProjects.contains(project) { continue }
        if let allowed = allowedProjects, !allowed.contains(project) { continue }
      }
      let task = e.task?.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanTask = (task?.isEmpty == false) ? task : nil
      let agent = e.agent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let brief = cleanBrief(e.text ?? "")

      let kind: AssistantTimelineNode.Kind
      let title: String
      var status = ""
      var taskName: String? = nil
      var actorLine: String? = nil

      func resolveTaskName(isDispatch: Bool) -> String? {
        if let extracted = Self.extractTaskName(from: e.text ?? "", task: cleanTask, isDispatch: isDispatch) {
          return extracted
        }
        if let t = cleanTask,
           let boardTitle = taskTitleLookup?(t, project)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !boardTitle.isEmpty {
          return boardTitle
        }
        return nil
      }

      switch e.kind {
      case "dispatch":
        kind = .dispatch
        let actor = agent.isEmpty ? "派活" : "派给 \(agent)"
        title = actor
        actorLine = actor
        taskName = resolveTaskName(isDispatch: true)
        if let t = cleanTask {
          let dedupKey = "\(project)|\(TaskID.base(t))|\(agent)"
          if let prevIdx = lastDispatchIndex[dedupKey],
             d.timeIntervalSince(rawNodes[prevIdx].date) < 90 {
            if !brief.isEmpty {
              rawNodes[prevIdx].summary = brief
            }
            if let extracted = Self.extractTaskName(from: e.text ?? "", task: cleanTask, isDispatch: true) {
              rawNodes[prevIdx].taskName = extracted
            } else if rawNodes[prevIdx].taskName == nil, let resolved = taskName {
              rawNodes[prevIdx].taskName = resolved
            }
            continue
          }
          lastDispatchIndex[dedupKey] = rawNodes.count
        }
      case "merge":
        kind = .merge
        let actor = agent.isEmpty ? "合并到主线" : "\(agent) 合并"
        title = actor
        actorLine = actor
        taskName = resolveTaskName(isDispatch: false)
        if let t = cleanTask {
          let k = project + "|" + TaskID.base(t)
          if let start = dispatchHistory[k]?.last(where: { $0 <= d }) {
            let mins = Int(d.timeIntervalSince(start) / 60)
            if mins <= 0 {
              status = "用时不到 1 分钟"
            } else if mins < 60 {
              status = "用时 \(mins) 分钟"
            } else {
              let h = mins / 60
              let m = mins % 60
              status = m > 0 ? "用时 \(h) 小时 \(m) 分" : "用时 \(h) 小时"
            }
          }
          let dedupKey = "\(project)|\(TaskID.base(t))|\(agent)"
          lastDispatchIndex[dedupKey] = nil
        }
      case "verify", "review":
        kind = .verify
        title = agent.isEmpty ? "验收" : "\(agent) 验收"
        status = e.by == "user" ? "站长复核" : (e.by.map { "由 \($0)" } ?? "")
      case "deploy":
        kind = .deploy
        title = brief.isEmpty ? "发版部署" : "发版 · \(brief)"
        status = e.commit.map { "提交 \($0)" } ?? "已发布"
      case "wait_user", "ask_user":
        kind = .waitUser
        title = agent.isEmpty ? "等待拍板" : "\(agent) 等待拍板"
        status = "等你定"
      default:
        continue
      }

      rawNodes.append(AssistantTimelineNode(
        id: "ev-\(e.line)-\(e.ts)",
        date: d,
        hasClockTime: true,
        kind: kind,
        project: project,
        isGlobalProject: isGlobal,
        lane: 0,
        task: cleanTask,
        title: title,
        summary: brief.isEmpty ? title : brief,
        status: status,
        commit: e.commit,
        taskName: taskName,
        actorLine: actorLine
      ))
    }

    // 3. 合并各项目群里的汇报、发给某人、站长发言与未送达警告（丰富泳道内容）
    for (proj, dNodes) in projectDiscussions {
      guard HaiyinPaths.isUsableProjectName(proj) else { continue }
      if hiddenProjects.contains(proj) { continue }
      if let allowed = allowedProjects, !allowed.contains(proj) { continue }

      for dn in dNodes {
        guard dn.date >= startDate, dn.date < endDate else { continue }
        let mappedKind: AssistantTimelineNode.Kind
        switch dn.kind {
        case .report:
          mappedKind = .report
        case .send, .human:
          mappedKind = .message
        case .dispatch, .merge, .review:
          // events.jsonl 已覆盖常规派活/合并/验收；只有没送达的异常才额外补进泳道
          guard dn.failed else { continue }
          mappedKind = .message
        }
        let cleanTask = dn.key.isEmpty ? nil : dn.key
        rawNodes.append(AssistantTimelineNode(
          id: "chat-\(proj)-\(dn.id)",
          date: dn.date,
          hasClockTime: true,
          kind: mappedKind,
          project: proj,
          isGlobalProject: false,
          lane: 0,
          task: cleanTask,
          title: dn.title,
          summary: dn.summary,
          status: dn.status,
          commit: dn.commit,
          failed: dn.failed,
          messageID: dn.messageID,
          bodyFile: dn.bodyFile,
          rawText: dn.rawText
        ))
      }
    }

    // 4. 按时间正序（最早在上、最新在最下面，站长 12-14 定；打开时自动滚到底看最新）
    rawNodes.sort { a, b in
      if a.date != b.date { return a.date < b.date }
      return a.id < b.id
    }

    // 5. 分配项目泳道（全局决定排在最左/或按最近活跃排，具体项目按事件数与最近时间排）
    var countsByProject: [String: Int] = [:]
    var latestByProject: [String: Date] = [:]
    var globalFlags: [String: Bool] = [:]
    for n in rawNodes {
      countsByProject[n.project, default: 0] += 1
      if let prev = latestByProject[n.project] {
        if n.date > prev { latestByProject[n.project] = n.date }
      } else {
        latestByProject[n.project] = n.date
      }
      globalFlags[n.project] = n.isGlobalProject
    }

    let orderedProjects = countsByProject.keys.sorted { a, b in
      let ga = globalFlags[a] ?? false
      let gb = globalFlags[b] ?? false
      if ga != gb { return !ga } // 具体项目在前，全局决定泳道在最后
      let la = latestByProject[a] ?? .distantPast
      let lb = latestByProject[b] ?? .distantPast
      if la != lb { return la > lb }
      return a < b
    }

    let lanes: [AssistantTimelineLane] = orderedProjects.enumerated().map { idx, name in
      AssistantTimelineLane(
        name: name,
        laneIndex: idx,
        count: countsByProject[name] ?? 0,
        isGlobal: globalFlags[name] ?? false
      )
    }
    let laneMap = Dictionary(uniqueKeysWithValues: lanes.map { ($0.name, $0.laneIndex) })
    var counts: [AssistantTimelineNode.Kind: Int] = [:]
    var failedCount = 0
    for i in rawNodes.indices {
      rawNodes[i].lane = laneMap[rawNodes[i].project] ?? 0
      counts[rawNodes[i].kind, default: 0] += 1
      if rawNodes[i].failed { failedCount += 1 }
    }

    return Self(lanes: lanes, nodes: rawNodes, counts: counts, failedCount: failedCount)
  }

  /// 「完成时间线」用：只留合并（= 任务完成）的节点，去掉没有完成的项目列；列序号不变，配色和协作时间线一致
  func onlyCompleted() -> AssistantTimelineData {
    let done = nodes.filter { $0.kind == .merge }
    var perLane: [Int: Int] = [:]
    for n in done { perLane[n.lane, default: 0] += 1 }
    let keptLanes = lanes.compactMap { lane -> AssistantTimelineLane? in
      guard let c = perLane[lane.laneIndex], c > 0 else { return nil }
      var l = lane
      l.count = c
      return l
    }
    return AssistantTimelineData(lanes: keptLanes, nodes: done, counts: [.merge: done.count], failedCount: 0)
  }

  /// 复用 T57 DiscussionTimeline 的轨道语义配色体系
  static func laneColor(_ lane: Int, isGlobal: Bool = false) -> Color {
    if isGlobal { return DS.roleAssistant }
    let palette: [Color] = [DS.roleBrain, DS.roleWorker, DS.quotaTime, DS.roleQA, DS.quotaNormal, DS.roleAssistant]
    return palette[lane % palette.count]
  }

  /// 竖向分列泳道的一横行：同一分钟（或同为无钟点决定）且分布在不同项目的事件并排放在同一行，减少无意义空行
  struct SwimlaneRow: Identifiable, Equatable {
    var id: String
    var date: Date
    var hasClockTime: Bool
    /// laneIndex -> 落在该列里的节点
    var cells: [Int: AssistantTimelineNode]
  }

  static func buildSwimlaneRows(from nodes: [AssistantTimelineNode], timeZone: TimeZone = .current) -> [SwimlaneRow] {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    var rows: [SwimlaneRow] = []

    func bucketKey(_ n: AssistantTimelineNode) -> String {
      let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: n.date)
      if !n.hasClockTime {
        return "day-\(comps.year ?? 0)-\(comps.month ?? 0)-\(comps.day ?? 0)"
      }
      return "min-\(comps.year ?? 0)-\(comps.month ?? 0)-\(comps.day ?? 0)-\(comps.hour ?? 0)-\(comps.minute ?? 0)"
    }

    var lastBucket = ""
    for n in nodes {
      let key = bucketKey(n)
      if let lastIdx = rows.indices.last, key == lastBucket, rows[lastIdx].cells[n.lane] == nil {
        rows[lastIdx].cells[n.lane] = n
      } else {
        rows.append(SwimlaneRow(
          id: "row-\(rows.count)-\(n.id)",
          date: n.date,
          hasClockTime: n.hasClockTime,
          cells: [n.lane: n]
        ))
        lastBucket = key
      }
    }
    return rows
  }
}

// MARK: - 「全景」跨项目横向脑图视图（复用 CollabBoard 任务节点与连线；支持同时展开多个项目脑图）

/// 外层全景脑图专用的 Anchor PreferenceKey：与内嵌 TaskBoardView 的 MapAnchorKey 隔离，避免同时展开多项目时连线串台
private struct PanoramaAnchorKey: PreferenceKey {
  static let defaultValue: [String: Anchor<CGRect>] = [:]
  static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
    value.merge(nextValue(), uniquingKeysWith: { _, new in new })
  }
}

struct AssistantPanoramaView: View {
  @Environment(Haiyin.self) private var desk
  @Environment(Collab.self) private var collab
  @Environment(\.colorScheme) private var scheme

  @State private var configStore = ConfigStore.shared
  @State private var pendingHideProject: String? = nil
  @AppStorage("assistantPreviewHideProject") private var previewHideProject = ""
  @AppStorage("boardPick") private var pickRaw = ""
  @AppStorage("boardInspectorVisible") private var inspectorVisible = false
  /// 脑图缩放比例（双指捏合或右上角 − / + 调，记住上次的比例）
  @AppStorage("assistantPanoramaZoom") private var zoom: Double = 1.0
  @State private var graphSize: CGSize = .zero
  @State private var canvasSize: CGSize = .zero
  @State private var pinchBase: Double? = nil

  private static let zoomRange: ClosedRange<Double> = 0.4...1.6

  private func setZoom(_ z: Double) {
    zoom = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, z))
  }

  private func fitZoom() {
    guard graphSize.width > 0, graphSize.height > 0, canvasSize.width > 0 else { return }
    let z = min(1.0, min(canvasSize.width / graphSize.width, canvasSize.height / graphSize.height))
    withAnimation(.easeInOut(duration: 0.18)) { setZoom(z) }
  }

  /// 当前在项目卡片右边原地展开的项目集合（协作模式下，凡有 TODO.md 或已完成记录的项目都可同时展开）
  private func expandedProjects(in projects: [ProjectSummary]) -> Set<String> {
    guard configStore.config.multiAgentCollab else { return [] }
    let expandable = Set(projects.filter(\.canExpand).map(\.name))
    return desk.expandedBoardProjects.intersection(expandable)
  }

  /// 右侧信息栏当前聚焦的项目
  private func activeFocusedProject(expanded: Set<String>) -> String? {
    guard !expanded.isEmpty else { return nil }
    if let focused = desk.focusedBoardProject, expanded.contains(focused) {
      return focused
    }
    return expanded.sorted().first
  }

  private func toggleExpand(_ name: String, canExpand: Bool) {
    guard canExpand, configStore.config.multiAgentCollab else {
      // 没有任务记录或没开协作模式：没有脑图可展开，照旧去会话页看这个项目
      desk.openBoard(project: name)
      return
    }
    withAnimation(.easeInOut(duration: 0.18)) {
      desk.toggleBoardExpanded(name)
    }
  }

  /// 收起状态下点任务卡 / 头像：将该项加入展开集合、聚焦并在右栏看信息卡
  private func pickInProject(_ name: String, _ pick: BoardPick) {
    withAnimation(.easeInOut(duration: 0.18)) {
      desk.expandedBoardProjects.insert(name)
      desk.focusedBoardProject = name
      pickRaw = pick.raw
      inspectorVisible = true
    }
  }

  private struct ProjectSummary: Identifiable {
    var id: String { name }
    var name: String
    var icon: String
    var color: Color
    var board: TodoBoard?
    var brain: AgentRow?
    var activeTasks: [MapTask]
    var reviewTasks: [MapTask]
    var queueCount: Int
    var doneCount: Int
    var totalCount: Int

    var hasUrgent: Bool { !activeTasks.isEmpty || !reviewTasks.isEmpty }
    /// 有 TODO.md 或有已完成合并记录的项目，都支持在脑图里原地展开
    var canExpand: Bool { board != nil || totalCount > 0 || doneCount > 0 }
  }

  private var projects: [ProjectSummary] {
    let workspaces = configStore.config.workspaces
    let workspaceNames = Set(workspaces.map(\.name))
    let onlineProjects = Set(
      collab.rows
        .filter { $0.state != .missing }
        .map(\.project)
        .filter { !$0.isEmpty }
    )
    let hiddenProjects = Set(configStore.config.hiddenProjects)
    let wsByName = Dictionary(uniqueKeysWithValues: workspaces.map { ($0.name, $0) })
    let boardsByName = Dictionary(uniqueKeysWithValues: collab.data.boards.map { ($0.project, $0) })

    var names: [String] = []
    func addName(_ raw: String) {
      guard !names.contains(raw),
            AssistantProjectFilter.isVisible(
              project: raw,
              workspaceNames: workspaceNames,
              onlineProjects: onlineProjects,
              hiddenProjects: hiddenProjects
            ) else { return }
      names.append(raw)
    }

    for ws in workspaces { addName(ws.name) }
    for p in onlineProjects { addName(p) }
    for b in collab.data.boards { addName(b.project) }

    var summaries: [ProjectSummary] = []
    for name in names {
      let board = boardsByName[name]
      let allTasks = TaskBoardView.buildTasks(for: name, board: board, collab: collab)
      let active = allTasks.filter { $0.branch == .active }
      let review = allTasks.filter { $0.branch == .review }
      let queueCount = allTasks.filter { $0.branch == .queue }.count
      let doneCount = allTasks.filter { $0.branch == .done }.count
      let totalCount = allTasks.filter { $0.branch != .paused }.count

      let projRows = collab.rows.filter { $0.project == name }
      let brain = projRows.first { $0.isBrain && $0.state != .missing } ?? projRows.first(where: \.isBrain)
      let hasOnline = projRows.contains { $0.state != .missing }

      // 只展示有 TODO.md、有合并完成记录、有大脑或有在线成员的项目，避免一堆空文件夹占满脑图
      guard board != nil || !allTasks.isEmpty || brain != nil || hasOnline else { continue }

      let ws = wsByName[name]
      summaries.append(ProjectSummary(
        name: name,
        icon: ws?.icon ?? "folder.fill",
        color: Color.named(ws?.color ?? "indigo"),
        board: board,
        brain: brain,
        activeTasks: active,
        reviewTasks: review,
        queueCount: queueCount,
        doneCount: doneCount,
        totalCount: totalCount
      ))
    }

    // 排序：有进行中 > 有待验收 > 有在线大脑 > 可展开（有 TODO.md 或合并记录）
    summaries.sort { a, b in
      let ka = (
        a.activeTasks.isEmpty ? 1 : 0,
        a.reviewTasks.isEmpty ? 1 : 0,
        (a.brain?.state != nil && a.brain?.state != .missing) ? 0 : 1,
        a.canExpand ? 0 : 1,
        a.name
      )
      let kb = (
        b.activeTasks.isEmpty ? 1 : 0,
        b.reviewTasks.isEmpty ? 1 : 0,
        (b.brain?.state != nil && b.brain?.state != .missing) ? 0 : 1,
        b.canExpand ? 0 : 1,
        b.name
      )
      return ka < kb
    }
    return summaries
  }

  private var todayMergedCount: Int {
    let cal = Calendar.current
    return collab.data.events.filter { $0.kind == "merge" && ($0.date.map { cal.isDateInToday($0) } ?? false) }.count
  }

  var body: some View {
    let list = projects
    let expanded = expandedProjects(in: list)

    ZStack {
      DotGridBackground(isDark: scheme == .dark)

      if list.isEmpty {
        ContentUnavailableView(
          "还没有可展示的项目全景",
          systemImage: "point.3.connected.trianglepath.dotted",
          description: Text("在「工作区」添加含 TODO.md 的项目文件夹，或启动 AI 会话后，这里会自动画成跨项目横向脑图。")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        HStack(spacing: 0) {
          VStack(spacing: 0) {
            panoramaTopBar(projects: list, expanded: expanded)
            Rectangle().fill(DS.divider).frame(height: 1)
            GeometryReader { geo in
              ScrollView([.horizontal, .vertical], showsIndicators: true) {
                // 先按原尺寸排好、量出大小，再整体缩放；外框跟着缩放后的大小走，滚动范围才对
                panoramaGraph(projects: list, expanded: expanded, viewport: geo.size.width / zoom)
                  .padding(.horizontal, 28)
                  .padding(.vertical, 24)
                  .fixedSize()
                  .onGeometryChange(for: CGSize.self) { $0.size } action: { graphSize = $0 }
                  .scaleEffect(zoom, anchor: .topLeading)
                  .frame(width: graphSize.width * zoom, height: graphSize.height * zoom, alignment: .topLeading)
                  .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
              }
              .onAppear { canvasSize = geo.size }
              .onChange(of: geo.size) { _, v in canvasSize = v }
              // 触控板双指捏合缩放
              .simultaneousGesture(
                MagnifyGesture()
                  .onChanged { v in
                    if pinchBase == nil { pinchBase = zoom }
                    setZoom((pinchBase ?? zoom) * v.magnification)
                  }
                  .onEnded { _ in pinchBase = nil }
              )
            }
          }

          // 展开项目后点任务卡或头像：右侧弹出成员 / 任务信息卡（跟随当前聚焦项目）
          if let focused = activeFocusedProject(expanded: expanded), inspectorVisible {
            Rectangle().fill(DS.divider).frame(width: 1)
            BoardInspectorPanel(project: focused)
              .frame(width: ChatLayout.memberCardWidth)
              .transition(.move(edge: .trailing))
          }
        }
      }
    }
    .wallpaperPageBackground()
    .alert(
      "从全景移除「\(pendingHideProject ?? "")」？",
      isPresented: Binding(
        get: { pendingHideProject != nil },
        set: { if !$0 { pendingHideProject = nil } }
      )
    ) {
      Button("取消", role: .cancel) {
        pendingHideProject = nil
      }
      Button("从全景移除", role: .destructive) {
        if let name = pendingHideProject {
          configStore.hideProject(name)
          desk.expandedBoardProjects.remove(name)
          if desk.focusedBoardProject == name {
            desk.focusedBoardProject = desk.expandedBoardProjects.sorted().first
          }
          Task { await collab.refresh() }
        }
        pendingHideProject = nil
      }
    } message: {
      Text("只是在「全景」里不再显示，不会删改任何项目文件。之后可随时在「设置 → 工作区 → 已移除的项目」里恢复。")
    }
    .onAppear { syncPreviewHideAlert() }
    .onChange(of: previewHideProject) { _, _ in syncPreviewHideAlert() }
  }

  // MARK: 顶栏：项目胶囊（支持多选同时展开）+ 缩放

  private func panoramaTopBar(projects: [ProjectSummary], expanded: Set<String>) -> some View {
    let expandable = configStore.config.multiAgentCollab
      ? projects.filter(\.canExpand).map(\.name)
      : []
    return HStack(spacing: 10) {
      if !expandable.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 7) {
            topChip(title: "全部收起", active: expanded.isEmpty, help: "收起所有已展开的项目脑图") {
              desk.collapseAllBoards()
            }
            ForEach(expandable, id: \.self) { name in
              let isExpanded = expanded.contains(name)
              topChip(
                title: ProjectLabel.text(name),
                active: isExpanded,
                help: isExpanded
                  ? "收起「\(ProjectLabel.text(name))」的任务脑图"
                  : "在卡片右边展开「\(ProjectLabel.text(name))」的任务脑图（可同时展开多个）"
              ) {
                desk.toggleBoardExpanded(name)
              }
            }
          }
          .padding(.vertical, 2)
        }
      } else {
        Spacer()
      }

      HStack(spacing: 0) {
        zoomButton("minus", help: "缩小") { withAnimation(.easeInOut(duration: 0.14)) { setZoom(zoom - 0.1) } }
        Button {
          withAnimation(.easeInOut(duration: 0.14)) { setZoom(1.0) }
        } label: {
          Text("\(Int((zoom * 100).rounded()))%")
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(DS.roleAssistant)
            .frame(width: 44, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("回到 100%")
        Button("适合窗口") { fitZoom() }
          .buttonStyle(.plain)
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 6)
          .help("整张脑图缩进一屏")
        zoomButton("plus", help: "放大") { withAnimation(.easeInOut(duration: 0.14)) { setZoom(zoom + 0.1) } }
      }
      .padding(.horizontal, 4)
      .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.subtleFill))
      .fixedSize()
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 7)
    .wallpaperSurfaceBackground()
  }

  private func zoomButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(.secondary)
        .frame(width: 24, height: 22)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
  }

  private func topChip(title: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
    Button {
      withAnimation(.easeInOut(duration: 0.16)) { action() }
    } label: {
      Text(title)
        .font(.system(size: 11, weight: active ? .semibold : .medium))
        .foregroundStyle(active ? .primary : .secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(Capsule().fill(active ? DS.roleAssistant.opacity(0.16) : DS.subtleFill))
        .overlay(Capsule().strokeBorder(active ? DS.roleAssistant.opacity(0.55) : Color.clear, lineWidth: 1))
    }
    .buttonStyle(.plain)
    .help(help)
  }

  private func syncPreviewHideAlert() {
    guard let env = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"], !env.isEmpty else { return }
    let trimmed = previewHideProject.trimmingCharacters(in: .whitespacesAndNewlines)
    pendingHideProject = trimmed.isEmpty ? nil : trimmed
  }

  private func panoramaGraph(projects: [ProjectSummary], expanded: Set<String>, viewport: CGFloat) -> some View {
    let wires = buildWires(projects: projects, expanded: expanded)
    // 展开的脑图可用宽度：扣掉左右留白、站长节点、项目节点和两段间距
    let embedWidth = max(MapTaskNode.width + 220, viewport - 56 - PanoramaRootNode.width - 60 - PanoramaProjectNode.width - 48)
    let totalActive = projects.reduce(0) { $0 + $1.activeTasks.count }
    let totalReview = projects.reduce(0) { $0 + $1.reviewTasks.count }

    return HStack(alignment: .center, spacing: 0) {
      PanoramaRootNode(
        projectCount: projects.count,
        activeCount: totalActive,
        reviewCount: totalReview,
        todayMerged: todayMergedCount
      )
      .anchorPreference(key: PanoramaAnchorKey.self, value: .bounds) { ["root": $0] }

      Color.clear.frame(width: 60, height: 1)

      VStack(alignment: .leading, spacing: 20) {
        ForEach(projects) { proj in
          let isExpanded = expanded.contains(proj.name)
          HStack(alignment: .center, spacing: 0) {
            PanoramaProjectNode(
              name: proj.name,
              icon: proj.icon,
              tint: proj.color,
              brain: proj.brain,
              activeCount: proj.activeTasks.count,
              reviewCount: proj.reviewTasks.count,
              queueCount: proj.queueCount,
              doneCount: proj.doneCount,
              canExpand: proj.canExpand,
              expanded: isExpanded,
              onOpen: {
                toggleExpand(proj.name, canExpand: proj.canExpand)
              },
              onRequestHide: {
                pendingHideProject = proj.name
              }
            )
            .anchorPreference(key: PanoramaAnchorKey.self, value: .bounds) { ["proj:" + proj.name: $0] }

            Color.clear.frame(width: 48, height: 1)

            // 第二层：进行中与待验收任务卡（复用 CollabBoard 的 MapTaskNode）；
            // 点开的项目在这里原地展开完整脑图（进行中 / 待验收 / 排队 / 已完成 / 暂缓），支持同时展开多个项目
            let displayTasks = proj.activeTasks + proj.reviewTasks
            if isExpanded {
              TaskBoardView(embeddedProject: proj.name, embeddedWidth: embedWidth)
                .id(proj.name)
                .anchorPreference(key: PanoramaAnchorKey.self, value: .bounds) { ["projmap:" + proj.name: $0] }
                .transition(.opacity)
            } else if displayTasks.isEmpty {
              HStack(spacing: 6) {
                Image(systemName: "checkmark.circle")
                  .font(.system(size: 11))
                  .foregroundStyle(.tertiary)
                Text(idleSummaryText(proj))
                  .font(.system(size: 11.5))
                  .foregroundStyle(.tertiary)
              }
              .padding(.horizontal, 10)
              .padding(.vertical, 6)
              .background(Capsule().fill(DS.subtleFill))
            } else {
              VStack(alignment: .leading, spacing: 10) {
                let fallbackBoard = proj.board ?? TodoBoard(project: proj.name, file: "", sections: [], items: [], text: "")
                ForEach(displayTasks) { t in
                  MapTaskNode(
                    task: t,
                    board: fallbackBoard,
                    completion: nil,
                    selected: false
                  ) { pick in
                    pickInProject(proj.name, pick)
                  }
                  .anchorPreference(key: PanoramaAnchorKey.self, value: .bounds) { ["task:\(proj.name):\(t.id)": $0] }
                }
              }
            }
          }
        }
      }
    }
    .backgroundPreferenceValue(PanoramaAnchorKey.self) { anchors in
      GeometryReader { proxy in
        MapWiresOverlay(wires: wires, anchors: anchors, proxy: proxy, isDark: scheme == .dark)
      }
    }
  }

  private func idleSummaryText(_ proj: ProjectSummary) -> String {
    var parts: [String] = []
    if proj.queueCount > 0 { parts.append("排队 \(proj.queueCount) 件") }
    if proj.doneCount > 0 { parts.append("已完成 \(proj.doneCount) 件") }
    if parts.isEmpty { return "当前没有进行中任务" }
    return "当前没有进行中任务 · " + parts.joined(separator: " · ")
  }

  private func buildWires(projects: [ProjectSummary], expanded: Set<String>) -> [MapWire] {
    var wires: [MapWire] = []
    for proj in projects {
      let hasWorking = proj.activeTasks.contains { $0.workerOnIt && $0.worker?.state == .working }
      let rootColor: Color = {
        if !proj.activeTasks.isEmpty { return MapBranch.active.color.opacity(0.8) }
        if !proj.reviewTasks.isEmpty { return MapBranch.review.color.opacity(0.75) }
        return Color.secondary.opacity(0.4)
      }()
      wires.append(MapWire(
        fromID: "root",
        toID: "proj:" + proj.name,
        color: rootColor,
        lineWidth: proj.hasUrgent ? 1.9 : 1.3,
        animated: hasWorking
      ))

      if expanded.contains(proj.name) {
        // 展开时：项目节点 → 展开脑图的左边缘中点，脑图自己再从那里分出各个分支
        wires.append(MapWire(
          fromID: "proj:" + proj.name,
          toID: "projmap:" + proj.name,
          color: Color.secondary.opacity(0.5),
          lineWidth: 1.8,
          animated: hasWorking
        ))
        continue
      }

      for t in proj.activeTasks + proj.reviewTasks {
        let working = t.workerOnIt && t.worker?.state == .working
        let erroring = t.workerOnIt && t.worker?.state == .error
        wires.append(MapWire(
          fromID: "proj:" + proj.name,
          toID: "task:\(proj.name):\(t.id)",
          color: erroring ? AgentState.error.color : t.branch.color.opacity(0.78),
          lineWidth: working ? 2.0 : 1.5,
          animated: working
        ))
      }
    }
    return wires
  }
}

/// 全景根节点：站长（跨项目总控摘要）
private struct PanoramaRootNode: View {
  static let width: CGFloat = 224
  var projectCount: Int
  var activeCount: Int
  var reviewCount: Int
  var todayMerged: Int

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 10) {
        ZStack {
          Circle()
            .fill(DS.quotaTime.opacity(0.14))
            .frame(width: 34, height: 34)
          Image(systemName: "person.circle.fill")
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(DS.quotaTime)
        }
        VStack(alignment: .leading, spacing: 2) {
          Text("站长")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.primary)
          Text("\(projectCount) 个活跃项目")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
      }

      Rectangle().fill(DS.divider).frame(height: 1)

      VStack(alignment: .leading, spacing: 7) {
        statRow(color: MapBranch.active.color, label: "进行中", value: "\(activeCount) 件")
        statRow(color: MapBranch.review.color, label: "待验收", value: "\(reviewCount) 件")
        statRow(color: .green, label: "今日合并", value: "+\(todayMerged)")
      }
    }
    .padding(14)
    .frame(width: Self.width, alignment: .leading)
    .surfaceCard(radius: 14, accentBorder: DS.roleAssistant.opacity(0.38))
  }

  private func statRow(color: Color, label: String, value: String, emphasize: Bool = false) -> some View {
    HStack(spacing: 6) {
      Circle().fill(color).frame(width: 6, height: 6)
      Text(label)
        .font(.system(size: 11.5))
        .foregroundStyle(emphasize ? .primary : .secondary)
      Spacer()
      Text(value)
        .font(.system(size: 11.5, weight: emphasize ? .bold : .semibold).monospacedDigit())
        .foregroundStyle(emphasize ? color : .primary)
    }
  }
}

/// 全景第一层节点：单个项目（大脑头像、状态灯、进行中 / 待验收 / 排队 / 已完成数；点击原地展开该项目的完整脑图）
private struct PanoramaProjectNode: View {
  static let width: CGFloat = 284
  var name: String
  var icon: String
  var tint: Color
  var brain: AgentRow?
  var activeCount: Int
  var reviewCount: Int
  var queueCount: Int
  var doneCount: Int
  var canExpand: Bool
  var expanded: Bool = false
  var onOpen: () -> Void
  var onRequestHide: () -> Void
  @State private var hover = false
  @State private var hoverClose = false

  var body: some View {
    ZStack(alignment: .topTrailing) {
      Button(action: onOpen) {
        VStack(alignment: .leading, spacing: 10) {
          HStack(spacing: 8) {
            IconTile(symbol: icon, color: tint, size: 26)
            Text(ProjectLabel.text(name))
              .font(.system(size: 14, weight: .semibold))
              .foregroundStyle(.primary)
              .lineLimit(1)
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(hover || expanded ? .primary : .tertiary)
              .rotationEffect(.degrees(expanded ? 180 : 0))
          }

          // 进行中 / 待验收 / 排队 / 已完成 统计
          HStack(spacing: 8) {
            countDot(color: MapBranch.active.color, title: "进行中", count: activeCount)
            countDot(color: MapBranch.review.color, title: "待验收", count: reviewCount)
            countDot(color: MapBranch.queue.color, title: "排队", count: queueCount)
            countDot(color: MapBranch.done.color, title: "已完成", count: doneCount)
          }

          Rectangle().fill(DS.divider).frame(height: 1)

          // 大脑头像 + 状态灯
          if let brain {
            HStack(spacing: 8) {
              MemberAvatar(visual: MemberVisual.forRole(.brain, tool: brain.tool), size: 22)
              Text(brain.title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
              Spacer(minLength: 4)
              StateIndicator(state: brain.state)
            }
          } else {
            HStack(spacing: 6) {
              Image(systemName: "brain.head.profile")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
              Text("尚未登记大脑")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
              Spacer()
              if canExpand {
                Text(expanded ? "收起脑图" : "展开脑图")
                  .font(.system(size: 10.5))
                  .foregroundStyle(.secondary)
              }
            }
          }
        }
        .padding(12)
        .frame(width: Self.width, alignment: .leading)
        .surfaceCard(
          radius: 12,
          hovered: hover,
          accentBorder: expanded
            ? DS.roleAssistant.opacity(0.6)
            : (activeCount > 0 ? MapBranch.active.color.opacity(hover ? 0.55 : 0.32) : nil)
        )
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(expanded ? "点击收起「\(ProjectLabel.text(name))」的脑图" : (canExpand ? "点击在右边展开「\(ProjectLabel.text(name))」的完整任务脑图" : "这个项目还没有任务记录，点击去会话页看"))

      if hover {
        Button(action: onRequestHide) {
          Image(systemName: "xmark")
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(hoverClose ? .white : .secondary)
            .frame(width: 18, height: 18)
            .background(
              Circle()
                .fill(hoverClose ? Color.red.opacity(0.88) : DS.surface)
            )
            .overlay(
              Circle()
                .strokeBorder(hoverClose ? Color.clear : DS.borderStrong, lineWidth: 0.75)
            )
            .shadow(color: DS.shadow, radius: 2, y: 1)
        }
        .buttonStyle(.plain)
        .offset(x: 6, y: -6)
        .onHover { hoverClose = $0 }
        .help("从全景移除")
        .transition(.opacity.combined(with: .scale(scale: 0.85)))
      }
    }
    .onHover { on in
      withAnimation(.easeInOut(duration: 0.12)) {
        hover = on
        if !on { hoverClose = false }
      }
    }
    .contextMenu {
      Button(role: .destructive, action: onRequestHide) {
        Label("从全景移除", systemImage: "eye.slash")
      }
    }
  }

  private func countDot(color: Color, title: String, count: Int) -> some View {
    HStack(spacing: 3.5) {
      Circle()
        .fill(count > 0 ? color : Color.secondary.opacity(0.35))
        .frame(width: 5.5, height: 5.5)
      Text("\(title) \(count)")
        .font(.system(size: 11, weight: count > 0 ? .semibold : .regular).monospacedDigit())
        .foregroundStyle(count > 0 ? .primary : .secondary)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }
  }
}

// MARK: - 「时间线」缩放模式与布局计算（纯函数，供视图与单元测试共用）

enum AssistantTimelineZoomMode: String, Equatable {
  case fit
  case manual
}

enum AssistantTimelineZoom {
  static let minScale: CGFloat = 0.25
  static let maxScale: CGFloat = 2.5
  static let timeColWidth: CGFloat = 56
  static let headerHeight: CGFloat = 38
  static let dayDividerHeight: CGFloat = 28
  static let rowHeight: CGFloat = 56
  static let bottomPadding: CGFloat = 14
  static let minLaneWidth: CGFloat = 264
  static let maxLaneWidth: CGFloat = 356
  static let maxSingleLaneWidth: CGFloat = 460

  struct LayoutMetrics: Equatable {
    var laneWidth: CGFloat
    var naturalWidth: CGFloat
    var naturalHeight: CGFloat
    var fitScale: CGFloat
    var scale: CGFloat
    var scaledWidth: CGFloat
    var scaledHeight: CGFloat
    var canPan: Bool
  }

  static func clamp(_ value: CGFloat) -> CGFloat {
    min(maxScale, max(minScale, value))
  }

  static func stepUp(from current: CGFloat) -> CGFloat {
    let raw = current * 1.2
    let snapped = (raw * 20).rounded() / 20
    return clamp(max(current + 0.05, snapped))
  }

  static func stepDown(from current: CGFloat) -> CGFloat {
    let raw = current / 1.2
    let snapped = (raw * 20).rounded() / 20
    return clamp(min(current - 0.05, snapped))
  }

  /// 计算竖向分列泳道画布的逻辑尺寸与缩放比例：
  /// - 每列宽度有上限（maxLaneWidth），避免项目少时在大屏上被拉成细长条；
  /// - 适合窗口（fit）模式下自动把全部项目列和全部事件行缩进一屏；
  /// - 手动（manual）模式下保持基础列宽不变，按记住的比例等比缩放，超出视口后可上下左右拖动。
  static func layout(
    laneCount: Int,
    rowCount: Int,
    dayDividerCount: Int,
    viewport: CGSize,
    mode: AssistantTimelineZoomMode,
    manualScale: CGFloat
  ) -> LayoutMetrics {
    let safeLanes = max(1, laneCount)
    let vpW = viewport.width > 10 ? viewport.width : 1120
    let vpH = viewport.height > 10 ? viewport.height : 600

    let usableW = max(minLaneWidth, vpW - timeColWidth - 2)
    let capWidth = safeLanes == 1 ? maxSingleLaneWidth : maxLaneWidth
    let baseLaneWidth: CGFloat = safeLanes == 1
      ? min(capWidth, usableW)
      : min(capWidth, max(minLaneWidth, floor(usableW / CGFloat(safeLanes))))
    let baseTotalWidth = timeColWidth + baseLaneWidth * CGFloat(safeLanes)

    let naturalHeight = headerHeight
      + CGFloat(max(0, dayDividerCount)) * dayDividerHeight
      + CGFloat(max(1, rowCount)) * rowHeight
      + bottomPadding

    let fitX = max(0.01, (vpW - 2) / max(1, baseTotalWidth))
    let fitY = max(0.01, (vpH - 2) / max(1, naturalHeight))
    let fitScale = min(1.0, max(minScale, min(fitX, fitY)))

    let activeScale: CGFloat = mode == .fit ? fitScale : clamp(manualScale)

    // 适合窗口模式下若因行数多缩小了画布、横向有空余，可在封顶宽度内适度补宽，但不超过 maxLaneWidth
    let laneWidth: CGFloat = {
      guard mode == .fit, safeLanes > 1 else { return baseLaneWidth }
      let targetTotalW = (vpW - 2) / activeScale
      let expanded = floor((targetTotalW - timeColWidth) / CGFloat(safeLanes))
      return min(capWidth, max(baseLaneWidth, expanded))
    }()

    let naturalWidth = timeColWidth + laneWidth * CGFloat(safeLanes)
    let scaledWidth = naturalWidth * activeScale
    let scaledHeight = naturalHeight * activeScale
    let canPan = scaledWidth > vpW + 1.5 || scaledHeight > vpH + 1.5

    return LayoutMetrics(
      laneWidth: laneWidth,
      naturalWidth: naturalWidth,
      naturalHeight: naturalHeight,
      fitScale: fitScale,
      scale: activeScale,
      scaledWidth: scaledWidth,
      scaledHeight: scaledHeight,
      canPan: canPan
    )
  }

  /// 单行卡片的紧凑短标题
  static func compactTitle(for node: AssistantTimelineNode) -> String {
    switch node.kind {
    case .deploy, .report, .message:
      return node.title
    case .dispatch, .merge:
      if let taskName = node.taskName?.trimmingCharacters(in: .whitespacesAndNewlines),
         !taskName.isEmpty {
        return taskName
      }
      if (node.title == "派活" || node.title == "合并到主线"), !node.summary.isEmpty {
        return node.summary
      }
      return node.title
    case .verify, .waitUser:
      if (node.title == "验收" || node.title == "等待拍板"),
         !node.summary.isEmpty {
        return node.summary
      }
      return node.title
    }
  }

  /// 把「用时 17 分钟」「用时 1 小时 5 分」「用时不到 1 分钟」压成紧凑单行用时标签
  static func compactDuration(from status: String) -> String? {
    guard status.hasPrefix("用时") else { return nil }
    if status.contains("不到 1") { return "<1分" }
    let body = status
      .replacingOccurrences(of: "用时 ", with: "")
      .replacingOccurrences(of: "小时 ", with: "h")
      .replacingOccurrences(of: "小时", with: "h")
      .replacingOccurrences(of: "分钟", with: "分")
      .replacingOccurrences(of: " ", with: "")
    return body.isEmpty ? nil : body
  }
}

// MARK: - 「时间线」竖向分列泳道视图（紧凑单行 + 捏合/按钮缩放 + 适合窗口一屏看全 + 放大可拖动）

/// 进程内时间线滚动位置记忆（按「完成/协作 + 时间范围 + 项目筛选」记住用户滑到的位置，切页回来精准恢复）
@MainActor
private final class TimelineScrollMemory {
  static let shared = TimelineScrollMemory()
  private var offsets: [String: CGPoint] = [:]

  func key(completedOnly: Bool, rangeKey: String, filterProject: String?) -> String {
    "\(completedOnly ? "done" : "collab")|\(rangeKey)|\(filterProject ?? "*")"
  }

  func saved(completedOnly: Bool, rangeKey: String, filterProject: String?) -> CGPoint? {
    offsets[key(completedOnly: completedOnly, rangeKey: rangeKey, filterProject: filterProject)]
  }

  func save(_ offset: CGPoint, completedOnly: Bool, rangeKey: String, filterProject: String?) {
    offsets[key(completedOnly: completedOnly, rangeKey: rangeKey, filterProject: filterProject)] = offset
  }
}

/// 非响应式滚动位置容器：只给缩放/拖动手势读取当前偏移，滚动时绝不触发 SwiftUI body 重绘
private final class TimelineScrollTracker {
  var offset: CGPoint = .zero
  var hasRestoredKey: String = ""
}

struct AssistantTimelineView: View {
  @Environment(Haiyin.self) private var desk
  @Environment(Collab.self) private var collab
  @Environment(\.colorScheme) private var scheme
  var data: AssistantTimelineData
  var range: AssistantTimelineRange
  /// 「完成时间线」：只显示任务完成（合并），点项目只收窄成单列，不切到单项目分支图
  var completedOnly: Bool = false

  @AppStorage("assistantTimelineZoomModeV2") private var zoomModeRaw = AssistantTimelineZoomMode.manual.rawValue
  @AppStorage("assistantTimelineZoomScaleV2") private var storedManualScale: Double = 1.0
  @AppStorage("assistantPreviewTimelineProject") private var previewTimelineProject = ""

  @State private var filterProject: String? = nil
  @State private var viewport: CGSize = .zero
  @State private var scrollPosition = ScrollPosition()
  @State private var scrollTracker = TimelineScrollTracker()
  @State private var pinchStart: (scale: CGFloat, offset: CGPoint)? = nil
  @State private var dragStartOffset: CGPoint? = nil

  private static let dayHeaderFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "M月d日 EEEE"
    return f
  }()

  /// 选中具体项目（非「全局决定」）时，直接展开整页宽的单项目分支时间线（含摘要、没送达红叉、展开全文与跳 AI 讨论）
  private var selectedBranchProject: String? {
    guard !completedOnly, let fp = filterProject, fp != AssistantTimelineData.globalLaneName else { return nil }
    return fp
  }

  private var zoomMode: AssistantTimelineZoomMode {
    AssistantTimelineZoomMode(rawValue: zoomModeRaw) ?? .fit
  }

  private var isFitMode: Bool { zoomMode == .fit }

  private var visibleLanes: [AssistantTimelineLane] {
    guard let fp = filterProject else { return data.lanes }
    return data.lanes.filter { $0.name == fp }
  }

  private var visibleNodes: [AssistantTimelineNode] {
    let base = filterProject.map { fp in data.nodes.filter { $0.project == fp } } ?? data.nodes
    return base.map { enrichTaskName($0) }
  }

  /// 合并 / 派活事件文本未提取到任务名时，兜底从看板取任务标题
  private func enrichTaskName(_ node: AssistantTimelineNode) -> AssistantTimelineNode {
    guard (node.kind == .merge || node.kind == .dispatch),
          node.taskName == nil,
          let task = node.task, !task.isEmpty,
          let boardTitle = collab.taskTitle(task, project: node.project)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
          !boardTitle.isEmpty
    else {
      return node
    }
    var copy = node
    copy.taskName = boardTitle
    return copy
  }

  private struct DayGroup: Identifiable {
    var id: String
    var label: String
    var eventCount: Int
    var rows: [AssistantTimelineData.SwimlaneRow]
    var laneBounds: [Int: (first: Int, last: Int)]
    var activeSpans: [Int: Set<Int>]
  }

  @State private var cachedDayGroups: [DayGroup] = []
  @State private var cachedTotalRowCount: Int = 0
  @State private var cachedGroupsSig: String = ""

  private func rebuildDayGroupsIfNeeded() {
    let sig = "\(data.nodes.count)|\(data.nodes.first?.id ?? "")|\(data.nodes.last?.id ?? "")|\(data.lanes.count)|\(filterProject ?? "*")"
    guard sig != cachedGroupsSig else { return }
    cachedGroupsSig = sig

    let cal = Calendar.current
    let f = Self.dayHeaderFormatter
    let base = filterProject.map { fp in data.nodes.filter { $0.project == fp } } ?? data.nodes
    let nodes = base.map { enrichTaskName($0) }

    var buckets: [(id: String, label: String, nodes: [AssistantTimelineNode])] = []
    for n in nodes {
      let dayStart = cal.startOfDay(for: n.date)
      let key = String(Int(dayStart.timeIntervalSince1970))
      let title: String = {
        if cal.isDateInToday(n.date) { return "今天 · " + f.string(from: n.date) }
        if cal.isDateInYesterday(n.date) { return "昨天 · " + f.string(from: n.date) }
        return f.string(from: n.date)
      }()
      if buckets.last?.id == key {
        buckets[buckets.count - 1].nodes.append(n)
      } else {
        buckets.append((key, title, [n]))
      }
    }
    let groups = buckets.map { b -> DayGroup in
      let rows = AssistantTimelineData.buildSwimlaneRows(from: b.nodes)
      return DayGroup(
        id: b.id,
        label: b.label,
        eventCount: b.nodes.count,
        rows: rows,
        laneBounds: Self.computeLaneRowBounds(in: rows),
        activeSpans: Self.computeActiveTaskSpans(in: rows)
      )
    }
    cachedDayGroups = groups
    cachedTotalRowCount = groups.reduce(0) { $0 + $1.rows.count }
  }

  private var dayGroups: [DayGroup] { cachedDayGroups }

  private var showDayDividers: Bool {
    !range.isSingleDay() || cachedDayGroups.count > 1
  }

  private var totalRowCount: Int { cachedTotalRowCount }

  private var metrics: AssistantTimelineZoom.LayoutMetrics {
    AssistantTimelineZoom.layout(
      laneCount: visibleLanes.count,
      rowCount: totalRowCount,
      dayDividerCount: showDayDividers ? dayGroups.count : 0,
      viewport: viewport,
      mode: zoomMode,
      manualScale: CGFloat(storedManualScale)
    )
  }

  var body: some View {
    let m = metrics

    VStack(spacing: 0) {
      // 顶部快速筛选 + 分类统计 + 右上角「− / 适合窗口 / +」缩放控制
      laneFilterBar(metrics: m)
      Rectangle().fill(DS.divider).frame(height: 1)

      if let branchProject = selectedBranchProject {
        // 单项目模式：直接展示整页宽分支时间线（分支画线 + AI 头像 + 标题 + 摘要 + 送达状态 + 原地展开 + 到 AI 讨论里看）
        ProjectTimelineView(project: branchProject)
          .id(branchProject)
      } else if data.nodes.isEmpty || visibleLanes.isEmpty {
        ContentUnavailableView(
          completedOnly
            ? "\(range.title)还没有完成的任务"
            : "\(range.title)还没有跨项目动态",
          systemImage: completedOnly ? "checkmark.circle" : "timeline.selection",
          description: Text(completedOnly
            ? "大脑把工人的活合并进主线后，这里按完成时刻落进对应项目的列。"
            : "各项目大脑派活、汇报、验收、合并、发版等动态会自动按项目落进对应泳道。")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .wallpaperPageBackground()
      } else {
        let isDefaultScale = abs(m.scale - 1.0) < 0.005
        ScrollView([.horizontal, .vertical], showsIndicators: true) {
          if isDefaultScale {
            // 100% 默认模式：LazyVStack 直接作为 ScrollView 子视图，只渲染屏幕内约 15 行（120fps 零卡顿，且无 scaleEffect 裁剪空白）
            timelineCanvasLazy(lanes: visibleLanes, metrics: m)
              .frame(minWidth: max(viewport.width, m.naturalWidth), alignment: .topLeading)
          } else {
            ZStack(alignment: .topLeading) {
              timelineCanvasLazy(lanes: visibleLanes, metrics: m)
                .frame(width: m.naturalWidth, alignment: .topLeading)
                .scaleEffect(m.scale, anchor: .topLeading)
            }
            .frame(width: max(viewport.width, m.scaledWidth), alignment: m.scaledWidth < viewport.width ? .top : .topLeading)
          }
        }
        .wallpaperPageBackground()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { old in
          let first = viewport.height < 1
          viewport = old
          if first { restoreScrollIfNeeded() }
        }
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: CGPoint.self) { $0.contentOffset } action: { _, offset in
          scrollTracker.offset = offset
          let k = TimelineScrollMemory.shared.key(
            completedOnly: completedOnly,
            rangeKey: range.cacheKey,
            filterProject: filterProject
          )
          if scrollTracker.hasRestoredKey == k {
            TimelineScrollMemory.shared.save(
              offset,
              completedOnly: completedOnly,
              rangeKey: range.cacheKey,
              filterProject: filterProject
            )
          }
        }
        // 触控板双指捏合缩放：以手指所在位置为锚点平滑缩放并记住比例
        .simultaneousGesture(
          MagnifyGesture()
            .onChanged { value in
              if pinchStart == nil { pinchStart = (m.scale, scrollTracker.offset) }
              guard let start = pinchStart else { return }
              applyManualZoom(
                start.scale * value.magnification,
                anchor: value.startAnchor,
                from: start,
                currentMetrics: m
              )
            }
            .onEnded { _ in
              pinchStart = nil
            }
        )
        // 放大后支持鼠标左键按住上下左右拖动画布（最小距离 6pt，不拦截卡片单击）
        .simultaneousGesture(
          DragGesture(minimumDistance: 6)
            .onChanged { value in
              guard m.canPan else { return }
              if dragStartOffset == nil { dragStartOffset = scrollTracker.offset }
              guard let start = dragStartOffset else { return }
              let maxX = max(0, m.scaledWidth - viewport.width)
              let maxY = max(0, m.scaledHeight - viewport.height)
              let nextX = max(0, min(maxX, start.x - value.translation.width))
              let nextY = max(0, min(maxY, start.y - value.translation.height))
              scrollPosition.scrollTo(x: nextX, y: nextY)
            }
            .onEnded { _ in
              dragStartOffset = nil
            }
        )
      }
    }
    .onAppear {
      rebuildDayGroupsIfNeeded()
      restoreScrollIfNeeded()
    }
    .onChange(of: data.nodes.count) { _, _ in
      rebuildDayGroupsIfNeeded()
      restoreScrollIfNeeded()
    }
    .onChange(of: data.nodes.last?.id) { _, _ in
      rebuildDayGroupsIfNeeded()
    }
    .onChange(of: filterProject) { _, _ in
      rebuildDayGroupsIfNeeded()
      restoreScrollIfNeeded(force: true)
    }
    .onChange(of: range) { _, _ in
      rebuildDayGroupsIfNeeded()
      restoreScrollIfNeeded(force: true)
    }
    .onChange(of: previewTimelineProject, initial: true) { _, p in
      if !p.isEmpty {
        filterProject = p
      } else if filterProject != nil && ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"] != nil {
        filterProject = nil
      }
    }
  }

  // MARK: - 缩放控制逻辑

  private func zoomIn(metrics m: AssistantTimelineZoom.LayoutMetrics) {
    let target = AssistantTimelineZoom.stepUp(from: m.scale)
    applyManualZoom(target, anchor: .center, from: (m.scale, scrollTracker.offset), currentMetrics: m)
  }

  private func zoomOut(metrics m: AssistantTimelineZoom.LayoutMetrics) {
    let target = AssistantTimelineZoom.stepDown(from: m.scale)
    applyManualZoom(target, anchor: .center, from: (m.scale, scrollTracker.offset), currentMetrics: m)
  }

  private func resetToFit() {
    zoomModeRaw = AssistantTimelineZoomMode.fit.rawValue
    scrollPosition.scrollTo(x: 0, y: 0)
  }

  /// 恢复当前「视图 + 时间范围 + 筛选」上次滑到的位置；首次进入该区间时默认从顶部（日期范围开头）开始。
  private func restoreScrollIfNeeded(force: Bool = false) {
    let k = TimelineScrollMemory.shared.key(
      completedOnly: completedOnly,
      rangeKey: range.cacheKey,
      filterProject: filterProject
    )
    if !force && scrollTracker.hasRestoredKey == k { return }
    let target = TimelineScrollMemory.shared.saved(
      completedOnly: completedOnly,
      rangeKey: range.cacheKey,
      filterProject: filterProject
    ) ?? .zero

    func apply() {
      scrollPosition.scrollTo(x: target.x, y: target.y)
      scrollTracker.offset = target
      scrollTracker.hasRestoredKey = k
    }
    DispatchQueue.main.async { apply() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { apply() }
  }

  private func applyManualZoom(
    _ requested: CGFloat,
    anchor: UnitPoint,
    from start: (scale: CGFloat, offset: CGPoint),
    currentMetrics: AssistantTimelineZoom.LayoutMetrics
  ) {
    let clamped = AssistantTimelineZoom.clamp(requested)
    let nextMetrics = AssistantTimelineZoom.layout(
      laneCount: visibleLanes.count,
      rowCount: totalRowCount,
      dayDividerCount: showDayDividers ? dayGroups.count : 0,
      viewport: viewport,
      mode: .manual,
      manualScale: clamped
    )

    let vpW = max(1, viewport.width)
    let vpH = max(1, viewport.height)
    let ratioX = (start.offset.x + vpW * anchor.x) / max(1, currentMetrics.scaledWidth)
    let ratioY = (start.offset.y + vpH * anchor.y) / max(1, currentMetrics.scaledHeight)
    let nextX = max(0, min(max(0, nextMetrics.scaledWidth - vpW), ratioX * nextMetrics.scaledWidth - vpW * anchor.x))
    let nextY = max(0, min(max(0, nextMetrics.scaledHeight - vpH), ratioY * nextMetrics.scaledHeight - vpH * anchor.y))

    zoomModeRaw = AssistantTimelineZoomMode.manual.rawValue
    storedManualScale = Double(clamped)
    scrollPosition.scrollTo(x: nextX, y: nextY)
  }

  // MARK: - 整张时间线画布（固定逻辑尺寸，外层统一等比缩放）

  private func timelineCanvasLazy(lanes: [AssistantTimelineLane], metrics m: AssistantTimelineZoom.LayoutMetrics) -> some View {
    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
      Section {
        ForEach(dayGroups) { group in
          if showDayDividers {
            dayDividerRow(group: group, totalWidth: m.naturalWidth)
          }

          ForEach(Array(group.rows.enumerated()), id: \.element.id) { rowIdx, row in
            swimlaneBodyRow(
              row: row,
              rowIndex: rowIdx,
              totalRows: group.rows.count,
              lanes: lanes,
              laneWidth: m.laneWidth,
              laneBounds: group.laneBounds,
              activeSpans: group.activeSpans
            )
          }
        }

        Color.clear.frame(height: AssistantTimelineZoom.bottomPadding)
      } header: {
        VStack(spacing: 0) {
          swimlaneHeader(lanes: lanes, laneWidth: m.laneWidth)
          Rectangle().fill(DS.divider).frame(height: 1)
        }
        .wallpaperSurfaceBackground()
      }
    }
    .wallpaperPageBackground()
  }

  // MARK: - 顶部筛选、分类汇总与右上角缩放按钮组

  private func laneFilterBar(metrics m: AssistantTimelineZoom.LayoutMetrics) -> some View {
    HStack(spacing: 10) {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 7) {
          if data.lanes.count > 1 || completedOnly {
            Button {
              withAnimation(.easeInOut(duration: 0.14)) { filterProject = nil }
            } label: {
              Text(completedOnly
                ? "\(range == .today ? "今日" : range.title)完成 \(data.nodes.count) 件"
                : "全部泳道 \(data.nodes.count)")
                .font(.system(size: 11, weight: filterProject == nil ? .semibold : .regular).monospacedDigit())
                .foregroundStyle(filterProject == nil ? .primary : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(filterProject == nil ? DS.selectedFill : DS.subtleFill))
            }
            .buttonStyle(.plain)
          }

          ForEach(data.lanes) { lane in
            let color = AssistantTimelineData.laneColor(lane.laneIndex, isGlobal: lane.isGlobal)
            let active = filterProject == lane.name
            Button {
              withAnimation(.easeInOut(duration: 0.14)) { filterProject = active ? nil : lane.name }
            } label: {
              HStack(spacing: 5) {
                Circle().fill(color).frame(width: 6.5, height: 6.5)
                Text(lane.isGlobal ? lane.name : ProjectLabel.text(lane.name))
                  .font(.system(size: 11, weight: active ? .semibold : .medium))
                  .foregroundStyle(.primary)
                Text("\(lane.count)")
                  .font(.system(size: 10, weight: .semibold).monospacedDigit())
                  .foregroundStyle(color)
              }
              .padding(.horizontal, 8)
              .padding(.vertical, 3.5)
              .background(Capsule().fill(active ? color.opacity(0.16) : DS.subtleFill))
              .overlay(Capsule().strokeBorder(active ? color.opacity(0.55) : Color.clear, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(active ? "点击回到全部泳道" : "只看「\(lane.name)」单列时间轴")
          }
        }
      }

      if let branchProject = selectedBranchProject {
        Button {
          desk.openBoard(project: branchProject)
        } label: {
          Label("打开「\(branchProject)」全景脑图", systemImage: "point.3.connected.trianglepath.dotted")
            .font(.system(size: 11, weight: .medium))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      } else {
        HStack(spacing: 8) {
          kindBadge(label: "派活", count: data.counts[.dispatch] ?? 0, color: .blue)
          kindBadge(label: "汇报", count: data.counts[.report] ?? 0, color: DS.roleWorker)
          kindBadge(label: "合并", count: data.counts[.merge] ?? 0, color: .green)
          kindBadge(label: "验收", count: data.counts[.verify] ?? 0, color: DS.roleQA)
          kindBadge(label: "发版", count: data.counts[.deploy] ?? 0, color: .teal)
          kindBadge(label: "待定", count: data.counts[.waitUser] ?? 0, color: .purple)
          if data.failedCount > 0 {
            HStack(spacing: 3) {
              Image(systemName: "xmark.circle.fill")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(DS.stateError)
              Text("未送达 \(data.failedCount)")
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(DS.stateError)
            }
          }
        }
        .fixedSize()

        Rectangle().fill(DS.divider).frame(width: 1, height: 14)

        // 右上角「− / 适合窗口 / +」缩放控制条
        zoomControlBar(metrics: m)
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 6)
    .wallpaperSurfaceBackground()
  }

  private func zoomControlBar(metrics m: AssistantTimelineZoom.LayoutMetrics) -> some View {
    let atMin = m.scale <= AssistantTimelineZoom.minScale + 0.001
    let atMax = m.scale >= AssistantTimelineZoom.maxScale - 0.001
    let pct = Int((m.scale * 100).rounded())

    return HStack(spacing: 6) {
      Button {
        applyManualZoom(1.0, anchor: .center, from: (m.scale, scrollTracker.offset), currentMetrics: m)
      } label: {
        Text("\(pct)%")
          .font(.system(size: 10.5, weight: .medium).monospacedDigit())
          .foregroundStyle(isFitMode ? .secondary : DS.roleAssistant)
          .frame(minWidth: 34, alignment: .trailing)
      }
      .buttonStyle(.plain)
      .help("恢复 100% 原始大小")

      HStack(spacing: 0) {
        Button {
          zoomOut(metrics: m)
        } label: {
          Image(systemName: "minus")
            .font(.system(size: 10.5, weight: .semibold))
            .frame(width: 24, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(atMin ? .tertiary : .primary)
        .disabled(atMin)
        .help("缩小时间线（也支持触控板双指捏合）")

        Rectangle().fill(DS.divider).frame(width: 1, height: 13)

        Button {
          resetToFit()
        } label: {
          Text("适合窗口")
            .font(.system(size: 11, weight: isFitMode ? .semibold : .medium))
            .foregroundStyle(isFitMode ? DS.roleAssistant : .secondary)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(isFitMode ? DS.roleAssistant.opacity(0.13) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("一键把全部项目和事件缩进当前窗口（默认）")

        Rectangle().fill(DS.divider).frame(width: 1, height: 13)

        Button {
          zoomIn(metrics: m)
        } label: {
          Image(systemName: "plus")
            .font(.system(size: 10.5, weight: .semibold))
            .frame(width: 24, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(atMax ? .tertiary : .primary)
        .disabled(atMax)
        .help("放大时间线（放大后可上下左右拖动）")
      }
      .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.subtleFill))
      .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))
      .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
    .fixedSize()
  }

  @ViewBuilder
  private func kindBadge(label: String, count: Int, color: Color) -> some View {
    if count > 0 {
      HStack(spacing: 3) {
        Circle().fill(color).frame(width: 5, height: 5)
        Text("\(label) \(count)")
          .font(.system(size: 10.5).monospacedDigit())
          .foregroundStyle(.secondary)
      }
    }
  }

  // MARK: - 泳道表头（每个项目正上方写清名字）

  private func swimlaneHeader(lanes: [AssistantTimelineLane], laneWidth: CGFloat) -> some View {
    HStack(spacing: 0) {
      HStack {
        Spacer()
        Text("时间")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(.tertiary)
      }
      .padding(.trailing, 10)
      .frame(width: AssistantTimelineZoom.timeColWidth, height: AssistantTimelineZoom.headerHeight)
      .wallpaperSurfaceBackground()

      ForEach(Array(lanes.enumerated()), id: \.element.id) { idx, lane in
        let color = AssistantTimelineData.laneColor(lane.laneIndex, isGlobal: lane.isGlobal)
        HStack(spacing: 0) {
          Rectangle().fill(DS.divider).frame(width: 1)

          VStack(spacing: 0) {
            Rectangle()
              .fill(color)
              .frame(height: 2.5)

            HStack(spacing: 6) {
              Button {
                if !lane.isGlobal {
                  withAnimation(.easeInOut(duration: 0.14)) { filterProject = lane.name }
                }
              } label: {
                HStack(spacing: 6) {
                  Circle().fill(color).frame(width: 7, height: 7)
                  Text(lane.isGlobal ? lane.name : ProjectLabel.text(lane.name))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                  Text("\(lane.count)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(color)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 0.5)
                    .background(Capsule().fill(color.opacity(0.13)))
                }
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .help(lane.isGlobal ? "跨项目动态" : "展开「\(lane.name)」完整分支时间线")

              Spacer(minLength: 4)

              if !lane.isGlobal {
                Button {
                  desk.openBoard(project: lane.name)
                } label: {
                  Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("打开「\(lane.name)」的完整任务脑图")
              }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(laneColumnTint(index: idx, isHeader: true))
          }
        }
        .frame(width: laneWidth, height: AssistantTimelineZoom.headerHeight)
      }
    }
    .wallpaperSurfaceBackground()
  }

  private func dayDividerRow(group: DayGroup, totalWidth: CGFloat) -> some View {
    HStack(spacing: 8) {
      Text(group.label)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
      Text("\(group.eventCount) 条")
        .font(.system(size: 10).monospacedDigit())
        .foregroundStyle(.tertiary)
      Spacer()
    }
    .padding(.horizontal, 14)
    .frame(width: totalWidth, height: AssistantTimelineZoom.dayDividerHeight, alignment: .leading)
    .background(DS.surface.opacity(0.92))
    .overlay(alignment: .bottom) {
      Rectangle().fill(DS.divider).frame(height: 0.75)
    }
  }

  // MARK: - 泳道正文单行（固定紧凑行高 30pt：左时间轴 + 右侧并排单行事件卡）

  private func swimlaneBodyRow(
    row: AssistantTimelineData.SwimlaneRow,
    rowIndex: Int,
    totalRows: Int,
    lanes: [AssistantTimelineLane],
    laneWidth: CGFloat,
    laneBounds: [Int: (first: Int, last: Int)],
    activeSpans: [Int: Set<Int>]
  ) -> some View {
    let rowH = AssistantTimelineZoom.rowHeight

    return HStack(spacing: 0) {
      // 最左时间列：时刻文字 + 竖向主刻度线 + 小圆点
      ZStack(alignment: .trailing) {
        GeometryReader { g in
          let lineX = g.size.width - 5
          let topY: CGFloat = rowIndex == 0 ? g.size.height / 2 : 0
          let botY: CGFloat = rowIndex == totalRows - 1 ? g.size.height / 2 : g.size.height
          if topY < botY {
            Path { p in
              p.move(to: CGPoint(x: lineX, y: topY))
              p.addLine(to: CGPoint(x: lineX, y: botY))
            }
            .stroke(DS.borderStrong, lineWidth: 1)
          }
          Circle()
            .fill(DS.surface)
            .overlay(Circle().strokeBorder(DS.borderStrong, lineWidth: 1.25))
            .frame(width: 6, height: 6)
            .position(x: lineX, y: g.size.height / 2)
        }
        .allowsHitTesting(false)

        Text(formatRowClock(row))
          .font(.system(size: 10.5, weight: .medium).monospacedDigit())
          .foregroundStyle(.secondary)
          .padding(.trailing, 12)
      }
      .frame(width: AssistantTimelineZoom.timeColWidth, height: rowH)

      // 并排泳道格
      ForEach(Array(lanes.enumerated()), id: \.element.id) { colIdx, lane in
        let color = AssistantTimelineData.laneColor(lane.laneIndex, isGlobal: lane.isGlobal)
        let node = row.cells[lane.laneIndex]
        let bound = laneBounds[lane.laneIndex]
        let isInTaskSpan = activeSpans[lane.laneIndex]?.contains(rowIndex) ?? false

        HStack(spacing: 0) {
          Rectangle().fill(DS.divider).frame(width: 1)

          ZStack {
            // 泳道中心引导竖线（同任务派活→合并跨度内加粗高亮）
            if let bound, rowIndex >= bound.first, rowIndex <= bound.last {
              GeometryReader { g in
                let midX = g.size.width / 2
                let midY = g.size.height / 2
                let topY: CGFloat = rowIndex == bound.first ? midY : 0
                let botY: CGFloat = rowIndex == bound.last ? midY : g.size.height
                if topY < botY {
                  Path { p in
                    p.move(to: CGPoint(x: midX, y: topY))
                    p.addLine(to: CGPoint(x: midX, y: botY))
                  }
                  .stroke(
                    color.opacity(isInTaskSpan ? 0.65 : 0.22),
                    style: StrokeStyle(
                      lineWidth: isInTaskSpan ? 2.0 : 1.1,
                      lineCap: .round,
                      dash: isInTaskSpan ? [] : [3, 3]
                    )
                  )
                }
              }
              .allowsHitTesting(false)
            }

            if let node {
              SwimlaneEventCard(
                node: node,
                laneColor: color,
                timeLabel: formatNodeClock(node),
                onOpenBranchTimeline: node.isGlobalProject ? nil : {
                  withAnimation(.easeInOut(duration: 0.14)) { filterProject = node.project }
                },
                onJumpToChat: node.messageID.map { mid in
                  { desk.openDiscussion(project: node.project, messageID: mid) }
                },
                onOpenTarget: node.isGlobalProject ? nil : {
                  desk.openBoard(project: node.project)
                }
              )
              .padding(.horizontal, 8)
            }
          }
          .frame(maxWidth: .infinity, minHeight: rowH, maxHeight: rowH)
          .background(laneColumnTint(index: colIdx, isHeader: false))
        }
        .frame(width: laneWidth, height: rowH)
      }
    }
    .frame(height: rowH)
    .overlay(alignment: .bottom) {
      Rectangle()
        .fill(DS.divider.opacity(0.35))
        .frame(height: 0.5)
    }
  }

  private func laneColumnTint(index: Int, isHeader: Bool) -> Color {
    if isHeader {
      return index.isMultiple(of: 2) ? DS.surface : DS.subtleFill.opacity(scheme == .dark ? 0.5 : 0.45)
    }
    if index.isMultiple(of: 2) {
      return Color.clear
    }
    return scheme == .dark ? Color.white.opacity(0.02) : Color.black.opacity(0.018)
  }

  private func formatRowClock(_ row: AssistantTimelineData.SwimlaneRow) -> String {
    formatClock(date: row.date, hasClockTime: row.hasClockTime)
  }

  private func formatNodeClock(_ node: AssistantTimelineNode) -> String {
    formatClock(date: node.date, hasClockTime: node.hasClockTime)
  }

  private func formatClock(date: Date, hasClockTime: Bool) -> String {
    if !hasClockTime {
      let f = DateFormatter()
      f.dateFormat = "MM-dd"
      return Calendar.current.isDateInToday(date) ? "今日" : f.string(from: date)
    }
    if !Calendar.current.isDateInToday(date) {
      let f = DateFormatter()
      f.dateFormat = "HH:mm"
      return f.string(from: date)
    }
    return ChatTime.clock(date)
  }

  /// 每条泳道在当前天里第一张卡片到最后一张卡片的行号区间
  private static func computeLaneRowBounds(in rows: [AssistantTimelineData.SwimlaneRow]) -> [Int: (first: Int, last: Int)] {
    var bounds: [Int: (first: Int, last: Int)] = [:]
    for (idx, row) in rows.enumerated() {
      for laneIdx in row.cells.keys {
        if let prev = bounds[laneIdx] {
          bounds[laneIdx] = (prev.first, idx)
        } else {
          bounds[laneIdx] = (idx, idx)
        }
      }
    }
    return bounds
  }

  /// 同一泳道内，同一任务的 merge（上）到 dispatch（下）之间的行号集合，用来加粗高亮任务连接线
  private static func computeActiveTaskSpans(in rows: [AssistantTimelineData.SwimlaneRow]) -> [Int: Set<Int>] {
    var result: [Int: Set<Int>] = [:]
    var merges: [String: [Int]] = [:]
    var dispatches: [String: [Int]] = [:]
    var laneForKey: [String: Int] = [:]

    for (idx, row) in rows.enumerated() {
      for (laneIdx, node) in row.cells {
        guard let task = node.task, !task.isEmpty else { continue }
        let key = "\(laneIdx)|\(TaskID.base(task))"
        laneForKey[key] = laneIdx
        if node.kind == .merge {
          merges[key, default: []].append(idx)
        } else if node.kind == .dispatch {
          dispatches[key, default: []].append(idx)
        }
      }
    }

    for (key, mergeRows) in merges {
      guard let dispatchRows = dispatches[key], let laneIdx = laneForKey[key] else { continue }
      for mIdx in mergeRows {
        if let dIdx = dispatchRows.first(where: { $0 > mIdx }) {
          for r in mIdx...dIdx {
            result[laneIdx, default: []].insert(r)
          }
        }
      }
    }
    return result
  }
}

/// 落在项目泳道里的丰富事件卡：上方图标 + 任务号 + 标题 + 用时/时间，下方一行摘要或红色未送达提示；点开看全文并可直达 AI 讨论
private struct SwimlaneEventCard: View {
  let node: AssistantTimelineNode
  let laneColor: Color
  let timeLabel: String
  var onOpenBranchTimeline: (() -> Void)? = nil
  var onJumpToChat: (() -> Void)? = nil
  var onOpenTarget: (() -> Void)? = nil
  @State private var hovered = false
  @State private var showDetail = false
  @State private var loadedBody: String? = nil

  private var kindTint: Color {
    if node.failed { return DS.stateError }
    switch node.kind {
    case .dispatch: return laneColor
    case .report: return DS.roleWorker
    case .message: return .blue
    case .merge: return .green
    case .verify: return DS.roleQA
    case .deploy: return .teal
    case .waitUser: return .purple
    }
  }

  private var kindLabel: String {
    if node.failed { return "未送达" }
    switch node.kind {
    case .dispatch: return "派活"
    case .report: return "汇报"
    case .message: return "讨论"
    case .merge: return "合并"
    case .verify: return "验收"
    case .deploy: return "发版"
    case .waitUser: return "待定"
    }
  }

  private var statusTint: Color {
    if node.failed { return DS.stateError }
    switch node.kind {
    case .merge: return DS.roleWorker
    case .report: return DS.roleWorker
    case .message: return .secondary
    case .deploy: return .teal
    case .verify: return DS.roleQA
    case .waitUser: return .purple
    case .dispatch: return .secondary
    }
  }

  private var kindSymbol: String {
    if node.failed { return "xmark.circle.fill" }
    switch node.kind {
    case .dispatch: return "circle"
    case .report: return "text.bubble.fill"
    case .message: return "paperplane.fill"
    case .merge: return "checkmark.circle.fill"
    case .verify: return "checkmark.seal.fill"
    case .deploy: return "icloud.and.arrow.up.fill"
    case .waitUser: return "hand.raised.fill"
    }
  }

  private var compactTitle: String {
    AssistantTimelineZoom.compactTitle(for: node)
  }

  private var compactDuration: String? {
    node.kind == .merge ? AssistantTimelineZoom.compactDuration(from: node.status) : nil
  }

  /// 第二行副标题：未送达优先显示红色原因；合并/派活类显示执行人动作（「agy-t123 合并」/「派给 …」），其余显示摘要或状态
  private var subtitleLine: (text: String, isError: Bool)? {
    if node.failed {
      let msg = node.status.isEmpty ? "没有送达" : node.status
      return (msg, true)
    }
    if node.kind == .merge || node.kind == .dispatch {
      let actor = (node.actorLine ?? node.title).trimmingCharacters(in: .whitespacesAndNewlines)
      if !actor.isEmpty && actor != compactTitle {
        return (actor, false)
      }
    }
    let cleanSummary = node.summary.trimmingCharacters(in: .whitespacesAndNewlines)
    if !cleanSummary.isEmpty && cleanSummary != compactTitle && cleanSummary != node.title {
      return (cleanSummary, false)
    }
    let cleanStatus = node.status.trimmingCharacters(in: .whitespacesAndNewlines)
    if !cleanStatus.isEmpty && compactDuration == nil {
      return (cleanStatus, false)
    }
    return nil
  }

  private var hoverTooltip: String {
    let headTitle: String = {
      if (node.kind == .merge || node.kind == .dispatch),
         let task = node.task, !task.isEmpty,
         let taskName = node.taskName, !taskName.isEmpty {
        return "\(task) · \(taskName)"
      }
      return compactTitle
    }()
    var lines: [String] = ["\(node.project) · \(headTitle) · \(timeLabel)"]
    if let actor = node.actorLine?.trimmingCharacters(in: .whitespacesAndNewlines),
       !actor.isEmpty, actor != compactTitle {
      lines.append(actor)
    }
    let cleanSummary = node.summary.trimmingCharacters(in: .whitespacesAndNewlines)
    let isDuplicateSummary: Bool = {
      if cleanSummary.isEmpty || cleanSummary == compactTitle || cleanSummary == node.title { return true }
      if let taskName = node.taskName, !taskName.isEmpty {
        let stripped = AssistantTimelineData.extractTaskName(
          from: cleanSummary,
          task: node.task,
          isDispatch: node.kind == .dispatch
        )
        if stripped == taskName { return true }
      }
      return false
    }()
    if !isDuplicateSummary {
      lines.append(cleanSummary)
    }
    if !node.status.isEmpty {
      lines.append(node.status)
    }
    if let commit = node.commit, !commit.isEmpty {
      lines.append("提交：\(commit)")
    }
    lines.append("点击查看全文")
    return lines.joined(separator: "\n")
  }

  var body: some View {
    Button {
      showDetail.toggle()
      if showDetail, loadedBody == nil {
        loadFullBodyIfNeeded()
      }
    } label: {
      HStack(spacing: 7) {
        // 左侧语义色竖条
        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
          .fill(kindTint.opacity(node.kind == .dispatch && !node.failed ? 0.65 : 0.92))
          .frame(width: 3, height: subtitleLine == nil ? 20 : 30)

        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 5) {
            Image(systemName: kindSymbol)
              .font(.system(size: node.kind == .dispatch && !node.failed ? 9.5 : 11, weight: .bold))
              .foregroundStyle(kindTint)
              .fixedSize()

            if let task = node.task, !task.isEmpty {
              Text(task)
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(laneColor)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1)
                .background(laneColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                .fixedSize()
            }

            Text(compactTitle)
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(.primary)
              .lineLimit(1)
              .truncationMode(.tail)

            Spacer(minLength: 4)

            if let dur = compactDuration {
              Text(dur)
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(DS.roleWorker)
                .fixedSize()
            }

            Text(timeLabel)
              .font(.system(size: 10, weight: .regular).monospacedDigit())
              .foregroundStyle(.tertiary)
              .fixedSize()
          }

          if let sub = subtitleLine {
            Text(sub.text)
              .font(.system(size: 10.5, weight: sub.isError ? .medium : .regular))
              .foregroundStyle(sub.isError ? DS.stateError : .secondary)
              .lineLimit(1)
              .truncationMode(.tail)
          }
        }
      }
      .padding(.leading, 6)
      .padding(.trailing, 9)
      .frame(maxWidth: .infinity, minHeight: 46, maxHeight: 46, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
          .fill(node.failed ? DS.stateError.opacity(0.05) : DS.surface)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
          .strokeBorder(
            (hovered || showDetail)
              ? kindTint.opacity(0.7)
              : (node.failed ? DS.stateError.opacity(0.42) : DS.border),
            lineWidth: (hovered || showDetail || node.failed) ? 1.0 : 0.75
          )
      )
      .shadow(color: DS.shadow, radius: hovered ? 2.5 : 0.8, y: 0.5)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .help(hoverTooltip)
    .popover(isPresented: $showDetail, arrowEdge: .bottom) {
      detailPopover
    }
  }

  private func loadFullBodyIfNeeded() {
    let fallback = node.rawText.isEmpty ? node.summary : node.rawText
    guard let file = node.bodyFile, !file.isEmpty else {
      loadedBody = fallback
      return
    }
    Task {
      let full = await Task.detached(priority: .userInitiated) {
        let path = ChatBodyCache.absolutePath(file)
        if let text = try? String(contentsOfFile: path, encoding: .utf8), !text.isEmpty {
          return text
        }
        return fallback
      }.value
      loadedBody = full
    }
  }

  private var detailPopover: some View {
    let displayBody = (loadedBody ?? (node.rawText.isEmpty ? node.summary : node.rawText))
      .trimmingCharacters(in: .whitespacesAndNewlines)

    return VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Image(systemName: kindSymbol)
          .font(.system(size: 12, weight: .bold))
          .foregroundStyle(kindTint)
        Text(kindLabel)
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(kindTint)
          .padding(.horizontal, 6)
          .padding(.vertical, 1.5)
          .background(kindTint.opacity(0.14), in: Capsule())

        if let task = node.task, !task.isEmpty {
          Text(task)
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .foregroundStyle(laneColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(laneColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }

        Spacer(minLength: 8)

        Text(timeLabel)
          .font(.system(size: 11, weight: .medium).monospacedDigit())
          .foregroundStyle(.secondary)
      }

      Text("\(node.project) · \(compactTitle)")
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.primary)
        .textSelection(.enabled)

      if let actor = node.actorLine?.trimmingCharacters(in: .whitespacesAndNewlines),
         !actor.isEmpty, actor != compactTitle {
        Text(actor)
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
      }

      if !displayBody.isEmpty && displayBody != node.title {
        ScrollView {
          Text(displayBody)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
        .frame(maxHeight: 220)
      }

      if !node.status.isEmpty || (node.commit?.isEmpty == false) {
        HStack(spacing: 8) {
          if !node.status.isEmpty {
            Text(node.status)
              .font(.system(size: 11, weight: node.failed ? .semibold : .medium))
              .foregroundStyle(statusTint)
              .fixedSize(horizontal: false, vertical: true)
          }
          if let commit = node.commit, !commit.isEmpty {
            Text(commit)
              .font(.system(size: 10.5, design: .monospaced))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(DS.subtleFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
          }
        }
      }

      Rectangle().fill(DS.divider).frame(height: 1)

      HStack(spacing: 8) {
        if let onJumpToChat {
          Button {
            showDetail = false
            onJumpToChat()
          } label: {
            Label("到项目群里看", systemImage: "arrow.turn.down.right")
              .font(.caption.weight(.medium))
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }

        Spacer()

        if let onOpenBranchTimeline {
          Button {
            showDetail = false
            onOpenBranchTimeline()
          } label: {
            Text("分支时间线")
              .font(.caption.weight(.medium))
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        if let onOpenTarget {
          Button {
            showDetail = false
            onOpenTarget()
          } label: {
            Label("全景脑图", systemImage: "arrow.up.right")
              .font(.caption.weight(.medium))
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }
    }
    .padding(14)
    .frame(width: 360, alignment: .leading)
  }
}
