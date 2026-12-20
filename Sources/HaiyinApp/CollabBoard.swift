import AppKit
import SwiftUI

// MARK: - 任务作战地图（T29）
// 横向脑图：最左根节点＝项目 + 大脑，向右分「进行中 / 待验收 / 排队中 / 已完成」四个分支，
// 每个任务一个节点卡片、一条清晰曲线；按 TODO.md「依赖」列画依赖箭头；顶部是今日时间线（events.jsonl）；
// 点节点或头像，右侧弹出可收起信息栏，里面是共用的 MemberInfoCard（T28 复用）。缩放、图例、小地图暂不做。

struct MapAnchorKey: PreferenceKey {
  static let defaultValue: [String: Anchor<CGRect>] = [:]
  static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
    value.merge(nextValue(), uniquingKeysWith: { _, new in new })
  }
}

/// 作战地图的四个分支
enum MapBranch: String, CaseIterable, Identifiable {
  case active, review, queue, done, paused
  var id: String { rawValue }
  var title: String {
    switch self {
    case .active: "进行中"
    case .review: "待验收"
    case .queue: "排队中"
    case .done: "已完成"
    case .paused: "暂缓"
    }
  }
  /// 默认折叠成「暂缓 (N) ⌄」的分支
  var collapsible: Bool { self == .paused }
  var symbol: String {
    switch self {
    case .active: "bolt.fill"
    case .review: "checkmark.seal"
    case .queue: "tray.full"
    case .done: "checkmark.circle.fill"
    case .paused: "pause.circle"
    }
  }
  /// 沿用状态配色：进行中橙（working）、待验收蓝（等人看）、排队灰、已完成绿
  var color: Color {
    switch self {
    case .active: .orange
    case .review: .blue
    case .queue: .gray
    case .done: .green
    case .paused: .brown
    }
  }
}

/// 信息栏里看的是谁：成员（members.json 的 id）或没派人的任务
enum BoardPick: Hashable {
  case member(String)
  case task(String)

  var raw: String {
    switch self {
    case .member(let id): "member:" + id
    case .task(let id): "task:" + id
    }
  }

  init?(raw: String) {
    // 截图预览指令用冒号分段，所以也认「member=<id>」「task=<编号>」写法
    let raw = raw.hasPrefix("member=") || raw.hasPrefix("task=")
      ? raw.replacingOccurrences(of: "=", with: ":", options: [], range: raw.range(of: "="))
      : raw
    if raw.hasPrefix("member:") { self = .member(String(raw.dropFirst(7))) }
    else if raw.hasPrefix("task:") { self = .task(String(raw.dropFirst(5))) }
    else { return nil }
  }
}

/// 地图上的一个任务节点
struct MapTask: Identifiable {
  var item: TodoItem
  var branch: MapBranch
  var worker: AgentRow?
  var start: Date?
  var merged: Date?
  var id: String { item.id }

  /// 负责人此刻是不是正在做这一条（在线且当前任务就是它）
  var workerOnIt: Bool {
    guard let w = worker else { return false }
    return w.state != .missing && w.task.map(TaskID.base) == item.id
  }

  /// 「已干多久」：进行中 / 待验收从第一次派活算到现在，已完成算派活→合并
  var elapsed: String? {
    switch branch {
    case .active, .review:
      guard let s = start ?? worker?.since else { return nil }
      return "已干 " + spanText(Date().timeIntervalSince(s))
    case .done:
      if let s = start, let m = merged, m >= s { return "用时 " + spanText(m.timeIntervalSince(s)) }
      return nil
    case .queue, .paused:
      return nil
    }
  }
}

enum CompletionRange: String, CaseIterable {
  case today = "今日", week = "本周", month = "本月", all = "全部"
}

struct CompletionCalendar {
  private let calendar: Calendar
  private let day, week, month: DateInterval

  init(now: Date = Date(), timeZone: TimeZone = .current) {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    cal.firstWeekday = 2
    calendar = cal
    day = cal.dateInterval(of: .day, for: now)!
    week = cal.dateInterval(of: .weekOfYear, for: now)!
    month = cal.dateInterval(of: .month, for: now)!
  }

  func includes(_ date: Date?, in range: CompletionRange) -> Bool {
    guard let date else { return range == .all }
    let interval: DateInterval
    switch range {
    case .today: interval = day
    case .week: interval = week
    case .month: interval = month
    case .all: return true
    }
    return date >= interval.start && date < interval.end
  }

  func label(_ date: Date?) -> String {
    guard let date else { return "时间未知" }
    let time = String(format: "%02d:%02d", calendar.component(.hour, from: date), calendar.component(.minute, from: date))
    if includes(date, in: .today) { return time }
    if includes(date, in: .week) {
      let weekday = ["日", "一", "二", "三", "四", "五", "六"][calendar.component(.weekday, from: date) - 1]
      return "周\(weekday) " + time
    }
    return String(format: "%02d-%02d", calendar.component(.month, from: date), calendar.component(.day, from: date))
  }
}

struct CompletedTasks {
  let groups: [CompletionRange: [MapTask]]
  let selected: CompletionRange
  let visible: [MapTask]
  let remaining: Int

  init(tasks: [MapTask], calendar: CompletionCalendar, preferred: CompletionRange, expanded: Bool) {
    let done = tasks.filter { $0.branch == .done }.sorted { ($0.merged ?? .distantPast) > ($1.merged ?? .distantPast) }
    let groups = Dictionary(uniqueKeysWithValues: CompletionRange.allCases.map { range in
      (range, done.filter { calendar.includes($0.merged, in: range) })
    })
    // 自动跳过空范围时保留手选偏好，切回原项目后仍然有效。
    let selected = groups[preferred]?.isEmpty == false ? preferred :
      CompletionRange.allCases.first { groups[$0]?.isEmpty == false } ?? .today
    let matches = groups[selected] ?? []
    self.groups = groups
    self.selected = selected
    visible = expanded ? matches : Array(matches.prefix(12))
    remaining = matches.count - visible.count
  }
}

struct MapWire {
  enum Kind { case tree, dependency }
  var fromID: String
  var toID: String
  var color: Color
  var kind: Kind = .tree
  var lineWidth: CGFloat = 1.6
  var animated = false
  /// 依赖弧线的错开序号：多条弧线不挤在同一条竖线上
  var lane = 0
}

struct TaskBoardView: View {
  @Environment(Haiyin.self) private var desk
  @Environment(Collab.self) private var collab
  @Environment(\.colorScheme) private var scheme
  @State private var project: String?
  @State private var section: String?
  @State private var query = ""
  @AppStorage("boardCompletionRange") private var completionRange = CompletionRange.today
  /// 嵌入全景脑图时每个项目独立维护自己的「今日 / 本周 / 本月 / 全部」范围，避免多项目同时展开互相串台
  @State private var embeddedCompletionRange = CompletionRange.today
  @State private var expandedDone = false
  @State private var showPaused = false
  @State private var showHistory = false
  @AppStorage("boardPick") private var pickRaw = ""
  /// 已完成卡片点中的是哪一张（任务编号）：右栏照旧看工人，但只亮这一张，不让同一工人的其他已完成卡片一起亮
  @AppStorage("boardPickDone") private var pickDone = ""
  @AppStorage("boardInspectorVisible") private var inspectorVisible = false
  /// 仅供隔离截图预览（HAIYIN_PREVIEW_CMD_FILE）用：不用鼠标也能填搜索、展开已完成与历史成员
  @AppStorage("boardPreviewQuery") private var previewQuery = ""
  @AppStorage("boardPreviewDone") private var previewDone = false
  @AppStorage("boardPreviewHideProject") private var previewHideProject = ""
  /// 点了「从全景移除」后等待确认的项目名
  @State private var pendingHideProject: String? = nil
  @State private var hoverProjectHeader = false

  /// 嵌在海印助手「全景」里、挂在项目节点右边原地展开时用：只画分支和任务卡（不画根节点、顶栏、今日时间线和右栏）
  private let embeddedProject: String?
  /// 嵌入时可用的宽度（决定「已完成」网格排几列）
  private let embeddedWidth: CGFloat

