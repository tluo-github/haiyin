import AppKit
import HaiyinCore
import SwiftUI

// MARK: - 项目时间线数据模型（复用 T57 分支构图逻辑，T57b 升级工具头像、展开全文与任务号修复）

struct DiscussionNode: Identifiable, Equatable {
  enum Kind: Equatable { case dispatch, merge, report, send, review, human }
  struct Track: Equatable {
    var lane: Int
    var thin: Bool
    var start: Bool
    var end: Bool
  }

  var id: String
  var date: Date
  var kind: Kind
  var key: String
  var title: String
  var summary: String
  var status: String
  var messageID: String?
  var failed = false
  var lane = 0
  var tracks: [Track] = []
  var overflow = 0

  /// 节点主角的 AI 工具与协作角色（用于画线区大圆头像）
  var tool: AITool = .unknown
  var role: CollabRole = .none
  var actorName: String = ""
  /// 展开全文用：原始正文 / 长文相对路径 / 合并提交号 / 原始消息序号
  var rawText: String = ""
  var bodyFile: String? = nil
  var commit: String? = nil
  var messageSeq: Int? = nil
  /// 合并处挂在分支上的用时胶囊（如「用时 7 分钟」）
  var durationText: String? = nil
  /// 发给对方后对方尚未回复或合并
  var waitingReply = false
  /// 该节点处有分支并回主线（merge 或跨项目回复）
  var mergesToMain = false

  /// 兼容旧构图尺寸辅助（单测或窄场景仍可用）
  static func laneX(_ lane: Int) -> CGFloat { 16 + CGFloat(lane) * 18 }
  static func graphWidth(_ nodes: [DiscussionNode]) -> CGFloat {
    var maxLane = 0
    for n in nodes {
      maxLane = max(maxLane, n.lane, n.tracks.map(\.lane).max() ?? 0)
      if n.overflow > 0 { maxLane = 5 }
    }
    return laneX(maxLane) + 22
  }

  /// 从 members.json 的成员登记里提取任务号：
  /// 优先用 member.task；没有时再认显示名和 worktree 目录名，绝不从成员 ID 末尾截字母（避免 agy-t57c → T57c）。
  static func registeredTask(of member: MemberRecord) -> String? {
    if let task = member.task?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty {
      return task
    }
    if let inName = TaskID.first(in: member.name) { return inName }
    if member.path.contains("/worktrees/") {
      let folder = URL(fileURLWithPath: member.path).lastPathComponent
      if let inFolder = TaskID.first(in: folder) { return inFolder }
    }
    return nil
  }

  static func build(items: [ChatStore.TimelineItem], events: [HaiyinEvent], members: [MemberRecord], project: String?) -> [Self] {
    let local = events.filter { project != nil && $0.project == project && ["dispatch", "merge", "verify", "review"].contains($0.kind) }
    var brains = Set(local.filter { $0.kind == "dispatch" || $0.kind == "merge" }.compactMap(\.by))
    var aliases = [String: MemberRecord]()
    var brainTool: AITool = .claude
    for person in members {
      aliases[person.id] = person
      aliases[person.name] = person
      if person.role == .brain && person.project == project {
        brains.formUnion([person.id, person.name])
        if person.tool != .unknown { brainTool = person.tool }
      }
    }
    if let project { brains.insert("大脑 · " + project) }
    for b in brains {
      if let m = aliases[b], m.tool != .unknown {
        brainTool = m.tool
        break
      }
    }

    func inferTool(_ name: String) -> AITool {
      if let m = aliases[name], m.tool != .unknown { return m.tool }
      let low = name.lowercased()
      if low.contains("claude") { return .claude }
      if low.contains("codex") { return .codex }
      if low.contains("agy") || low.contains("antigravity") { return .agy }
      if brains.contains(name) || name.contains("大脑") { return brainTool }
      return .unknown
    }

    func inferRole(_ name: String, qaHint: Bool) -> CollabRole {
      if let m = aliases[name], m.role != .none { return m.role }
      if brains.contains(name) || name.contains("大脑") { return .brain }
      if qaHint { return .qa }
      return .worker
    }

    // 成员任务归属：先看派活记录，再以 members.json 登记的任务号为准；截不出来就不显示标签，绝不从成员 ID 强截字母。
    let assignments = Dictionary(grouping: local.filter { $0.agent != nil && $0.task != nil }, by: { $0.agent ?? "" })
    func task(_ name: String, at date: Date) -> String? {
      let member = aliases[name]
      let id = member?.id ?? name
      if let other = member?.project, other != project { return nil }
      let latest = assignments[id]?.last(where: { ($0.date ?? .distantFuture) <= date })
      if let latest, latest.kind != "merge" { return latest.task }
      if let member {
        if let registered = Self.registeredTask(of: member) { return registered }
        // 刚合并完几分钟内的收尾消息仍归同一任务
        if let latest, let lDate = latest.date, abs(date.timeIntervalSince(lDate)) <= 300 {
          return latest.task
        }
        return nil
      }
      // 未在 members.json 登记的历史/测试名：只认原本规范的大写任务号，不把小写成员 ID 转大写乱截
      return TaskID.first(in: name)
    }

    func brief(_ text: String) -> String {
      String(text.prefix(400)).components(separatedBy: .newlines)
        .map {
          $0.trimmingCharacters(in: CharacterSet(charactersIn: "#* >-·"))
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespaces)
        }
        .first { !$0.isEmpty && $0 != "结论" && $0 != "概要" } ?? ""
    }

