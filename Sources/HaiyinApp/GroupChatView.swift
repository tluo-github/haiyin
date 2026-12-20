import AppKit
import HaiyinCore
import SwiftUI

/// 协作 · AI 群聊（T102：全局一个「AI 群」，消息带项目标签并支持顶部按项目多选 / 成员下拉筛选；
/// 「微信流」独立保留；旧项目群、跨项目群与旧私聊均为只读归档，不迁移不改原文件）。
/// 严守 v2 红线：App 不往任何 iTerm 分屏打字，无输入框（站长只看不发）；不设暂停 / 结束按钮；
/// 右键「删除群…」把群记录挪进 ~/Documents/海印/.trash/，不硬删。
struct GroupChatView: View {
  @Environment(Haiyin.self) private var desk
  @Environment(Collab.self) private var collab
  @State private var configStore = ConfigStore.shared

  /// 群列表、成员登记、各群时间线都在共用数据源里（会话左栏也读它），这里不再自己读盘
  private var model: ChatThreadsModel { ChatThreadsModel.shared }
  private var threads: [ChatStore.ChatThread] { model.threads }
  /// members.json 里的成员登记。
  private var registered: [MemberRecord] { model.registered }
  /// 当前看的群 = 会话页左栏选中的群（nil 表示右边看的是会话，不是群）
  private var selectedId: String? {
    get { desk.chatThread }
    nonmutating set { desk.chatThread = newValue }
  }
  /// 当前群的时间线（正文、长文判断、时间分隔都已在后台算好）
  @State private var rows: [GroupTimelineRow] = []
  /// `rows` 属于哪个群；和选中的群对不上时（首次打开 / 切群中）显示加载菊花，不显示旧群内容也不闪空态
  @State private var loadedThreadId: String?
  /// 尾部优先：只渲染 displayRows[shownFrom...]，打开或切群时先只出最近 30 条，顶部按钮再往上分批加
  @State private var shownFrom = 0
  /// 「加载更早记录」后要留在顶部的那条（不带动画地滚回去，画面不跳）
  @State private var keepTopMessageId: String?
  /// 贴底滚动状态机（T91）：打开或切群直接停在最底，用户上翻看历史时来新消息绝不拽回底部
  @State private var scrollPin = ChatScrollPinState()
  @State private var settleTask: Task<Void, Never>?
  @State private var expanded: Set<String> = []
  /// 顶部筛选状态（只影响显示，不改文件）：项目多选胶囊 + 成员下拉
  @State private var selectedProjects: Set<String> = []
  @State private var selectedMember: String? = nil
  @State private var copiedHint = false
  /// 右侧信息栏开关状态（记住偏好，默认展开形成三栏居中布局）
  @AppStorage("chatInspectorVisible") private var inspectorOpen = true
  /// 右栏各标签共用一个宽度（默认 300pt，拖过记住）
  @AppStorage("discussionPanelWidth") private var panelWidth = 300.0

  private var columnWidth: Binding<Double>? {
    if cardMember != nil { return sideSessionRow != nil && !sideShowsCard ? $sideWidth : nil }
    return $panelWidth
  }

  /// 右侧滑出的是谁的会话（点工人头像 / 名字时）；找不到会话就退回成员信息卡
  private var sideSessionRow: AgentRow? {
    guard let mid = cardMember else { return nil }
    return collab.rows.first { $0.id == mid }
  }

  /// 群右侧信息栏中「已下线 (N)」折叠开关（默认折叠）
  @State private var offlineMembersExpanded = false
  /// 右栏正在看谁的成员信息卡（members.json 的成员 ID，T28）；nil 就是原来的群成员 / 长文文件栏
  @State private var cardMember: String?
  /// 点击右侧长文文件或时间线节点时，定位滚动并短暂高亮的消息 ID
  @State private var jumpToMessageId: String?
  @State private var highlightedMessageId: String?
  @State private var highlightToken = 0
  @State private var jumpSettledExpand = false
  /// 按需打开的长文/附件内嵌预览
  @State private var preview: PreviewTarget?
  /// 点击图片时弹出的通用大图查看器
  @State private var imageViewer: ImageViewerRequest?
  /// 右栏看的会话是否切到了成员信息卡（点工人头像先滑出他的会话，顶上按钮再切信息卡）
  @State private var sideShowsCard = false
  /// 右侧滑出的会话栏宽度（拖过记住）
  @AppStorage("chatSessionSideWidth") private var sideWidth = 480.0

  /// 打开 / 切群先渲染的条数，也是「加载更早记录」每批的条数
  private static let pageSize = 30

  private var activeThread: ChatStore.ChatThread? {
    guard let id = selectedId else { return nil }
    return threads.first { $0.id == id }
  }

  var body: some View {
    rightPane
      .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
    .overlay(alignment: .bottomTrailing) {
      if let notice = model.exportNotice {
        exportFeedback(notice)
          .padding(16)
      }
    }
    .onChange(of: model.version, initial: true) { _, _ in
      syncFromModel()
    }
    .task {
      await previewHookLoop()
    }
    .onChange(of: selectedId) { _, _ in
      expanded.removeAll()
      selectedProjects.removeAll()
      selectedMember = nil
      offlineMembersExpanded = false
      cardMember = nil
      sideShowsCard = false
      preview = nil
      imageViewer = nil
      highlightedMessageId = nil
      settleTask?.cancel()
      scrollPin.resetForNewConversation()
      Task { await reloadSelected() }
    }
    .onChange(of: desk.pendingChatJump, initial: true) { _, _ in
      consumePendingJump()
    }
    .sheet(item: $imageViewer) { req in
      ImageViewerSheet(paths: req.paths, index: req.index) {
        imageViewer = nil
      }
    }
    .onChange(of: loadedThreadId) { _, _ in
      consumePendingJump()
    }
    .onAppear {
      consumePendingJump()
    }
  }

  // MARK: - 中间居中时间线 + 右侧可收起信息栏（只看不发）

  private func openPreview(_ target: PreviewTarget) {
    switch target {
    case .markdown:
      preview = target
    case .image(let path):
      imageViewer = ImageViewerRequest(paths: [path], index: 0)
    }
  }

  /// 群内带长文正文文件的消息条目（倒序：最新的排前面）。正文和摘要行都在后台算好，这里不读盘
  private var longFileItems: [GroupTimelineRow] {
    guard loadedThreadId != nil, loadedThreadId == activeThread?.id else { return [] }
    return rows.reversed().filter { $0.filePath != nil }
  }

  @ViewBuilder
  private var rightPane: some View {
    if let thread = activeThread {
      VStack(spacing: 0) {
        threadHeader(thread)
        Rectangle().fill(DS.divider).frame(height: 1)

        ChatPreviewLayout(preview: preview, inspectorOpen: inspectorOpen,
                          inspectorWidth: columnWidth, inspectorMin: 260) {
          chatTimelineColumn(thread)
        } pane: { target in
          FilePreviewPane(
            target: target,
            allDocs: longFileItems.compactMap(\.filePath),
            baseDirs: [HaiyinPaths.base],
            onSelect: { openPreview($0) },
            onClose: { preview = nil }
          )
        } inspector: {
          if let row = sideSessionRow, !sideShowsCard {
            // B 方案（12-14 站长定）：在群里点工人，右侧滑出他的会话，群里读到哪不丢
            AgentDetail(row: row, side: AgentDetail.SideActions(
              showCard: { withAnimation(.easeOut(duration: 0.16)) { sideShowsCard = true } },
              openFull: { openFullSession(row) },
              close: { withAnimation(.easeOut(duration: 0.16)) { cardMember = nil } }
            ))
            .id(row.id)
          } else if let mid = cardMember {
            MemberCardPane(memberID: mid) {
              withAnimation(.easeOut(duration: 0.16)) {
                if sideSessionRow != nil { sideShowsCard = false } else { cardMember = nil }
              }
            }
          } else {
            DiscussionTabs { tab in
              groupInspector(thread, tab: tab)
            }
          }
        }
      }
      .wallpaperGlass(.clear, solid: DS.canvas)
    } else if model.isLoading {
      ChatLoadingView()
        .wallpaperGlass(.clear, solid: DS.canvas)
    } else {
      rightEmptyState
    }
  }

  /// 筛选是否生效（只影响显示）
  private var isFiltering: Bool {
    !selectedProjects.isEmpty || selectedMember != nil
  }