  init(embeddedProject: String? = nil, embeddedWidth: CGFloat = 900) {
    self.embeddedProject = embeddedProject
    self.embeddedWidth = embeddedWidth
  }

  private var boards: [TodoBoard] { collab.data.boards }
  private var board: TodoBoard? { boards.first { $0.project == project } ?? boards.first }
  private var pick: BoardPick? { BoardPick(raw: pickRaw) }
  private var activeCompletionRange: CompletionRange {
    embeddedProject != nil ? embeddedCompletionRange : completionRange
  }

  var body: some View {
    if let ep = embeddedProject {
      embeddedBody(ep)
    } else {
      fullBody
    }
  }

  /// 嵌入模式：分支 + 任务卡，连线从左边缘中点（紧挨着全景里的项目节点）发出（支持无 TODO.md 但有合并记录的项目）
  @ViewBuilder
  private func embeddedBody(_ name: String) -> some View {
    let b = boards.first(where: { $0.project == name })
    let allTasks = Self.buildTasks(for: name, board: b, collab: collab)
    if b != nil || !allTasks.isEmpty {
      let displayBoard = b ?? TodoBoard(project: name, file: "", sections: [], items: [], text: "")
      let sec = section ?? b?.sections.last ?? ""
      let calendar = CompletionCalendar()
      let completed = CompletedTasks(tasks: allTasks, calendar: calendar, preferred: activeCompletionRange, expanded: expandedDone)
      mindMap(board: displayBoard, section: sec, tasks: allTasks, all: allTasks, completed: completed, calendar: calendar,
              brain: nil, standby: [], viewport: embeddedWidth, embedded: true)
        // 内部锚点（root / branch / task）只给自己画线用，不往外传，免得和相邻项目脑图撞车
        .transformPreference(MapAnchorKey.self) { $0 = [:] }
        .onChange(of: completed.selected) { expandedDone = false }
    }
  }