    // 投递错误通常另占一条系统记录。按房间和原序号找回原因，避免重复画叉。
    var errors = [String: String]()
    var receipts = Set<String>()
    var nodes = [Self]()
    for item in items where item.message.from == "system" {
      let m = item.message
      if let error = m.error, m.text.hasPrefix("第 "),
         let seq = m.text.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) {
        receipts.insert(item.id)
        errors["\(item.kind.rawValue)|\(item.room)|\(seq)"] = error
      }
    }
    for item in items {
      let m = item.message
      guard let date = ISO.date(m.ts), !receipts.contains(item.id) else { continue }
      let human = ["站长", "user"].contains(m.from)
      let outgoing = brains.contains(m.from)
      let peer = outgoing ? (m.to.first ?? "") : m.from
      let qa = aliases[peer]?.role == .qa || peer.contains("验收") || peer.contains("-qa-")
      let key: String
      if human || peer.isEmpty || peer == "system" {
        key = ""
      } else {
        key = task(peer, at: date) ?? (qa ? TaskID.first(in: m.text) : nil) ?? "@" + peer
      }
      let kind: Kind = human ? .human : outgoing ? .send : qa ? .review : .report
      let title: String
      if human { title = "站长" }
      else if outgoing { title = peer.isEmpty ? "大脑发言" : "发给 " + m.to.joined(separator: "、") }
      else if peer == "system" { title = "系统通知" }
      else { title = peer + (qa ? " 验收" : key.hasPrefix("@") ? " 回复" : " 汇报") }
      let error = m.error ?? errors[item.id] ?? ""
      let reason = error.hasPrefix(peer + "：") ? String(error.dropFirst(peer.count + 1)) : error
      let delivered = m.to.isEmpty ? "已记录" : (m.inbox?.isEmpty == false ? "已送达大脑收件箱" : "已送达")
      let status = m.delivered ? delivered :
        "没有送达" + (reason.isEmpty ? "" : "：" + reason)

      var summary = brief(m.text)
      if summary.isEmpty, let file = m.file, !file.isEmpty {
        summary = brief(ChatBodyCache.shared.fullText(of: m))
      }

      let actor = human ? "站长" : (peer.isEmpty ? m.from : peer)
      let tool: AITool = human ? .unknown : (peer.isEmpty ? brainTool : inferTool(peer))
      let role: CollabRole = human ? .none : (peer.isEmpty ? .brain : inferRole(peer, qaHint: qa))

      nodes.append(Self(
        id: item.id, date: date, kind: kind, key: key, title: title,
        summary: summary, status: status, messageID: item.id, failed: !m.delivered,
        tool: tool, role: role, actorName: actor,
        rawText: m.text, bodyFile: m.file, messageSeq: m.seq
      ))
    }

    // 自动开工和大脑补记常常是同一次派活。保留开工时间，用补记做摘要。
    var lastDispatch = [String: Int]()
    for event in local {
      guard let date = event.date, let key = event.task, !key.isEmpty else { continue }
      let agent = event.agent ?? "大脑"
      let kind: Kind = event.kind == "dispatch" ? .dispatch : event.kind == "merge" ? .merge : .review
      let displayAgent = aliases[agent]?.name ?? agent
      let label = kind == .dispatch ? "派给 " + agent : kind == .merge ? "合并到主线" : agent + " 验收"
      let rawEventText = (event.text ?? "").replacingOccurrences(of: "haiyin start 开工：", with: "")
      let summary = brief(rawEventText)
      if kind == .dispatch {
        if let index = lastDispatch[key], nodes[index].title == label,
           date.timeIntervalSince(nodes[index].date) < 90 {
          if !summary.isEmpty { nodes[index].summary = summary }
          if rawEventText.count > nodes[index].rawText.count { nodes[index].rawText = rawEventText }
          continue
        }
        lastDispatch[key] = nodes.count
      } else if kind == .merge { lastDispatch[key] = nil }
      let qaHint = kind == .review || aliases[agent]?.role == .qa
      nodes.append(Self(
        id: "event-\(event.line)", date: date, kind: kind, key: key, title: label,
        summary: summary, status: "", messageID: nil,
        tool: inferTool(agent), role: inferRole(agent, qaHint: qaHint), actorName: displayAgent,
        rawText: rawEventText, commit: event.commit
      ))
    }
    nodes.sort { $0.date < $1.date }

    // 按每轮派活到合并分段。没有合并记录时只画到最后一条，不补造合并。
    var spans = [[Int]]()
    var open = [String: Int]()
    for i in nodes.indices {
      let key = nodes[i].key
      guard !key.isEmpty else { continue }
      if open[key] == nil {
        open[key] = spans.count
        spans.append([])
      }
      guard let n = open[key] else { continue }
      spans[n].append(i)
      if nodes[i].kind == .merge || (key.hasPrefix("@") && nodes[i].kind == .report) { open[key] = nil }
    }
    var occupied = Array(repeating: -1, count: 5)
    var overflowChanges = Array(repeating: 0, count: nodes.count + 1)
    for span in spans {
      guard let first = span.first, let last = span.last else { continue }
      let thin = nodes[first].key.hasPrefix("@")
      let lane = occupied.firstIndex(where: { $0 < first }) ?? 5
      if lane < 5 { occupied[lane] = last }
      let merge = nodes[last].kind == .merge
      let crossJoin = thin && nodes[last].kind == .report
      if merge || crossJoin {
        nodes[last].mergesToMain = true
      }
      if merge && first != last && [.dispatch, .send].contains(nodes[first].kind) {
        let minutes = Int(nodes[last].date.timeIntervalSince(nodes[first].date) / 60)
        let text = minutes > 0 ? "用时 \(minutes) 分钟" : "用时不到 1 分钟"
        nodes[last].status = text
        nodes[last].durationText = text
      } else if !merge && !crossJoin && !nodes[last].failed && nodes[last].kind == .send {
        nodes[last].waitingReply = true
      }
      let messages = span.filter { nodes[$0].messageID != nil }
      for i in span {
        nodes[i].lane = min(5, lane + 1)
        if nodes[i].messageID == nil {
          let date = nodes[i].date
          let nearest = messages.min {
            abs(nodes[$0].date.timeIntervalSince(date)) < abs(nodes[$1].date.timeIntervalSince(date))
          }
          nodes[i].messageID = nearest.flatMap { nodes[$0].messageID }
        }
      }
      if lane >= 5 {
        overflowChanges[first] += 1
        overflowChanges[last + 1] -= 1
        continue
      }
      for i in first...last {
        nodes[i].tracks.append(Track(lane: lane + 1, thin: thin, start: i == first, end: i == last))
      }
    }
    var overflow = 0
    for i in nodes.indices {
      overflow += overflowChanges[i]
      nodes[i].overflow = overflow
    }
    return nodes
  }
}

