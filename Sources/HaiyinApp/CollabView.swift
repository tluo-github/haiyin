import AppKit
import HaiyinCore
import SwiftUI

/// 协作页：按项目分组的紧凑列表（大脑置顶 + 工人 + 一键新开 AI CLI）+ 右侧宽敞详情。
struct CollabView: View {
  @State private var collab = Collab.shared
  @State private var configStore = ConfigStore.shared

  private var visibleTabs: [CollabTab] {
    configStore.config.multiAgentCollab ? CollabTab.allCases : [.live, .chat, .history]
  }

  var body: some View {
    Group {
      switch collab.view {
      case .live: CollabLiveView()
      case .chat: GroupChatView()
      case .board: configStore.config.multiAgentCollab ? AnyView(TaskBoardView()) : AnyView(CollabLiveView())
      case .history: EventHistoryView()
      }
    }
    .environment(collab)
    .toolbar {
      ToolbarItem(placement: .principal) {
        Picker("视图", selection: $collab.view) {
          ForEach(visibleTabs) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .controlSize(.small)
        .frame(width: configStore.config.multiAgentCollab ? 244 : 186)
      }
      ToolbarItemGroup {
        if collab.refreshing { ProgressView().controlSize(.small) }
        Button { Task { await collab.refresh() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
          .help("立刻读一遍（平时窗口开着时每 8 秒自动读）")
        Button { Terminal.open(AgentPaths.base) } label: { Label("底座", systemImage: "folder") }
          .help("打开 ~/.haiyin（成员名单、事件记录、haiyin）")
      }
    }
    .task { await collab.loop() }
    .onChange(of: configStore.config.multiAgentCollab) { _, enabled in
      if !enabled && collab.view == .board {
        collab.view = .live
      }
    }
    .onAppear {
      if let tName = UserDefaults.standard.string(forKey: "openCollabTab"),
         let t = CollabTab(rawValue: tName) {
        if t == .board && !configStore.config.multiAgentCollab {
          collab.view = .live
        } else {
          collab.view = t
        }
      } else if collab.view == .board && !configStore.config.multiAgentCollab {
        collab.view = .live
      }
    }
  }
}

/// 左栏顶部状态栏「战时筛选」状态（仅会话内局部生效，不持久化）
enum SidebarActivityFilter: String, Equatable, Hashable {
  case all
  case online
  case waiting
  case error

  func matches(_ state: AgentState) -> Bool {
    switch self {
    case .all: true
    case .online: state != .missing
    case .waiting: state == .waiting
    case .error: state == .error
    }
  }

  var title: String {
    switch self {
    case .all: "全部"
    case .online: "在线"
    case .waiting: "等回复"
    case .error: "出错"
    }
  }

  var tint: Color {
    switch self {
    case .all: .accentColor
    case .online: AgentState.done.color
    case .waiting: AgentState.waiting.color
    case .error: AgentState.error.color
    }
  }
}

/// 工作区标题行右侧的常驻活跃胶囊摘要（按 error > waiting > online 优先级计算）
struct ProjectActivityBadge: Equatable {
  enum Kind: Equatable {
    case error
    case waiting
    case online(hasWorking: Bool, hasDone: Bool = false)
  }

  var kind: Kind
  var count: Int

  var text: String {
    switch kind {
    case .error: "\(count) 出错"
    case .waiting: "\(count) 等回复"
    case .online: "\(count) 在线"
    }
  }

  var color: Color {
    switch kind {
    case .error: AgentState.error.color
    case .waiting: AgentState.waiting.color
    case .online: AgentState.done.color
    }
  }

  var isPulsing: Bool {
    if case .online(let hasWorking, _) = kind {
      return hasWorking
    }
    return false
  }

  static func make(
    errorCount: Int,
    waitingCount: Int,
    workingCount: Int,
    doneCount: Int = 0,
    onlineCount: Int
  ) -> ProjectActivityBadge? {
    if errorCount > 0 {
      return ProjectActivityBadge(kind: .error, count: errorCount)
    }
    if waitingCount > 0 {
      return ProjectActivityBadge(kind: .waiting, count: waitingCount)
    }
    if onlineCount > 0 {
      return ProjectActivityBadge(
        kind: .online(hasWorking: workingCount > 0, hasDone: doneCount > 0),
        count: onlineCount
      )
    }
    return nil
  }

  /// 仅当完全没有在线会话（onlineCount == 0）时压淡退为背景；有 done / idle 在线会话不压淡
  static func isQuietWorkspace(onlineCount: Int) -> Bool {
    onlineCount <= 0
  }
}

extension CollabView {
  /// 按战时筛选条件过滤工作区列表：严格保持 projects 原有固定顺序，不重排。
  static func filterSidebarProjects(
    _ projects: [String],
    groups: [String: [AgentRow]],
    filter: SidebarActivityFilter
  ) -> [String] {
    guard filter != .all else { return projects }
    return projects.filter { project in
      guard let rows = groups[project] else { return false }
      return rows.contains { filter.matches($0.state) }
    }
  }

  /// 按战时筛选条件过滤非工作区其他会话
  static func filterMiscRows(
    _ rows: [AgentRow],
    filter: SidebarActivityFilter
  ) -> [AgentRow] {
    guard filter != .all else { return rows }
    return rows.filter { filter.matches($0.state) }
  }
}

/// 传给新建 AI CLI 弹窗的初始上下文
struct NewAgentContext: Identifiable {
  let id = UUID()
  var project: String?
  var path: String
  /// 预填的工具和角色（nil 时按弹窗默认：Claude · 大脑）
  var tool: String? = nil
  var role: AgentRole? = nil
}

// MARK: - 总览（紧凑列表 + 宽敞大详情）

struct SessionPages {
  enum Group: Hashable {
    case project(String)
    case special(String)
  }

  /// 分组会话分页结果：默认只显示在线会话，离线会话通过「加载更多」按页展开
  struct Slice {
    var visible: [AgentRow]
    var remaining: Int
  }

  static let pageSize = 5
  private var extra: [Group: Int] = [:]

  func limit(for group: Group, online: Int) -> Int {
    online + extra[group, default: 0]
  }

  mutating func loadMore(_ group: Group) {
    extra[group, default: 0] += Self.pageSize
  }

  /// 按当前分页上限切出可见会话与剩余数量（调用方已按 sidebarOrder 排好序：在线在前、离线在后）
  func slice(_ rows: [AgentRow], group: Group) -> Slice {
    let online = rows.filter { $0.state != .missing }.count
    let visible = Array(rows.prefix(limit(for: group, online: online)))
    return Slice(visible: visible, remaining: max(0, rows.count - visible.count))
  }
}

/// 挂在主窗口容器上的协作会话生命周期与确认弹窗（跨页也能响应右键关闭会话与群聊跳转）
struct CollabSessionLifecycleModifier: ViewModifier {
  @Environment(Collab.self) private var collab
  @Environment(Haiyin.self) private var desk
  @State private var configStore = ConfigStore.shared
  private var chats: ChatThreadsModel { ChatThreadsModel.shared }

  private var recentRows: [AgentRow] {
    if let p = collab.focusedProject {
      return collab.sortedRows.filter { $0.project == p }
    }
    return collab.sortedRows
  }

  /// 当前有会话行且属于已配置（若配置了工作区）、未被隐藏的工作区，用于持久化常驻左栏
  private var projectsToRemember: [String] {
    let active = Set(collab.rows.map(\.project).filter { !$0.isEmpty })
    let hidden = Set(configStore.config.hiddenProjects)
    let configured = Set(configStore.config.workspaces.map(\.name))
    return collab.projects.filter { p in
      active.contains(p) && !hidden.contains(p) && (configured.isEmpty || configured.contains(p))
    }
  }

  func body(content: Content) -> some View {
    content
      // 每 10 秒读一次本地额度文件（只读，不联网）
      .task { await LiveQuota.shared.loop() }
      .alert(
        collab.pendingSessionClose?.title ?? "关闭会话（关终端）",
        isPresented: Binding(
          get: { collab.pendingSessionClose != nil },
          set: { if !$0 { collab.pendingSessionClose = nil } }
        ),
        presenting: collab.pendingSessionClose
      ) { _ in
        Button("确认关闭", role: .destructive) { collab.confirmPendingSessionClose() }
        Button("取消", role: .cancel) {}
      } message: { pending in
        Text(pending.message)
      }
      .alert(
        "关闭会话失败",
        isPresented: Binding(
          get: { collab.closeSessionError != nil },
          set: { if !$0 { collab.closeSessionError = nil } }
        )
      ) {
        Button("好", role: .cancel) {}
      } message: {
        Text(collab.closeSessionError ?? "")
      }
      // 时间线「到 AI 讨论里看」：先选中项目群，定位消息交给群聊自己做
      .onChange(of: desk.pendingChatJump, initial: true) { _, _ in openPendingChat() }
      .onChange(of: chats.version) { _, _ in openPendingChat() }
      .onChange(of: collab.rows.map(\.id), initial: true) { _, ids in
        // 若聚焦的项目已无任何成员，自动退回全部项目
        if let fp = collab.focusedProject, !collab.projects.contains(fp) && !ids.isEmpty {
          collab.focusedProject = nil
        }
        if let sel = collab.selected, ids.contains(sel) { return }
        collab.selected = recentRows.first?.id
      }
      .onChange(of: projectsToRemember, initial: true) { _, names in
        guard !names.isEmpty else { return }
        configStore.rememberSidebarProjects(names)
      }
  }

  private func openPendingChat() {
    guard let req = desk.pendingChatJump, !chats.isLoading else { return }
    let target: ChatStore.ChatThread? = {
      if let mid = req.messageID, mid.hasPrefix("group|\(ChatStore.globalRoomName)|") {
        return chats.globalThread
      }
      if ChatStore.isGlobalRoomAlias(req.project) {
        return chats.globalThread
      }
      if ChatStore.isWechatflowRoom(req.project) {
        return chats.wechatflowThread
      }
      return chats.projectThread(req.project)
        ?? chats.threads.first(where: { $0.title == req.project })
        ?? chats.globalThread
    }()
    guard let target else {
      desk.pendingChatJump = nil
      return
    }
    desk.showingNewChat = false
    if desk.chatThread != target.id { desk.chatThread = target.id }
  }
}

/// 右侧悬浮大圆角主画布内的会话详情区（接入 NewChatCanvasView 与背景图原图展示）
struct CollabDetailCanvas: View {
  @Environment(Collab.self) private var collab
  @Environment(Haiyin.self) private var desk

  var body: some View {
    Group {
      if desk.showingAsks {
        PendingAsksView()
      } else if desk.showingNewChat {
        NewChatCanvasView(
          initialProject: desk.newChatProject,
          initialPath: desk.newChatPath,
          onOpenAdvanced: { project, path in
            desk.openNewSession(project: project, path: path)
          }
        )
      } else if desk.chatThread != nil {
        GroupChatView()
      } else if let r = collab.row {
        AgentDetail(row: r).id(r.id)
      } else {
        NewChatCanvasView(
          initialProject: desk.newChatProject,
          initialPath: desk.newChatPath,
          onOpenAdvanced: { project, path in
            desk.openNewSession(project: project, path: path)
          }
        )
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(DS.readingPane)
  }
}

/// 兼容既有引用的双栏封装（主窗口已直接使用 CollabSessionSidebar + CollabDetailCanvas）
struct CollabLiveView: View {
  var body: some View {
    HSplitView {
      CollabSessionSidebar()
        .background(DS.windowChrome)
        .frame(
          minWidth: ChatLayout.sidebarMinWidth,
          idealWidth: ChatLayout.sidebarIdealWidth,
          maxWidth: ChatLayout.sidebarMaxWidth
        )

      CollabDetailCanvas()
        .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
    }
    .modifier(CollabSessionLifecycleModifier())
  }
}

/// 嵌入全局单左栏的会话列表区：
/// - 知识工作模式（multiAgentCollab == false）：清爽极简「最近对话」单列列表（默认 8 条 + 再显示 5 项）
/// - 软件工程模式（multiAgentCollab == true）：等你拍板 + AI 群 + 工作区折叠分组会话 + 归档群
struct CollabSessionSidebar: View {
  @Environment(Collab.self) private var collab
  @Environment(Haiyin.self) private var desk
  @State private var configStore = ConfigStore.shared
  @State private var pages = SessionPages()
  /// 知识工作模式「最近对话」当前显示条数（默认 8 条，每次点「再显示 5 项」+5）
  @State private var knowledgeLimit = 8
  /// 顶部状态栏可点击「战时筛选」（局部状态，不持久化，默认看全部工作区）
  @State private var activityFilter: SidebarActivityFilter = .all
  /// 左栏底部「归档群 (N)」折叠开关（默认折叠）
  @State private var archivedChatsExpanded = false
  private var chats: ChatThreadsModel { ChatThreadsModel.shared }
  /// 右键「删除群…」后等确认的群
  @State private var pendingDelete: ChatStore.ChatThread?
  @State private var deleteError: String?

  private var multiCollab: Bool { configStore.config.multiAgentCollab }

  /// 左栏顶部「AI 群」：只列全局「AI 群」和独立「微信流」
  private var chatList: [ChatStore.ChatThread] {
    if let fp = collab.focusedProject {
      if ChatStore.isWechatflowRoom(fp) {
        return chats.wechatflowThread.map { [$0] } ?? []
      }
      return chats.globalThread.map { [$0] } ?? []
    }
    return chats.activeThreads
  }

  /// 左栏底部折叠的「归档群 (N)」：旧项目群、旧跨项目群、旧私聊
  private var archivedChatList: [ChatStore.ChatThread] {
    if let fp = collab.focusedProject {
      return chats.archivedThreads.filter { $0.project == fp }
    }
    return chats.archivedThreads
  }

  /// 已按 sidebarOrder 排好序的当前可见成员（Collab.sortedRows 在数据变化时只排一次，这里不重排）
  private var recentRows: [AgentRow] {
    if let p = collab.focusedProject {
      return collab.sortedRows.filter { $0.project == p }
    }
    return collab.sortedRows
  }

  /// 知识工作模式：按最近活动时间倒序排列的全部会话
  private var knowledgeRows: [AgentRow] {
    collab.sortedRows.sorted { a, b in
      if a.lastActivity != b.lastActivity {
        return a.lastActivity > b.lastActivity
      }
      return a.id < b.id
    }
  }

  /// 跨项目全局大脑（仅多 AI 协作模式且不归属任何具体工作区时才单列在顶部）
  private func globalBrains(in ordered: [AgentRow]) -> [AgentRow] {
    guard multiCollab else { return [] }
    return ordered.filter { $0.isBrain && $0.project.isEmpty }
  }

  /// 不在已配置工作区下且不是全局大脑的其他 iTerm 分屏
  private func otherSessions(in ordered: [AgentRow]) -> [AgentRow] {
    if multiCollab {
      return ordered.filter { !$0.isBrain && $0.conf == nil && $0.project.isEmpty }
    }
    return ordered.filter { $0.project.isEmpty }
  }

  var body: some View {
    Group {
      if multiCollab {
        engineeringSidebar
      } else {
        knowledgeSidebar
      }
    }
    .task { await previewSidebarHookLoop() }
    .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
      syncPreviewState()
    }
    .onAppear {
      syncPreviewState()
    }
    .onChange(of: desk.chatThread) { _, tid in
      guard let tid,
            let target = chats.threads.first(where: { $0.id == tid }),
            target.isArchived else { return }
      archivedChatsExpanded = true
    }
    .onChange(of: collab.sidebarFilterResetNonce) { _, _ in
      if activityFilter == .waiting || activityFilter == .error {
        activityFilter = .all
      }
    }
    .alert(
      "删除群「\(pendingDelete?.title ?? "")」？",
      isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
      presenting: pendingDelete
    ) { t in
      Button("移到回收站", role: .destructive) { trash(t) }
      Button("取消", role: .cancel) {}
    } message: { t in
      Text(chats.deleteMessage(t, onlineCount: chats.memberRows(of: t, in: collab.rows).filter { $0.state != .missing }.count))
    }
    .alert(
      "删除群失败",
      isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })
    ) {
      Button("好", role: .cancel) {}
    } message: {
      Text(deleteError ?? "")
    }
  }

  private static let isPreviewMode: Bool = {
    guard let env = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"] else { return false }
    return !env.isEmpty
  }()

  /// 截图预览专用：在设置 HAIYIN_PREVIEW_CMD_FILE 时同步折叠展开状态
  private func syncPreviewState() {
    guard Self.isPreviewMode else { return }
    let next = UserDefaults.standard.bool(forKey: "previewArchivedExpanded")
    if archivedChatsExpanded != next {
      archivedChatsExpanded = next
    }
  }

  /// 隔离截图自测专用：仅在设置了 HAIYIN_PREVIEW_CMD_FILE 时监听 s-filter=<all|online|waiting|error>，平时零开销
  private func previewSidebarHookLoop() async {
    guard let file = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"], !file.isEmpty else { return }
    var last = ""
    while !Task.isCancelled {
      try? await Task.sleep(for: .milliseconds(250))
      guard let raw = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
      let cmd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cmd.isEmpty, cmd != last else { continue }
      last = cmd
      for opt in cmd.split(separator: ":").map(String.init) where opt.hasPrefix("s-filter=") {
        let value = String(opt.dropFirst(9))
        if let parsed = SidebarActivityFilter(rawValue: value) {
          activityFilter = parsed
        }
      }
    }
  }

  // MARK: - 知识工作模式：极简最近对话列表

  private var knowledgeSidebar: some View {
    let all = knowledgeRows
    let visible = Array(all.prefix(knowledgeLimit))
    let remaining = max(0, all.count - visible.count)

    return ScrollView {
      VStack(alignment: .leading, spacing: 2) {
        HStack {
          Text("最近对话")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.tertiary)
          Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 2)
        .padding(.bottom, 4)

        if let e = collab.data.snapError {
          Banner(text: e)
            .padding(.horizontal, 4)
            .padding(.bottom, 4)
        }

        if collab.lastRefresh == nil && all.isEmpty {
          HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在读取会话…")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
        } else if visible.isEmpty {
          Text("点上方「新建对话」开始第一次聊天")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        } else {
          ForEach(visible) { row in
            KnowledgeSessionRow(row: row)
          }

          if remaining > 0 {
            Button {
              withAnimation(.easeInOut(duration: 0.16)) {
                knowledgeLimit += 5
              }
            } label: {
              HStack(spacing: 5) {
                Image(systemName: "chevron.down")
                  .font(.system(size: 9, weight: .semibold))
                Text(remaining >= 5 ? "再显示 5 项" : "再显示 \(remaining) 项")
                  .font(.caption)
                Spacer()
              }
              .foregroundStyle(.secondary)
              .padding(.horizontal, 10)
              .padding(.vertical, 7)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
    }
  }

  // MARK: - 软件工程模式：完整协作侧栏

  private var engineeringSidebar: some View {
    let orderedRows = recentRows
    let brains = globalBrains(in: orderedRows)
    let miscRows = otherSessions(in: orderedRows)

    return ScrollView {
      VStack(alignment: .leading, spacing: 6) {
        if collab.focusedProject != nil {
          HStack(spacing: 6) {
            Button {
              withAnimation(.easeInOut(duration: 0.16)) { collab.focusProject(nil) }
            } label: {
              HStack(spacing: 3) {
                Image(systemName: "chevron.left")
                  .font(.system(size: 10.5, weight: .semibold))
                Text("全部工作区")
                  .font(.caption.weight(.medium))
              }
              .foregroundStyle(Color.accentColor)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("返回全部工作区列表")
            Spacer()
          }
          .padding(.horizontal, 10)
          .padding(.top, 2)
        }

        if !chats.pendingAsks.isEmpty {
          Button {
            desk.pane = .collab
            desk.showingNewChat = false
            desk.chatThread = nil
            desk.showingAsks = true
          } label: {
            HStack(spacing: 8) {
              Image(systemName: "questionmark.bubble.fill")
                .font(.system(size: 13))
                .foregroundStyle(Color.accentColor)
              Text("等你拍板")
                .font(.system(size: 13, weight: .semibold))
              Spacer()
              Text("\(chats.pendingAsks.count)")
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.13), in: Capsule())
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
              (desk.pane == .collab && desk.showingAsks) ? Color.accentColor.opacity(0.11) : Color.clear,
              in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }

        if let e = collab.data.snapError { Banner(text: e) }

        if collab.lastRefresh == nil && collab.rows.isEmpty {
          HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在读取会话…")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .padding(.horizontal, 10)
          .padding(.top, 4)
        }

        if let fp = collab.focusedProject {
          // 单工作区聚焦视图：顶上是这个项目的群，下面是它的会话
          if showChatSection {
            chatGroupSection
            Rectangle().fill(DS.divider).frame(height: 1).padding(.horizontal, 10)
          }
          projectSection(fp, members: orderedRows, focused: true)
        } else {
          if !brains.isEmpty {
            flatGroup(title: "全局调度", subtitle: nil, icon: "brain.head.profile", iconColor: .orange, members: brains)
          }

          if showChatSection {
            if !brains.isEmpty {
              Rectangle().fill(DS.divider).frame(height: 1).padding(.horizontal, 10)
            }
            chatGroupSection
            Rectangle().fill(DS.divider).frame(height: 1).padding(.horizontal, 10)
          }

          let groups = Dictionary(grouping: orderedRows, by: \.project)
          let allProjects = CollabLiveView.projectOrder(
            CollabLiveView.sidebarVisibleProjects(
              active: collab.projects.filter { groups[$0] != nil },
              remembered: configStore.config.sidebarProjects,
              hidden: configStore.config.hiddenProjects
            ),
            manual: configStore.config.sidebarOrder,
            displayName: { configStore.config.projectLabel($0) }
          )
          let isFiltered = activityFilter != .all
          let projects = CollabView.filterSidebarProjects(allProjects, groups: groups, filter: activityFilter)
          workspaceSectionHeader(currentSidebar: Set(allProjects))
          if isFiltered && projects.isEmpty {
            VStack(spacing: 8) {
              Text("当前没有「\(activityFilter.title)」工作区")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
              Button {
                withAnimation(.easeInOut(duration: 0.16)) { activityFilter = .all }
              } label: {
                Text("返回全部工作区")
                  .font(.system(size: 11.5, weight: .medium))
                  .foregroundStyle(Color.accentColor)
                  .padding(.horizontal, 10)
                  .padding(.vertical, 5)
                  .background(Capsule().fill(Color.accentColor.opacity(0.1)))
                  .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 0.75))
              }
              .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .padding(.horizontal, 8)
          } else if allProjects.isEmpty {
            Button {
              addWorkspaceFolder()
            } label: {
              HStack(spacing: 6) {
                Image(systemName: "folder.badge.plus")
                  .font(.system(size: 12, weight: .medium))
                Text("添加工作区文件夹")
                  .font(.system(size: 12, weight: .medium))
              }
              .foregroundStyle(Color.accentColor)
              .frame(maxWidth: .infinity)
              .padding(.vertical, 9)
              .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .fill(Color.accentColor.opacity(0.08))
              )
              .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 0.75)
              )
              .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
          } else {
            VStack(alignment: .leading, spacing: 2) {
              ForEach(Array(projects.enumerated()), id: \.element) { idx, p in
                projectSection(
                  p,
                  members: groups[p] ?? [],
                  focused: false,
                  order: isFiltered ? [] : projects,
                  index: idx
                )
              }
            }
          }

          let filteredMiscRows = CollabView.filterMiscRows(miscRows, filter: activityFilter)
          if !filteredMiscRows.isEmpty {
            if !projects.isEmpty || !brains.isEmpty {
              Rectangle().fill(DS.divider).frame(height: 1).padding(.horizontal, 10)
            }
            flatGroup(title: "其他会话", subtitle: nil, icon: "terminal", iconColor: .secondary, members: filteredMiscRows)
          }

          if !archivedChatList.isEmpty {
            Rectangle().fill(DS.divider).frame(height: 1).padding(.horizontal, 10)
            archivedGroupSection
          }
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
    }
  }

  private func projectSection(
    _ project: String,
    members ms: [AgentRow],
    focused: Bool,
    order: [String] = [],
    index: Int = 0
  ) -> some View {
    let online = ms.filter { $0.state != .missing }
    let errored = online.filter { $0.state == .error }.count
    let working = online.filter { $0.state == .working }.count
    let waiting = online.filter { $0.state == .waiting }.count
    let done = online.filter { $0.state == .done }.count
    let activityBadge = ProjectActivityBadge.make(
      errorCount: errored,
      waitingCount: waiting,
      workingCount: working,
      doneCount: done,
      onlineCount: online.count
    )
    let isQuiet = ProjectActivityBadge.isQuietWorkspace(onlineCount: online.count)
    let countText = working > 0 ? "\(working)/\(ms.count)" : "\(ms.count)"
    let dir = collab.projectDirectory(for: project)
    let collapsed = !focused && collab.collapsedProjects.contains(project)
    let canMoveUp = !focused && index > 0 && index < order.count
    let canMoveDown = !focused && index >= 0 && index + 1 < order.count
    let hasCustomOrder = !configStore.config.sidebarOrder.isEmpty
    return VStack(alignment: .leading, spacing: 2) {
      ProjectHeaderRow(
        project: project,
        fullDir: dir,
        pathText: Paths.pretty(dir),
        countText: countText,
        offlineCount: ms.filter { $0.state == .missing && $0.conf != nil }.count,
        hasWorking: working > 0,
        activityBadge: activityBadge,
        isQuiet: isQuiet,
        hasDoneDot: activityBadge == nil && done > 0,
        collapsed: collapsed,
        focused: focused,
        canMoveUp: canMoveUp,
        canMoveDown: canMoveDown,
        hasCustomOrder: hasCustomOrder,
        onToggleCollapse: {
          withAnimation(.easeInOut(duration: 0.16)) { collab.toggleCollapse(project) }
        },
        onFocus: {
          withAnimation(.easeInOut(duration: 0.16)) { collab.focusProject(project) }
        },
        onCleanOffline: {
          collab.removeOfflineMembers(in: project)
        },
        onMoveUp: {
          guard index > 0, index < order.count else { return }
          var next = order
          next.swapAt(index - 1, index)
          configStore.setSidebarOrder(next)
        },
        onMoveDown: {
          guard index >= 0, index + 1 < order.count else { return }
          var next = order
          next.swapAt(index, index + 1)
          configStore.setSidebarOrder(next)
        },
        onHide: {
          configStore.hideProject(project)
        },
        onResetOrder: {
          configStore.setSidebarOrder([])
        }
      )

      if !collapsed {
        Group {
          if ms.isEmpty {
            Text("这个工作区还没有打开的会话")
              .font(.caption)
              .foregroundStyle(.tertiary)
              .padding(.horizontal, 14)
              .padding(.vertical, 10)
          } else {
            sessionRows(ms, group: .project(project))
          }
        }
        .padding(.bottom, 4)
      }
    }
  }

  private func flatGroup(title: String, subtitle: String?, icon: String, iconColor: Color, members ms: [AgentRow]) -> some View {
    return VStack(alignment: .leading, spacing: 2) {
      HStack(alignment: .center, spacing: 8) {
        Image(systemName: icon)
          .font(.system(size: 13.5, weight: .medium))
          .foregroundStyle(iconColor)
          .frame(width: 22, height: 22, alignment: .center)
        VStack(alignment: .leading, spacing: 1) {
          Text(title)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.primary)
          if let subtitle {
            Text(subtitle).font(.system(size: 10)).foregroundStyle(.tertiary)
          }
        }
        Spacer()
        Text("\(ms.count)")
          .font(.system(size: 11).monospacedDigit())
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 4)

      sessionRows(ms, group: .special(title))
    }
  }

  @ViewBuilder
  private func sessionRows(_ rows: [AgentRow], group: SessionPages.Group) -> some View {
    let slice = pages.slice(rows, group: group)
    ForEach(slice.visible) {
      AgentListRow(row: $0)
        .padding(.leading, ChatLayout.sidebarRowIndent)
    }
    if slice.remaining > 0 {
      Button {
        pages.loadMore(group)
      } label: {
        HStack(spacing: 5) {
          Image(systemName: "chevron.down").font(.caption2)
          Text("加载更多（剩余 \(slice.remaining) 条）").font(.caption)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .padding(.leading, ChatLayout.sidebarRowIndent)
    }
  }

  /// 左栏两段（群聊 / 工作区）的标题：同一种灰色小字，平级（12-14 站长定，不带数字）
  private func sectionLabel(_ title: String) -> some View {
    Text(title)
      .font(.system(size: 11, weight: .medium))
      .foregroundStyle(.tertiary)
      .padding(.horizontal, 10)
      .padding(.top, 4)
      .padding(.bottom, 1)
  }

  /// 左栏「工作区」标题行：右侧直接提供 + 入口（选新文件夹，或把已配置但暂未显示的工作区放回左栏）；
  /// 战时筛选激活时显示「仅看在线/等回复/出错 · 显示全部」轻提示。
  @ViewBuilder
  private func workspaceSectionHeader(currentSidebar: Set<String>) -> some View {
    let availableExisting = configStore.config.workspaces.filter { !currentSidebar.contains($0.name) }
    HStack(spacing: 5) {
      Text("工作区")
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.tertiary)
        .fixedSize()
      if activityFilter != .all {
        Text("仅看\(activityFilter.title)")
          .font(.system(size: 10.5, weight: .medium))
          .foregroundStyle(activityFilter.tint)
          .lineLimit(1)
        Text("·")
          .font(.system(size: 10.5))
          .foregroundStyle(.tertiary)
        Button {
          withAnimation(.easeInOut(duration: 0.16)) { activityFilter = .all }
        } label: {
          Text("显示全部")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(Color.accentColor)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("还原显示全部工作区")
      }
      Spacer(minLength: 4)
      if availableExisting.isEmpty {
        Button {
          addWorkspaceFolder()
        } label: {
          Image(systemName: "plus")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("添加工作区文件夹")
      } else {
        Menu {
          Button {
            addWorkspaceFolder()
          } label: {
            Label("选择新文件夹…", systemImage: "folder.badge.plus")
          }
          Divider()
          Section("已配置的工作区") {
            ForEach(availableExisting) { ws in
              Button {
                configStore.addWorkspace(ws, showInSidebar: true)
                collab.collapsedProjects.remove(ws.name)
                desk.reload()
              } label: {
                Label(configStore.config.projectLabel(ws.name), systemImage: ws.icon ?? "folder.fill")
              }
            }
          }
        } label: {
          Image(systemName: "plus")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("添加工作区")
      }
    }
    .padding(.leading, 10)
    .padding(.trailing, 6)
    .padding(.top, 4)
    .padding(.bottom, 1)
  }

  private func addWorkspaceFolder() {
    guard let chosen = chooseFiles(directories: true, files: false, multiple: true) else { return }
    let palette = ["blue", "teal", "indigo", "orange", "purple", "green", "pink"]
    for dir in chosen {
      let pretty = Paths.pretty(dir)
      let name = URL(fileURLWithPath: dir).lastPathComponent
      let color = palette[ConfigStore.shared.config.workspaces.count % palette.count]
      let item = HaiyinProject(
        name: name,
        path: pretty,
        note: nil,
        icon: FileManager.default.fileExists(atPath: dir + "/.git") ? "chevron.left.forwardslash.chevron.right" : "folder.fill",
        color: color,
        pinned: false
      )
      ConfigStore.shared.addWorkspace(item, showInSidebar: true)
      collab.collapsedProjects.remove(name)
    }
    desk.reload()
  }

  // MARK: - 群聊（T102：全局「AI 群」+ 独立「微信流」，旧群折叠到底部「归档群 (N)」）

  private var chatGroupSection: some View {
    VStack(alignment: .leading, spacing: 2) {
      sectionLabel("AI 群")
      if chatList.isEmpty {
        if !chats.isLoading {
          Text("AI 第一次用 haiyin say 发言后，「AI 群」会自动出现在这里")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
      } else {
        ForEach(chatList) { t in
          let title: String? = t.isGlobal ? ChatStore.globalRoomTitle : (t.isWechatflow ? "微信流" : nil)
          threadRow(t, title: title)
        }
      }
    }
  }

  private var archivedGroupSection: some View {
    VStack(alignment: .leading, spacing: 2) {
      foldDisclosureButton(
        title: "归档群 (\(archivedChatList.count))",
        expanded: archivedChatsExpanded,
        helpText: archivedChatsExpanded ? "收起只读归档的旧群聊" : "展开查看 \(archivedChatList.count) 个只读归档旧群"
      ) {
        withAnimation(.easeInOut(duration: 0.16)) {
          archivedChatsExpanded.toggle()
        }
      }
      if archivedChatsExpanded {
        ForEach(archivedChatList) { threadRow($0, archived: true) }
      }
    }
  }

  private func foldDisclosureButton(
    title: String,
    expanded: Bool,
    helpText: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 5) {
        Image(systemName: expanded ? "chevron.down" : "chevron.right")
          .font(.system(size: 8.5, weight: .semibold))
          .foregroundStyle(.tertiary)
          .frame(width: 10)
        Text(title)
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(.secondary)
        Spacer(minLength: 4)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background(
        RoundedRectangle(cornerRadius: 6, style: .continuous)
          .fill(expanded ? DS.subtleFill : Color.clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(helpText)
  }

  /// 「AI 群」段是否显示：有活跃群就显示；开了多 AI 协作时即使还没建也显示（空着给提示），免得换机后以为功能没了
  private var showChatSection: Bool {
    !chatList.isEmpty || configStore.config.multiAgentCollab
  }

  private func threadRow(_ t: ChatStore.ChatThread, title: String? = nil, archived: Bool = false) -> some View {
    let showing = desk.pane == .collab && !desk.showingNewChat && !desk.showingAsks && desk.chatThread == t.id
    let flags = archived ? (hasError: false, hasWaiting: false) : chats.threadAlertFlags(of: t, in: collab)
    return ThreadListRow(
      thread: t,
      preview: chats.previews[t.id] ?? "暂无发言",
      visual: MemberVisual.forThread(t),
      selected: showing,
      unread: showing ? 0 : (archived ? 0 : (chats.unread[t.id] ?? 0)),
      hasError: flags.hasError,
      hasWaiting: flags.hasWaiting,
      titleOverride: title,
      archived: archived,
      iconSize: 26
    ) {
      desk.pane = .collab
      desk.showingNewChat = false
      desk.showingAsks = false
      desk.chatThread = t.id
    }
    .contextMenu {
      Button("导出为 Markdown", systemImage: "square.and.arrow.up") {
        desk.pane = .collab
        desk.showingNewChat = false
        desk.chatThread = t.id
        chats.export(t)
      }
      .disabled(chats.exporting)
      Divider()
      Button("删除群…", role: .destructive) { pendingDelete = t }
    }
  }

  private func trash(_ t: ChatStore.ChatThread) {
    Task {
      if desk.chatThread == t.id { desk.chatThread = nil }
      if let err = await chats.trash(t) { deleteError = err.localizedDescription }
    }
  }
}

/// 知识工作模式下的极简最近对话行（只显状态点 + 标题 + 相对时间）
private struct KnowledgeSessionRow: View {
  @Environment(Collab.self) private var collab
  @Environment(Haiyin.self) private var desk
  var row: AgentRow
  @State private var hover = false
  @State private var closeHover = false

  private var selected: Bool {
    desk.pane == .collab
      && !desk.showingNewChat
      && !desk.showingAsks
      && desk.chatThread == nil
      && collab.selected == row.id
  }

  private var isOffline: Bool { row.state == .missing }

  private var relativeTimeText: String? {
    guard row.lastActivity != .distantPast else { return nil }
    let elapsed = Date().timeIntervalSince(row.lastActivity)
    if elapsed < 60 { return "刚刚" }
    if elapsed < 3600 { return "\(Int(elapsed / 60))分前" }
    return ChatTime.short(row.lastActivity)
  }

  var body: some View {
    Button {
      desk.pane = .collab
      desk.showingNewChat = false
      desk.chatThread = nil
      desk.showingAsks = false
      collab.selected = row.id
      collab.sessionMemberCard = false
    } label: {
      HStack(spacing: 8) {
        statusIndicator
          .frame(width: 12, height: 12)

        Text(row.title)
          .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
          .foregroundStyle(isOffline ? .secondary : .primary)
          .lineLimit(1)
          .truncationMode(.tail)

        Spacer(minLength: 6)

        if collab.isClosingSession(row) {
          ProgressView()
            .controlSize(.mini)
            .scaleEffect(0.72)
            .frame(width: 16, height: 16)
        } else if hover && SessionClosePolicy.canClose(row) {
          Button {
            collab.requestCloseOnlineSession(row)
          } label: {
            Image(systemName: "xmark")
              .font(.system(size: 8.5, weight: .bold))
              .foregroundStyle(closeHover ? .primary : .secondary)
              .frame(width: 18, height: 18)
              .background(Circle().fill(closeHover ? DS.hoverFill : Color.clear))
              .contentShape(Circle())
          }
          .buttonStyle(.plain)
          .onHover { closeHover = $0 }
          .help(row.isHostedPty ? "关闭会话（结束后台）" : "关闭会话（关终端）")
        } else if let timeText = relativeTimeText {
          Text(timeText)
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.tertiary)
            .fixedSize()
        }
      }
      .padding(.horizontal, 10)
      .frame(height: 30)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(selected ? DS.selectedFill : (hover ? DS.hoverFill : Color.clear))
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { on in
      hover = on
      if !on { closeHover = false }
    }
    .contextMenu {
      if row.session != nil {
        Button {
          Task { _ = await collab.resumeHostedSession(row) }
        } label: { Label("恢复会话", systemImage: "arrow.counterclockwise") }
      }
      if !row.path.isEmpty {
        Button { Terminal.open(row.path) } label: { Label("在访达打开目录", systemImage: "folder") }
      }
      if SessionClosePolicy.canClose(row) {
        Divider()
        Button(role: .destructive) {
          collab.requestCloseOnlineSession(row)
        } label: {
          Label(row.isHostedPty ? "关闭会话（结束后台）" : "关闭会话（关终端）", systemImage: "xmark.circle")
        }
        .disabled(collab.isClosingSession(row))
      } else if row.canRemoveFromList {
        Divider()
        Button(role: .destructive) { collab.removeOffline(row) } label: {
          Label("从列表移除", systemImage: "trash")
        }
      }
    }
  }

  @ViewBuilder
  private var statusIndicator: some View {
    switch row.state {
    case .error:
      PulsingStatusDot(color: AgentState.error.color, pulsing: false, size: 6)
    case .working:
      PulsingStatusDot(color: AgentState.working.color, pulsing: true, size: 6)
    case .waiting:
      PulsingStatusDot(color: AgentState.waiting.color, pulsing: true, size: 6)
    case .done:
      PulsingStatusDot(color: AgentState.done.color, pulsing: false, size: 6)
    case .idle, .unknown:
      Circle()
        .fill(Color.secondary.opacity(0.45))
        .frame(width: 5.5, height: 5.5)
    case .missing:
      Circle()
        .fill(Color.secondary.opacity(0.2))
        .frame(width: 5, height: 5)
    }
  }
}

/// 轻量脉冲状态点：仅在 pulsing == true（working / waiting / 活跃胶囊）时启用柔和呼吸光晕动画；
/// 视图消失或状态退出活跃态时立刻停动画，避免后台空转拉高 CPU。
private struct PulsingStatusDot: View {
  var color: Color
  var pulsing: Bool
  var size: CGFloat = 7
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var expanding = false

  var body: some View {
    ZStack {
      if pulsing {
        // 常驻柔和内光晕，保证任意瞬间（含减弱动态或静态画面）都与静止圆点区分清晰
        Circle()
          .fill(color.opacity(0.28))
          .frame(width: size + 5.5, height: size + 5.5)
        if !reduceMotion {
          Circle()
            .fill(color.opacity(expanding ? 0.0 : 0.45))
            .frame(width: size, height: size)
            .scaleEffect(expanding ? 2.3 : 1.0)
        }
      }
      Circle()
        .fill(color)
        .frame(width: size, height: size)
    }
    .frame(width: size + 6, height: size + 6)
    .onAppear {
      syncAnimation(pulsing && !reduceMotion)
    }
    .onChange(of: pulsing) { _, next in
      syncAnimation(next && !reduceMotion)
    }
    .onChange(of: reduceMotion) { _, reduced in
      syncAnimation(pulsing && !reduced)
    }
    .onDisappear {
      stopAnimation()
    }
  }

  private func syncAnimation(_ active: Bool) {
    if active {
      stopAnimation()
      withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) {
        expanding = true
      }
    } else {
      stopAnimation()
    }
  }

  private func stopAnimation() {
    var tx = Transaction()
    tx.disablesAnimations = true
    withTransaction(tx) {
      expanding = false
    }
  }
}

/// 工作区分组头：点击展开/收起；点右侧 + 居中弹出「新建 AI 会话」面板（选 AI+账号 → 设角色 → 回车即开）
private struct ProjectHeaderRow: View {
  @Environment(Collab.self) private var collab
  @Environment(Haiyin.self) private var desk
  var project: String
  var fullDir: String
  var pathText: String
  var countText: String
  var offlineCount: Int
  var hasWorking: Bool
  var activityBadge: ProjectActivityBadge?
  var isQuiet: Bool
  var hasDoneDot: Bool
  var collapsed: Bool
  var focused: Bool
  var canMoveUp: Bool = false
  var canMoveDown: Bool = false
  var hasCustomOrder: Bool = false
  var onToggleCollapse: () -> Void
  var onFocus: () -> Void
  var onCleanOffline: () -> Void
  var onMoveUp: () -> Void = {}
  var onMoveDown: () -> Void = {}
  var onHide: () -> Void = {}
  var onResetOrder: () -> Void = {}
  @State private var hover = false
  @State private var editingNote = false
  @State private var noteDraft = ""

  /// 静止工作区非 hover 时压淡退为背景，hover 时恢复亮度
  private var dimmed: Bool { isQuiet && !hover && !focused }

  /// 已配置工作区在 config.workspaces 里的下标（未配置的分组不能写描述）
  private var workspaceIndex: Int? {
    ConfigStore.shared.config.workspaces.firstIndex(where: { $0.name == project })
  }

  /// 工作区描述（如名字的《楞严经》出处），存在 config.json 的 note 字段
  private var note: String? {
    guard let idx = workspaceIndex else { return nil }
    let n = ConfigStore.shared.config.workspaces[idx].note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return n.isEmpty ? nil : n
  }

  /// 左栏行内展示的单行描述（取第一行）
  private var inlineNote: String? {
    guard let n = note else { return nil }
    let first = n.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
    return first.isEmpty ? nil : first
  }

  private func saveNote() {
    guard let idx = workspaceIndex else { return }
    ConfigStore.shared.setWorkspaceNote(path: ConfigStore.shared.config.workspaces[idx].path, noteDraft)
    desk.reload()
  }

  /// 和群聊里同一个项目用同一个图标、同一个颜色
  private var visual: MemberVisual {
    if let ws = ConfigStore.shared.config.workspaces.first(where: { $0.name == project }) {
      return MemberVisual(symbol: ws.icon ?? "folder.fill", tint: Color.named(ws.color ?? "indigo"))
    }
    return MemberVisual(symbol: "folder.fill", tint: .indigo)
  }

  var body: some View {
    HStack(alignment: .center, spacing: 0) {
      // 点击左侧箭头 + 文件夹 + 项目名 + 路径：默认收起 / 展开
      Button {
        if !focused { onToggleCollapse() }
      } label: {
        HStack(alignment: .center, spacing: 0) {
          // 12-14 站长定：图标和颜色跟群聊里同一个项目一致；活跃工作区加粗，无在线会话的静止工作区压淡退为背景
          HStack(spacing: 3) {
            Image(systemName: collapsed ? "chevron.right" : "chevron.down")
              .font(.system(size: 8, weight: .bold))
              .foregroundStyle(.tertiary)
              .frame(width: 12, height: 24)
              .opacity(focused ? 0 : (dimmed ? 0.55 : 1))
            Image(systemName: visual.symbol)
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(visual.tint)
              .frame(width: 18, height: 24)
              .opacity(dimmed ? 0.55 : 1)
          }
          .padding(.leading, 2)

          HStack(alignment: .center, spacing: 5) {
            Text(ProjectLabel.text(project))
              .font(.system(size: 12.5, weight: activityBadge != nil ? .semibold : .medium))
              .foregroundStyle(dimmed ? .secondary : .primary)
              .lineLimit(1)
              .truncationMode(.tail)
              .layoutPriority(1)
            if hasDoneDot && activityBadge == nil {
              Circle()
                .fill(AgentState.done.color)
                .frame(width: 5, height: 5)
            }
            if let desc = inlineNote {
              Text(desc)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .opacity(dimmed ? 0.72 : 1)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 2)
            }
            Spacer(minLength: 4)
          }
          .padding(.leading, 5)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(focused)
      .help(note ?? (focused ? pathText : (collapsed ? "展开 \(project)" : "收起 \(project)")))

      // 右侧：非 hover 时展示常驻紧凑活跃胶囊；hover 时切换为进入/计数/+ 按钮，互不挤压
      HStack(spacing: 4) {
        if !hover, let badge = activityBadge {
          HStack(spacing: 3.5) {
            if badge.isPulsing {
              PulsingStatusDot(color: badge.color, pulsing: true, size: 5)
            } else {
              Circle()
                .fill(badge.color)
                .frame(width: 5, height: 5)
            }
            Text(badge.text)
              .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
              .foregroundStyle(badge.color)
          }
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Capsule().fill(badge.color.opacity(0.13)))
          .overlay(Capsule().strokeBorder(badge.color.opacity(0.24), lineWidth: 0.6))
          .fixedSize()
        }

        if !focused && hover {
          Button(action: onFocus) {
            Image(systemName: "arrow.right.circle")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(.secondary)
              .frame(width: 20, height: 20)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .instantTooltip("只看 \(project) 的会话", placement: .bottomTrailing)
        }

        if hover {
          Text(countText)
            .font(.system(size: 11, weight: hasWorking ? .semibold : .regular).monospacedDigit())
            .foregroundStyle(hasWorking ? AgentState.working.color : Color.secondary)
            .help(hasWorking ? "工作中 / 会话总数" : "会话总数")
        }

        if hover {
          Button {
            desk.openNewSession(project: project, path: fullDir)
          } label: {
            Image(systemName: "plus")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(.secondary)
              .frame(width: 22, height: 22)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .instantTooltip("在 \(project) 新开 AI 会话", placement: .bottomTrailing)
        }
      }
      .frame(height: 24)
      .padding(.trailing, 8)
    }
    .padding(.vertical, 3)
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(!focused && hover ? DS.hoverFill : Color.clear)
    )
    .onHover { hover = $0 }
    .popover(isPresented: $editingNote, arrowEdge: .trailing) {
      WorkspaceNoteEditor(
        title: ProjectLabel.text(project),
        draft: $noteDraft,
        onSave: { saveNote(); editingNote = false },
        onCancel: { editingNote = false }
      )
    }
    .contextMenu {
      if workspaceIndex != nil {
        Button {
          noteDraft = note ?? ""
          editingNote = true
        } label: { Label(note == nil ? "添加描述…" : "编辑描述…", systemImage: "text.quote") }
        Divider()
      }
      if !focused {
        Button { onToggleCollapse() } label: { Label(collapsed ? "展开会话" : "收起会话", systemImage: collapsed ? "chevron.down" : "chevron.right") }
        Button { onFocus() } label: { Label("进入 \(project)（只看此项目）", systemImage: "arrow.right.circle") }
        Divider()
        Button { onMoveUp() } label: { Label("上移", systemImage: "arrow.up") }
          .disabled(!canMoveUp)
        Button { onMoveDown() } label: { Label("下移", systemImage: "arrow.down") }
          .disabled(!canMoveDown)
        if hasCustomOrder {
          Button { onResetOrder() } label: { Label("恢复字母顺序", systemImage: "textformat.abc") }
        }
        Divider()
        Button { onHide() } label: { Label("在左栏隐藏", systemImage: "eye.slash") }
        Divider()
      }
      Button { Terminal.open(Paths.expand(pathText)) } label: { Label("在访达打开目录", systemImage: "folder") }
      if offlineCount > 0 {
        Divider()
        Button(role: .destructive) { onCleanOffline() } label: {
          Label("清理离线会话（\(offlineCount) 个）", systemImage: "trash")
        }
      }
    }
  }
}

/// 左侧列表中的单个紧凑成员条目（支持右键切换身份）
private struct AgentListRow: View {
  @Environment(Collab.self) private var collab
  @Environment(Haiyin.self) private var desk
  var row: AgentRow
  @State private var configStore = ConfigStore.shared
  @State private var hover = false
  @State private var closeHover = false
  @AppStorage("sessionInspectorVisible") private var inspectorOpen = true

  private var multiCollab: Bool { configStore.config.multiAgentCollab }

  private var selected: Bool {
    desk.pane == .collab
      && !desk.showingNewChat
      && !desk.showingAsks
      && desk.chatThread == nil
      && collab.selected == row.id
  }
  private var cardOpen: Bool { selected && collab.sessionMemberCard && inspectorOpen }

  /// 右栏换成这个人的成员信息卡（T28）；已经开着就收回会话概览
  private func toggleCard() {
    withAnimation(.easeOut(duration: 0.16)) {
      if cardOpen {
        collab.sessionMemberCard = false
      } else {
        desk.pane = .collab
        desk.showingNewChat = false
        desk.showingAsks = false
        desk.chatThread = nil
        collab.selected = row.id
        collab.sessionMemberCard = true
        inspectorOpen = true
      }
    }
  }

  /// 副本会话的悬停路径说明：副本目录与任务/分支标签
  private var worktreeHelp: String? {
    guard let wt = row.worktree else { return nil }
    let pretty = Paths.pretty(wt.worktreeRoot)
    return wt.label.isEmpty ? pretty : "\(pretty)（\(wt.label)）"
  }

  /// 当前步骤 / 简短描述（用于悬停说明）
  private var inlineDesc: String? {
    if let active = row.session?.steps?.activeStepTitle, !active.isEmpty {
      return active
    }
    if multiCollab, let t = row.task {
      return collab.taskTitle(t, project: row.project)
    }
    if row.unrecognized {
      return row.unrecognizedHint
    }
    if let l = row.lastLine, !l.isEmpty, row.state != .missing {
      return l
    }
    if let p = row.session?.prompt, row.session?.clearedAt == nil, !p.isEmpty {
      return p
    }
    return nil
  }

  /// 指标或路径回退信息（挪进悬停说明）
  private var secondLine: (isMetrics: Bool, text: String)? {
    if let st = row.session?.stats {
      var parts: [String] = []
      if let d = st.duration(working: row.state == .working) {
        parts.append(SessionStats.formatDuration(d))
      }
      if st.contextTokens > 0 {
        parts.append("上下文 " + SessionStats.formatTokens(st.contextTokens))
      }
      if st.totalTokens > 0 {
        parts.append("共 " + SessionStats.formatTokens(st.totalTokens))
      }
      if !parts.isEmpty {
        return (true, parts.joined(separator: " · "))
      }
    }
    var meta: [String] = []
    if let p = row.pane { meta.append("分屏 \(p.coordinate)") }
    if multiCollab, let port = row.conf?.port { meta.append(":" + String(port)) }
    let fallback = meta.isEmpty ? Paths.pretty(row.path) : meta.joined(separator: " · ")
    return fallback.isEmpty ? nil : (false, fallback)
  }

  /// 悬停说明：第一行「任务号 · 副本路径 · 5h 额度 · 最后活动时间」，附带出错/摘要/指标/步骤
  private func rowHelp(profile: Clix.Profile?) -> String {
    var head: [String] = []
    if multiCollab, let t = row.task, !t.isEmpty {
      head.append(t)
    }
    if let wt = worktreeHelp {
      head.append(wt)
    } else if !row.path.isEmpty {
      head.append(Paths.pretty(row.path))
    }
    if ConfigStore.shared.config.showUsageInSidebar,
       let quota = LiveQuota.shared.info(for: row, profile: profile),
       let label = quota.label {
      head.append(label)
    }
    if row.lastActivity != .distantPast {
      head.append(ChatTime.long(row.lastActivity))
    }

    var lines: [String] = []
    if !head.isEmpty {
      lines.append(head.joined(separator: " · "))
    }
    if row.state == .error, let ed = row.errorDetail, !ed.isEmpty {
      lines.append("出错：\(ed)")
    } else if let desc = inlineDesc, !desc.isEmpty {
      lines.append(desc)
    }
    if let second = secondLine,
       !lines.contains(where: { $0.contains(second.text) }) {
      lines.append(second.text)
    }
    if let plan = row.session?.steps, plan.totalCount > 0, !(row.state == .missing && plan.isAllCompleted) {
      lines.append("步骤 \(plan.summaryText)")
    }
    return lines.isEmpty ? row.title : lines.joined(separator: "\n")
  }

  private var isActiveHighlight: Bool {
    row.state == .working || row.state == .waiting
  }

  private var rowBackgroundFill: Color {
    if selected { return DS.selectedFill }
    if isActiveHighlight {
      return row.state.color.opacity(hover ? 0.11 : 0.06)
    }
    return hover ? DS.hoverFill : Color.clear
  }

  var body: some View {
    let profile = collab.accountProfile(for: row)
    let visual = MemberVisual.forAgentRow(row, multiCollab: multiCollab)
    let collabRole = MemberVisual.collabRole(for: row, multiCollab: multiCollab)
    let isOffline = row.state == .missing
    Button {
      // 第一次点选中这个会话；再点一次已选中的行，右栏在会话概览和成员信息卡之间切换（T28）
      if selected {
        toggleCard()
      } else {
        desk.pane = .collab
        desk.showingNewChat = false
        desk.showingAsks = false
        desk.chatThread = nil
        collab.selected = row.id
      }
    } label: {
      HStack(alignment: .center, spacing: 7) {
        Button(action: toggleCard) {
          MemberAvatar(visual: visual, size: 20)
        }
        .buttonStyle(MemberTapStyle(active: cardOpen, cornerRadius: 7))
        .help(cardOpen ? "收起成员信息卡" : "看 \(row.title) 的成员信息卡")

        Text(row.title)
          .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
          .foregroundStyle(isOffline ? .secondary : .primary)
          .lineLimit(1)
          .truncationMode(.tail)
          .layoutPriority(2)

        if collabRole == .brain, let label = MemberVisual.roleLabel(collabRole) {
          RoleTag(label: label, tint: visual.tint)
            .fixedSize()
            .layoutPriority(2)
        }

        Spacer(minLength: 4)

        trailingStatusOrClose
          .layoutPriority(2)
      }
      .padding(.horizontal, 8)
      .frame(height: 29)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(rowBackgroundFill)
      )
      .overlay(alignment: .leading) {
        if isActiveHighlight && !selected {
          Capsule()
            .fill(row.state.color.opacity(0.85))
            .frame(width: 2, height: 16)
            .padding(.leading, 2)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(rowHelp(profile: profile))
    .onHover { on in
      hover = on
      if !on { closeHover = false }
    }
    .contextMenu {
      Button(action: toggleCard) {
        Label(cardOpen ? "收起成员信息卡" : "看成员信息卡", systemImage: "person.text.rectangle")
      }
      Divider()
      if multiCollab {
        let roleOptions = PresetStore.shared.selectableRoles(forProject: row.project.isEmpty ? nil : row.project)
        let currentRole = MemberVisual.collabRole(for: row, multiCollab: true)
        ForEach(roleOptions) { item in
          let targetRole = CollabRole(item.id)
          Button { collab.setRole(row, to: targetRole) } label: {
            Label(
              currentRole == targetRole ? "✓ 当前：\(item.name)" : "设为\(item.name)",
              systemImage: item.roleIcon
            )
          }
        }
        Button { collab.setRole(row, to: .none) } label: {
          Label(currentRole == .none ? "✓ 当前：普通" : "设为普通（无角色）", systemImage: "person")
        }
        Divider()
      }
      if let sid = row.paneSessionId {
        if row.isHostedPty {
          Button {
            Task { _ = await collab.handoffToExternalTerminal(row) }
          } label: { Label("在终端打开", systemImage: "terminal") }
        } else {
          Button { Terminal.focus(session: sid) } label: { Label("去 iTerm 分屏", systemImage: "arrow.up.forward.app") }
        }
      }
      if row.isCodexWorker, !row.path.isEmpty {
        Button {
          collab.launchCLI(
            tool: "codex",
            role: .worker,
            path: row.path,
            project: row.project.isEmpty ? nil : row.project,
            account: collab.launchAccount(for: row)
          )
        } label: { Label("新开会话（不 resume · YOLO）", systemImage: "plus.rectangle.on.rectangle") }
      } else if row.session != nil {
        Button {
          Task { _ = await collab.resumeHostedSession(row) }
        } label: { Label("恢复会话", systemImage: "arrow.counterclockwise") }
      }
      if !row.path.isEmpty {
        Button { Terminal.open(row.path) } label: { Label("在访达打开目录", systemImage: "folder") }
      }
      if SessionClosePolicy.canClose(row) {
        Divider()
        Button(role: .destructive) {
          collab.requestCloseOnlineSession(row)
        } label: {
          Label(row.isHostedPty ? "关闭会话（结束后台）" : "关闭会话（关终端）", systemImage: "xmark.circle")
        }
        .disabled(collab.isClosingSession(row))
      } else if row.canRemoveFromList {
        Divider()
        Button(role: .destructive) { collab.removeOffline(row) } label: {
          Label("从列表移除", systemImage: "trash")
        }
      }
    }
  }

  /// 右侧状态区：关闭中显示迷你转圈；在线行悬停切换为快捷关闭 × 按钮；其余显示状态圆点
  @ViewBuilder
  private var trailingStatusOrClose: some View {
    if collab.isClosingSession(row) {
      ProgressView()
        .controlSize(.mini)
        .scaleEffect(0.75)
        .frame(width: 18, height: 18)
        .help("正在关闭会话…")
    } else if hover && SessionClosePolicy.canClose(row) {
      Button {
        collab.requestCloseOnlineSession(row)
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 8.5, weight: .bold))
          .foregroundStyle(closeHover ? .primary : .secondary)
          .frame(width: 18, height: 18)
          .background(
            Circle()
              .fill(closeHover ? DS.hoverFill : Color.clear)
          )
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .onHover { closeHover = $0 }
      .help(row.isHostedPty ? "关闭会话（结束后台）" : "关闭会话（关终端）")
    } else if row.state != .missing {
      statusDot
        .frame(width: 18, height: 18)
    }
  }

  /// 右侧状态圆点：working / waiting 使用轻量脉冲光晕点，其余在线状态为静止圆点，离线不显示
  @ViewBuilder
  private var statusDot: some View {
    switch row.state {
    case .error:
      PulsingStatusDot(color: AgentState.error.color, pulsing: false, size: 7)
    case .working:
      PulsingStatusDot(color: AgentState.working.color, pulsing: true, size: 7)
    case .waiting:
      PulsingStatusDot(color: AgentState.waiting.color, pulsing: true, size: 7)
    case .done:
      PulsingStatusDot(color: AgentState.done.color, pulsing: false, size: 7)
    case .missing:
      EmptyView()
    case .idle, .unknown:
      Circle()
        .fill(row.unrecognized ? Color.gray.opacity(0.75) : Color.secondary.opacity(0.45))
        .frame(width: 6.5, height: 6.5)
        .frame(width: 13, height: 13)
    }
  }
}

extension CollabLiveView {
  /// 左栏要列出的工作区：当前有会话的 + 常驻的，去掉已隐藏的（有在线会话也不列）
  static func sidebarVisibleProjects(active: [String], remembered: [String], hidden: [String]) -> [String] {
    Array(Set(active).union(remembered).subtracting(hidden))
  }

  /// 工作区排序：manual 里的工作区按其顺序排在前面，其余按显示名（中文按拼音）字母顺序跟在后面
  static func projectOrder(
    _ projects: [String],
    manual: [String],
    displayName: (String) -> String
  ) -> [String] {
    var manualRank: [String: Int] = [:]
    for (idx, name) in manual.enumerated() where manualRank[name] == nil {
      manualRank[name] = idx
    }
    let zhLocale = Locale(identifier: "zh_Hans")
    let labels = Dictionary(projects.map { ($0, displayName($0)) }, uniquingKeysWith: { first, _ in first })
    return projects.sorted { a, b in
      switch (manualRank[a], manualRank[b]) {
      case let (ra?, rb?):
        return ra < rb
      case (_?, nil):
        return true
      case (nil, _?):
        return false
      case (nil, nil):
        let la = labels[a] ?? a
        let lb = labels[b] ?? b
        let cmp = la.compare(lb, options: [.caseInsensitive, .numeric], range: nil, locale: zhLocale)
        if cmp != .orderedSame { return cmp == .orderedAscending }
        return a < b
      }
    }
  }
}

struct Banner: View {
  var text: String
  var body: some View {
    Label(text, systemImage: "exclamationmark.triangle.fill")
      .font(.caption)
      .foregroundStyle(.orange)
      .textSelection(.enabled)
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.orange.opacity(0.08)))
      .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.orange.opacity(0.22), lineWidth: 1))
  }
}

struct StateBadge: View {
  var state: AgentState
  var detail: String? = nil
  var unhooked: Bool = false
  var body: some View {
    HStack(spacing: 4.5) {
      if !unhooked && state == .working {
        ProgressView().controlSize(.mini).scaleEffect(0.8)
      } else {
        Circle().fill(unhooked ? Color.gray.opacity(0.75) : state.color).frame(width: 6, height: 6)
      }
      Text(unhooked ? "未接入" : state.label)
        .fontWeight(!unhooked && (state == .error || state == .waiting) ? .semibold : .medium)
      if let detail, !detail.isEmpty {
        Text("· \(detail)")
          .lineLimit(1)
          .truncationMode(.tail)
      }
    }
    .font(.system(size: 11, weight: .medium))
    .padding(.horizontal, 8)
    .padding(.vertical, 3)
    .background(Capsule().fill(unhooked || state == .idle || state == .missing || state == .unknown ? DS.subtleFill : state.color.opacity(state == .error ? 0.14 : 0.12)))
    .foregroundStyle(unhooked || state == .idle || state == .missing || state == .unknown ? Color.secondary : state.color)
  }
}

/// 会话头单行状态圆点：7pt 圆点沿用 AgentState.color，运行中显示小转圈，悬停展示状态文字与详情
struct StateDot: View {
  var state: AgentState
  var detail: String? = nil
  var unhooked: Bool = false
  var unhookedHint: String = ""

  private var tooltip: String {
    if unhooked {
      return unhookedHint.isEmpty ? "未接入" : "未接入 · \(unhookedHint)"
    }
    if state == .error {
      if let detail, !detail.isEmpty { return "\(state.label) · \(detail)" }
      return "\(state.label) · 会话出错"
    }
    if let detail, !detail.isEmpty {
      return "\(state.label) · \(detail)"
    }
    return state.label
  }

  var body: some View {
    Group {
      if !unhooked && state == .working {
        ProgressView()
          .controlSize(.mini)
          .scaleEffect(0.68)
          .frame(width: 12, height: 12)
      } else {
        Circle()
          .fill(unhooked ? Color.gray.opacity(0.75) : state.color)
          .frame(width: 7, height: 7)
          .frame(width: 12, height: 12)
      }
    }
    .contentShape(Rectangle())
    .help(tooltip)
    .accessibilityLabel(tooltip)
  }
}

/// 右侧内嵌预览目标：本地 Markdown 文档、本地 3D 模型（.glb）或本地图片（高清大图）
enum PreviewTarget: Hashable, Identifiable {
  case markdown(String)
  case image(String)
  case model(String)

  var id: String { path }
  var path: String {
    switch self {
    case .markdown(let p), .image(let p), .model(let p): p
    }
  }
  var isMarkdown: Bool {
    if case .markdown = self { return true }
    return false
  }
  var isModel: Bool {
    if case .model = self { return true }
    return false
  }

  private static let mdExts: Set<String> = ["md", "markdown", "mdx"]
  private static let imgExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic"]
  private static let modelExts: Set<String> = ["glb"]

  static func from(path raw: String, baseDirs: [String] = []) -> PreviewTarget? {
    let fm = FileManager.default
    var candidates: [String] = []
    if raw.hasPrefix("/") || raw.hasPrefix("~") {
      candidates.append(Paths.expand(raw))
    } else {
      for dir in baseDirs where !dir.isEmpty {
        candidates.append((dir as NSString).appendingPathComponent(raw))
      }
    }
    for p in candidates {
      let std = HistoryPaths.resolve(URL(fileURLWithPath: p).standardizedFileURL.path)
      guard fm.fileExists(atPath: std) else { continue }
      let ext = (std as NSString).pathExtension.lowercased()
      if mdExts.contains(ext) { return .markdown(std) }
      if imgExts.contains(ext) { return .image(std) }
      if modelExts.contains(ext) { return .model(std) }
    }
    return nil
  }

  static func from(url: URL, baseDirs: [String] = []) -> PreviewTarget? {
    if url.isFileURL {
      return from(path: url.path, baseDirs: baseDirs)
    }
    if url.scheme == nil {
      return from(path: url.path, baseDirs: baseDirs)
    }
    return nil
  }
}

// MARK: - 详情（中间居中对话 + 按需文件预览 + 右侧可收起信息栏）

/// 单会话时间线是否需要重读的纯逻辑判断（`mtime` + `fileSize` 双重变化检测，防半行截断或同 tick 二次写入漏读）
enum SessionTimelineSync {
  static func needsReload(
    currentMtime: Date?,
    lastLoadedMtime: Date?,
    currentSize: UInt64,
    loadedEnd: UInt64?,
    isOpenCode: Bool
  ) -> Bool {
    if isOpenCode {
      return currentMtime != lastLoadedMtime
    }
    if currentMtime != lastLoadedMtime {
      return true
    }
    guard let loadedEnd else { return true }
    return currentSize != loadedEnd
  }

  /// 读取完成后应记录的 `lastLoadedMtime`：
  /// 文件型会话若尾部仍有未闭合半行（`currentSize > loadedEnd`），不把 `lastLoadedMtime` 锁定成当前 `mtime`，
  /// 配合 `size != loadedEnd` 保证下一轮立刻补读。
  static func settledMtime(
    currentMtime: Date?,
    previousMtime: Date?,
    currentSize: UInt64,
    loadedEnd: UInt64,
    isOpenCode: Bool
  ) -> Date? {
    if !isOpenCode, currentSize > loadedEnd {
      return previousMtime == currentMtime ? nil : previousMtime
    }
    return currentMtime
  }
}

/// T224：单会话页按 `Esc` 打断运行中 AI 会话的纯决策策略（同时支持后台 PTY 与 iTerm2 分屏）。
enum EscapeInterruptPolicy {
  /// macOS 硬件 Esc 键码
  static let escapeKeyCode: UInt16 = 53
  /// 连按防抖间隔（秒）：300ms 内重复按 Esc 只发送一次
  static let debounceInterval: TimeInterval = 0.3

  /// 会话是否满足在线可打断条件（在线有活跃分屏/PTY、非 shell、处于 working 状态）
  static func canInterrupt(row: AgentRow) -> Bool {
    guard row.state == .working else { return false }
    guard row.tool != "shell" else { return false }
    guard let sid = row.paneSessionId, !sid.isEmpty else { return false }
    return true
  }

  /// 是否允许本次按键触发会话打断
  static func shouldInterrupt(
    row: AgentRow,
    keyCode: UInt16 = escapeKeyCode,
    modifiers: NSEvent.ModifierFlags = [],
    hasMarkedText: Bool = false,
    hasModalOverlay: Bool = false,
    hasPreviewPane: Bool = false,
    lastTriggeredAt: Date? = nil,
    now: Date = Date()
  ) -> Bool {
    guard keyCode == escapeKeyCode else { return false }
    let disallowedModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
    guard modifiers.intersection(disallowedModifiers).isEmpty else { return false }
    guard !hasMarkedText else { return false }
    guard !hasModalOverlay else { return false }
    guard !hasPreviewPane else { return false }
    guard canInterrupt(row: row) else { return false }
    if let last = lastTriggeredAt {
      let elapsed = now.timeIntervalSince(last)
      // 预留 1 微秒容差，避免 Unix 秒级时间戳 Double 加法精度误差把恰好 300ms 误判为不足
      if elapsed >= 0 && elapsed < debounceInterval - 1e-6 {
        return false
      }
    }
    return true
  }
}

/// T236：单会话页顶栏极简展示策略（对齐 Windows 极简版）。
enum SessionHeaderPolicy {
  /// 顶栏仅在开启多智能体协作且已分配非普通角色时展示只读角色胶囊。
  static func shouldShowRolePill(multiCollab: Bool, role: CollabRole) -> Bool {
    multiCollab && role != .none
  }

  /// 顶栏「打断」按钮仅在运行中可打断或刚触发打断反馈期间出现。
  static func shouldShowInterruptButton(row: AgentRow, interruptFeedbackActive: Bool) -> Bool {
    EscapeInterruptPolicy.canInterrupt(row: row) || interruptFeedbackActive
  }

  /// 顶栏标题旁运行中小转圈仅在运行中（非普通终端 shell）出现。
  static func shouldShowWorkingRing(row: AgentRow) -> Bool {
    row.state == .working && row.tool != "shell"
  }
}

/// T224：随 `AgentDetail` 生命周期自动注册/注销的轻量窗口级本地 `Esc` 键盘监听。
/// 仅在主单会话页（`isEnabled == true`）且宿主窗口为 keyWindow、无 attachedSheet 时生效；
/// 焦点在 `ComposerNSTextView` 时放行交给输入框自身 `cancelOperation`，避免重复触发。
private struct EscapeKeyMonitorBridge: NSViewRepresentable {
  var isEnabled: Bool
  var onEscape: (NSEvent) -> Bool

  func makeNSView(context: Context) -> EscapeMonitorHostView {
    let view = EscapeMonitorHostView()
    view.isMonitoringEnabled = isEnabled
    view.onEscape = onEscape
    return view
  }

  func updateNSView(_ nsView: EscapeMonitorHostView, context: Context) {
    nsView.onEscape = onEscape
    nsView.isMonitoringEnabled = isEnabled
  }

  static func dismantleNSView(_ nsView: EscapeMonitorHostView, coordinator: ()) {
    nsView.removeMonitor()
  }
}

private final class EscapeMonitorHostView: NSView {
  var onEscape: ((NSEvent) -> Bool)?
  var isMonitoringEnabled = false {
    didSet { syncMonitor() }
  }
  private var monitor: Any?

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    syncMonitor()
  }

  deinit {
    if let monitor {
      NSEvent.removeMonitor(monitor)
    }
  }

  func removeMonitor() {
    if let monitor {
      NSEvent.removeMonitor(monitor)
    }
    monitor = nil
  }

  private func syncMonitor() {
    guard isMonitoringEnabled, window != nil else {
      removeMonitor()
      return
    }
    guard monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      self?.handleKeyDown(event) ?? event
    }
  }

  private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
    guard isMonitoringEnabled, let hostWindow = window else { return event }
    guard event.window === hostWindow, hostWindow.isKeyWindow else { return event }
    guard hostWindow.attachedSheet == nil else { return event }
    guard event.keyCode == EscapeInterruptPolicy.escapeKeyCode else { return event }
    let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
    guard mods.isEmpty else { return event }

    // 焦点在单会话输入框时交由 ComposerNSTextView.cancelOperation 走统一回调，避免双触发
    if hostWindow.firstResponder is ComposerNSTextView {
      return event
    }
    // 任意输入控件正在输入法组字期间放行，优先取消候选
    if let client = hostWindow.firstResponder as? NSTextInputClient, client.hasMarkedText() {
      return event
    }
    // 其他可编辑文本控件（如重命名框）按 Esc 保留取消编辑行为
    if let textView = hostWindow.firstResponder as? NSTextView, textView.isEditable {
      return event
    }

    return onEscape?(event) == true ? nil : event
  }
}

struct AgentDetail: View {
  @Environment(Collab.self) private var collab
  var row: AgentRow
  /// 在群聊右侧滑出时的三个按钮（12-14 B 方案）；nil 是会话页的整页详情
  struct SideActions {
    var showCard: () -> Void
    var openFull: () -> Void
    var close: () -> Void
  }
  var side: SideActions? = nil
  @State private var configStore = ConfigStore.shared
  @AppStorage("sessionInspectorVisible") private var inspectorOpen = true
  @State private var timeline: SessionReader.Page?
  @State private var images: [String] = []
  @State private var docs: [SessionDoc] = []
  @State private var walkthrough: String?
  @State private var liveStats: SessionStats?
  @State private var liveSteps: AgentStepPlan?
  @State private var lastLoadedMtime: Date?
  @State private var loadedSessionFile: String?
  @State private var activeTimelineLoad: (file: String, id: UUID)?
  @State private var pendingTimelineReload: (force: Bool, triggerExtrasIfNeeded: Bool)?
  /// 切到另一个会话、正在后台读记录时为 true：中间显示大菊花（后台定时刷新不触发）
  @State private var loadingSession = false
  @State private var extrasScheduler = SessionExtrasScheduler()
  @State private var preview: PreviewTarget?
  @State private var imageViewer: ImageViewerRequest?
  @State private var modelViewer: ModelViewerRequest?
  @State private var confirmResume = false
  @State private var showingPtyOutput = false
  @State private var resumeError: String? = nil
  @State private var moreMenuHover = false
  @State private var interruptHover = false
  @State private var lastInterruptAt: Date?
  @State private var interruptFeedbackActive = false
  @State private var interruptFeedbackTask: Task<Void, Never>?

  @MainActor
  init(row: AgentRow, side: SideActions? = nil) {
    self.row = row
    self.side = side
    if let file = row.session?.file,
       let cached = SessionDetailCache.shared.peek(file) {
      _timeline = State(initialValue: cached.timeline)
      _images = State(initialValue: cached.images)
      _docs = State(initialValue: cached.docs)
      _walkthrough = State(initialValue: cached.walkthrough)
      _liveStats = State(initialValue: cached.stats)
      _liveSteps = State(initialValue: cached.steps)
      _lastLoadedMtime = State(initialValue: cached.lastLoadedMtime)
      _loadedSessionFile = State(initialValue: file)
      _loadingSession = State(initialValue: false)
    } else {
      _timeline = State(initialValue: nil)
      _images = State(initialValue: [])
      _docs = State(initialValue: [])
      _walkthrough = State(initialValue: nil)
      _liveStats = State(initialValue: nil)
      _liveSteps = State(initialValue: nil)
      _lastLoadedMtime = State(initialValue: nil)
      _loadedSessionFile = State(initialValue: nil)
      _loadingSession = State(initialValue: row.session != nil)
    }
  }

  private var stats: SessionStats? { liveStats ?? row.session?.stats }
  private var steps: AgentStepPlan? { liveSteps ?? row.session?.steps }
  private var multiCollab: Bool { configStore.config.multiAgentCollab }
  private var quota: QuotaInfo? { LiveQuota.shared.info(for: row, profile: collab.accountProfile(for: row)) }
  private var canResume: Bool { row.isCodexWorker ? !row.path.isEmpty : row.session != nil }

  private var docBaseDirs: [String] {
    [row.path, row.session?.folder].compactMap { $0 }.filter { !$0.isEmpty }
  }

  private var walkthroughPath: String? {
    guard walkthrough != nil, let folder = row.session?.folder else { return nil }
    return folder + "/walkthrough.md"
  }

  /// 当前会话时间线中出现的所有去重 .glb 模型路径（供弹窗 ← / → 切换）
  private var sessionGLBs: [String] {
    var seen: [String] = []
    for item in timeline?.items ?? [] {
      for p in item.models where (p as NSString).pathExtension.lowercased() == "glb" {
        if !seen.contains(p) { seen.append(p) }
      }
    }
    return seen
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let side {
        sideHeader(side)
      } else {
        header
      }
      Rectangle().fill(DS.divider).frame(height: 1)

      ChatPreviewLayout(preview: preview, inspectorOpen: inspectorOpen && side == nil) {
        VStack(spacing: 0) {
          ChatView(
            row: row,
            items: timeline?.items ?? [],
            loading: loadingSession,
            hasEarlier: (timeline?.start ?? 0) > 0,
            loadEarlier: loadEarlier,
            steps: steps,
            modelName: stats?.model,
            quota: quota,
            onResume: canResume ? { triggerResume() } : nil,
            onResumeAndSend: { text, attachments in
              Task {
                if let err = await collab.resumeHostedSession(row, initialText: text, attachments: attachments) {
                  resumeError = err
                }
              }
            },
            onOpenInTerminal: {
              triggerOpenInExternalTerminal()
            },
            onInterrupt: {
              handleComposerEscape()
            },
            interruptSent: interruptFeedbackActive
          ) { target in
            openPreview(target)
          }
          .id(row.session?.file ?? row.id)
        }
      } pane: { target in
        FilePreviewPane(
          target: target,
          allDocs: docs.map(\.path),
          baseDirs: docBaseDirs,
          onSelect: { openPreview($0) },
          onClose: { preview = nil }
        )
      } inspector: {
        if collab.sessionMemberCard {
          MemberCardPane(memberID: row.id) {
            withAnimation(.easeOut(duration: 0.16)) { collab.sessionMemberCard = false }
          }
        } else {
          SessionInspectorPane(
            row: row,
            stats: stats,
            steps: steps,
            docs: docs,
            images: images,
            walkthrough: walkthrough,
            walkthroughPath: walkthroughPath,
            activePreviewPath: preview?.path,
            onSelectPreview: { target in
              openPreview(target)
            }
          )
        }
      }
    }
    .background(DS.canvas)
    .background(
      EscapeKeyMonitorBridge(isEnabled: side == nil) { event in
        handleEscapeEvent(
          keyCode: event.keyCode,
          modifiers: event.modifierFlags,
          hasMarkedText: false,
          hasAttachedSheet: event.window?.attachedSheet != nil
        )
      }
    )
    // 详情开着时每 1.5 秒轻检会话文件修改时间，变了立刻在后台增量读聊天内容并补附属信息
    .task(id: row.session?.file ?? row.id) {
      let targetFile = row.session?.file

      extrasScheduler.configure(
        onPatch: { file, patch in
          applyExtrasPatch(patch, file: file)
        },
        onComplete: { file, mtime in
          guard file == loadedSessionFile else { return }
          SessionDetailCache.shared.markExtrasLoaded(mtime: mtime, for: file)
        }
      )

      if loadedSessionFile != targetFile {
        pendingTimelineReload = nil
        if let targetFile, let cached = SessionDetailCache.shared.get(targetFile) {
          timeline = cached.timeline
          images = cached.images
          docs = cached.docs
          walkthrough = cached.walkthrough
          liveStats = cached.stats
          liveSteps = cached.steps
          lastLoadedMtime = cached.lastLoadedMtime
          loadedSessionFile = targetFile
          loadingSession = false
        } else {
          timeline = nil
          liveStats = nil
          liveSteps = nil
          images = []
          docs = []
          walkthrough = nil
          lastLoadedMtime = nil
          loadedSessionFile = targetFile
          loadingSession = row.session != nil
        }
      } else if let targetFile {
        // init 已通过 peek 同步恢复首帧，这里刷新一次 LRU 顺序
        _ = SessionDetailCache.shared.get(targetFile)
      }

      let activationToken = extrasScheduler.activate(file: targetFile)
      defer { extrasScheduler.cancel(generation: activationToken) }

      guard let file = targetFile else {
        loadingSession = false
        return
      }

      await loadTimeline(force: timeline == nil, triggerExtrasIfNeeded: true)
      guard !Task.isCancelled else { return }
      loadingSession = false
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(1500))
        if Task.isCancelled { break }
        let isOpenCode = OpenCodeSessionStore.parseRef(file) != nil
        let mtime = sessionModifiedDate(file)
        let size = isOpenCode ? 0 : FileTail.size(file)
        if SessionTimelineSync.needsReload(
          currentMtime: mtime,
          lastLoadedMtime: lastLoadedMtime,
          currentSize: size,
          loadedEnd: timeline?.end,
          isOpenCode: isOpenCode
        ) {
          await loadTimeline(force: false, triggerExtrasIfNeeded: true)
        }
      }
    }
    .onChange(of: row.state) { _, newState in
      if newState != .working {
        resetInterruptFeedback()
      }
      guard row.session?.file != nil,
            newState == .done || newState == .waiting || newState == .error else { return }
      Task { await loadTimeline(force: true, triggerExtrasIfNeeded: true) }
    }
    .onChange(of: row.lastReply) { _, newReply in
      guard row.session?.file != nil,
            let newReply, !newReply.isEmpty else { return }
      Task { await loadTimeline(force: true, triggerExtrasIfNeeded: true) }
    }
    .onDisappear {
      extrasScheduler.cancel()
      resetInterruptFeedback()
    }
    .sheet(item: $imageViewer) { req in
      ImageViewerSheet(paths: req.paths, index: req.index, externalZoomOverride: req.initialZoom) {
        imageViewer = nil
      }
    }
    .sheet(item: $modelViewer) { req in
      ModelViewerSheet(paths: req.paths, index: req.index, externalYawOverride: req.initialYaw) {
        modelViewer = nil
      }
    }
    .sheet(isPresented: $showingPtyOutput) {
      if let sid = row.paneSessionId {
        PtyOutputSheet(sessionId: sid, title: MemberLabel.text(row.title, project: row.project)) {
          showingPtyOutput = false
        }
      }
    }
    .task { await previewImageHookLoop() }
    .confirmationDialog(row.isHostedPty ? "这个会话正在后台运行" : "这个会话的 iTerm 分屏还开着", isPresented: $confirmResume) {
      Button(row.isCodexWorker ? "仍然新开一个会话启动" : "仍然新开一个后台会话恢复") {
        row.isCodexWorker ? launchFreshCodexWorker() : resume()
      }
    } message: {
      Text(row.isCodexWorker
        ? "Codex 工人不走 resume，将新开一个 YOLO mode 会话并注入守则。"
        : "再恢复一次，会有两个进程用同一个会话。一般直接继续对话或点「在终端打开」就行。")
    }
    .alert("恢复会话失败", isPresented: Binding(
      get: { resumeError != nil },
      set: { if !$0 { resumeError = nil } }
    )) {
      Button("好", role: .cancel) { resumeError = nil }
    } message: {
      Text(resumeError ?? "")
    }
  }

  private func openPreview(_ target: PreviewTarget) {
    switch target {
    case .markdown:
      preview = target
    case .image(let path):
      imageViewer = ImageViewerRequest.open(path, in: images)
    case .model(let path):
      modelViewer = ModelViewerRequest.open(path, in: sessionGLBs)
    }
  }

  /// 隔离截图自测专用：仅在设置了 HAIYIN_PREVIEW_CMD_FILE 时生效，平时零开销。
  private func previewImageHookLoop() async {
    guard let file = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"], !file.isEmpty else { return }
    var last = ""
    while !Task.isCancelled {
      try? await Task.sleep(for: .milliseconds(250))
      guard let raw = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
      let cmd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cmd.isEmpty, cmd != last else { continue }
      last = cmd
      let opts = cmd.split(separator: ":").map(String.init)
      let yawOpt: Float? = opts
        .first(where: { $0.hasPrefix("s-model-yaw=") })
        .flatMap { Float($0.dropFirst(12)) }
      for opt in opts {
        if opt == "s-img=off" {
          imageViewer = nil
        } else if opt == "s-img=first" {
          if let first = images.first {
            imageViewer = ImageViewerRequest.open(first, in: images)
          }
        } else if opt.hasPrefix("s-img=") {
          let list = String(opt.dropFirst(6))
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
          if !list.isEmpty && imageViewer?.paths != list {
            imageViewer = ImageViewerRequest(paths: list, index: 0)
          }
        } else if opt == "s-model=off" {
          modelViewer = nil
        } else if opt.hasPrefix("s-model=") {
          let list = String(opt.dropFirst(8))
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
          if !list.isEmpty {
            if modelViewer?.paths == list {
              modelViewer?.initialYaw = yawOpt
            } else {
              modelViewer = ModelViewerRequest(paths: list, index: 0, initialYaw: yawOpt)
            }
          }
        } else if opt == "s-preview=off" {
          preview = nil
        } else if opt.hasPrefix("s-preview=") {
          let rawPath = String(opt.dropFirst(10)).trimmingCharacters(in: .whitespaces)
          if let target = PreviewTarget.from(path: rawPath, baseDirs: docBaseDirs) {
            openPreview(target)
          }
        }
      }
    }
  }

  /// 群聊右侧滑出时的窄顶栏：头像 + 名字 + 状态 + 任务号，右边「成员信息 / 去 iTerm / 整页打开 / 关闭」
  private func sideHeader(_ side: SideActions) -> some View {
    let visual = MemberVisual.forAgentRow(row, multiCollab: multiCollab)
    return VStack(alignment: .leading, spacing: 3) {
      HStack(spacing: 8) {
        MemberAvatar(visual: visual, size: 22)
        Text(MemberLabel.text(row.title, project: row.project))
          .font(.system(size: 13, weight: .semibold))
          .lineLimit(1)
        StateBadge(state: row.state, detail: row.state == .error ? row.errorDetail : nil, unhooked: row.unrecognized)
        Spacer(minLength: 6)
        HStack(spacing: 0) {
          HeaderIconButton(symbol: "person.text.rectangle", help: "看成员信息卡", action: side.showCard)
          HeaderIconButton(symbol: "terminal", help: row.isHostedPty ? "在终端中实时查看与操作底层会话（关闭终端不结束后台会话）" : "去 iTerm（切到该分屏）", disabled: row.paneSessionId == nil) {
            triggerOpenInExternalTerminal()
          }
          HeaderIconButton(symbol: "arrow.up.left.and.arrow.down.right", help: "整页打开这个会话", action: side.openFull)
          HeaderIconButton(symbol: "xmark", help: "关掉，回到群成员栏", action: side.close)
        }
      }
      if multiCollab, let t = row.task {
        HStack(spacing: 5) {
          Text(t)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(Color.accentColor)
          if let title = collab.taskTitle(t, project: row.project) {
            Text(title)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
        .padding(.leading, 30)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .frame(minHeight: 46)
    .background(DS.readingPane)
    .zIndex(20)
  }

  /// 极简单行顶栏：22pt 头像 + 标题 + 只读角色胶囊（非普通时）+ 任务号 + 运行中小转圈 + 右侧打断（仅运行中）/「⋯」菜单 / 信息栏开关
  private var header: some View {
    let visual = MemberVisual.forAgentRow(row, multiCollab: multiCollab)
    let collabRole = MemberVisual.collabRole(for: row, multiCollab: multiCollab)
    let roleTint = MemberVisual.roleTint(collabRole)
    let canInterruptNow = EscapeInterruptPolicy.canInterrupt(row: row)
    return HStack(spacing: 8) {
      MemberAvatar(visual: visual, size: 22)

      Text(MemberLabel.text(row.title, project: row.project))
        .font(.system(size: 14, weight: .semibold))
        .foregroundStyle(.primary)
        .lineLimit(1)
        .layoutPriority(1)

      if SessionHeaderPolicy.shouldShowRolePill(multiCollab: multiCollab, role: collabRole),
         let roleLabel = MemberVisual.roleLabel(collabRole) {
        Text(roleLabel)
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(roleTint)
          .padding(.horizontal, 7)
          .padding(.vertical, 2.5)
          .background(Capsule().fill(roleTint.opacity(0.13)))
          .fixedSize()
      }

      if multiCollab, let t = row.task {
        HStack(spacing: 5) {
          Text(t)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.accentColor.opacity(0.11)))
            .fixedSize()
          if let title = collab.taskTitle(t, project: row.project) {
            Text(title)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
          }
        }
      }

      if SessionHeaderPolicy.shouldShowWorkingRing(row: row) {
        ProgressView()
          .controlSize(.mini)
          .scaleEffect(0.65)
          .frame(width: 12, height: 12)
          .fixedSize()
          .help("运行中")
      }

      Spacer(minLength: 10)

      if SessionHeaderPolicy.shouldShowInterruptButton(row: row, interruptFeedbackActive: interruptFeedbackActive) {
        Button {
          triggerInterruptFromUser()
        } label: {
          HStack(spacing: 4) {
            Image(systemName: interruptFeedbackActive ? "checkmark.circle" : "stop.circle")
              .font(.system(size: 11, weight: .medium))
            Text(interruptFeedbackActive ? "已发送打断…" : "打断")
              .font(.system(size: 11.5, weight: .medium))
          }
          .foregroundStyle(
            interruptFeedbackActive
              ? Color.accentColor
              : (interruptHover ? Color.primary : Color.secondary)
          )
          .padding(.horizontal, 7)
          .padding(.vertical, 3.5)
          .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
              .fill(
                interruptFeedbackActive
                  ? Color.accentColor.opacity(0.12)
                  : (interruptHover ? DS.hoverFill : DS.subtleFill)
              )
          )
          .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
              .strokeBorder(
                interruptFeedbackActive ? Color.accentColor.opacity(0.32) : DS.border,
                lineWidth: 1
              )
          )
          .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!canInterruptNow)
        .fixedSize()
        .onHover { on in
          withAnimation(.easeOut(duration: 0.12)) { interruptHover = on }
        }
        .help("按 Esc 或点击打断当前操作")
      }

      Menu {
        if row.isHostedPty {
          Button {
            triggerOpenInExternalTerminal()
          } label: {
            Label("在终端打开", systemImage: "terminal")
          }
          .disabled(row.paneSessionId == nil)

          Button {
            showingPtyOutput = true
          } label: {
            Label("查看后台输出（排错）", systemImage: "doc.text.magnifyingglass")
          }
          .disabled(row.paneSessionId == nil)
        } else {
          Button {
            if let id = row.paneSessionId { Terminal.focus(session: id) }
          } label: {
            Label("去 iTerm", systemImage: "terminal")
          }
          .disabled(row.paneSessionId == nil)
        }

        Button {
          triggerResume()
        } label: {
          if row.isCodexWorker {
            Label("新开 Codex 工人会话", systemImage: "arrow.clockwise")
          } else {
            Label("恢复会话", systemImage: "arrow.counterclockwise")
          }
        }
        .disabled(!canResume)

        Button {
          if let s = row.session { Terminal.reveal(s.folder ?? s.file) }
        } label: {
          Label("在访达显示会话文件", systemImage: "folder")
        }
        .disabled(row.session == nil)

        if multiCollab {
          let roleOptions = PresetStore.shared.selectableRoles(forProject: row.project.isEmpty ? nil : row.project)
          Divider()
          Menu {
            ForEach(roleOptions) { item in
              let targetRole = CollabRole(item.id)
              Button {
                collab.setRole(row, to: targetRole)
              } label: {
                if collabRole == targetRole {
                  Label(item.name, systemImage: "checkmark")
                } else {
                  Text(item.project.map { "\(item.name)（\($0)）" } ?? item.name)
                }
              }
            }
            Divider()
            Button {
              collab.setRole(row, to: .none)
            } label: {
              if collabRole == .none {
                Label("普通（无角色）", systemImage: "checkmark")
              } else {
                Text("普通（无角色）")
              }
            }
          } label: {
            Label("切换角色", systemImage: "person.2")
          }
        }

        Divider()

        Button {
          Terminal.open(AgentPaths.base)
        } label: {
          Label("打开 ~/.haiyin", systemImage: "folder")
        }

        if SessionClosePolicy.canClose(row) {
          Divider()
          Button(role: .destructive) {
            collab.requestCloseOnlineSession(row)
          } label: {
            Label(row.isHostedPty ? "关闭会话（结束后台）" : "关闭会话（关终端）", systemImage: "xmark.circle")
          }
          .disabled(collab.isClosingSession(row))
        }
      } label: {
        Image(systemName: "ellipsis")
          .font(.system(size: 12.5, weight: .medium))
          .foregroundStyle(moreMenuHover ? .primary : .secondary)
          .frame(width: 24, height: 24)
          .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
              .fill(moreMenuHover ? DS.hoverFill : Color.clear)
          )
          .contentShape(Rectangle())
      }
      .menuStyle(.button)
      .buttonStyle(.plain)
      .menuIndicator(.hidden)
      .fixedSize()
      .onHover { on in
        withAnimation(.easeOut(duration: 0.12)) { moreMenuHover = on }
      }
      .help("更多操作")

      InspectorToggleButton(isOpen: $inspectorOpen)
    }
    .padding(.horizontal, 16)
    .frame(height: 46)
    .background(DS.readingPane)
    .zIndex(20)
  }

  /// 当前是否存在遮挡弹窗 / sheet / 对话框
  private var hasModalOverlay: Bool {
    imageViewer != nil
      || modelViewer != nil
      || showingPtyOutput
      || confirmResume
      || resumeError != nil
      || collab.pendingSessionClose != nil
      || collab.closeSessionError != nil
      || NSApp?.modalWindow != nil
  }

  /// 输入框 `ComposerNSTextView.cancelOperation` 回调入口
  private func handleComposerEscape() -> Bool {
    let keyEvent = NSApp?.currentEvent
    let keyCode: UInt16 = (keyEvent?.type == .keyDown) ? keyEvent!.keyCode : EscapeInterruptPolicy.escapeKeyCode
    let modifiers: NSEvent.ModifierFlags = (keyEvent?.type == .keyDown) ? keyEvent!.modifierFlags : []
    let hasAttachedSheet = (keyEvent?.window ?? NSApp?.keyWindow)?.attachedSheet != nil
    return handleEscapeEvent(
      keyCode: keyCode,
      modifiers: modifiers,
      hasMarkedText: false,
      hasAttachedSheet: hasAttachedSheet
    )
  }

  /// 统一的 `Esc` 处理入口：有弹窗时不拦截；开着文件预览栏时优先关预览栏；否则按 `EscapeInterruptPolicy` 决定是否打断 AI。
  private func handleEscapeEvent(
    keyCode: UInt16,
    modifiers: NSEvent.ModifierFlags,
    hasMarkedText: Bool,
    hasAttachedSheet: Bool
  ) -> Bool {
    let modalOpen = hasModalOverlay || hasAttachedSheet
    guard !hasMarkedText, !modalOpen else { return false }

    // 若开着文件预览栏，优先用 Esc 关预览栏而不是误打断 AI
    if preview != nil {
      let mods = modifiers.intersection([.command, .control, .option, .shift])
      if keyCode == EscapeInterruptPolicy.escapeKeyCode && mods.isEmpty {
        preview = nil
        return true
      }
      return false
    }

    let now = Date()
    guard EscapeInterruptPolicy.shouldInterrupt(
      row: row,
      keyCode: keyCode,
      modifiers: modifiers,
      hasMarkedText: hasMarkedText,
      hasModalOverlay: modalOpen,
      hasPreviewPane: preview != nil,
      lastTriggeredAt: lastInterruptAt,
      now: now
    ) else {
      return false
    }
    triggerInterrupt(now: now)
    return true
  }

  /// 顶栏「打断」按钮点击入口（复用 300ms 防抖与即时反馈）
  private func triggerInterruptFromUser() {
    let now = Date()
    guard EscapeInterruptPolicy.shouldInterrupt(
      row: row,
      lastTriggeredAt: lastInterruptAt,
      now: now
    ) else {
      return
    }
    triggerInterrupt(now: now)
  }

  private func triggerInterrupt(now: Date) {
    guard let sid = row.paneSessionId, !sid.isEmpty else { return }
    lastInterruptAt = now
    Terminal.interruptSession(
      sessionId: sid,
      tool: row.tool,
      sessionFile: row.session?.file,
      conversationId: row.session?.id,
      cwd: row.path.isEmpty ? nil : row.path
    )
    showInterruptFeedback()
  }

  private func showInterruptFeedback() {
    interruptFeedbackTask?.cancel()
    interruptFeedbackActive = true
    interruptFeedbackTask = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(1200))
      guard !Task.isCancelled else { return }
      interruptFeedbackActive = false
      interruptFeedbackTask = nil
    }
  }

  private func resetInterruptFeedback() {
    interruptFeedbackTask?.cancel()
    interruptFeedbackTask = nil
    interruptFeedbackActive = false
  }

  /// 会话头「⋯」与底栏「后台恢复」共用的恢复入口
  private func triggerResume() {
    if row.isCodexWorker {
      row.pane == nil ? launchFreshCodexWorker() : (confirmResume = true)
    } else {
      row.pane == nil ? resume() : (confirmResume = true)
    }
  }

  /// 顶栏 / 菜单 / 底栏共用的「在终端打开」入口：
  /// 后台 PTY 直接无损实时附着（不结束后台进程、不弹警告）；手动 iTerm2 会话直接聚焦对应分屏。
  private func triggerOpenInExternalTerminal() {
    guard let id = row.paneSessionId else { return }
    guard row.isHostedPty else {
      Terminal.focus(session: id)
      return
    }
    Task { _ = await collab.handoffToExternalTerminal(row) }
  }

  private func resume() {
    Task {
      if let err = await collab.resumeHostedSession(row) {
        resumeError = err
      }
    }
  }

  private func launchFreshCodexWorker() {
    guard !row.path.isEmpty else { return }
    collab.launchCLI(
      tool: "codex",
      role: .worker,
      path: row.path,
      project: row.project.isEmpty ? nil : row.project,
      account: collab.launchAccount(for: row)
    )
  }

  private func loadEarlier() async {
    guard let session = row.session, let start = timeline?.start, start > 0 else { return }
    let baseDir = row.path
    // 读得很快时也让顶部菊花可见，避免只闪一帧。读文件与计时同时开始。
    let deadline = ContinuousClock.now + .milliseconds(250)
    let earlier = await Task.detached(priority: .userInitiated) {
      try? SessionReader.page(session, baseDir: baseDir, before: start)
    }.value
    try? await Task.sleep(until: deadline, clock: .continuous)
    guard !Task.isCancelled, let earlier, timeline?.start == start else { return }
    timeline?.prepend(earlier)
    if let updated = timeline {
      SessionDetailCache.shared.updateTimeline(updated, mtime: lastLoadedMtime, for: session.file)
    }
  }

  private func sessionModifiedDate(_ file: String) -> Date? {
    OpenCodeSessionStore.parseRef(file) != nil
      ? OpenCodeSessionStore.modifiedDate(ref: file)
      : FileTail.modified(file)
  }

  /// 两段加载的第一段：只读聊天内容（首次整页 / 切回与刷新增量续读），读完立刻显示并写回缓存，
  /// 然后非阻塞地触发附属信息后台计算，聊天内容绝不等附属信息。
  private func loadTimeline(force: Bool, triggerExtrasIfNeeded: Bool) async {
    guard let s = row.session else { return }
    if activeTimelineLoad?.file == s.file {
      let existing = pendingTimelineReload
      pendingTimelineReload = (
        force: (existing?.force ?? false) || force,
        triggerExtrasIfNeeded: (existing?.triggerExtrasIfNeeded ?? false) || triggerExtrasIfNeeded
      )
      return
    }

    let loadId = UUID()
    activeTimelineLoad = (s.file, loadId)
    defer {
      if activeTimelineLoad?.id == loadId {
        activeTimelineLoad = nil
      }
    }

    var nextForce = force
    var nextTriggerExtras = triggerExtrasIfNeeded

    while !Task.isCancelled, loadedSessionFile == s.file {
      await performSingleTimelineLoad(session: s, force: nextForce, triggerExtrasIfNeeded: nextTriggerExtras)
      guard !Task.isCancelled, loadedSessionFile == s.file, let pending = pendingTimelineReload else {
        break
      }
      pendingTimelineReload = nil
      nextForce = pending.force
      nextTriggerExtras = pending.triggerExtrasIfNeeded
    }
  }

  private func performSingleTimelineLoad(session s: SessionRef, force: Bool, triggerExtrasIfNeeded: Bool) async {
    let isOpenCode = OpenCodeSessionStore.parseRef(s.file) != nil
    let mtime = sessionModifiedDate(s.file)
    let sizeBefore = isOpenCode ? 0 : FileTail.size(s.file)
    let cached = SessionDetailCache.shared.peek(s.file)
    if !force,
       !SessionTimelineSync.needsReload(
         currentMtime: mtime,
         lastLoadedMtime: lastLoadedMtime,
         currentSize: sizeBefore,
         loadedEnd: timeline?.end,
         isOpenCode: isOpenCode
       ) {
      if triggerExtrasIfNeeded,
         let items = timeline?.items,
         !(cached?.hasLoadedExtras == true && cached?.extrasMtime == mtime) {
        scheduleExtras(session: s, mtime: mtime, items: items)
      }
      return
    }
    let baseDir = row.path
    let offset = timeline?.end
    let last = timeline?.items.last
    let result = await Task.detached(priority: .userInitiated) {
      if let offset {
        return try SessionReader.updates(s, baseDir: baseDir, after: offset, last: last)
      } else {
        return try SessionReader.page(s, baseDir: baseDir)
      }
    }.result
    guard !Task.isCancelled, loadedSessionFile == s.file, case .success(let page) = result else { return }
    // 上翻期间仍可能有新消息，两端各自合并，不能覆盖另一端；文件变短（/clear、压缩后换文件）时整页重读。
    let incremental = (offset != nil && page.start == offset)
    let sizeAfter = isOpenCode ? 0 : max(sizeBefore, FileTail.size(s.file))
    let hasTrailingHalfLine = !isOpenCode && sizeAfter > page.end
    let recordedMtime = SessionTimelineSync.settledMtime(
      currentMtime: mtime,
      previousMtime: lastLoadedMtime,
      currentSize: sizeAfter,
      loadedEnd: page.end,
      isOpenCode: isOpenCode
    )

    if incremental {
      guard timeline?.end == offset else { return }
      if page.end == offset, hasTrailingHalfLine {
        // 尾部只有未闭合半行，本次没有新完整行：不锁死 lastLoadedMtime，等下轮补读
        lastLoadedMtime = recordedMtime
        return
      }
      timeline?.append(page)
    } else {
      timeline = page
    }
    lastLoadedMtime = recordedMtime
    loadingSession = false
    if let current = timeline {
      SessionDetailCache.shared.updateTimeline(current, mtime: recordedMtime, for: s.file)
      if triggerExtrasIfNeeded {
        scheduleExtras(session: s, mtime: recordedMtime, items: current.items)
      }
    }
  }

  private func scheduleExtras(session: SessionRef, mtime: Date?, items: [TimelineItem]) {
    extrasScheduler.schedule(.init(
      session: session,
      baseDir: row.path,
      mtime: mtime,
      timelineItems: items
    ))
  }

  private func applyExtrasPatch(_ patch: SessionExtrasPatch, file: String) {
    guard file == loadedSessionFile else { return }
    switch patch {
    case .walkthrough(let value):
      walkthrough = value
    case .stats(let value):
      liveStats = value
    case .steps(let value):
      liveSteps = value
    case .images(let value):
      images = value
    case .docs(let value):
      docs = value
    }
    SessionDetailCache.shared.applyExtrasPatch(patch, for: file)
  }
}