  private var fullBody: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let b = board {
        let sec = section ?? b.sections.last ?? ""
        // 别的仓库的条目（如 quotlet、WeChatKB 里做的 T3 / T5 / T7）不进本项目地图；同时融合 events.jsonl 里的合并记录
        let allTasks = Self.buildTasks(for: b.project, board: b, section: sec, collab: collab)
        let tasks = filter(allTasks)
        let calendar = CompletionCalendar()
        let completed = CompletedTasks(tasks: tasks, calendar: calendar, preferred: activeCompletionRange, expanded: expandedDone)
        let projectRows = collab.rows.filter { $0.project == b.project }
        let brain = projectRows.first { $0.isBrain && $0.state != .missing } ?? projectRows.first(where: \.isBrain)
        let busyIDs = Set(allTasks.filter { $0.branch == .active || $0.branch == .review }.compactMap { $0.workerOnIt ? $0.worker?.id : nil })
        let others = projectRows.filter { !$0.isBrain && !busyIDs.contains($0.id) }
        // 在线但手上没有进行中 / 待验收任务的：在根节点里显示「在线待命」
        let standby = others.filter { $0.state != .missing && ($0.conf != nil || $0.task != nil) }
        // 离线（off）且手上没有进行中任务的登记成员：收进底部「历史成员」，不再算执行中
        let history = others.filter { $0.state == .missing && $0.conf?.role != nil }

        controls(b, tasks: allTasks, today: allTasks.filter { $0.branch == .done && calendar.includes($0.merged, in: .today) }.count)
          .padding(.horizontal, 20)
          .padding(.vertical, 10)
          .wallpaperSurfaceBackground()
        Rectangle().fill(DS.divider).frame(height: 1)

        HStack(spacing: 0) {
          VStack(spacing: 0) {
            TodayTimeline(events: collab.todayEvents(project: b.project)) { e in
              if let a = e.agent, let r = collab.member(a) { choose(.member(r.id)) }
              else if let t = e.task { choose(.task(TaskID.base(t))) }
            }
            .zIndex(2)
            Rectangle().fill(DS.divider).frame(height: 1)

            ZStack {
              DotGridBackground(isDark: scheme == .dark)
              GeometryReader { geo in
                ScrollView([.horizontal, .vertical], showsIndicators: true) {
                  VStack(alignment: .leading, spacing: 26) {
                    mindMap(board: b, section: sec, tasks: tasks, all: allTasks, completed: completed, calendar: calendar, brain: brain, standby: standby, viewport: geo.size.width)
                    if !history.isEmpty {
                      historyMembers(history)
                    }
                  }
                  .padding(.vertical, 24)
                  .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
                }
              }
            }
          }
          .wallpaperPageBackground()
          .onChange(of: b.project) { expandedDone = false }
          .onChange(of: sec) { expandedDone = false }
          .onChange(of: query) { expandedDone = false }
          .onChange(of: completed.selected) { expandedDone = false }
          .onChange(of: previewDone, initial: true) { _, v in expandedDone = v; showPaused = v; showHistory = v }
          .onChange(of: previewQuery, initial: true) { _, v in query = v }

          if inspectorVisible {
            Rectangle().fill(DS.divider).frame(width: 1)
            BoardInspectorPanel(project: b.project)
              .frame(width: ChatLayout.memberCardWidth)
              .transition(.move(edge: .trailing))
          }
        }
      } else {
        ContentUnavailableView("没有任务清单", systemImage: "checklist",
                               description: Text("工人所在项目的根目录里还没有 TODO.md（带「条目 / 编号」「状态」两列的表格）"))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .wallpaperPageBackground()
      }
    }
    .onChange(of: desk.focusedBoardProject, initial: true) { _, target in
      if let target, boards.contains(where: { $0.project == target }) {
        if project != target {
          project = target
          section = nil
        }
      }
    }
    .onChange(of: previewHideProject, initial: true) { _, name in
      pendingHideProject = name.isEmpty ? nil : name
    }
    .alert(
      "从全景移除「\(pendingHideProject ?? "")」？",
      isPresented: Binding(
        get: { pendingHideProject != nil },
        set: { if !$0 { pendingHideProject = nil; previewHideProject = "" } }
      ),
      presenting: pendingHideProject
    ) { name in
      Button("从全景移除", role: .destructive) {
        hideProject(name)
      }
      Button("取消", role: .cancel) {}
    } message: { _ in
      Text("只是不显示，项目文件不动，以后可以在设置里随时恢复。")
    }
  }

  private func hideProject(_ name: String) {
    ConfigStore.shared.hideProject(name)
    // 移除项目后顺便把它从展开集合里移出
    desk.expandedBoardProjects.remove(name)
    if desk.focusedBoardProject == name {
      desk.focusedBoardProject = desk.expandedBoardProjects.sorted().first
    }
    Task { await collab.refresh() }
  }

  // MARK: 数据：TODO 条目 + events.jsonl 合并记录 → 地图节点（全景跨项目图与单项目展开图共用）

  /// 清理合并事件的摘要文字：去掉「合并 T68：」「T68：」等重复前缀，避免「T56 + T56b」被错切
  static func cleanMergedTitle(_ raw: String, taskID: String) -> String {
    var s = raw
      .components(separatedBy: .newlines)
      .map {
        $0.trimmingCharacters(in: CharacterSet(charactersIn: "#* >"))
          .replacingOccurrences(of: "`", with: "")
          .replacingOccurrences(of: "**", with: "")
      }
      .first { !$0.isEmpty } ?? ""

    if s.hasPrefix("合并 ") {
      s = String(s.dropFirst(3)).trimmingCharacters(in: .whitespaces)
    }
    if !taskID.isEmpty {
      let low = s.lowercased()
      let tidLow = taskID.lowercased()
      var stripped = false
      for sep in ["：", ":", " · ", " - "] {
        let prefix = tidLow + sep
        if low.hasPrefix(prefix) {
          s = String(s.dropFirst(taskID.count + sep.count)).trimmingCharacters(in: .whitespaces)
          stripped = true
          break
        }
      }
      if !stripped, low.hasPrefix(tidLow + " ") {
        let rest = String(s.dropFirst(taskID.count + 1)).trimmingCharacters(in: .whitespaces)
        if let first = rest.first, !"+/、&".contains(first) {
          s = rest
        }
      }
    }
    if let range = s.range(of: #"（[^）]*(实现|验收|大脑)[^）]*）$"#, options: .regularExpression) {
      s.removeSubrange(range)
    }
    let final = s.trimmingCharacters(in: .whitespaces)
    return final.isEmpty ? taskID : final
  }

  /// 构建指定项目的脑图任务列表：TODO.md 条目优先，归档移除或无 TODO.md 项目的 merge 事件补进「已完成」分支并按任务 ID 去重
  static func buildTasks(
    project: String,
    board: TodoBoard?,
    section: String? = nil,
    events: [HaiyinEvent],
    merges: MergeTimes? = nil,
    workerResolver: (String, String?) -> AgentRow? = { _, _ in nil }
  ) -> [MapTask] {
    let eventDate: (HaiyinEvent) -> Date? = { $0.date ?? ISO.date($0.ts) }
    let sec = section ?? board?.sections.last ?? ""

    struct MergeAggregate {
      var taskID: String
      var date: Date?
      var text: String
      var owner: String
      var agent: String?
    }

    var firstDispatch: [String: Date] = [:]
    var mergeOrder: [String] = []
    var mergeByID: [String: MergeAggregate] = [:]

    for e in events {
      if e.kind == "dispatch", e.project == nil || e.project == project,
         let rawTask = e.task?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTask.isEmpty,
         let d = eventDate(e) {
        let base = TaskID.base(rawTask)
        if let prev = firstDispatch[base] {
          if d < prev { firstDispatch[base] = d }
        } else {
          firstDispatch[base] = d
        }
      } else if e.kind == "merge", e.project == project {
        let rawTask = e.task?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tid = !rawTask.isEmpty ? rawTask : (TaskID.first(in: e.text ?? "") ?? "")
        guard !tid.isEmpty else { continue }
        let d = eventDate(e)
        let text = e.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let agent = e.agent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAgent = (agent?.isEmpty == false) ? agent : nil
        let by = e.by?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let owner = cleanAgent ?? by

        if var existing = mergeByID[tid] {
          if let d, existing.date == nil || d >= existing.date! {
            existing.date = d
            if !text.isEmpty { existing.text = text }
            if let cleanAgent {
              existing.agent = cleanAgent
              existing.owner = cleanAgent
            } else if existing.owner.isEmpty && !owner.isEmpty {
              existing.owner = owner
            }
          } else if existing.text.isEmpty && !text.isEmpty {
            existing.text = text
          }
          mergeByID[tid] = existing
        } else {
          mergeOrder.append(tid)
          mergeByID[tid] = MergeAggregate(taskID: tid, date: d, text: text, owner: owner, agent: cleanAgent)
        }
      }
    }

    var out: [MapTask] = []
    var existingIDs = Set<String>()

    // 1. 先纳入 TODO.md 条目（同任务 ID 时以 TODO.md 优先）
    if let board {
      let items = board.items.filter { $0.section == sec && !isOtherRepo($0, board: board) }
      for it in items {
        existingIDs.insert(it.id)
        let w = workerResolver(it.id, nil)
        let start = firstDispatch[TaskID.base(it.id)]
        let merged = merges?[project, it.id] ?? mergeByID[it.id]?.date
        var t = MapTask(item: it, branch: .queue, worker: w, start: start, merged: merged)
        let onIt = t.workerOnIt
        switch it.column {
        case .done: t.branch = .done
        case .review: t.branch = .review
        case .active: t.branch = (onIt && w?.state == .done) ? .review : .active
        case .ready, .waiting, .paused:
          // 表里还写着「待办」，但已有工人在做：算进行中；工人交了活（done）算待验收；没人做的暂缓条目单独折叠
          if onIt { t.branch = w?.state == .done ? .review : .active }
          else { t.branch = it.column == .paused ? .paused : .queue }
        }
        out.append(t)
      }
    }

    // 2. 再融合 events.jsonl 里的 merge 记录（已归档移出 TODO.md 的任务，或没有 TODO.md 的项目）
    for tid in mergeOrder where !existingIDs.contains(tid) {
      guard let agg = mergeByID[tid] else { continue }
      existingIDs.insert(tid)
      let title = cleanMergedTitle(agg.text, taskID: tid)
      let item = TodoItem(
        id: tid,
        order: "",
        title: title,
        detail: "",
        owner: agg.owner,
        status: "已合并",
        column: .done,
        section: sec
      )
      let w = workerResolver(tid, agg.agent)
      let start = firstDispatch[TaskID.base(tid)]
      let merged = merges?[project, tid] ?? agg.date
      out.append(MapTask(item: item, branch: .done, worker: w, start: start, merged: merged))
    }

    // 进行中：报错 / 等批准的排前面；已完成由 CompletedTasks 排序；其余按原顺序
    func rank(_ t: MapTask) -> Int {
      guard t.workerOnIt, let s = t.worker?.state else { return 9 }
      switch s {
      case .error: return 0
      case .waiting: return 1
      case .working: return 2
      default: return 5
      }
    }
    let order = Dictionary(uniqueKeysWithValues: out.enumerated().map { ($1.id, $0) })
    out.sort { a, b in
      if a.branch != b.branch {
        return MapBranch.allCases.firstIndex(of: a.branch)! < MapBranch.allCases.firstIndex(of: b.branch)!
      }
      if a.branch == .active, rank(a) != rank(b) { return rank(a) < rank(b) }
      return (order[a.id] ?? 0) < (order[b.id] ?? 0)
    }
    return out
  }

  @MainActor
  static func buildTasks(for project: String, board: TodoBoard?, section: String? = nil, collab: Collab) -> [MapTask] {
    buildTasks(
      project: project,
      board: board,
      section: section,
      events: collab.data.events,
      merges: collab.data.merges
    ) { taskID, eventAgent in
      if let w = collab.worker(forTask: taskID, project: project) { return w }
      if let a = eventAgent, let row = collab.member(a) { return row }
      return nil
    }
  }

  @MainActor
  static func buildTasks(for board: TodoBoard, section: String? = nil, collab: Collab) -> [MapTask] {
    buildTasks(for: board.project, board: board, section: section, collab: collab)
  }

  /// 条目的「副本 / 分支」列指向别的仓库（如 `~/Code/quotlet`）且没指向本项目：算别的仓库的活
  static func isOtherRepo(_ it: TodoItem, board b: TodoBoard) -> Bool {
    guard !it.workplace.isEmpty else { return false }
    let folder = URL(fileURLWithPath: b.file).deletingLastPathComponent().lastPathComponent
    let own: Set<String> = [b.project.lowercased(), folder.lowercased()]
    var repos: [String] = []
    for pattern in [#"/Code/([^/\s`]+)"#, #"worktrees/([^/\s`]+)/"#] {
      guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
      let ns = it.workplace as NSString
      for m in re.matches(in: it.workplace, range: NSRange(location: 0, length: ns.length)) {
        repos.append(ns.substring(with: m.range(at: 1)).lowercased())
      }
    }
    return !repos.isEmpty && !repos.contains(where: own.contains)
  }

  private func isOtherRepo(_ it: TodoItem, board b: TodoBoard) -> Bool {
    Self.isOtherRepo(it, board: b)
  }

  private func filter(_ list: [MapTask]) -> [MapTask] {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return list }
    return list.filter {
      $0.item.id.localizedCaseInsensitiveContains(q)
        || $0.item.title.localizedCaseInsensitiveContains(q)
        || $0.item.detail.localizedCaseInsensitiveContains(q)
        || $0.item.owner.localizedCaseInsensitiveContains(q)
        || ($0.worker?.title.localizedCaseInsensitiveContains(q) ?? false)
    }
  }

  private func choose(_ p: BoardPick) {
    if let targetProject = embeddedProject ?? project {
      desk.focusedBoardProject = targetProject
    }
    pickRaw = p.raw
    pickDone = ""
    if !inspectorVisible {
      withAnimation(.easeOut(duration: 0.18)) { inspectorVisible = true }
    }
  }

  // MARK: 脑图

  private func mindMap(board b: TodoBoard, section: String, tasks: [MapTask], all: [MapTask],
                       completed: CompletedTasks, calendar: CompletionCalendar, brain: AgentRow?, standby: [AgentRow], viewport: CGFloat,
                       embedded: Bool = false) -> some View {
    let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    func isOpen(_ br: MapBranch) -> Bool {
      guard br.collapsible, !searching else { return true }
      return showPaused
    }
    let total = all.filter { $0.branch != .paused }.count
    let doneCount = all.filter { $0.branch == .done }.count
    // 已完成整组连到范围选择器，避免跨列穿过卡片，也不参与依赖连线。
    let visible = tasks.filter { $0.branch != .done && isOpen($0.branch) }
    let wires = buildWires(tasks: tasks, visible: visible)

    let inset: CGFloat = embedded ? 0 : 28, rootGap: CGFloat = embedded ? 40 : 64, branchWidth: CGFloat = 132, branchGap: CGFloat = 44
    let rootWidth: CGFloat = embedded ? 1 : MapRootNode.width
    let cardWidth = MapTaskNode.width, columnGap: CGFloat = 10
    let gridWidth = max(cardWidth, viewport - 2 * inset - rootWidth - rootGap - branchWidth - branchGap)
    let columnCount = max(1, Int((gridWidth + columnGap) / (cardWidth + columnGap)))

    return HStack(alignment: .center, spacing: 0) {
      Group {
        if embedded {
          // 嵌入全景时根节点就是左边的项目卡片：这里只留一个看不见的点当连线起点
          Color.clear.frame(width: 1, height: 1)
        } else {
          MapRootNode(
            board: b, section: section, brain: brain, done: doneCount, total: total,
            counts: Dictionary(grouping: all, by: \.branch).mapValues(\.count),
            standby: standby,
            selected: brain.map { pick == .member($0.id) } ?? false,
            onPick: choose,
            onRemove: { pendingHideProject = b.project }
          )
        }
      }
      .anchorPreference(key: MapAnchorKey.self, value: .bounds) { ["root": $0] }

      Color.clear.frame(width: rootGap, height: 1)

      VStack(alignment: .leading, spacing: 24) {
        ForEach(MapBranch.allCases.filter { $0 != .paused || tasks.contains { $0.branch == .paused } }) { br in
          let list = br == .done ? completed.visible : tasks.filter { $0.branch == br }
          HStack(alignment: br == .done ? .top : .center, spacing: 0) {
            MapBranchPill(
              branch: br, count: br == .done ? completed.groups[.all]?.count ?? 0 : list.count,
              collapsible: br.collapsible && !searching,
              expanded: isOpen(br)
            ) {
              withAnimation(.easeInOut(duration: 0.18)) {
                showPaused.toggle()
              }
            }
            .anchorPreference(key: MapAnchorKey.self, value: .bounds) { ["branch:" + br.rawValue: $0] }
            .frame(width: branchWidth, alignment: .leading)

            Color.clear.frame(width: branchGap, height: 1)

            if br == .done {
              VStack(alignment: .leading, spacing: 8) {
                rangePicker(completed)
                  .anchorPreference(key: MapAnchorKey.self, value: .bounds) { ["completed": $0] }
                if list.isEmpty {
                  Text("暂无已完成任务").font(.caption).foregroundStyle(.secondary)
                } else {
                  LazyVGrid(columns: Array(repeating: GridItem(.fixed(cardWidth), spacing: columnGap), count: columnCount),
                            alignment: .leading, spacing: 6) {
                    ForEach(list) { t in
                      taskNode(t, board: b, completion: calendar.label(t.merged))
                    }
                  }
                }
                if completed.remaining > 0 {
                  Button("再显示 \(completed.remaining) 条") { expandedDone = true }
                    .buttonStyle(.link)
                    .frame(maxWidth: .infinity)
                }
              }
              .frame(width: gridWidth, alignment: .leading)
            } else if list.isEmpty {
              Text(br == .active ? "现在没有在干的任务" : (br == .review ? "没有等验收的" : "暂无"))
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
            } else if !isOpen(br) {
              Text("点「\(br.title)」展开 \(list.count) 条")
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
            } else {
              VStack(alignment: .leading, spacing: 10) {
                ForEach(list) { t in
                  taskNode(t, board: b, completion: nil)
                    .anchorPreference(key: MapAnchorKey.self, value: .bounds) { ["task:" + t.id: $0] }
                }
              }
              .padding(.trailing, 150) // 只有这些卡片需要给依赖弧线留位置
            }
          }
        }
      }
    }
    .padding(.leading, inset)
    .backgroundPreferenceValue(MapAnchorKey.self) { anchors in
      GeometryReader { proxy in
        MapWiresOverlay(wires: wires, anchors: anchors, proxy: proxy, isDark: scheme == .dark)
      }
    }
  }

  private func taskNode(_ t: MapTask, board: TodoBoard, completion: String?) -> some View {
    let pickedWorker = t.worker.map { pick == .member($0.id) } ?? false
    // 多项目同时展开时只高亮当前聚焦项目里的卡片，避免同编号任务误亮
    let isFocusedProject = embeddedProject == nil || desk.focusedBoardProject == embeddedProject
    // 已完成卡片：工人早已不在这个任务上，只认「点中的就是这一张」；其他分支照旧按工人正在做来亮
    let selected = isFocusedProject && (pick == .task(t.id) || pickedWorker && (t.branch == .done ? pickDone == t.id : t.workerOnIt))
    return MapTaskNode(
      task: t, board: board, completion: completion, selected: selected,
      onPick: { p in
        choose(p)
        if t.branch == .done, case .member = p { pickDone = t.id }
      }
    )
  }

  private func rangePicker(_ completed: CompletedTasks) -> some View {
    HStack(spacing: 4) {
      ForEach(CompletionRange.allCases, id: \.self) { range in
        let count = completed.groups[range]?.count ?? 0
        let selected = range == completed.selected
        Button {
          if embeddedProject != nil {
            embeddedCompletionRange = range
          } else {
            completionRange = range
          }
          expandedDone = false
        } label: {
          Text("\(range.rawValue) \(count)")
            .font(.system(size: 11.5, weight: selected ? .semibold : .medium).monospacedDigit())
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 27)
            .background(Capsule().fill(selected ? Color.green.opacity(0.18) : DS.surface))
            .overlay(Capsule().strokeBorder(selected ? Color.green.opacity(0.55) : DS.divider))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(count == 0)
        .opacity(count == 0 ? 0.5 : 1)
        .accessibilityAddTraits(selected ? .isSelected : [])
      }
    }
    .frame(width: 300)
  }

  private func buildWires(tasks: [MapTask], visible: [MapTask]) -> [MapWire] {
    var wires: [MapWire] = []
    for br in MapBranch.allCases where br != .paused || tasks.contains(where: { $0.branch == .paused }) {
      wires.append(MapWire(fromID: "root", toID: "branch:" + br.rawValue, color: br.color.opacity(0.75), lineWidth: 1.8))
    }
    wires.append(MapWire(fromID: "branch:" + MapBranch.done.rawValue, toID: "completed",
                         color: MapBranch.done.color.opacity(0.7), lineWidth: 1.5))
    // 一任务一条线：分支 → 任务节点
    for t in visible {
      let working = t.workerOnIt && t.worker?.state == .working
      let erroring = t.workerOnIt && t.worker?.state == .error
      wires.append(MapWire(
        fromID: "branch:" + t.branch.rawValue, toID: "task:" + t.id,
        color: erroring ? AgentState.error.color : t.branch.color.opacity(t.branch == .queue ? 0.45 : 0.7),
        lineWidth: working ? 2 : 1.5,
        animated: working
      ))
    }
    // 依赖箭头：前置 → 后续（两头都在图上才画）
    let shown = Set(visible.map(\.id))
    var lane = 0
    for t in visible {
      for d in t.item.deps where shown.contains(d) {
        wires.append(MapWire(fromID: "task:" + d, toID: "task:" + t.id, color: DS.mapDependency, kind: .dependency, lineWidth: 1.3, lane: lane))
        lane += 1
      }
    }
    return wires
  }

  // MARK: 历史成员

  private func historyMembers(_ list: [AgentRow]) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Button {
        withAnimation(.easeInOut(duration: 0.18)) { showHistory.toggle() }
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "clock.arrow.circlepath")
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.secondary)
          Text("历史成员 (\(list.count))")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
          Image(systemName: showHistory ? "chevron.up" : "chevron.down")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.tertiary)
          Text("已下线、手上没有在干的活")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if showHistory {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 196), spacing: 8)], alignment: .leading, spacing: 8) {
          ForEach(list) { r in
            HistoryMemberChip(row: r, lastTask: collab.tasksHandled(by: r).first, selected: pick == .member(r.id)) {
              choose(.member(r.id))
            }
          }
        }
        .frame(maxWidth: 860, alignment: .leading)
      }
    }
    .padding(.horizontal, 28)
  }

  // MARK: 顶栏

  private func controls(_ b: TodoBoard, tasks: [MapTask], today: Int) -> some View {
    let total = tasks.filter { $0.branch != .paused }.count
    let done = tasks.filter { $0.branch == .done }.count
    let active = tasks.filter { $0.branch == .active }.count
    let review = tasks.filter { $0.branch == .review }.count
    let pct = total > 0 ? Double(done) / Double(total) : 0
    return HStack(spacing: 14) {
      HStack(spacing: 8) {
        IconTile(symbol: "point.3.connected.trianglepath.dotted", color: .indigo, size: 26)
        // 切项目统一用海印助手「全景」标签栏右侧的项目胶囊（12-14 全景任务并入海印助手）
        Text(b.project).font(.system(size: 14, weight: .semibold))
        Button {
          pendingHideProject = b.project
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(hoverProjectHeader ? 1 : 0)
        .allowsHitTesting(hoverProjectHeader)
        .help("从全景移除")
      }
      .padding(.trailing, 2)
      .contentShape(Rectangle())
      .onHover { hoverProjectHeader = $0 }
      .contextMenu {
        Button("从全景移除", systemImage: "eye.slash") {
          pendingHideProject = b.project
        }
      }

      if b.sections.count > 1 {
        Picker("清单", selection: Binding(get: { section ?? b.sections.last ?? "" }, set: { section = $0 })) {
          ForEach(b.sections, id: \.self) { Text($0).tag($0) }
        }
        .labelsHidden()
        .controlSize(.small)
        .frame(maxWidth: 260)
        .fixedSize()
      }

      if total > 0 {
        HStack(spacing: 8) {
          Rectangle().fill(DS.divider).frame(width: 1, height: 14)
          GeometryReader { g in
            ZStack(alignment: .leading) {
              Capsule().fill(DS.subtleFill)
              Capsule().fill(Color.green.opacity(0.85))
                .frame(width: max(4, g.size.width * pct))
            }
          }
          .frame(width: 84, height: 5)
          Text("\(done)/\(total) 已完成")
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundStyle(.secondary)
          Text("今日 +\(today)")
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
          if active > 0 { Chip(text: "进行中 \(active)", tint: MapBranch.active.color) }
          if review > 0 { Chip(text: "待验收 \(review)", tint: MapBranch.review.color) }
        }
      }

      Spacer(minLength: 10)

      HStack(spacing: 5) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: 11))
          .foregroundStyle(.tertiary)
        TextField("筛编号、关键词或成员…", text: $query)
          .textFieldStyle(.plain)
          .font(.system(size: 12))
          .frame(width: 150)
        if !query.isEmpty {
          Button { query = "" } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 11))
              .foregroundStyle(.tertiary)
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.subtleFill))
      .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))

      Button { MarkRead.open(b.file) } label: {
        Label("打开 TODO.md", systemImage: "doc.text")
      }
      .buttonStyle(.bordered)
      .controlSize(.small)

      Button {
        withAnimation(.easeOut(duration: 0.18)) { inspectorVisible.toggle() }
      } label: {
        Image(systemName: "sidebar.right")
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .help(inspectorVisible ? "收起信息栏" : "展开信息栏")
    }
  }
}