// MARK: - 群聊与单会话共用的右栏标签

enum InspectorTab: String, CaseIterable {
  case members = "成员"
  case files = "文件"
  case events = "事件"
}

struct DiscussionTabs<Content: View>: View {
  @AppStorage("discussionTab") private var selected: InspectorTab = .members
  @ViewBuilder let content: (InspectorTab) -> Content

  var body: some View {
    VStack(spacing: 0) {
      tabs
      if selected == .events {
        MQInspectorView()
      } else {
        content(selected)
      }
    }
    .wallpaperGlass(.bar, solid: DS.listBg)
  }

  private var tabs: some View {
    HStack(spacing: 22) {
      ForEach(InspectorTab.allCases, id: \.self) { tab in
        Button { selected = tab } label: {
          Text(tab.rawValue).font(.system(size: 13, weight: selected == tab ? .semibold : .regular))
            .foregroundStyle(selected == tab ? .primary : .secondary)
            .frame(height: 40)
            .overlay(alignment: .bottom) {
              if selected == tab { Capsule().frame(height: 2.5) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
      Spacer()
    }
    .padding(.horizontal, 17)
    .wallpaperGlass(.clear, solid: DS.surface)
    .overlay(alignment: .bottom) { Divider() }
  }
}

// MARK: - 全景任务 · 整页宽时间线（T57b，参照站长两张参考图）

struct ProjectTimelineView: View {
  @Environment(Haiyin.self) private var desk
  @Environment(Collab.self) private var collab

  let project: String
  var query: String = ""

  @State private var nodes: [DiscussionNode] = []
  @State private var loading = true
  @State private var expandedIDs: Set<String> = []
  @State private var resolvedBodies: [String: String] = [:]
  @State private var lastSignature = ""
  @State private var previewHookApplied = ""

  /// 正在干活的工人数（当前项目里状态为 working 的非大脑成员）
  private var activeWorkers: [AgentRow] {
    collab.rows.filter {
      $0.project == project && !$0.isBrain && $0.state == .working
    }
  }

  private var waitingWorkersCount: Int {
    collab.rows.filter { $0.project == project && !$0.isBrain && $0.state == .waiting }.count
  }

  private var errorWorkersCount: Int {
    collab.rows.filter { $0.project == project && !$0.isBrain && $0.state == .error }.count
  }

  /// 按顶部搜索词过滤（保留原有分支坐标，搜索为空直接返回全部）
  private var visibleNodes: [DiscussionNode] {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return nodes }
    return nodes.filter {
      $0.key.localizedCaseInsensitiveContains(q)
        || $0.title.localizedCaseInsensitiveContains(q)
        || $0.summary.localizedCaseInsensitiveContains(q)
        || $0.status.localizedCaseInsensitiveContains(q)
        || $0.actorName.localizedCaseInsensitiveContains(q)
    }
  }

  private var maxLaneUsed: Int {
    var m = 1
    for n in visibleNodes {
      m = max(m, n.lane, n.tracks.map(\.lane).max() ?? 0)
      if n.overflow > 0 { m = 5 }
    }
    return min(5, max(1, m))
  }

  var body: some View {
    VStack(spacing: 0) {
      statusStrip
      Rectangle().fill(DS.divider).frame(height: 1)

      if loading && nodes.isEmpty {
        ChatLoadingView(text: "正在加载项目时间线…")
          .background(DS.canvas)
      } else if visibleNodes.isEmpty {
        ContentUnavailableView(
          query.isEmpty ? "还没有项目讨论记录" : "没有匹配的时间线节点",
          systemImage: query.isEmpty ? "point.3.connected.trianglepath.dotted" : "magnifyingglass",
          description: Text(query.isEmpty
            ? "大脑派活和工人在项目群里汇报后，这里会画出完整的分支时间线。"
            : "换个关键词试试")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DS.canvas)
      } else {
        GeometryReader { geo in
          let contentWidth = min(geo.size.width, 1260)
          // 左约 1/3 画线区，右约 2/3 内容区（紧凑平衡，避免分支少时中间留大片空白）
          let graphWidth = min(max(220, contentWidth * 0.28), 350)
          let layout = TimelineGraphGeometry(graphWidth: graphWidth, maxLane: maxLaneUsed)
          let list = visibleNodes
          ScrollViewReader { proxy in
            ScrollView {
              LazyVStack(spacing: 0) {
                ForEach(Array(list.enumerated()), id: \.element.id) { index, node in
                  let showDayBanner = index == 0 || !Calendar.current.isDate(list[index - 1].date, inSameDayAs: node.date)
                  if showDayBanner {
                    TimelineDayBanner(
                      date: node.date,
                      carryTracks: index == 0 ? [] : carryOverTracks(from: list[index - 1], to: node),
                      geometry: layout
                    )
                  }
                  FullTimelineNodeRow(
                    node: node,
                    geometry: layout,
                    expanded: expandedIDs.contains(node.id),
                    bodyText: resolvedBodies[node.id],
                    onToggleExpand: { toggleExpand(node) },
                    onJumpToChat: node.messageID.map { mid in
                      { desk.openDiscussion(project: project, messageID: mid) }
                    }
                  )
                  .id(node.id)
                }
                Color.clear.frame(height: 28).id("timeline-bottom")
              }
              .frame(width: contentWidth, alignment: .leading)
              .frame(maxWidth: .infinity, alignment: .center)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .background(DS.readingPane)
            .onChange(of: nodes.count) { oldCount, newCount in
              if oldCount == 0 && newCount > 0 {
                proxy.scrollTo("timeline-bottom", anchor: .bottom)
              }
            }
          }
        }
      }
    }
    .background(DS.readingPane)
    .task(id: project) {
      lastSignature = ""
      expandedIDs.removeAll()
      resolvedBodies.removeAll()
      loading = true
      await pollLoop()
    }
    .onChange(of: collab.data.events.count) { _, _ in
      Task { await refresh(force: true) }
    }
  }

  // MARK: - 顶部状态行（参考图顶部：「x 个工人在干活」）

  private var statusStrip: some View {
    let working = activeWorkers.count
    let todayCount = nodes.filter { Calendar.current.isDateInToday($0.date) }.count
    let failedCount = nodes.filter(\.failed).count

    return HStack(spacing: 12) {
      HStack(spacing: 7) {
        Circle()
          .fill(working > 0 ? DS.quotaNormal : DS.roleNone.opacity(0.6))
          .frame(width: 8, height: 8)
        Text("\(working) 个工人在干活")
          .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
          .foregroundStyle(.primary)

        if waitingWorkersCount > 0 {
          Chip(text: "\(waitingWorkersCount) 等待批准", tint: AgentState.waiting.color)
        }
        if errorWorkersCount > 0 {
          Chip(text: "\(errorWorkersCount) 报错", tint: DS.stateError)
        }
      }

      Spacer(minLength: 10)

      HStack(spacing: 10) {
        if todayCount > 0 {
          Text("今日 \(todayCount) 条动态")
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundStyle(.secondary)
        }
        if failedCount > 0 {
          HStack(spacing: 4) {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 10.5))
              .foregroundStyle(DS.stateError)
            Text("\(failedCount) 条未送达")
              .font(.system(size: 11.5, weight: .medium).monospacedDigit())
              .foregroundStyle(DS.stateError)
          }
        }
        Text("共 \(nodes.count) 条 · 点任一条展开全文")
          .font(.system(size: 11.5).monospacedDigit())
          .foregroundStyle(.tertiary)
      }
    }
    .padding(.horizontal, 24)
    .frame(height: 36)
    .background(DS.surface)
  }

  /// 跨日期分隔条上需要保持连通的竖线（不要把正在进行中的分支线在日期条处切断）
  private func carryOverTracks(from prev: DiscussionNode, to next: DiscussionNode) -> [DiscussionNode.Track] {
    let continuingLanes = Set(prev.tracks.filter { !$0.end }.map(\.lane))
    return next.tracks.filter { !$0.start && continuingLanes.contains($0.lane) }
  }

  private func toggleExpand(_ node: DiscussionNode) {
    withAnimation(.easeInOut(duration: 0.18)) {
      if expandedIDs.contains(node.id) {
        expandedIDs.remove(node.id)
      } else {
        expandedIDs.insert(node.id)
      }
    }
    guard expandedIDs.contains(node.id), resolvedBodies[node.id] == nil else { return }
    let file = node.bodyFile
    let fallback = node.rawText.isEmpty ? node.summary : node.rawText
    if let file, !file.isEmpty {
      Task {
        let full = await Task.detached(priority: .userInitiated) {
          let path = ChatBodyCache.absolutePath(file)
          if let text = try? String(contentsOfFile: path, encoding: .utf8), !text.isEmpty {
            return text
          }
          return fallback
        }.value
        resolvedBodies[node.id] = full
      }
    } else {
      resolvedBodies[node.id] = fallback
    }
  }

  // MARK: - 轻量轮询加载项目群记录与事件

  private func pollLoop() async {
    await refresh(force: true)
    while !Task.isCancelled {
      try? await Task.sleep(for: .seconds(1))
      await refresh(force: false)
    }
  }

  private func refresh(force: Bool) async {
    let proj = project
    let eventsSnapshot = collab.data.events
    let sig = await Task.detached(priority: .utility) { Self.signature(project: proj, eventCount: eventsSnapshot.count) }.value
    if !force && sig == lastSignature {
      applyPreviewHookIfNeeded()
      return
    }
    let built = await Task.detached(priority: .userInitiated) { () -> [DiscussionNode] in
      let members = MemberStore.load()
      let items = ChatStore.projectTimeline(project: proj)
      return DiscussionNode.build(items: items, events: eventsSnapshot, members: members, project: proj)
    }.value
    guard !Task.isCancelled else { return }
    lastSignature = sig
    if built != nodes { nodes = built }
    loading = false
    applyPreviewHookIfNeeded()
  }

  private nonisolated static func signature(project: String, eventCount: Int) -> String {
    let fm = FileManager.default
    var parts = ["ev:\(eventCount)"]
    func stamp(_ path: String) {
      guard let attrs = try? fm.attributesOfItem(atPath: path) else { return }
      let m = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
      let s = (attrs[.size] as? NSNumber)?.int64Value ?? 0
      parts.append("\(path):\(Int64(m * 1000)):\(s)")
    }
    if let db = try? HaiyinDatabase.shared() {
      parts.append("db:\(db.changeStamp())")
    }
    stamp(HaiyinPaths.membersFile)
    stamp(ChatStore.jsonlPath(room: ChatStore.globalRoomName, kind: .group))
    stamp(ChatStore.jsonlPath(room: project, kind: .group))
    for file in ChatStore.roomLogFiles() where file.room == project || file.room.hasPrefix(project + "-") {
      stamp(file.path)
    }
    return parts.joined(separator: "|")
  }

  /// 隔离截图预览钩子：支持 `tl-expand=<seq>` 不模拟鼠标即可展开指定消息核对排版
  private func applyPreviewHookIfNeeded() {
    guard let file = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"], !file.isEmpty,
          let cmd = (try? String(contentsOfFile: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
          cmd != previewHookApplied else { return }
    previewHookApplied = cmd
    for opt in cmd.split(separator: ":").map(String.init) {
      if opt.hasPrefix("tl-expand="), let seq = Int(opt.dropFirst(10)),
         let hit = nodes.first(where: { $0.messageSeq == seq }) {
        if !expandedIDs.contains(hit.id) { toggleExpand(hit) }
      } else if opt == "tl-collapse" {
        expandedIDs.removeAll()
      }
    }
  }
}

// MARK: - 画线区坐标计算（左约 1/3 画布，大脑主线靠左、分支舒展铺开）

private struct TimelineGraphGeometry: Equatable {
  let graphWidth: CGFloat
  let maxLane: Int

  /// 主线位置：在左 1/3 画线区里靠左居中，右边给并发分支留足空间，整体贴近右侧文字区
  var mainX: CGFloat {
    let span = CGFloat(maxLane) * laneStep
    return max(48, min(graphWidth * 0.36, graphWidth - span - 42))
  }

  /// 车道间距：随并发数动态调整，保证 28pt 大头像绝不重叠且贝塞尔曲线优雅
  var laneStep: CGFloat {
    let avail = max(120, graphWidth - 96)
    let raw = avail / CGFloat(max(1, maxLane))
    return min(54, max(36, raw))
  }

  func x(_ lane: Int) -> CGFloat {
    mainX + CGFloat(lane) * laneStep
  }
}

// MARK: - 跨日期分隔条（保持分支竖线连续不断）

private struct TimelineDayBanner: View {
  let date: Date
  let carryTracks: [DiscussionNode.Track]
  let geometry: TimelineGraphGeometry

  private var label: String {
    let cal = Calendar.current
    let dayText = date.formatted(.dateTime.month(.defaultDigits).day())
    if cal.isDateInToday(date) { return "今天 · \(dayText)" }
    if cal.isDateInYesterday(date) { return "昨天 · \(dayText)" }
    return dayText
  }

  var body: some View {
    HStack(spacing: 0) {
      Canvas { context, size in
        let h = size.height
        let mx = geometry.x(0)
        var mainPath = Path()
        mainPath.move(to: CGPoint(x: mx, y: 0))
        mainPath.addLine(to: CGPoint(x: mx, y: h))
        context.stroke(mainPath, with: .color(DS.roleBrain.opacity(0.8)), lineWidth: 2.4)

        for track in carryTracks {
          let lx = geometry.x(track.lane)
          var p = Path()
          p.move(to: CGPoint(x: lx, y: 0))
          p.addLine(to: CGPoint(x: lx, y: h))
          context.stroke(
            p,
            with: .color(DiscussionNode.laneColor(track.lane).opacity(0.85)),
            lineWidth: track.thin ? 1.5 : 2.1
          )
        }
      }
      .frame(width: geometry.graphWidth, height: 34)

      HStack(spacing: 10) {
        Text(label)
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 10)
          .padding(.vertical, 3)
          .background(Capsule().fill(DS.subtleFill))
        Rectangle()
          .fill(DS.divider)
          .frame(height: 1)
      }
      .padding(.trailing, 24)
    }
  }
}

// MARK: - 单条整页时间线行（左画线区 + 右内容区，原地展开全文 + 独立跳页按钮）

private struct FullTimelineNodeRow: View {
  let node: DiscussionNode
  let geometry: TimelineGraphGeometry
  let expanded: Bool
  let bodyText: String?
  let onToggleExpand: () -> Void
  let onJumpToChat: (() -> Void)?

  @State private var hovered = false

  /// 节点圆心固定在行顶 32pt 处，展开全文往下延展时头像始终和标题行对齐
  private static let anchorY: CGFloat = 32
  private var minRowHeight: CGFloat {
    if node.durationText != nil { return 88 }
    if node.failed { return 78 }
    return 68
  }

  private var statusText: String {
    if node.failed { return node.status }
    if node.waitingReply { return "等待回复" }
    if let dur = node.durationText {
      if let commit = node.commit, !commit.isEmpty { return "已合并 · \(dur) · \(commit)" }
      return "已合并 · \(dur)"
    }
    return node.status
  }

  private var statusColor: Color {
    if node.failed { return DS.stateError }
    if node.waitingReply { return DS.roleWorker }
    if node.durationText != nil { return node.ink }
    return .secondary
  }

  var body: some View {
    HStack(alignment: .top, spacing: 0) {
      // 左侧约 1/3：分支曲线 + AI 工具头像 + 合并耗时胶囊 + 红叉
      FullBranchCanvas(node: node, geometry: geometry, anchorY: Self.anchorY)
        .frame(width: geometry.graphWidth)
        .frame(maxHeight: .infinity)

      // 右侧约 2/3：标题、摘要、时间、状态、原地展开区
      VStack(alignment: .leading, spacing: 5) {
        // 顶部可点击区域：展开 / 收起全文
        VStack(alignment: .leading, spacing: 4) {
          HStack(alignment: .firstTextBaseline, spacing: 7) {
            if !node.key.isEmpty && !node.key.hasPrefix("@") {
              Text(node.key)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(node.ink)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(node.ink.opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            Text(node.title)
              .font(.system(size: 13.5, weight: .semibold))
              .foregroundStyle(.primary)
              .lineLimit(1)

            if node.role == .qa {
              RoleTag(label: "验收员", tint: DS.roleQA)
            }

            Spacer(minLength: 8)

            Text(ChatTime.clock(node.date))
              .font(.system(size: 12).monospacedDigit())
              .foregroundStyle(.secondary)
              .fixedSize()

            Image(systemName: expanded ? "chevron.up" : "chevron.down")
              .font(.system(size: 9.5, weight: .semibold))
              .foregroundStyle(hovered || expanded ? .secondary : .tertiary)
              .frame(width: 14)
          }

          if !expanded && !node.summary.isEmpty {
            Text(node.summary)
              .font(.system(size: 12.8))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
          }

          HStack(spacing: 10) {
            if !statusText.isEmpty {
              Text(statusText)
                .font(.system(size: 11.5, weight: (node.failed || node.waitingReply || node.durationText != nil) ? .medium : .regular))
                .foregroundStyle(statusColor)
                .lineLimit(node.failed ? 2 : 1)
            }

            // 悬停或展开前，参考图样式的轻量跳页按钮（仅点它才跳到 AI 讨论）
            if !expanded, let onJumpToChat {
              Button(action: onJumpToChat) {
                HStack(spacing: 3) {
                  Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 10, weight: .medium))
                  Text("到项目群里看")
                    .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(hovered ? Color.accentColor : Color.secondary.opacity(0.85))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                  RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(hovered ? Color.accentColor.opacity(0.10) : Color.clear)
                )
              }
              .buttonStyle(.plain)
              .opacity(hovered || node.kind == .report || node.kind == .review ? 1 : 0)
            }

            Spacer(minLength: 0)
          }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggleExpand)

        // 原地展开全文区域
        if expanded {
          expandedCard
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
      .frame(maxWidth: .infinity, minHeight: minRowHeight, alignment: .topLeading)
      .background(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(expanded ? DS.subtleFill.opacity(0.75) : (hovered ? DS.hoverFill : Color.clear))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(expanded ? DS.border : Color.clear, lineWidth: 0.75)
      )
      .padding(.trailing, 24)
      .padding(.vertical, 2)
    }
    .onHover { hovered = $0 }
  }

  private var expandedCard: some View {
    let text = bodyText ?? (node.rawText.isEmpty ? node.summary : node.rawText)
    return VStack(alignment: .leading, spacing: 10) {
      if text.isEmpty {
        Text("这条记录没有更多正文。")
          .font(.system(size: 12.5))
          .foregroundStyle(.tertiary)
      } else {
        ChatMarkdown(
          text: text,
          baseDirs: [HaiyinPaths.base],
          fontSize: 13,
          folded: false
        )
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
      }

      Rectangle().fill(DS.divider).frame(height: 1)

      HStack(spacing: 10) {
        Text(ChatTime.long(node.date))
          .font(.system(size: 11).monospacedDigit())
          .foregroundStyle(.tertiary)

        if let commit = node.commit, !commit.isEmpty {
          Text("提交 \(commit)")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
        }

        if let file = node.bodyFile, !file.isEmpty {
          Text(URL(fileURLWithPath: file).lastPathComponent)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.tertiary)
        }

        Spacer(minLength: 8)

        if let onJumpToChat {
          Button(action: onJumpToChat) {
            HStack(spacing: 4) {
              Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 10.5, weight: .semibold))
              Text("到项目群里看")
                .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.accentColor.opacity(0.12)))
          }
          .buttonStyle(.plain)
        }

        Button(action: onToggleExpand) {
          Text("收起")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(DS.subtleFill))
        }
        .buttonStyle(.plain)
      }
    }
    .padding(12)
    .background(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .fill(DS.surface)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .strokeBorder(DS.borderStrong, lineWidth: 0.75)
    )
    .padding(.top, 4)
  }
}