/// 后台 PTY 最近输出排错弹窗（等宽可选文本，支持手动刷新）
private struct PtyOutputSheet: View {
  var sessionId: String
  var title: String
  var onClose: () -> Void

  @State private var output = ""
  @State private var errorMessage: String? = nil
  @State private var loading = true

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Label("后台输出 · \(title)", systemImage: "terminal")
          .font(.headline)
          .lineLimit(1)
        Text(sessionId)
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer()
        if loading {
          ProgressView().controlSize(.small)
        }
        Button("刷新") {
          Task { await reload() }
        }
        .controlSize(.small)
        .disabled(loading)
        Button("关闭", action: onClose)
          .controlSize(.small)
          .keyboardShortcut(.cancelAction)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .background(DS.readingPane)

      Rectangle().fill(DS.divider).frame(height: 1)

      Group {
        if let err = errorMessage {
          ContentUnavailableView("无法读取后台输出", systemImage: "exclamationmark.triangle", description: Text(err))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !loading && output.isEmpty {
          ContentUnavailableView("暂无后台输出", systemImage: "text.alignleft", description: Text("当前后台会话缓冲区为空"))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollView([.vertical, .horizontal]) {
            Text(output)
              .font(.system(size: 12, design: .monospaced))
              .foregroundStyle(.primary)
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(14)
          }
          .background(DS.codeBg)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(minWidth: 640, minHeight: 420)
    .background(DS.canvas)
    .task { await reload() }
  }

  private func reload() async {
    loading = true
    errorMessage = nil
    do {
      output = try await Terminal.tailPtyOutput(sessionId: sessionId)
    } catch {
      errorMessage = error.localizedDescription
    }
    loading = false
  }
}

func markdown(_ s: String) -> Text {
  let a = (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
  return Text(a)
}

/// 顶栏统一风格的极简无框图标按钮（26×26，悬停即时浮现描述气泡，不等系统 tooltip 延迟）
struct HeaderIconButton: View {
  var symbol: String
  var help: String
  var disabled: Bool = false
  var action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(disabled ? .quaternary : (hover ? .primary : .secondary))
        .frame(width: 26, height: 26)
        .background(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(!disabled && hover ? DS.hoverFill : Color.clear)
        )
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(disabled)
    .onHover { on in
      withAnimation(.easeOut(duration: 0.12)) { hover = on }
    }
    .overlay(alignment: .bottomTrailing) {
      if hover {
        Text(help)
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(.primary)
          .fixedSize()
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.elevated))
          .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.borderStrong, lineWidth: 0.8))
          .shadow(color: DS.shadow, radius: 6, y: 2)
          .offset(y: 28)
          .allowsHitTesting(false)
          .transition(.opacity)
      }
    }
  }
}