// MARK: - 画布：微点阵底 + 导线

struct DotGridBackground: View {
  var isDark: Bool

  var body: some View {
    Canvas { ctx, size in
      let step: CGFloat = 22
      let dotColor = isDark ? Color.white.opacity(0.065) : Color.black.opacity(0.055)
      var y: CGFloat = 12
      while y < size.height {
        var x: CGFloat = 12
        while x < size.width {
          ctx.fill(Path(ellipseIn: CGRect(x: x - 0.9, y: y - 0.9, width: 1.8, height: 1.8)), with: .color(dotColor))
          x += step
        }
        y += step
      }
    }
    .allowsHitTesting(false)
  }
}

struct MapWiresOverlay: View {
  var wires: [MapWire]
  var anchors: [String: Anchor<CGRect>]
  var proxy: GeometryProxy
  var isDark: Bool

  var body: some View {
    if wires.contains(where: \.animated) {
      TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { tl in
        let phase = tl.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.4) / 2.4
        canvas(phase: phase)
      }
    } else {
      canvas(phase: nil)
    }
  }

  private func canvas(phase: Double?) -> some View {
    Canvas { ctx, _ in
      for w in wires {
        guard let aFrom = anchors[w.fromID], let aTo = anchors[w.toID] else { continue }
        let rFrom = proxy[aFrom], rTo = proxy[aTo]
        switch w.kind {
        case .tree: drawTree(&ctx, w, rFrom, rTo, phase: phase)
        case .dependency: drawDependency(&ctx, w, rFrom, rTo)
        }
      }
    }
    .allowsHitTesting(false)
  }

  /// 树枝：起点右边中点 → 终点左边中点，一条平滑 S 形曲线
  private func drawTree(_ ctx: inout GraphicsContext, _ w: MapWire, _ a: CGRect, _ b: CGRect, phase: Double?) {
    let p0 = CGPoint(x: a.maxX, y: a.midY)
    let p3 = CGPoint(x: b.minX, y: b.midY)
    let dx = max(24, (p3.x - p0.x) * 0.55)
    let c1 = CGPoint(x: p0.x + dx, y: p0.y)
    let c2 = CGPoint(x: p3.x - dx, y: p3.y)
    var path = Path()
    path.move(to: p0)
    path.addCurve(to: p3, control1: c1, control2: c2)

    if w.animated {
      ctx.stroke(path, with: .color(w.color.opacity(isDark ? 0.22 : 0.14)), style: StrokeStyle(lineWidth: w.lineWidth + 4, lineCap: .round))
    }
    ctx.stroke(path, with: .color(w.color), style: StrokeStyle(lineWidth: w.lineWidth, lineCap: .round))

    if w.animated, let phase {
      let pt = cubic(p0, c1, c2, p3, CGFloat(phase))
      ctx.fill(Path(ellipseIn: CGRect(x: pt.x - 5, y: pt.y - 5, width: 10, height: 10)), with: .color(w.color.opacity(0.25)))
      ctx.fill(Path(ellipseIn: CGRect(x: pt.x - 2.5, y: pt.y - 2.5, width: 5, height: 5)), with: .color(w.color))
    }
    port(&ctx, p3, w.color)
  }

  /// 依赖：两张任务卡的右边之间向右鼓出一道弧，箭头指向后续任务
  private func drawDependency(_ ctx: inout GraphicsContext, _ w: MapWire, _ a: CGRect, _ b: CGRect) {
    let p0 = CGPoint(x: a.maxX + 2, y: a.midY)
    let p3 = CGPoint(x: b.maxX + 6, y: b.midY)
    let bulge = 26 + min(70, abs(p3.y - p0.y) * 0.16) + CGFloat(w.lane % 6) * 22
    let farX = max(p0.x, p3.x) + bulge
    let c1 = CGPoint(x: farX, y: p0.y)
    let c2 = CGPoint(x: farX, y: p3.y)
    var path = Path()
    path.move(to: p0)
    path.addCurve(to: p3, control1: c1, control2: c2)
    ctx.stroke(path, with: .color(w.color), style: StrokeStyle(lineWidth: w.lineWidth, lineCap: .round, dash: [4, 3]))

    // 箭头（沿曲线末端切线方向）
    let angle = atan2(p3.y - c2.y, p3.x - c2.x)
    let len: CGFloat = 7, spread: CGFloat = .pi / 7
    var head = Path()
    head.move(to: p3)
    head.addLine(to: CGPoint(x: p3.x - len * cos(angle - spread), y: p3.y - len * sin(angle - spread)))
    head.addLine(to: CGPoint(x: p3.x - len * cos(angle + spread), y: p3.y - len * sin(angle + spread)))
    head.closeSubpath()
    ctx.fill(head, with: .color(w.color))
    ctx.fill(Path(ellipseIn: CGRect(x: p0.x - 2.5, y: p0.y - 2.5, width: 5, height: 5)), with: .color(w.color))
  }

  private func port(_ ctx: inout GraphicsContext, _ pt: CGPoint, _ color: Color) {
    let outer = Path(ellipseIn: CGRect(x: pt.x - 3.5, y: pt.y - 3.5, width: 7, height: 7))
    ctx.fill(outer, with: .color(isDark ? Color(red: 0.14, green: 0.14, blue: 0.16) : .white))
    ctx.stroke(outer, with: .color(color), lineWidth: 1.5)
  }

  private func cubic(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ t: CGFloat) -> CGPoint {
    let u = 1 - t
    return CGPoint(
      x: u*u*u*p0.x + 3*u*u*t*p1.x + 3*u*t*t*p2.x + t*t*t*p3.x,
      y: u*u*u*p0.y + 3*u*u*t*p1.y + 3*u*t*t*p2.y + t*t*t*p3.y
    )
  }
}