// MARK: - 画线区（大脑玫红主线 + 优雅贝塞尔分支 + AI 工具大圆头像 + 合并耗时胶囊 + 红叉）

private extension DiscussionNode {
  static func laneColor(_ lane: Int) -> Color {
    let palette: [Color] = [
      DS.roleBrain,     // 0: 大脑主线（玫红）
      DS.roleWorker,    // 1: 青绿
      DS.quotaTime,     // 2: 蓝
      DS.roleAssistant, // 3: 靛蓝
      DS.roleQA,        // 4: 琥珀
      DS.quotaNormal    // 5: 翡翠绿
    ]
    return palette[min(max(0, lane), palette.count - 1)]
  }

  var ink: Color { Self.laneColor(lane) }
}

private struct FullBranchCanvas: View {
  let node: DiscussionNode
  let geometry: TimelineGraphGeometry
  let anchorY: CGFloat

  var body: some View {
    GeometryReader { geo in
      let h = geo.size.height
      let y = min(anchorY, h / 2)
      let x0 = geometry.x(0)
      let nodeX = geometry.x(node.lane)

      ZStack(alignment: .topLeading) {
        Canvas { context, size in
          let height = size.height
          let cy = min(anchorY, height / 2)
          func x(_ lane: Int) -> CGFloat { geometry.x(lane) }

          func curve(_ a: CGPoint, _ b: CGPoint, _ color: Color, _ width: CGFloat) {
            var path = Path()
            path.move(to: a)
            let midY = (a.y + b.y) / 2
            path.addCurve(to: b, control1: CGPoint(x: a.x, y: midY), control2: CGPoint(x: b.x, y: midY))
            context.stroke(path, with: .color(color), lineWidth: width)
          }

          func line(_ a: CGPoint, _ b: CGPoint, _ color: Color, _ width: CGFloat) {
            var path = Path()
            path.move(to: a)
            path.addLine(to: b)
            context.stroke(path, with: .color(color), lineWidth: width)
          }

          func dot(_ point: CGPoint, _ color: Color, hollow: Bool) {
            let r: CGFloat = hollow ? 4.2 : 4.5
            let circle = Path(ellipseIn: CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2))
            context.fill(circle, with: .color(hollow ? DS.readingPane : color))
            context.stroke(circle, with: .color(hollow ? color : DS.readingPane), lineWidth: 2)
          }

          // 1. 大脑玫红主线贯穿整行
          line(CGPoint(x: x(0), y: 0), CGPoint(x: x(0), y: height), DS.roleBrain.opacity(0.82), 2.4)

          // 2. 各任务分支曲线
          for track in node.tracks {
            let color = DiscussionNode.laneColor(track.lane)
            let lx = x(track.lane)
            let width: CGFloat = track.thin ? 1.5 : 2.2
            let center = CGPoint(x: lx, y: cy)
            let fork = CGPoint(x: x(0), y: 9)
            let joinY = max(cy + 26, height - 10)
            let join = CGPoint(x: x(0), y: min(height - 8, joinY))

            if track.start {
              curve(fork, center, color, width)
              dot(fork, color, hollow: true)
            } else {
              line(CGPoint(x: lx, y: 0), center, color, width)
            }

            if !track.end {
              line(center, CGPoint(x: lx, y: height), color, width)
            } else if node.mergesToMain {
              // 合并 / 跨项目回复并回主线：如有耗时胶囊，在胶囊下方平缓折回主线
              if node.durationText != nil {
                let knee = CGPoint(x: lx, y: min(height - 22, cy + 28))
                line(center, knee, color, width)
                curve(knee, join, color, width)
              } else {
                curve(center, join, color, width)
              }
              dot(join, color, hollow: false)
            }
          }
        }

        // 3. 节点 AI 头像 / 红叉 / 站长节点（精确定位在 (nodeX, y)）
        TimelineNodeBadge(node: node)
          .position(x: nodeX, y: y)

        // 4. 合并处「用时 xx 分钟」胶囊（稳稳挂在分支线上，不压住大脑玫红主线，参考图 1/2）
        if let duration = node.durationText {
          let capsuleX = node.lane > 0 ? max(x0 + 42, nodeX) : x0
          let capsuleY = min(h - 20, y + 29)
          Text(duration)
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(node.ink)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(DS.readingPane))
            .overlay(Capsule().strokeBorder(node.ink.opacity(0.8), lineWidth: 1.2))
            .shadow(color: DS.shadow, radius: 2, y: 1)
            .position(x: min(max(capsuleX, 46), geometry.graphWidth - 46), y: capsuleY)
        }

        // 5. 超出 5 条并发的 +N 提示
        if node.overflow > 0 {
          Text("+\(node.overflow)")
            .font(.system(size: 10, weight: .bold).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(DS.surface))
            .overlay(Capsule().strokeBorder(DS.borderStrong, lineWidth: 0.75))
            .position(x: min(geometry.graphWidth - 18, geometry.x(5) + 18), y: y + 18)
        }
      }
    }
  }
}