struct Thumb: View {
  var path: String
  var height: CGFloat = 100
  var onTap: (() -> Void)? = nil
  @State private var image: NSImage?
  @State private var hover = false

  var body: some View {
    Button {
      if let onTap { onTap() } else { Terminal.open(path) }
    } label: {
      ZStack {
        RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill)
        if let image {
          Image(nsImage: image)
            .resizable()
            .scaledToFit()
        } else {
          ProgressView().controlSize(.small)
        }
      }
      .frame(height: height)
      .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(hover ? DS.borderStrong : DS.border, lineWidth: 1)
      )
    }
    .buttonStyle(.plain)
    .onHover { on in
      hover = on
      if on { NSCursor.pointingHand.push() } else { NSCursor.pop() }
    }
    .help("点击查看大图：" + Paths.pretty(path))
    .task(id: path) {
      let p = path
      image = await Task.detached(priority: .utility) { Thumbs.make(p) }.value
    }
  }
}

// MARK: - 右侧内嵌预览栏（Markdown 用本地 MarkRead 渲染）

struct FilePreviewPane: View {
  var target: PreviewTarget
  var allDocs: [String] = []
  var baseDirs: [String] = []
  var showCloseButton: Bool = true
  var onSelect: (PreviewTarget) -> Void
  var onClose: () -> Void