  /// 当前群内所有出现过的项目标识（按工作区顺序优先，其余按名字排）
  private func availableProjects(in thread: ChatStore.ChatThread) -> [String] {
    var seen = Set<String>()
    for row in rows {
      if let p = rawProject(for: row, in: thread) {
        seen.insert(p)
      }
    }
    let wsOrder = configStore.config.workspaces.map(\.name)
    return seen.sorted { a, b in
      let ia = wsOrder.firstIndex(of: a) ?? Int.max
      let ib = wsOrder.firstIndex(of: b) ?? Int.max
      if ia != ib { return ia < ib }
      return a.localizedStandardCompare(b) == .orderedAscending
    }
  }

  /// 当前群内出现过的成员（发言人及被 @ 对象，大脑排前）
  private func availableMembers(in thread: ChatStore.ChatThread) -> [String] {
    var seen = Set<String>()
    for row in rows {
      let msg = row.item.message
      if msg.from != "system" && !msg.from.isEmpty { seen.insert(msg.from) }
      for m in msg.mentions ?? [] where !m.isEmpty && m != "system" { seen.insert(m) }
    }
    return seen.sorted { a, b in
      let ba = role(for: a) == .brain ? 0 : 1
      let bb = role(for: b) == .brain ? 0 : 1
      if ba != bb { return ba < bb }
      return a.localizedStandardCompare(b) == .orderedAscending
    }
  }

  /// 按项目多选 + 成员下拉筛选后的时间线（纯显示层过滤，不改数据）
  private func filteredRows(in thread: ChatStore.ChatThread) -> [GroupTimelineRow] {
    guard isFiltering else { return rows }
    let memberAliases: Set<String>? = selectedMember.map { sel in
      let low = sel.lowercased()
      if let m = registered.first(where: { $0.name.lowercased() == low || $0.id.lowercased() == low }) {
        return [m.id.lowercased(), m.name.lowercased(), low]
      }
      return [low]
    }
    return rows.filter { row in
      if !selectedProjects.isEmpty {
        guard let p = rawProject(for: row, in: thread), selectedProjects.contains(p) else {
          return false
        }
      }
      if let aliases = memberAliases {
        let msg = row.item.message
        let hitFrom = aliases.contains(msg.from.lowercased())
        let hitTo = msg.to.contains { aliases.contains($0.lowercased()) }
        let hitMention = (msg.mentions ?? []).contains { aliases.contains($0.lowercased()) }
        guard hitFrom || hitTo || hitMention else { return false }
      }
      return true
    }
  }

  /// 实际从第几条开始画：打开时是最后 30 条，新消息进来不挤掉已显示的，记录变少了也不越界
  private func visibleStart(for displayRows: [GroupTimelineRow]) -> Int {
    min(shownFrom, max(0, displayRows.count - Self.pageSize))
  }