// MARK: - 节点大圆头像（AI 工具图标 / 没送到红叉 / 站长）

private struct TimelineNodeBadge: View {
  let node: DiscussionNode

  /// 环绕圆环颜色：大脑玫红、验收员琥珀、工人用分支色
  private var ringColor: Color {
    if node.lane == 0 || node.role == .brain { return DS.roleBrain }
    if node.role == .qa { return DS.roleQA }
    return node.ink
  }

  var body: some View {
    if node.failed {
      // 没送到：醒目红叉（对标参考图 2）
      ZStack {
        Circle()
          .fill(DS.readingPane)
          .frame(width: 28, height: 28)
        Circle()
          .fill(DS.stateError)
          .frame(width: 22, height: 22)
        Image(systemName: "xmark")
          .font(.system(size: 11, weight: .bold))
          .foregroundStyle(.white)
      }
    } else if node.kind == .human {
      // 站长：蓝色人像圆点（对标参考图 2）
      ZStack {
        Circle()
          .fill(DS.readingPane)
          .frame(width: 30, height: 30)
        Circle()
          .fill(DS.quotaTime)
          .frame(width: 24, height: 24)
        Image(systemName: "person.fill")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.white)
      }
    } else {
      // AI 工具大圆头像（Claude 星芒 / Codex 代码标 / agy 星光）
      ZStack {
        Circle()
          .fill(DS.surface)
          .frame(width: 28, height: 28)
          .shadow(color: DS.shadow, radius: 2, y: 1)
        Circle()
          .strokeBorder(ringColor, lineWidth: 2)
          .frame(width: 28, height: 28)
        AIToolGlyph(tool: node.tool, accent: ringColor, isBrain: node.lane == 0 || RoleStore.isBrain(node.role))
      }
      .overlay(alignment: .bottomTrailing) {
        if node.kind == .merge {
          Circle()
            .fill(DS.readingPane)
            .frame(width: 13, height: 13)
            .overlay(
              Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(DS.quotaNormal)
            )
            .offset(x: 3, y: 3)
        } else if node.kind == .review || node.role == .qa {
          Circle()
            .fill(DS.readingPane)
            .frame(width: 13, height: 13)
            .overlay(
              Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(DS.roleQA)
            )
            .offset(x: 3, y: 3)
        }
      }
    }
  }
}