  @Environment(\.colorScheme) private var scheme
  @State private var mdText: String?

  private var filename: String {
    URL(fileURLWithPath: target.path).lastPathComponent
  }

  private var docIndex: Int? {
    guard case .markdown(let p) = target else { return nil }
    return allDocs.firstIndex(of: p)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      previewHeader
      Rectangle().fill(DS.divider).frame(height: 1)
      markdownBody(target.path)
    }
    .background(DS.readingPane)
    .task(id: target) {
      await loadContent()
    }
  }

  private var previewHeader: some View {
    HStack(spacing: 8) {
      Image(systemName: "doc.richtext")
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(Color.accentColor)

      VStack(alignment: .leading, spacing: 1) {
        Text(filename)
          .font(.system(size: 13, weight: .semibold))
          .lineLimit(1)
          .truncationMode(.middle)
        Text(Paths.pretty(target.path))
          .font(.system(size: 10.5))
          .foregroundStyle(.tertiary)
          .lineLimit(1)
          .truncationMode(.middle)
          .textSelection(.enabled)
      }

      Spacer(minLength: 8)

      HStack(spacing: 2) {
        if let idx = docIndex, allDocs.count > 1 {
          HeaderIconButton(symbol: "chevron.left", help: "上一份文档", disabled: idx == 0) {
            if idx > 0 { onSelect(.markdown(allDocs[idx - 1])) }
          }
          Text("\(idx + 1)/\(allDocs.count)")
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 3)
          HeaderIconButton(symbol: "chevron.right", help: "下一份文档", disabled: idx >= allDocs.count - 1) {
            if idx < allDocs.count - 1 { onSelect(.markdown(allDocs[idx + 1])) }
          }
        }

        HeaderIconButton(
          symbol: "arrow.up.forward.square",
          help: MarkRead.installed ? "在指月中打开" : "用外部应用打开"
        ) {
          MarkRead.open(target.path)
        }

        HeaderIconButton(symbol: "folder", help: "在访达中显示") {
          Terminal.reveal(target.path)
        }

        if showCloseButton {
          HeaderIconButton(symbol: "xmark", help: "关闭预览") {
            onClose()
          }
        }
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .zIndex(20)
  }

  @ViewBuilder
  private func markdownBody(_ path: String) -> some View {
    if let text = mdText {
      if MarkRead.webDir != nil {
        MarkdownView(text: text, file: path, theme: scheme == .dark ? "night" : "github-light") { rel in
          let dir = (path as NSString).deletingLastPathComponent
          if let next = PreviewTarget.from(path: rel, baseDirs: [dir] + baseDirs) {
            onSelect(next)
          }
        }
      } else {
        ScrollView {
          ChatMarkdown(text: text)
            .textSelection(.enabled)
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    } else {
      ProgressView()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private func loadContent() async {
    mdText = nil
    let resolved = HistoryPaths.resolve(target.path)
    let text = await Task.detached(priority: .userInitiated) {
      (try? String(contentsOfFile: resolved, encoding: .utf8)) ?? "无法读取文件：\(resolved)"
    }.value
    mdText = text
  }
}