// MARK: - 节点

/// 根节点：项目 + 大脑（名字、状态、里程碑进度）
private struct MapRootNode: View {
  static let width: CGFloat = 244
  var board: TodoBoard
  var section: String
  var brain: AgentRow?
  var done: Int
  var total: Int
  var counts: [MapBranch: Int]
  var standby: [AgentRow]
  var selected: Bool
  var onPick: (BoardPick) -> Void
  var onRemove: () -> Void = {}
  @State private var hover = false

  var body: some View {
    let pct = total > 0 ? Double(done) / Double(total) : 0
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 9) {
        IconTile(symbol: "folder.fill", color: .indigo, size: 30)
        VStack(alignment: .leading, spacing: 1) {
          Text(board.project)
            .font(.system(size: 15, weight: .semibold))
            .lineLimit(1)
          Text(section)
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .help(section)
        }
      }

      VStack(alignment: .leading, spacing: 5) {
        HStack {
          Text("里程碑进度")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
          Spacer()
          Text("\(done)/\(total) · \(Int((pct * 100).rounded()))%")
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
        }
        GeometryReader { g in
          ZStack(alignment: .leading) {
            Capsule().fill(DS.subtleFill)
            Capsule().fill(Color.green.opacity(0.85)).frame(width: max(4, g.size.width * pct))
          }
        }
        .frame(height: 5)
        HStack(spacing: 10) {
          ForEach([MapBranch.active, .review, .queue], id: \.self) { br in
            HStack(spacing: 3) {
              Circle().fill(br.color).frame(width: 5, height: 5)
              Text("\(br.title) \(counts[br] ?? 0)")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
            }
          }
        }
      }