/// 三家 AI 的专属矢量图标（纯 SwiftUI，零依赖，浅色/暗夜高辨识度）
private struct AIToolGlyph: View {
  let tool: AITool
  let accent: Color
  let isBrain: Bool

  var body: some View {
    switch tool {
    case .claude:
      // Claude 标志性星芒（参考图 1 的 10 瓣放射星芒；大脑用玫红，工人用温暖珊瑚橙）
      ClaudeStarburst()
        .stroke(isBrain ? DS.roleBrain : Color(red: 0.85, green: 0.45, blue: 0.28),
                style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
        .frame(width: 14, height: 14)
    case .codex:
      // Codex 标志性青绿终端代码徽标
      Image(systemName: "chevron.left.forwardslash.chevron.right")
        .font(.system(size: 10.5, weight: .bold))
        .foregroundStyle(DS.roleWorker)
    case .agy:
      // agy（Antigravity）标志性蓝紫星光
      Image(systemName: "sparkles")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(DS.roleAssistant)
    case .opencode:
      Image(systemName: "terminal").foregroundStyle(Color.accentColor)
    case .unknown:
      Image(systemName: isBrain ? "brain" : "terminal")
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(accent)
    }
  }
}

/// Claude 放射星芒矢量图形
private struct ClaudeStarburst: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    let center = CGPoint(x: rect.midX, y: rect.midY)
    let outer = min(rect.width, rect.height) / 2
    let inner = outer * 0.26
    let rays = 10
    for i in 0..<rays {
      let angle = CGFloat(i) * (.pi * 2 / CGFloat(rays)) - .pi / 2
      let p1 = CGPoint(x: center.x + cos(angle) * inner, y: center.y + sin(angle) * inner)
      let p2 = CGPoint(x: center.x + cos(angle) * outer, y: center.y + sin(angle) * outer)
      path.move(to: p1)
      path.addLine(to: p2)
    }
    return path
  }
}