  private func chatTimelineColumn(_ thread: ChatStore.ChatThread) -> some View {
    let displayRows = filteredRows(in: thread)
    let projects = availableProjects(in: thread)
    let members = availableMembers(in: thread)
    let showFilterBar = loadedThreadId == thread.id && (thread.isGlobal || !projects.isEmpty || members.count > 1)

    return VStack(spacing: 0) {
      if showFilterBar {
        filterBar(thread, projects: projects, members: members, matchedCount: displayRows.count)
        Rectangle().fill(DS.divider).frame(height: 1)
      }

      Group {
        if loadedThreadId != thread.id {
          // 首次打开 / 切群：记录还没读回来，先转菊花，不闪「没有记录」
          ChatLoadingView()
        } else if rows.isEmpty {
          // 读完确认真为空才显示空态
          ContentUnavailableView("群里还没有发言", systemImage: "ellipsis.bubble")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if displayRows.isEmpty {
          VStack(spacing: 10) {
            ContentUnavailableView("没有符合筛选条件的消息", systemImage: "line.3.horizontal.decrease.circle")
            Button("清除筛选") {
              selectedProjects.removeAll()
              selectedMember = nil
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          timelineScroll(thread, displayRows: displayRows)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)

      readonlyFooter(thread)
        .frame(maxWidth: ChatLayout.readingMaxWidth)
        .padding(.horizontal, ChatLayout.readingHorizontalMargin)
        .padding(.bottom, 12)
        .padding(.top, 8)
        .frame(maxWidth: .infinity)
    }
    // 设了背景图时群聊消息区和会话对话区一样透出整窗照片；没设就是原来的 DS.canvas
    .background(WallpaperChatBackdrop())
  }

  /// 顶部筛选条：项目（多选胶囊）+ 成员（下拉），筛选只影响显示
  private func filterBar(
    _ thread: ChatStore.ChatThread,
    projects: [String],
    members: [String],
    matchedCount: Int
  ) -> some View {
    HStack(spacing: 10) {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          // 「全部」胶囊
          let allSelected = selectedProjects.isEmpty
          Button {
            selectedProjects.removeAll()
          } label: {
            Text("全部")
              .font(.system(size: 11, weight: allSelected ? .semibold : .medium))
              .foregroundStyle(allSelected ? Color.accentColor : Color.secondary)
              .padding(.horizontal, 9)
              .padding(.vertical, 3.5)
              .background(Capsule().fill(allSelected ? Color.accentColor.opacity(0.14) : DS.subtleFill))
              .overlay(Capsule().strokeBorder(allSelected ? Color.accentColor.opacity(0.45) : DS.border, lineWidth: 0.75))
              .contentShape(Capsule())
          }
          .buttonStyle(.plain)

          ForEach(projects, id: \.self) { proj in
            let active = selectedProjects.contains(proj)
            let tint = projectTint(for: proj)
            Button {
              if active {
                selectedProjects.remove(proj)
              } else {
                selectedProjects.insert(proj)
              }
            } label: {
              HStack(spacing: 4.5) {
                Circle()
                  .fill(tint)
                  .frame(width: 6, height: 6)
                Text(ProjectLabel.text(proj))
                  .font(.system(size: 11, weight: active ? .semibold : .medium))
                  .lineLimit(1)
              }
              .foregroundStyle(active ? tint : Color.secondary)
              .padding(.horizontal, 8.5)
              .padding(.vertical, 3.5)
              .background(Capsule().fill(active ? tint.opacity(0.14) : DS.subtleFill))
              .overlay(Capsule().strokeBorder(active ? tint.opacity(0.45) : DS.border, lineWidth: 0.75))
              .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(active ? "取消筛选项目「\(ProjectLabel.text(proj))」" : "按项目「\(ProjectLabel.text(proj))」筛选（可多选）")
          }
        }
        .padding(.vertical, 1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      if isFiltering {
        Text("\(matchedCount)/\(rows.count)")
          .font(.system(size: 10.5).monospacedDigit())
          .foregroundStyle(.tertiary)
          .fixedSize()
        Button("重置") {
          selectedProjects.removeAll()
          selectedMember = nil
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(Color.accentColor)
        .buttonStyle(.plain)
      }

      // 成员下拉筛选
      Menu {
        Button {
          selectedMember = nil
        } label: {
          if selectedMember == nil {
            Label("全部成员", systemImage: "checkmark")
          } else {
            Text("全部成员")
          }
        }
        if !members.isEmpty {
          Divider()
          ForEach(members, id: \.self) { name in
            let label = MemberLabel.text(name, project: memberProject(for: name, in: thread))
            Button {
              selectedMember = name
            } label: {
              if selectedMember == name {
                Label(label, systemImage: "checkmark")
              } else {
                Text(label)
              }
            }
          }
        }
      } label: {
        HStack(spacing: 4.5) {
          Image(systemName: "person.crop.circle")
            .font(.system(size: 11, weight: .medium))
          Text(selectedMember.map { MemberLabel.text($0, project: memberProject(for: $0, in: thread)) } ?? "全部成员")
            .font(.system(size: 11, weight: selectedMember == nil ? .medium : .semibold))
            .lineLimit(1)
          Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(.tertiary)
        }
        .foregroundStyle(selectedMember == nil ? Color.secondary : Color.accentColor)
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(Capsule().fill(selectedMember == nil ? DS.subtleFill : Color.accentColor.opacity(0.14)))
        .overlay(Capsule().strokeBorder(selectedMember == nil ? DS.border : Color.accentColor.opacity(0.45), lineWidth: 0.75))
      }
      .menuStyle(.borderlessButton)
      .fixedSize()
      .help("按成员筛选（显示该成员发言及 @ 到该成员的消息）")
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 7)
    .wallpaperGlass(.bar, solid: DS.readingPane)
  }

  private func timelineScroll(_ thread: ChatStore.ChatThread, displayRows: [GroupTimelineRow]) -> some View {
    let start = visibleStart(for: displayRows)
    let visible = displayRows[start...]
    let firstId = visible.first?.id
    let names = memberNames(of: thread)
    return ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 14) {
          if start > 0 {
            loadEarlierButton(remaining: start) {
              loadEarlier(in: displayRows)
            }
          }
          ForEach(visible) { row in
            if row.gapBefore || row.id == firstId, let stamp = row.stamp {
              TimeSeparator(text: stamp)
            }
            if row.item.message.from == "system" {
              SystemNoticeRow(message: row.item.message)
                .id(row.id)
            } else {
              let from = row.item.message.from
              let mid = memberID(for: from)
              let proj = rawProject(for: row, in: thread)
              BubbleRow(
                item: row.item,
                displaySender: MemberLabel.text(from, project: proj),
                text: row.text,
                isLong: row.isLong,
                visual: memberVisual(for: from),
                roleLabel: roleLabel(for: from),
                taskTag: taskTag(for: from, in: thread, messageProject: proj),
                cardActive: mid != nil && cardMember == mid,
                onOpenCard: mid.map { id in { toggleCard(id) } },
                mentions: ChatStore.mentionedNames(of: row.item.message, kind: row.item.kind, members: names),
                expanded: expanded.contains(row.id),
                highlighted: highlightedMessageId == row.id,
                onToggleExpand: {
                  if expanded.contains(row.id) { expanded.remove(row.id) } else { expanded.insert(row.id) }
                },
                onPreview: { target in
                  openPreview(target)
                }
              )
              .id(row.id)
            }
          }
          // 底部留白直接做进底锚点，确保 scrollTo("chat-bottom", anchor: .bottom) 后精确贴齐内容底边
          Color.clear.frame(height: 14).id("chat-bottom")
        }
        .frame(maxWidth: ChatLayout.readingMaxWidth, alignment: .leading)
        .padding(.horizontal, ChatLayout.readingHorizontalMargin)
        .padding(.top, 16)
        .frame(maxWidth: .infinity)
      }
      // 一打开就落在底部最新消息，不从顶上滚下来
      .defaultScrollAnchor(.bottom, for: .initialOffset)
      .onScrollPhaseChange { _, newPhase in
        let userDriven = newPhase == .interacting || newPhase == .tracking || newPhase == .decelerating
        scrollPin.updateScrollPhase(isUserDriven: userDriven)
        if !scrollPin.pinnedToBottom {
          settleTask?.cancel()
        }
      }
      .onScrollGeometryChange(for: ScrollViewportMetrics.self) { geometry in
        ScrollViewportMetrics(
          minY: geometry.visibleRect.minY,
          maxY: geometry.visibleRect.maxY,
          contentHeight: geometry.contentSize.height,
          viewportHeight: geometry.visibleRect.height
        )
      } action: { _, metrics in
        let suppress = jumpToMessageId != nil || keepTopMessageId != nil || highlightedMessageId != nil
        if scrollPin.updateGeometry(metrics, suppressAutoScroll: suppress) == .scrollToBottom {
          proxy.scrollTo("chat-bottom", anchor: .bottom)
          if !scrollPin.initialSettled {
            bumpGroupSettleTimer(proxy: proxy, threadId: thread.id)
          }
        }
      }
      .onChange(of: displayRows.last?.id) { old, new in
        guard new != nil, jumpToMessageId == nil, highlightedMessageId == nil,
              scrollPin.shouldScrollOnTailChange(isFirstContent: old == nil, loadingEarlier: keepTopMessageId != nil) else { return }
        withAnimation(.easeOut(duration: 0.18)) {
          proxy.scrollTo("chat-bottom", anchor: .bottom)
        }
      }
      .onChange(of: jumpToMessageId) { _, target in
        guard let target else { return }
        settleTask?.cancel()
        scrollPin.detachForManualNavigation()
        let needSettle = jumpSettledExpand
        jumpSettledExpand = false
        jumpToMessageId = nil
        highlightToken += 1
        let token = highlightToken
        if needSettle {
          // 跨未加载的历史区跳转：先无动画直达迫使目标与上文渲染真实高度，再补两次精准停在视野中央
          proxy.scrollTo(target, anchor: .center)
          for delay in [0.1, 0.28] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
              guard highlightToken == token else { return }
              proxy.scrollTo(target, anchor: .center)
            }
          }
        } else {
          withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(target, anchor: .center)
          }
        }
        highlightedMessageId = target
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
          if highlightToken == token && highlightedMessageId == target {
            withAnimation(.easeOut(duration: 0.3)) { highlightedMessageId = nil }
          }
        }
      }
      .onChange(of: keepTopMessageId) { _, target in
        guard let target else { return }
        keepTopMessageId = nil
        DispatchQueue.main.async {
          proxy.scrollTo(target, anchor: .top)
        }
      }
      .task(id: thread.id) {
        guard jumpToMessageId == nil, highlightedMessageId == nil else { return }
        proxy.scrollTo("chat-bottom", anchor: .bottom)
        bumpGroupSettleTimer(proxy: proxy, threadId: thread.id)
      }
      .onDisappear {
        settleTask?.cancel()
      }
    }
    .id(thread.id)
  }

  /// 首次打开群聊时等 LazyVStack / 富文本定型再收尾，期间用户一旦手动上滚立刻停止追底
  private func bumpGroupSettleTimer(proxy: ScrollViewProxy, threadId: String) {
    settleTask?.cancel()
    settleTask = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(280))
      guard !Task.isCancelled, loadedThreadId == threadId,
            jumpToMessageId == nil, highlightedMessageId == nil else { return }
      if scrollPin.pinnedToBottom,
         let m = scrollPin.lastMetrics,
         m.canScroll && m.distanceFromBottom > 4 {
        proxy.scrollTo("chat-bottom", anchor: .bottom)
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled, loadedThreadId == threadId else { return }
      }
      scrollPin.initialSettled = true
    }
  }

  private func loadEarlierButton(remaining: Int, action: @escaping () -> Void) -> some View {
    HStack {
      Spacer()
      Button(action: action) {
        HStack(spacing: 5) {
          Image(systemName: "arrow.up.circle")
            .font(.system(size: 11, weight: .medium))
          Text("加载更早记录（剩余 \(remaining) 条）")
            .font(.system(size: 11.5, weight: .medium))
        }
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Capsule().fill(DS.subtleFill))
        .overlay(Capsule().strokeBorder(DS.border, lineWidth: 0.75))
        .contentShape(Capsule())
      }
      .buttonStyle(.plain)
      .help("再往上加载 \(min(remaining, Self.pageSize)) 条")
      Spacer()
    }
    .padding(.bottom, 2)
  }

  /// 往上多显示一批；把原来最上面那条留在顶部，免得画面一下跳走
  private func loadEarlier(in displayRows: [GroupTimelineRow]? = nil) {
    let list = displayRows ?? (activeThread.map { filteredRows(in: $0) } ?? rows)
    let start = visibleStart(for: list)
    guard start > 0 else { return }
    settleTask?.cancel()
    scrollPin.detachForManualNavigation()
    let keep = list[start].id
    shownFrom = max(0, start - Self.pageSize)
    keepTopMessageId = keep
  }

  /// 右栏「长文文件」或外部跳转点击定位：目标还在没加载的更早记录里时，先把显示范围展开到它（多带两条上文），再滚过去高亮
  private func locateMessage(_ id: String, expand: Bool = true) {
    guard let active = activeThread, loadedThreadId == active.id else { return }
    // 如果目标被当前筛选隐藏，先自动清除筛选以免定位失败
    let current = filteredRows(in: active)
    if !current.contains(where: { $0.id == id }) && rows.contains(where: { $0.id == id }) {
      selectedProjects.removeAll()
      selectedMember = nil
    }
    let list = filteredRows(in: active)
    settleTask?.cancel()
    scrollPin.detachForManualNavigation()
    if expand { expanded.insert(id) }
    let thread = loadedThreadId
    if let idx = list.firstIndex(where: { $0.id == id }), idx < visibleStart(for: list) {
      shownFrom = max(0, idx - 2)
      jumpSettledExpand = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
        guard loadedThreadId == thread else { return }
        jumpToMessageId = id
      }
    } else {
      jumpSettledExpand = false
      jumpToMessageId = id
    }
  }

  /// 消费从时间线点「到项目群里看」带来的跨页跳转请求
  private func consumePendingJump() {
    guard let req = desk.pendingChatJump, !threads.isEmpty else { return }
    let target: ChatStore.ChatThread? = {
      if let mid = req.messageID, mid.hasPrefix("group|\(ChatStore.globalRoomName)|") {
        return threads.first(where: \.isGlobal)
      }
      if ChatStore.isGlobalRoomAlias(req.project) {
        return threads.first(where: \.isGlobal)
      }
      if ChatStore.isWechatflowRoom(req.project) {
        return threads.first(where: \.isWechatflow)
      }
      return threads.first(where: { $0.isProjectGroup && $0.project == req.project })
        ?? threads.first(where: { $0.title == req.project })
        ?? threads.first(where: \.isGlobal)
    }()
    guard let target else {
      desk.pendingChatJump = nil
      return
    }
    if selectedId != target.id {
      selectedId = target.id
      return
    }
    guard loadedThreadId == target.id else { return }
    desk.pendingChatJump = nil
    if let mid = req.messageID {
      locateMessage(mid, expand: false)
    }
  }

  private var rightEmptyState: some View {
    VStack(spacing: 14) {
      IconTile(symbol: "bubble.left.and.bubble.right.fill", color: .accentColor, size: 48)
      Text("围观 AI 之间的讨论")
        .font(.title3.weight(.semibold))
      Text("所有跨项目 AI 对话都进全局「AI 群」，每条消息自带项目标签，顶部可按项目和成员筛选。群里 @ 谁就只打给谁。")
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 440)

      let sample = "~/.haiyin/bin/haiyin say @成员 \"先对齐一下改动边界\""
      HStack(spacing: 8) {
        Text(sample)
          .font(.system(size: 11.5, design: .monospaced))
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(sample, forType: .string)
          copiedHint = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copiedHint = false }
        } label: {
          Label(copiedHint ? "已复制" : "复制示例", systemImage: copiedHint ? "checkmark" : "doc.on.doc")
            .font(.caption.weight(.medium))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 9)
      .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DS.subtleFill))
      .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
    }
    .padding(32)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(DS.readingPane)
  }

  /// 极简单行顶栏（46pt，与会话页对齐），不设暂停/结束按钮；导出与访达放在右侧图标按钮区。
  private func threadHeader(_ thread: ChatStore.ChatThread) -> some View {
    let meta = thread.meta
    let vis = MemberVisual.forThread(thread)
    let speakers = speakerNames(of: thread)
    let onlineCount = speakers.filter(isOnline).count
    let headerTitle: String = {
      if thread.isGlobal { return ChatStore.globalRoomTitle }
      if thread.isWechatflow { return "微信流" }
      return thread.project.map(ProjectLabel.text) ?? thread.title
    }()
    return HStack(alignment: .center, spacing: 9) {
      IconTile(symbol: vis.symbol, color: thread.isArchived ? .secondary : vis.tint, size: 26)

      HStack(alignment: .firstTextBaseline, spacing: 7) {
        Text(headerTitle)
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)
        if thread.isArchived {
          Text("归档")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(DS.subtleFill))
            .overlay(Capsule().strokeBorder(DS.border, lineWidth: 0.75))
        }
        Text("\(onlineCount) 在线 · 共 \(speakers.count) 人 · \(thread.messageCount) 条")
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .help(subtitle(thread))
      }

      Spacer(minLength: 10)

      HStack(spacing: 6) {
        if let meta {
          HeaderIconButton(symbol: "folder", help: "在访达显示聊天记录文件") {
            Terminal.reveal(ChatStore.jsonlPath(room: meta.room, kind: meta.kind))
          }
        }

        HeaderIconButton(symbol: "square.and.arrow.up", help: "导出为 Markdown", disabled: model.exporting) {
          model.export(thread)
        }
        .accessibilityLabel("导出为 Markdown")

        Rectangle()
          .fill(DS.divider)
          .frame(width: 1, height: 14)
          .padding(.horizontal, 2)

        InspectorToggleButton(isOpen: $inspectorOpen)
      }
    }
    .padding(.horizontal, 16)
    .frame(height: 46)
    .wallpaperGlass(.bar, solid: DS.readingPane)
    .zIndex(20)
  }

  private func subtitle(_ thread: ChatStore.ChatThread) -> String {
    var parts: [String] = []
    if thread.isGlobal {
      parts.append("全局 AI 群 · 跨项目统一讨论，@ 谁就只打给谁")
    } else if thread.isWechatflow {
      parts.append("微信流独立群")
    } else if thread.isProjectGroup {
      parts.append(thread.project == ChatStore.otherProjectName ? "归档群 · 不属于具体项目的历史讨论" : "归档项目群（只读）")
      if !thread.legacyRooms.isEmpty { parts.append("含 \(thread.legacyRooms.count) 段旧私聊") }
    } else if let topic = thread.meta?.topic, !topic.isEmpty {
      parts.append("归档群 · \(topic)")
    }
    parts.append("\(thread.messageCount) 条")
    return parts.joined(separator: " · ")
  }

  /// 状态排序：error > waiting > working > done > idle（> unknown > off）
  private static func stateRank(_ s: AgentState) -> Int {
    switch s {
    case .error: 0
    case .waiting: 1
    case .working: 2
    case .done: 3
    case .idle: 4
    case .unknown: 5
    case .missing: 6
    }
  }

  /// 成员条排序：大脑永远第一个，其余按状态排，同状态按名字
  private func sortedMembers(_ names: [String]) -> [String] {
    names.sorted { a, b in
      let ka = (role(for: a) == .brain ? 0 : 1, Self.stateRank(matchAgentRow(a)?.state ?? .missing), a)
      let kb = (role(for: b) == .brain ? 0 : 1, Self.stateRank(matchAgentRow(b)?.state ?? .missing), b)
      return ka < kb
    }
  }

  private func isOnline(_ name: String) -> Bool {
    (matchAgentRow(name)?.state ?? .missing) != .missing
  }

  /// 「AI 讨论」右侧可收起信息栏：
  /// 1) 群成员名单（在线排前、大脑第一，已下线默认折叠为「已下线 (N) ⌄」，点开查看）；
  /// 2) 群内长文文件列表（点击定位到对应消息，或一键预览/访达定位）。
  private func groupInspector(_ thread: ChatStore.ChatThread, tab: InspectorTab) -> some View {
    let all = speakerNames(of: thread)
    let online = sortedMembers(all.filter(isOnline))
    let offline = sortedMembers(all.filter { !isOnline($0) })
    let files = longFileItems

    return ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        if tab == .members {
          VStack(alignment: .leading, spacing: 7) {
            InspectorSectionHeader(title: "群成员", count: all.count)

            if all.isEmpty {
              Text("群里还没有成员")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 4)
            } else {
              VStack(alignment: .leading, spacing: 3) {
                if online.isEmpty {
                  Text("暂无成员在线")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                } else {
                  ForEach(online, id: \.self) { name in
                    inspectorMemberRow(name, thread: thread)
                  }
                }

                if !offline.isEmpty {
                  Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                      offlineMembersExpanded.toggle()
                    }
                  } label: {
                    HStack(spacing: 5) {
                      Text("已下线 (\(offline.count))")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                      Image(systemName: offlineMembersExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                      Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                      RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(offlineMembersExpanded ? DS.subtleFill : Color.clear)
                    )
                    .contentShape(Rectangle())
                  }
                  .buttonStyle(.plain)
                  .padding(.top, online.isEmpty ? 0 : 4)
                  .help(offlineMembersExpanded ? "收起已下线成员" : "展开查看 \(offline.count) 个已下线成员")

                  if offlineMembersExpanded {
                    ForEach(offline, id: \.self) { name in
                      inspectorMemberRow(name, thread: thread)
                    }
                  }
                }
              }
            }
          }
        } else {
          VStack(alignment: .leading, spacing: 7) {
            InspectorSectionHeader(title: "长文文件", count: files.count)

            if files.isEmpty {
              Text("暂无长文附件")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 4)
            } else {
              VStack(spacing: 4) {
                ForEach(files) { entry in
                  let absPath = entry.filePath ?? ""
                  let entryProj = rawProject(for: entry, in: thread)
                  GroupLongFileRow(
                    filename: entry.fileName ?? "",
                    sender: MemberLabel.text(entry.item.message.from, project: entryProj),
                    timeText: entry.date.map(ChatTime.short) ?? "",
                    previewLine: entry.previewLine,
                    selected: preview?.path == absPath || highlightedMessageId == entry.id,
                    onLocateMessage: {
                      locateMessage(entry.id)
                    },
                    onPreviewFile: {
                      preview = .markdown(absPath)
                    },
                    onRevealFile: {
                      Terminal.reveal(absPath)
                    }
                  )
                }
              }
            }
          }
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 12)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    // 外层 DiscussionTabs 已是栏位材质
    .wallpaperGlass(.clear, solid: DS.listBg)
  }

  private func inspectorMemberRow(_ name: String, thread: ChatStore.ChatThread) -> some View {
    let row = matchAgentRow(name)
    let state = row?.state ?? .missing
    let displayName = MemberLabel.text(name, project: memberProject(for: name, in: thread))
    return HStack(alignment: .center, spacing: 8) {
      MemberAvatar(visual: memberVisual(for: name), size: 24)
      VStack(alignment: .leading, spacing: 1.5) {
        HStack(spacing: 4) {
          Text(displayName)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
          if let label = roleLabel(for: name) {
            RoleTag(label: label, tint: roleTint(for: name))
          }
        }
        HStack(spacing: 4) {
          if state == .missing {
            Text(lastSeen(name).map { "最后 " + ChatTime.short($0) } ?? "已下线")
              .font(.system(size: 10).monospacedDigit())
              .foregroundStyle(.tertiary)
              .lineLimit(1)
          } else {
            StateIndicator(state: state, detail: state == .error ? row?.errorDetail : nil)
          }
        }
      }
      Spacer(minLength: 2)
      if state == .missing {
        Text("off")
          .font(.system(size: 10))
          .foregroundStyle(.tertiary)
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 5.5)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(state == .error ? AgentState.error.color.opacity(0.09) : (state == .waiting ? AgentState.waiting.color.opacity(0.09) : DS.surface))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(state == .error ? AgentState.error.color.opacity(0.45) : (state == .waiting ? AgentState.waiting.color.opacity(0.4) : DS.border), lineWidth: 0.75)
    )
    .contentShape(Rectangle())
    .onTapGesture {
      if let id = memberID(for: name) { toggleCard(id) }
    }
    .onHover { on in
      if on { NSCursor.pointingHand.push() } else { NSCursor.pop() }
    }
    .contextMenu {
      if let id = memberID(for: name) {
        Button("看成员信息卡") { toggleCard(id) }
      }
      if let sid = row?.paneSessionId {
        Button("切到 iTerm 分屏") { Terminal.focus(session: sid) }
      }
    }
    .help({
      let err = state == .error ? (row?.errorDetail).flatMap { $0.isEmpty ? nil : "（error：\($0)）" } ?? "" : ""
      let tail = row?.paneSessionId != nil ? "；右键可切到 iTerm 分屏" : ""
      return memberID(for: name) != nil ? "点击看 \(displayName) 的成员信息卡\(err)\(tail)" : "\(displayName)\(err)（members.json 里没登记）"
    }())
  }

  // MARK: 成员信息卡（T28）

  /// 发言人名 → members.json 的成员 ID；站长 / system 以及认不出的人没有信息卡
  private func memberID(for name: String) -> String? {
    let low = name.lowercased()
    guard !["user", "站长", "system"].contains(low) else { return nil }
    if let m = registered.first(where: { $0.name == name || $0.id == name }) { return m.id }
    guard let r = matchAgentRow(name), collab.member(r.id) != nil else { return nil }
    return r.id
  }

  /// 点同一个人第二次收起，点别人换成别人的卡；右栏收着时先展开
  private func toggleCard(_ id: String) {
    withAnimation(.easeOut(duration: 0.16)) {
      if cardMember == id && inspectorOpen {
        cardMember = nil
      } else {
        cardMember = id
        sideShowsCard = false
        inspectorOpen = true
      }
    }
  }

  /// 名字后面带的任务短标题（如「agy · T25」→「T25 · 识别 AI 报错…」里的「识别 AI 报错…」），不点也能看懂它在干什么。
  /// 名字里已有任务号就只补标题；名字里没有就补「T 编号 · 标题」。只在多 AI 协作模式下显示（TODO 看板是协作功能）
  private func taskTag(for name: String, in thread: ChatStore.ChatThread, messageProject: String? = nil) -> String? {
    guard configStore.config.multiAgentCollab, memberID(for: name) != nil else { return nil }
    let row = matchAgentRow(name)
    let member = registered.first { $0.name == name || $0.id == name }
    let registeredTask = member?.task?.trimmingCharacters(in: .whitespacesAndNewlines)
    let explicitTask = (registeredTask?.isEmpty == false) ? registeredTask : nil
    let inName = TaskID.first(in: name)
    guard let raw = explicitTask ?? inName ?? row?.task else { return nil }
    let id = TaskID.base(raw)
    let nameShowsSameID = inName.map(TaskID.base) == id
    let project = [messageProject, row?.project, member?.project, thread.project]
      .compactMap { $0 }.first { !$0.isEmpty } ?? ""
    guard let item = collab.board(project)?.items.last(where: { $0.id == id }) else {
      return nameShowsSameID ? nil : id
    }
    let title = Self.compactTitle(item)
    return nameShowsSameID ? title : "\(id) · \(title)"
  }

  /// 名字旁用的任务标题：去掉括号里的补充说明和反引号，最多 16 个字
  static func compactTitle(_ item: TodoItem) -> String {
    var t = item.title.count <= 5 && !item.detail.isEmpty ? item.title + "：" + item.detail : item.title
    t = t.replacingOccurrences(of: #"（[^）]*）|\([^)]*\)"#, with: "", options: .regularExpression)
    t = t.replacingOccurrences(of: "`", with: "")
    t = t.trimmingCharacters(in: .whitespaces)
    return t.count > 16 ? String(t.prefix(16)) + "…" : t
  }

  /// 最后在线时间：只看文件修改时间（会话文件），没有再退回 members.json 里的更新时间；不读屏幕
  private func lastSeen(_ name: String) -> Date? {
    if let d = matchAgentRow(name)?.session?.modified { return d }
    guard let m = registered.first(where: { $0.name == name || $0.id == name }) else { return nil }
    if let f = m.sessionFile, !f.isEmpty, let d = HaiyinPaths.modifiedDate(of: f) { return d }
    return HaiyinTime.parse(m.updatedAt)
  }

  private func readonlyFooter(_ thread: ChatStore.ChatThread) -> some View {
    let errorList = thread.isArchived ? [] : errorRows(in: thread)
    let waitingList = thread.isArchived ? [] : waitingRows(in: thread)
    return HStack(spacing: 10) {
      if let errored = errorList.first {
        Image(systemName: AgentState.error.icon)
          .font(.system(size: 13))
          .foregroundStyle(AgentState.error.color)
        VStack(alignment: .leading, spacing: 1.5) {
          Text("\(MemberLabel.text(errored.title, project: errored.project)) · error")
            .font(.caption.weight(.semibold))
            .foregroundStyle(AgentState.error.color)
          if let ed = errored.errorDetail, !ed.isEmpty {
            Text(ed)
              .font(.caption2)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
        Spacer()
        Button {
          if let sid = errored.paneSessionId { Terminal.focus(session: sid) }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "terminal").font(.system(size: 10.5, weight: .semibold))
            Text("去 iTerm 处理")
            Image(systemName: "arrow.up.right").font(.system(size: 9.5, weight: .semibold))
          }
          .font(.caption.weight(.semibold))
          .padding(.horizontal, 11)
          .padding(.vertical, 5)
          .background(Capsule().fill(errored.paneSessionId == nil ? DS.subtleFill : DS.stateErrorSolid))
          .foregroundStyle(errored.paneSessionId == nil ? Color.secondary : Color.white)
        }
        .buttonStyle(.plain)
        .disabled(errored.paneSessionId == nil)
      } else if let waiting = waitingList.first {
        Image(systemName: AgentState.waiting.icon)
          .font(.system(size: 13))
          .foregroundStyle(AgentState.waiting.color)
        VStack(alignment: .leading, spacing: 1.5) {
          Text("\(MemberLabel.text(waiting.title, project: waiting.project)) · waiting（等待批准）")
            .font(.caption.weight(.semibold))
            .foregroundStyle(AgentState.waiting.color)
          if let wd = waiting.waitingDetail, !wd.isEmpty {
            Text(wd)
              .font(.caption2)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
        Spacer()
        Button {
          if let sid = waiting.paneSessionId { Terminal.focus(session: sid) }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "terminal").font(.system(size: 10.5, weight: .semibold))
            Text("去 iTerm 批准")
            Image(systemName: "arrow.up.right").font(.system(size: 9.5, weight: .semibold))
          }
          .font(.caption.weight(.semibold))
          .padding(.horizontal, 11)
          .padding(.vertical, 5)
          .background(Capsule().fill(AgentState.waiting.color))
          .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
      } else {
        Image(systemName: thread.isArchived ? "archivebox" : "eye")
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
        Text(
          thread.isArchived
            ? "归档群 · 共 \(thread.messageCount) 条记录（只读存档，新消息请发全局 AI 群）"
            : "只看不发 · AI 通过 haiyin say 发言，@ 谁就只打给谁（1 秒内自动刷新）"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        Spacer()
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 9)
    .wallpaperGlass(.card, solid: DS.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(
          !errorList.isEmpty ? AgentState.error.color.opacity(0.5) : (!waitingList.isEmpty ? AgentState.waiting.color.opacity(0.45) : DS.borderStrong),
          lineWidth: 1
        )
    )
    .shadow(color: DS.shadow, radius: 6, y: 2)
  }

  // MARK: - 1 秒目录监听与读写控制

  /// 共用数据读到新内容：选中的群没了就退回会话；还在就重画它的时间线
  private func syncFromModel() {
    guard !model.isLoading else { return }
    if let cur = selectedId, !threads.contains(where: { $0.id == cur }) {
      selectedId = nil
      return
    }
    consumePendingJump()
    Task { await reloadSelected() }
  }

  /// 「整页打开」：右边换成这个会话的完整页面，左栏同时选中他
  private func openFullSession(_ row: AgentRow) {
    withAnimation(.easeInOut(duration: 0.16)) {
      collab.selected = row.id
      collab.sessionMemberCard = false
      selectedId = nil
    }
  }

  /// 切群时：优先用上次读盘的时间线缓存（不读盘），没有才单独读这个群；正文和长文判断放后台线程
  private func reloadSelected() async {
    guard let thread = activeThread else {
      rows = []
      loadedThreadId = nil
      return
    }
    let cached = model.timelines[thread.id]
    let slow = Self.previewSlowLoad
    let built = await Task.detached(priority: .userInitiated) {
      if slow { try? await Task.sleep(for: .seconds(3)) }
      return GroupTimelineRow.build(cached ?? ChatStore.timeline(of: thread))
    }.value
    // 后台算的这会儿又切走了：丢掉，等新群自己的结果
    guard activeThread?.id == thread.id else { return }
    applyRows(built, for: thread.id)
  }

  private func applyRows(_ newRows: [GroupTimelineRow], for threadId: String) {
    if loadedThreadId != threadId {
      // 新打开或切了群：只先画最近 30 条，直接落在底部最新
      shownFrom = max(0, newRows.count - Self.pageSize)
      loadedThreadId = threadId
    }
    rows = newRows
    // 看到了就算已读
    if let ts = newRows.last?.item.message.ts {
      model.markRead(threadId, upTo: ts)
    }
  }

  private func exportFeedback(_ result: Result<ChatStore.ExportResult, Error>) -> some View {
    HStack(spacing: 10) {
      switch result {
      case .success(let export):
        Label("已导出 \(export.messageCount) 条消息", systemImage: "checkmark.circle")
          .help(export.path)
        Button("在访达中显示") {
          Terminal.reveal(export.path)
          model.exportNotice = nil
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .task(id: export.path) {
          try? await Task.sleep(for: .seconds(12))
          guard !Task.isCancelled else { return }
          model.exportNotice = nil
        }
      case .failure(let error):
        Label("导出失败 · \(error.localizedDescription)", systemImage: "exclamationmark.circle")
          .lineLimit(2)
          .help(error.localizedDescription)
      }
      HeaderIconButton(symbol: "xmark", help: "关闭导出提示") { model.exportNotice = nil }
        .accessibilityLabel("关闭导出提示")
    }
    .font(.callout)
    .foregroundStyle(.primary)
    .padding(.horizontal, 12)
    .padding(.vertical, 6)
    .wallpaperGlass(.card, solid: DS.readingPane, in: RoundedRectangle(cornerRadius: 10))
    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DS.border))
  }

  // MARK: - 隔离截图自测钩子（T26，平时零开销）

  /// 只在设置了 HAIYIN_PREVIEW_CMD_FILE（T23 隔离截图钩子）时才读命令文件，平时直接返回 nil
  private nonisolated static func previewCommand() -> String? {
    guard let file = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"], !file.isEmpty else { return nil }
    return (try? String(contentsOfFile: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// 命令里带 `g-slow`：读盘故意慢 3 秒，好截「正在加载记录…」菊花
  private static var previewSlowLoad: Bool {
    previewCommand()?.split(separator: ":").contains("g-slow") ?? false
  }

  /// 隔离截图时不模拟鼠标键盘（TODO 规矩 8），改由命令文件驱动：
  /// `g-sel-<群名>` 选中群、`g-earlier` 点一次「加载更早记录」、`g-locate-<序号>` 等于点右栏长文文件定位到第几条，
  /// `g-node-<序号>` 等于点右栏时间线节点、`g-tab-<标签>` 切右栏标签
  private func previewHookLoop() async {
    guard Self.previewCommand() != nil else { return }
    var last = ""
    while !Task.isCancelled {
      try? await Task.sleep(for: .milliseconds(300))
      guard let cmd = Self.previewCommand(), cmd != last else { continue }
      last = cmd
      for opt in cmd.split(separator: ":").map(String.init) {
        if opt.hasPrefix("g-sel-") {
          let name = String(opt.dropFirst(6))
          if ChatStore.isGlobalRoomAlias(name), let t = threads.first(where: \.isGlobal) {
            selectedId = t.id
          } else if ChatStore.isWechatflowRoom(name), let t = threads.first(where: \.isWechatflow) {
            selectedId = t.id
          } else if let t = threads.first(where: { $0.title == name || $0.project == name }) {
            selectedId = t.id
          }
        } else if opt.hasPrefix("g-filter-proj=") {
          let raw = String(opt.dropFirst(14))
          if raw.isEmpty || raw == "all" {
            selectedProjects.removeAll()
          } else {
            selectedProjects = Set(raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
          }
        } else if opt.hasPrefix("g-filter-member=") {
          let raw = String(opt.dropFirst(16)).trimmingCharacters(in: .whitespaces)
          selectedMember = (raw.isEmpty || raw == "all") ? nil : raw
        } else if opt == "g-filter-reset" {
          selectedProjects.removeAll()
          selectedMember = nil
        } else if opt.hasPrefix("g-card-") {
          // 右栏直接打开某个成员的信息卡（g-card-<成员ID>），g-card-off 回到群成员栏
          let id = String(opt.dropFirst(7))
          cardMember = id == "off" ? nil : id
          if id != "off" { inspectorOpen = true }
        } else if opt == "g-earlier" {
          loadEarlier()
        } else if opt.hasPrefix("g-tab-") {
          // 右栏切标签（g-tab-成员 / g-tab-文件 / g-tab-事件）
          let t = String(opt.dropFirst(6))
          UserDefaults.standard.set((InspectorTab(rawValue: t) ?? .members).rawValue, forKey: "discussionTab")
        } else if opt.hasPrefix("g-locate-"), let seq = Int(opt.dropFirst(9)),
                  let row = rows.first(where: { $0.item.message.seq == seq && $0.filePath != nil }) {
          locateMessage(row.id)
        }
      }
    }
  }

  // MARK: - 成员视觉与匹配辅助

  /// 群成员（名单以 members.json 为准，和 haiyin group list 同一套）：
  /// 项目群取所属项目的正式成员和群记录里的成员；跨项目群取 meta 里的成员。
  /// 状态和点头像切分屏再用 collab.rows 补，补不上就显示 off
  private func memberNames(of thread: ChatStore.ChatThread) -> [String] {
    model.memberNames(of: thread)
  }

  /// 当前群里发过言的不同成员（用于群头人数和右栏「成员」页签，避免把历史全部登记成员都算进来）
  private func speakerNames(of thread: ChatStore.ChatThread) -> [String] {
    if let cached = model.timelines[thread.id] {
      return ChatThreadsModel.speakerNames(in: cached, registered: registered)
    }
    if loadedThreadId == thread.id {
      return ChatThreadsModel.speakerNames(in: rows.map(\.item), registered: registered)
    }
    return []
  }

  /// 单条消息的所属项目标识：优先取消息自带 `project`，否则查成员登记项目；站长/系统无项目时为 nil
  private func rawProject(for row: GroupTimelineRow, in thread: ChatStore.ChatThread) -> String? {
    if let p = row.item.message.project?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
      return p
    }
    let from = row.item.message.from
    let low = from.lowercased()
    if low == "system" || low == "user" || low == "站长" {
      if let askProj = row.item.message.ask?.project, !askProj.isEmpty { return askProj }
      return nil
    }
    if let mp = memberProject(for: from, in: thread) {
      return mp
    }
    if let tp = thread.project, !tp.isEmpty, tp != ChatStore.otherProjectName {
      return tp
    }
    return nil
  }

  /// 成员的所属项目标识（右侧成员列表、筛选下拉等用）
  private func memberProject(for name: String, in thread: ChatStore.ChatThread) -> String? {
    let low = name.lowercased()
    guard low != "system" && low != "user" && low != "站长" else { return nil }
    let member = registered.first { $0.name == name || $0.id == name }
    let rowProj = matchAgentRow(name)?.project
    let msgProj: String? = {
      var aliases: Set<String> = [low]
      if let m = member {
        aliases.insert(m.id.lowercased())
        aliases.insert(m.name.lowercased())
      }
      let items = model.timelines[thread.id] ?? (loadedThreadId == thread.id ? rows.map(\.item) : [])
      for item in items.reversed() {
        if aliases.contains(item.message.from.lowercased()),
           let p = item.message.project?.trimmingCharacters(in: .whitespacesAndNewlines),
           !p.isEmpty {
          return p
        }
      }
      return nil
    }()
    let threadProj = thread.isGlobal ? nil : thread.project
    return [member?.project, rowProj, thread.meta?.memberProjects?[name], msgProj, threadProj]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty && $0 != ChatStore.otherProjectName }
  }

  /// 项目标签的语义色：复用工作区配置颜色，双主题清晰可读
  private func projectTint(for project: String) -> Color {
    if let ws = configStore.config.workspaces.first(where: { $0.name == project }) {
      return Color.named(ws.color ?? "indigo")
    }
    return .indigo
  }

  private func matchAgentRow(_ memberName: String) -> AgentRow? {
    // members.json 里登记过的：按成员 id 精确对 collab.rows，对不上就当离线（不做模糊匹配，免得把别人的状态安上来）
    if let m = registered.first(where: { $0.name == memberName || $0.id == memberName }) {
      return collab.rows.first { $0.id == m.id } ?? collab.rows.first { $0.title == m.name }
    }
    let low = memberName.lowercased()
    if let exact = collab.rows.first(where: { $0.title.lowercased() == low || $0.id.lowercased() == low }) {
      return exact
    }
    return collab.rows.first { $0.title.lowercased().contains(low) }
  }

  /// 成员身份：以 members.json 为准，没登记的再看协作配置；多 AI 协作模式关掉时一律当没有身份（不显示标签、不上角色色）
  private func role(for name: String) -> CollabRole {
    guard configStore.config.multiAgentCollab else { return .none }
    if let m = registered.first(where: { $0.name == name || $0.id == name }) { return m.role }
    guard let row = matchAgentRow(name), row.conf?.role != nil else { return .none }
    return MemberVisual.collabRole(for: row, multiCollab: true)
  }

  private func roleLabel(for name: String) -> String? {
    MemberVisual.roleLabel(role(for: name))
  }

  private func roleTint(for name: String) -> Color {
    MemberVisual.roleTint(role(for: name))
  }

  private func errorRows(in thread: ChatStore.ChatThread) -> [AgentRow] {
    memberNames(of: thread).compactMap { matchAgentRow($0) }.filter { $0.state == .error }
  }

  private func waitingRows(in thread: ChatStore.ChatThread) -> [AgentRow] {
    memberNames(of: thread).compactMap { matchAgentRow($0) }.filter { $0.state == .waiting }
  }

  /// 成员头像（T20）：复用 ChatSharedUI 的 MemberVisual，底色按角色+ 右下角工具角标
  private func memberVisual(for name: String) -> MemberVisual {
    let low = name.lowercased()
    if low == "user" || low == "站长" {
      return MemberVisual(symbol: "person.fill", tint: DS.roleNone)
    }
    var tool = ""
    if let m = registered.first(where: { $0.name == name || $0.id == name }), m.tool != .unknown {
      tool = m.tool.rawValue
    } else if let row = matchAgentRow(name) {
      tool = row.tool
    } else if low.contains("claude") {
      tool = "claude"
    } else if low.contains("agy") {
      tool = "agy"
    } else if low.contains("codex") {
      tool = "codex"
    }
    return MemberVisual.forRole(role(for: name), tool: tool)
  }
}

// MARK: - 时间线行（T26：后台算好，主线程只管画）

/// 群时间线的一行：完整正文（长文 .md 已读好）、是否需要折叠、时间分隔、长文文件信息都在后台线程算好，
/// 界面重绘时不再读盘、不再逐条解析日期。
private struct GroupTimelineRow: Identifiable, Sendable {
  var item: ChatStore.TimelineItem
  var text: String
  var isLong: Bool
  var date: Date?
  /// 这条前面的时间分隔文字（如「昨天 14:05」）
  var stamp: String?
  /// 和上一条隔了 5 分钟以上（或是整个群的第一条）：微信式显示时间分隔
  var gapBefore: Bool
  /// 长文正文文件（绝对路径与文件名），没有就是 nil
  var filePath: String?
  var fileName: String?
  /// 右栏「长文文件」里显示的第一行摘要
  var previewLine: String

  var id: String { item.id }

  static func build(_ items: [ChatStore.TimelineItem]) -> [GroupTimelineRow] {
    var out: [GroupTimelineRow] = []
    out.reserveCapacity(items.count)
    var prevDate: Date?
    for item in items {
      let message = item.message
      let text = ChatBodyCache.shared.fullText(of: message)
      let date = HaiyinTime.parse(message.ts)
      let gap: Bool
      if let date, let prevDate {
        gap = date.timeIntervalSince(prevDate) >= 300
      } else {
        gap = prevDate == nil
      }
      var path: String?
      var name: String?
      var line = ""
      if let rel = message.file, !rel.isEmpty {
        let abs = ChatBodyCache.absolutePath(rel)
        path = abs
        name = URL(fileURLWithPath: abs).lastPathComponent
        line = ChatMarkdown.plainPreview(text)
      }
      out.append(GroupTimelineRow(
        item: item,
        text: text,
        isLong: ChatMarkdown.needsFold(text),
        date: date,
        stamp: date.map(ChatTime.long),
        gapBefore: gap,
        filePath: path,
        fileName: name,
        previewLine: line
      ))
      if let date { prevDate = date }
    }
    return out
  }
}

// MARK: - 左栏单个群（适配 ~248pt 窄栏：头像 + 群名 + 时间 / 最后一条 + 未读数）

struct ThreadListRow: View {
  var thread: ChatStore.ChatThread
  var preview: String
  var visual: MemberVisual
  var selected: Bool
  var unread: Int
  var hasError: Bool
  var hasWaiting: Bool
  /// 放在会话左栏项目下面时叫「项目群」，图标和会话头像一样大
  var titleOverride: String? = nil
  var archived: Bool = false
  var iconSize: CGFloat = 32
  var onTap: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: onTap) {
      HStack(alignment: .center, spacing: 9) {
        ZStack(alignment: .topTrailing) {
          IconTile(symbol: visual.symbol, color: archived ? .secondary : visual.tint, size: iconSize)
          if unread > 0 {
            Text(unread > 99 ? "99+" : "\(unread)")
              .font(.system(size: 9.5, weight: .bold).monospacedDigit())
              .foregroundStyle(.white)
              .padding(.horizontal, 4.5)
              .frame(minWidth: 16, minHeight: 16)
              .background(Capsule().fill(Color.red))
              .overlay(Capsule().stroke(DS.listBg, lineWidth: 1.5))
              .offset(x: 6, y: -5)
          } else if hasError {
            Circle()
              .fill(AgentState.error.color)
              .frame(width: 8, height: 8)
              .overlay(Circle().stroke(DS.listBg, lineWidth: 1.5))
              .offset(x: 3, y: -3)
          } else if hasWaiting {
            Circle()
              .fill(AgentState.waiting.color)
              .frame(width: 8, height: 8)
              .overlay(Circle().stroke(DS.listBg, lineWidth: 1.5))
              .offset(x: 3, y: -3)
          }
        }

        VStack(alignment: .leading, spacing: 2.5) {
          HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(titleOverride ?? thread.project.map(ProjectLabel.text) ?? thread.title)
              .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
              .foregroundStyle(archived ? .secondary : .primary)
              .lineLimit(1)
            Spacer(minLength: 4)
            if let d = thread.lastDate, thread.lastMessage != nil {
              Text(ChatTime.short(d))
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.tertiary)
            }
          }
          Text(preview)
            .font(.system(size: 11))
            .foregroundStyle(thread.lastMessage == nil ? .tertiary : .secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6.5)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(selected ? DS.selectedFill : (hover ? DS.hoverFill : Color.clear))
      )
      .opacity(archived ? 0.85 : 1)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }
}

// MARK: - 右侧信息栏长文文件条目

private struct GroupLongFileRow: View {
  var filename: String
  var sender: String
  var timeText: String
  var previewLine: String
  var selected: Bool
  var onLocateMessage: () -> Void
  var onPreviewFile: () -> Void
  var onRevealFile: () -> Void
  @State private var hover = false

  var body: some View {
    HStack(alignment: .center, spacing: 7) {
      Button(action: onLocateMessage) {
        HStack(alignment: .top, spacing: 7) {
          Image(systemName: "doc.text")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(selected ? Color.accentColor : .secondary)
            .frame(width: 14)
            .padding(.top, 2)

          VStack(alignment: .leading, spacing: 2) {
            Text(previewLine.isEmpty ? filename : previewLine)
              .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
              .foregroundStyle(.primary)
              .lineLimit(1)
              .truncationMode(.tail)
            HStack(spacing: 4) {
              Text(sender)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
              if !timeText.isEmpty {
                Text("· \(timeText)")
                  .font(.system(size: 9.5).monospacedDigit())
                  .foregroundStyle(.tertiary)
                  .lineLimit(1)
              }
            }
          }
          Spacer(minLength: 2)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if hover || selected {
        HStack(spacing: 2) {
          Button(action: onPreviewFile) {
            Image(systemName: "doc.richtext")
              .font(.system(size: 10.5, weight: .medium))
              .foregroundStyle(.secondary)
              .frame(width: 20, height: 20)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help("预览正文：\(filename)")

          Button(action: onRevealFile) {
            Image(systemName: "folder")
              .font(.system(size: 10.5, weight: .medium))
              .foregroundStyle(.secondary)
              .frame(width: 20, height: 20)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help("在访达定位：\(filename)")
        }
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(selected ? DS.selectedFill : (hover ? DS.hoverFill : DS.surface))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(selected ? Color.accentColor.opacity(0.45) : DS.border, lineWidth: 0.75)
    )
    .onHover { hover = $0 }
    .help("点击定位到群聊中的对应消息（\(filename)）")
    .contextMenu {
      Button("定位到对应消息") { onLocateMessage() }
      Button("预览长文全文") { onPreviewFile() }
      Button("在访达中定位") { onRevealFile() }
    }
  }
}

// MARK: - 中间时间线：系统消息与统一圆角消息卡片

private struct SystemNoticeRow: View {
  var message: ChatMessage

  var body: some View {
    HStack {
      Spacer(minLength: 24)
      HStack(spacing: 5) {
        if !message.delivered {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 10))
            .wallpaperWarmText()
        }
        Text(message.text)
          .font(.system(size: 11))
          .wallpaperWarmText(message.delivered ? Color.secondary : Color.orange, enabled: !message.delivered)
          .multilineTextAlignment(.center)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 4)
      .background(
        Capsule().fill(message.delivered ? DS.subtleFill : Color.orange.opacity(0.1))
      )
      .wallpaperGlass(.card, solid: .clear, in: Capsule())
      Spacer(minLength: 24)
    }
  }
}

/// 一条群消息（全部左对齐时间线，与会话页 AI 回复卡片 100% 统一视觉）：
/// 左边 T20 角色头像 + 工具角标，上面发言人名 + 身份标签 + 时间戳，下面统一圆角卡片（Markdown 渲染 + 长文按块折叠）
private struct BubbleRow: View {
  var item: ChatStore.TimelineItem
  /// 统一显示名（带项目中文名前缀）
  var displaySender: String
  /// 完整正文（长文 .md 已在后台读好，这里不读盘）
  var text: String
  var isLong: Bool
  var visual: MemberVisual
  var roleLabel: String?
  /// 名字后面带的任务短标题（T28），没有就不显示
  var taskTag: String?
  /// 右栏正开着这个人的成员卡
  var cardActive = false
  /// 点头像或名字：切换右栏成员卡；站长 / 认不出的人为 nil，不能点
  var onOpenCard: (() -> Void)?
  var mentions: [String]
  var expanded: Bool
  var highlighted: Bool = false
  var onToggleExpand: () -> Void
  var onPreview: ((PreviewTarget) -> Void)? = nil

  private var message: ChatMessage { item.message }

  private var timeText: String {
    guard let d = HaiyinTime.parse(message.ts) else { return "" }
    return ChatTime.clock(d)
  }

  var body: some View {
    let fullText = text
    HStack(alignment: .top, spacing: 10) {
      memberTap(cornerRadius: 10) {
        MemberAvatar(visual: visual, size: 32)
      }
      .padding(.top, 1)

      VStack(alignment: .leading, spacing: 5) {
        // 发言人 + 身份 + 旧私聊标记 + 时间
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          memberTap(cornerRadius: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
              Text(displaySender)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
              if let taskTag {
                Text(" · " + taskTag)
                  .font(.system(size: 12))
                  .foregroundStyle(.secondary)
              }
            }
            .lineLimit(1)
          }
          .layoutPriority(1)
          if let roleLabel {
            RoleTag(label: roleLabel, tint: visual.tint)
          }
          if let topic = item.legacyTopic {
            Text("旧私聊")
              .font(.system(size: 9.5, weight: .medium))
              .foregroundStyle(.tertiary)
              .padding(.horizontal, 4.5)
              .padding(.vertical, 0.5)
              .background(Capsule().strokeBorder(DS.border, lineWidth: 0.75))
              .help("来自旧私聊「\(topic)」（只读并入，原文件没动）")
          }
          Text(timeText)
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.tertiary)
        }
        .wallpaperPlate()

        VStack(alignment: .leading, spacing: 8) {
          if !mentions.isEmpty {
            HStack(spacing: 4) {
              ForEach(mentions, id: \.self) { m in
                Text("@\(m)")
                  .font(.system(size: 11, weight: .semibold))
                  .foregroundStyle(Color.accentColor)
                  .padding(.horizontal, 6)
                  .padding(.vertical, 1.5)
                  .background(Capsule().fill(Color.accentColor.opacity(0.12)))
              }
            }
          }

          if let ref = message.ask, !ref.isAnswer,
             let ask = ChatThreadsModel.shared.asks.first(where: { $0.id == ref.id && $0.project == ref.project }) {
            AskCard(ask: ask).id(ask.id)
          } else {
            ChatMarkdown(
              text: fullText,
              baseDirs: [HaiyinPaths.base],
              onPreview: onPreview,
              fontSize: ChatLayout.messageFontSize,
              folded: isLong && !expanded,
              fillWidth: true
            )
            .textSelection(.enabled)

            if isLong {
              Button {
                withAnimation(.easeInOut(duration: 0.16)) { onToggleExpand() }
              } label: {
                HStack(spacing: 3) {
                  Text(expanded ? "收起" : "展开全文（\(fullText.count) 字）")
                  Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .chatMessageCard(highlighted: highlighted)

        // 卡片下面的小字：只存档 / 待大脑读取 / 投递失败 / 原文 .md
        footer
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  /// 头像 / 名字：能看成员卡的包成按钮（悬停小手 + 淡底，卡片开着时淡底常亮），否则原样显示
  @ViewBuilder
  private func memberTap<Label: View>(cornerRadius: CGFloat, @ViewBuilder label: () -> Label) -> some View {
    if let onOpenCard {
      Button(action: onOpenCard) { label() }
        .buttonStyle(MemberTapStyle(active: cardActive, cornerRadius: cornerRadius))
        .help(cardActive ? "收起 \(displaySender) 的成员信息卡" : "看 \(displaySender) 的成员信息卡" + (taskTag.map { "（\($0)）" } ?? ""))
    } else {
      label()
    }
  }

  @ViewBuilder
  private var footer: some View {
    let archived = !item.isLegacy && message.to.isEmpty
    let inbox = message.inbox ?? []
    let hasFile = !(message.file ?? "").isEmpty
    if archived || !inbox.isEmpty || !message.delivered || hasFile {
      HStack(spacing: 10) {
        if !message.delivered {
          Label("未投递\(message.error.map { "：\($0)" } ?? "")", systemImage: "exclamationmark.triangle.fill")
            .font(.caption2)
            .wallpaperWarmText()
            .lineLimit(2)
        }
        if !inbox.isEmpty {
          Label("已存，待 \(inbox.joined(separator: "、")) 读取", systemImage: "tray.and.arrow.down")
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        if archived {
          Label("没 @ 人 · 只存档", systemImage: "archivebox")
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        if let rel = message.file, !rel.isEmpty {
          let abs = ChatStore.bodyFilePath(rel)
          Button {
            if let onPreview {
              onPreview(.markdown(abs))
            } else {
              Terminal.reveal(abs)
            }
          } label: {
            Label(URL(fileURLWithPath: rel).lastPathComponent, systemImage: "doc.text")
              .font(.caption2)
              .foregroundStyle(.tertiary)
          }
          .buttonStyle(.plain)
          .instantTooltip("点击预览这条长消息的正文文件", placement: .bottomTrailing)
          .contextMenu {
            Button("预览正文") { onPreview?(.markdown(abs)) }
            Button("在访达中显示") { Terminal.reveal(abs) }
          }
        }
      }
      .wallpaperPlate()
      .padding(.leading, 4)
    }
  }
}