      Rectangle().fill(DS.divider).frame(height: 1)

      if let brain {
        Button { onPick(.member(brain.id)) } label: {
          HStack(spacing: 9) {
            MemberAvatar(visual: MemberVisual.forRole(.brain, tool: brain.tool), size: 28)
            VStack(alignment: .leading, spacing: 3) {
              Text(brain.title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
              HStack(spacing: 5) {
                RoleTag(label: AgentRole.brain.label, tint: DS.roleBrain)
                StateIndicator(state: brain.state)
              }
            }
            Spacer(minLength: 0)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("看大脑的成员信息卡")
      } else {
        Text("这个项目还没有登记大脑")
          .font(.system(size: 11.5))
          .foregroundStyle(.tertiary)
      }

      if !standby.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          Text("在线待命 \(standby.count)")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
          HStack(spacing: 6) {
            ForEach(standby.prefix(6)) { r in
              Button { onPick(.member(r.id)) } label: {
                MemberAvatar(visual: MemberVisual.forAgentRow(r, multiCollab: true), size: 22)
              }
              .buttonStyle(.plain)
              .help("\(r.title) · \(r.state.label)")
            }
            if standby.count > 6 {
              Text("+\(standby.count - 6)")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            }
          }
        }
      }
    }
    .padding(14)
    .frame(width: Self.width, alignment: .leading)
    .surfaceCard(radius: 14, hovered: hover, selected: selected, accentBorder: DS.roleBrain.opacity(hover ? 0.5 : 0.3))
    .overlay(alignment: .topTrailing) {
      if hover {
        Button(action: onRemove) {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 13.5))
            .foregroundStyle(.secondary)
            .padding(6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("从全景移除")
      }
    }
    .onHover { hover = $0 }
    .contextMenu {
      Button("从全景移除", systemImage: "eye.slash", action: onRemove)
    }
  }
}

/// 分支标签：「进行中 3」「暂缓 (12) ⌄」
private struct MapBranchPill: View {
  var branch: MapBranch
  var count: Int
  var collapsible: Bool
  var expanded: Bool
  var onToggle: () -> Void
  @State private var hover = false

  var body: some View {
    let label = HStack(spacing: 6) {
      Image(systemName: branch.symbol)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(branch.color)
      Text(collapsible ? "\(branch.title) (\(count))" : branch.title)
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.primary)
      if collapsible {
        Image(systemName: expanded ? "chevron.up" : "chevron.down")
          .font(.system(size: 9, weight: .bold))
          .foregroundStyle(.secondary)
      } else {
        Text("\(count)")
          .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
          .foregroundStyle(count > 0 ? branch.color : Color.secondary)
      }
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 6)
    .background(Capsule().fill(DS.surface))
    .overlay(Capsule().strokeBorder(branch.color.opacity(hover && collapsible ? 0.8 : 0.45), lineWidth: 1.2))
    .shadow(color: DS.shadow, radius: 1.5, y: 1)
    .fixedSize()

    if collapsible {
      Button(action: onToggle) { label }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(expanded ? "收起暂缓" : "展开暂缓")
    } else {
      label
    }
  }
}

/// 任务节点：T 编号 + 短标题 + 状态灯；工人头像 + 名字 + 已干多久；依赖
struct MapTaskNode: View {
  /// 进行中 / 待验收 / 排队中 / 已完成卡片统一宽度
  static let width: CGFloat = 300
  var task: MapTask
  var board: TodoBoard
  var completion: String?
  var selected: Bool
  var onPick: (BoardPick) -> Void
  var onRemove: () -> Void = {}
  @State private var hover = false

  private var accent: Color? {
    guard task.workerOnIt, let s = task.worker?.state else { return nil }
    switch s {
    case .error: return AgentState.error.color.opacity(hover ? 0.7 : 0.5)
    case .waiting: return AgentState.waiting.color.opacity(hover ? 0.6 : 0.4)
    case .working: return AgentState.working.color.opacity(hover ? 0.6 : 0.38)
    default: return nil
    }
  }

  var body: some View {
    let it = task.item
    let dim = task.branch == .paused
    VStack(alignment: .leading, spacing: 7) {
      HStack(spacing: 6) {
        TaskIDBadge(id: it.id, tint: task.branch == .queue || task.branch == .paused ? Color.secondary : task.branch.color)
        Text(it.shortTitle)
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(dim ? Color.secondary : Color.primary)
          .lineLimit(1)
          .help(it.title)
        Spacer(minLength: 4)
        statusLight
      }

      HStack(spacing: 6) {
        owner
        Spacer(minLength: 4)
        // 已完成卡片在耗时的位置放完成时间
        if let note = completion.map({ ("checkmark", $0) }) ?? task.elapsed.map({ ("clock", $0) }) {
          HStack(spacing: 3) {
            Image(systemName: note.0)
              .font(.system(size: 9, weight: .semibold))
            Text(note.1)
          }
          .font(.system(size: 10.5).monospacedDigit())
          .foregroundStyle(.tertiary)
          .lineLimit(1)
          .fixedSize()
        }
      }

      // 已完成卡片不显示依赖，保持各张高度一致
      if completion == nil, !it.deps.isEmpty {
        DepsLine(deps: it.deps, board: board)
      }
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 9)
    .frame(width: Self.width, alignment: .leading)
    .surfaceCard(radius: 10, hovered: hover, selected: selected, accentBorder: accent)
    .contentShape(Rectangle())
    .onHover { hover = $0 }
    .onTapGesture {
      if let w = task.worker { onPick(.member(w.id)) } else { onPick(.task(it.id)) }
    }
  }

  @ViewBuilder private var owner: some View {
    if let w = task.worker {
      Button { onPick(.member(w.id)) } label: {
        HStack(spacing: 6) {
          MemberAvatar(visual: MemberVisual.forAgentRow(w, multiCollab: true), size: 18)
          Text(w.title)
            .font(.system(size: 11))
            .foregroundStyle(.primary)
            .lineLimit(1)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("看 \(w.title) 的成员信息卡")
    } else {
      Image(systemName: "person.crop.circle.dashed")
        .font(.system(size: 13))
        .foregroundStyle(.tertiary)
      Text(task.item.owner.isEmpty || task.item.owner == "—" ? "还没派人" : task.item.owner)
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
        .lineLimit(1)
    }
  }

  /// 状态灯：负责人正在做时显示其实时状态；没人做时显示表里的状态
  @ViewBuilder private var statusLight: some View {
    if task.branch != .done, task.workerOnIt, let w = task.worker {
      StateIndicator(state: w.state)
    } else {
      switch task.branch {
      case .done:
        Image(systemName: "checkmark.circle.fill")
          .font(.system(size: 11))
          .foregroundStyle(.green)
      case .queue, .paused:
        Text(task.item.column.title)
          .font(.system(size: 10.5))
          .foregroundStyle(.secondary)
      case .active, .review:
        HStack(spacing: 4) {
          Circle().fill(Color.gray).frame(width: 6, height: 6)
          Text(task.worker == nil ? "未认领" : "off")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
        }
      }
    }
  }
}

/// 历史成员小卡：头像 + 名字 + 最后做的任务
private struct HistoryMemberChip: View {
  var row: AgentRow
  var lastTask: String?
  var selected: Bool
  var onTap: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: onTap) {
      HStack(spacing: 8) {
        MemberAvatar(visual: MemberVisual.forAgentRow(row, multiCollab: true), size: 22)
          .opacity(0.75)
        VStack(alignment: .leading, spacing: 1) {
          Text(row.title)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
          Text(lastTask.map { "最后做 \($0) · off" } ?? "off")
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 7)
      .surfaceCard(radius: 9, hovered: hover, selected: selected)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }
}

// MARK: - 今日时间线（读 events.jsonl 当天的派活 / 汇报 / 合并）

private struct TodayTimeline: View {
  var events: [HaiyinEvent]
  var onPick: (HaiyinEvent) -> Void
  @State private var hovered: Int?

  private let trackY: CGFloat = 16

  var body: some View {
    HStack(spacing: 14) {
      VStack(alignment: .leading, spacing: 2) {
        Text("今日时间线")
          .font(.system(size: 11.5, weight: .semibold))
        Text(summary)
          .font(.system(size: 10).monospacedDigit())
          .foregroundStyle(.tertiary)
          .lineLimit(1)
      }
      .frame(width: 168, alignment: .leading)

      if events.isEmpty {
        Text("今天还没有派活、验收或合并记录")
          .font(.system(size: 11.5))
          .foregroundStyle(.tertiary)
        Spacer()
      } else {
        GeometryReader { geo in track(width: geo.size.width) }
          .frame(height: 36)
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 8)
    .wallpaperSurfaceBackground()
  }

  private var summary: String {
    let d = events.filter { $0.kind == "dispatch" }.count
    let m = events.filter { $0.kind == "merge" }.count
    let r = events.count - d - m
    return "派活 \(d) · 汇报 \(r) · 合并 \(m)"
  }

  /// 时间轴范围：第一条记录所在整点 → 现在（或最后一条）的下一个整点，至少 2 小时
  private var range: (Date, Date) {
    let cal = Calendar.current
    let dates = events.compactMap(\.date)
    let first = dates.min() ?? Date()
    let last = max(dates.max() ?? Date(), Date())
    var start = cal.dateInterval(of: .hour, for: first)?.start ?? first
    var end = cal.dateInterval(of: .hour, for: last)?.end ?? last
    if end.timeIntervalSince(start) < 7200 { start = end.addingTimeInterval(-7200) }
    let dayStart = cal.startOfDay(for: Date())
    if start < dayStart { start = dayStart }
    if end <= start { end = start.addingTimeInterval(3600) }
    return (start, end)
  }

  private func track(width: CGFloat) -> some View {
    let (start, end) = range
    let span = end.timeIntervalSince(start)
    let inset: CGFloat = 8
    let usable = max(1, width - inset * 2)
    func x(_ d: Date) -> CGFloat { inset + CGFloat(d.timeIntervalSince(start) / span) * usable }
    let hours = Int((span / 3600).rounded())
    let step = hours > 12 ? 2 : 1
    let ticks: [Date] = stride(from: 0, through: hours, by: step).map { start.addingTimeInterval(Double($0) * 3600) }
    let now = Date()

    return ZStack(alignment: .topLeading) {
      Capsule()
        .fill(DS.subtleFill)
        .frame(width: usable, height: 4)
        .offset(x: inset, y: trackY - 2)

      ForEach(ticks, id: \.self) { t in
        Rectangle().fill(DS.borderStrong).frame(width: 1, height: 6)
          .position(x: x(t), y: trackY + 7)
        Text(String(format: "%02d:00", Calendar.current.component(.hour, from: t)))
          .font(.system(size: 9).monospacedDigit())
          .foregroundStyle(.tertiary)
          .fixedSize()
          .position(x: x(t), y: trackY + 17)
      }

      if now >= start && now <= end {
        Capsule().fill(Color.accentColor.opacity(0.7))
          .frame(width: 2, height: 14)
          .position(x: x(now), y: trackY)
          .help("现在")
      }

      ForEach(events) { e in
        if let d = e.date {
          let on = hovered == e.id
          Circle()
            .fill(e.kindColor)
            .frame(width: on ? 13 : 9, height: on ? 13 : 9)
            .overlay(Circle().strokeBorder(DS.surface, lineWidth: 1.5))
            .frame(width: 16, height: 16)
            .contentShape(Circle())
            // 悬停 / 点击要挂在 .position 之前：挂在之后感应区会变成整条时间线，最上层（最新）的点吃掉所有悬停
            .onHover { inside in
              if inside { hovered = e.id } else if hovered == e.id { hovered = nil }
            }
            .onTapGesture { onPick(e) }
            .position(x: x(d), y: trackY)
        }
      }

      if let h = hovered, let e = events.first(where: { $0.id == h }), let d = e.date {
        TimelineBubble(event: e)
          .position(x: min(max(x(d), 130), width - 130), y: trackY + 58)
          .allowsHitTesting(false)
      }
    }
    .frame(width: width, height: 36, alignment: .topLeading)
    .animation(.easeOut(duration: 0.12), value: hovered)
  }
}

/// 时间线悬停气泡：谁、哪条、几点、说了什么
private struct TimelineBubble: View {
  var event: HaiyinEvent

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        Text(event.date.map(InfoTime.text) ?? "")
          .font(.system(size: 11, weight: .semibold).monospacedDigit())
        Label(event.kindLabel, systemImage: event.kindIcon)
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(event.kindColor)
        if let t = event.task, !t.isEmpty {
          Text(t)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(.secondary)
        }
      }
      if let a = event.agent, !a.isEmpty {
        Text(a + (event.by.map { $0 == "user" ? " · 站长操作" : " · 由 \($0) 记录" } ?? ""))
          .font(.system(size: 10.5))
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      if let text = event.text, !text.isEmpty {
        Text(text)
          .font(.system(size: 11))
          .foregroundStyle(.primary)
          .lineLimit(3)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(10)
    .frame(width: 250, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .fill(DS.elevated)
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
    )
    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))
  }
}

struct TodoDetail: View {
  @Environment(Collab.self) private var collab
  @Environment(\.dismiss) private var dismiss
  var item: TodoItem
  var board: TodoBoard

  private var events: [HaiyinEvent] {
    collab.data.events.filter { $0.task.map(TaskID.base) == item.id && ($0.project == nil || $0.project == board.project) }.reversed()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(item.id)
            .font(.system(size: 13, weight: .bold, design: .monospaced))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.11)))
          Text(item.title).font(.title3.weight(.semibold))
        }
        HStack(spacing: 12) {
          if !item.status.isEmpty { Text("状态：" + item.status).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
          if !item.owner.isEmpty { Text("负责：" + item.owner).font(.callout).foregroundStyle(.secondary) }
        }
      }
      .padding(20)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(DS.surface)

      Rectangle().fill(DS.divider).frame(height: 1)

      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          if let body = board.body(for: item.id) {
            ChatMarkdown(text: body).textSelection(.enabled)
          } else {
            Text("TODO.md 里没有「### \(item.id)」这一节").foregroundStyle(.secondary)
          }
          if !events.isEmpty {
            Rectangle().fill(DS.divider).frame(height: 1)
            Text("协作事件").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            VStack(spacing: 6) {
              ForEach(events) { EventRow(event: $0) }
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
      }
      .background(DS.canvas)

      Rectangle().fill(DS.divider).frame(height: 1)

      HStack {
        Button("打开 TODO.md") { NSWorkspace.shared.open(URL(fileURLWithPath: board.file)) }
        Spacer()
        Button("关闭") { dismiss() }.keyboardShortcut(.defaultAction)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .background(DS.surface)
    }
    .frame(width: 680, height: 600)
  }
}

// MARK: - 历史

struct EventHistoryView: View {
  @Environment(Collab.self) private var collab
  @State private var project = ""
  @State private var agent = ""
  @State private var kind = ""
  @State private var task = ""

  private var filtered: [HaiyinEvent] {
    collab.data.events.reversed().filter { e in
      (project.isEmpty || e.project == project)
        && (agent.isEmpty || e.agent == agent)
        && (kind.isEmpty || e.kind == kind)
        && (task.isEmpty || (e.task.map { TaskID.base($0).localizedCaseInsensitiveContains(task) || $0.localizedCaseInsensitiveContains(task) } ?? false))
    }
  }

  private func values(_ k: KeyPath<HaiyinEvent, String?>) -> [String] {
    var seen: [String] = []
    for e in collab.data.events { if let v = e[keyPath: k], !v.isEmpty, !seen.contains(v) { seen.append(v) } }
    return seen.sorted()
  }

  private var kinds: [String] {
    var seen: [String] = []
    for e in collab.data.events where !seen.contains(e.kind) { seen.append(e.kind) }
    return seen
  }

  private var days: [(String, [HaiyinEvent])] {
    var out: [(String, [HaiyinEvent])] = []
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "M月d日 EEEE"
    for e in filtered {
      let key = e.date.map { f.string(from: $0) } ?? "时间不明"
      if out.last?.0 == key { out[out.count - 1].1.append(e) } else { out.append((key, [e])) }
    }
    return out
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        filter("项目", $project, values(\.project))
        filter("工人", $agent, values(\.agent))
        Picker("类型", selection: $kind) {
          Text("全部").tag("")
          ForEach(kinds, id: \.self) { k in
            Text(HaiyinEvent(ts: "", kind: k).kindLabel).tag(k)
          }
        }
        .frame(width: 126)
        TextField("任务编号", text: $task).textFieldStyle(.roundedBorder).frame(width: 110)
        Spacer()
        Text("\(filtered.count) 条")
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
        Button { Terminal.open(AgentPaths.eventsFile) } label: { Image(systemName: "doc.text") }
          .buttonStyle(.bordered)
          .help("打开 events.jsonl")
      }
      .controlSize(.small)
      .padding(.horizontal, 20)
      .padding(.vertical, 10)
      .background(DS.surface)

      Rectangle().fill(DS.divider).frame(height: 1)

      if collab.data.events.isEmpty {
        ContentUnavailableView("还没有协作事件", systemImage: "clock.arrow.circlepath",
                               description: Text("大脑 Claude 派活、验收、合并时会写进 ~/.haiyin/events.jsonl"))
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .wallpaperPageBackground()
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 20) {
            ForEach(days, id: \.0) { day, list in
              VStack(alignment: .leading, spacing: 8) {
                Text(day)
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(.secondary)
                  .padding(.leading, 4)
                VStack(spacing: 0) {
                  ForEach(Array(list.enumerated()), id: \.element.id) { idx, e in
                    EventRow(event: e) { task = TaskID.base($0) }
                      .padding(.horizontal, 14)
                      .padding(.vertical, 9)
                    if idx < list.count - 1 {
                      Rectangle().fill(DS.divider).frame(height: 1).padding(.leading, 14)
                    }
                  }
                }
                .surfaceCard(radius: 10)
              }
            }
          }
          .padding(20)
          .frame(maxWidth: 960, alignment: .leading)
          .frame(maxWidth: .infinity)
        }
        .wallpaperPageBackground()
      }
    }
  }

  private func filter(_ title: String, _ sel: Binding<String>, _ vals: [String]) -> some View {
    Picker(title, selection: sel) {
      Text("全部").tag("")
      ForEach(vals, id: \.self) { Text($0).tag($0) }
    }
    .frame(width: title == "项目" ? 185 : 126)
  }
}

struct EventRow: View {
  var event: HaiyinEvent
  var onTask: ((String) -> Void)?
  @State private var copied = false

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text(event.date.map { $0.formatted(date: .omitted, time: .shortened) } ?? "")
        .font(.caption.monospacedDigit())
        .foregroundStyle(.tertiary)
        .frame(width: 42, alignment: .leading)
      Label(event.kindLabel, systemImage: event.kindIcon)
        .font(.caption.weight(.semibold))
        .foregroundStyle(event.kindColor)
        .frame(width: 72, alignment: .leading)
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 5) {
          if let t = event.task, !t.isEmpty {
            Button { onTask?(t) } label: { Chip(text: t, tint: .accentColor) }
              .buttonStyle(.plain)
              .help("只看这条任务")
          }
          if let a = event.agent, !a.isEmpty { Chip(text: a) }
          if let p = event.project, !p.isEmpty { Chip(text: p) }
          if event.by == "user" { Chip(text: "站长") }
        }
        if let t = event.text { Text(t).font(.callout).textSelection(.enabled) }
      }
      Spacer(minLength: 8)
      if let c = event.commit, !c.isEmpty {
        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(c, forType: .string)
          copied = true
        } label: {
          Label(copied ? "已复制" : c, systemImage: copied ? "checkmark" : "number")
            .font(.caption.monospaced())
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help("复制提交号")
      }
    }
  }
}

// MARK: - 脑图右侧信息栏（全景任务单项目图与海印助手「全景」共用）

struct BoardInspectorPanel: View {
  var project: String
  @AppStorage("boardPick") private var pickRaw = ""
  @AppStorage("boardInspectorVisible") private var inspectorVisible = false
  private var pick: BoardPick? { BoardPick(raw: pickRaw) }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Text(pick.map { if case .task = $0 { return "任务信息" } else { return "成员信息" } } ?? "信息")
          .font(.system(size: 12.5, weight: .semibold))
        Spacer()
        Button {
          withAnimation(.easeOut(duration: 0.18)) { inspectorVisible = false }
        } label: {
          Image(systemName: "sidebar.right")
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("收起信息栏")
      }
      .padding(.horizontal, 14)
      .frame(height: 40)
      Rectangle().fill(DS.divider).frame(height: 1)

      ScrollView {
        Group {
          switch pick {
          case .member(let id): MemberInfoCard(memberID: id)
          case .task(let id): TaskInfoCard(taskID: id, project: project)
          case nil:
            InfoEmpty(symbol: "cursorarrow.click.2", text: "点脑图里的任务节点或头像，\n这里显示成员信息卡")
          }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .wallpaperReadingBackground()
  }
}
