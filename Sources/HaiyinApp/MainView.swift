import HaiyinCore
import SwiftUI

/// 主窗口骨架纯布局策略（零 GUI 依赖，便于单测）
enum AppShellLayoutPolicy {
  /// 单左栏主导航项：知识工作极简模式仅显「技能与卡片 / 工作区」；软件工程模式多「全景」
  static func primaryNavItems(multiAgentCollab: Bool) -> [Pane] {
    multiAgentCollab ? [.assistant, .desk, .projects] : [.desk, .projects]
  }

  /// 按当前布局模式归一化主画布激活页：
  /// - 知识工作模式下不展示「全景」，自动退回 `.collab`
  /// - 旧独立页 `.accounts` / `.settings` 已统一收归居中设置浮窗，归一化回 `.collab`
  static func resolvedPane(current: Pane, multiAgentCollab: Bool) -> Pane {
    switch current {
    case .accounts, .settings:
      return .collab
    case .assistant:
      return multiAgentCollab ? .assistant : .collab
    case .collab, .desk, .projects:
      return current
    }
  }
}

/// 海印主窗口骨架（Antigravity 风格）：
/// 单根 256pt 可折叠浅灰/深炭左栏（承接交通灯、+ 新建对话、双模式导航与会话列表、设置与主题）
/// + 右侧悬浮大圆角纯白/深灰主画布 + 顶层居中圆角设置浮窗
struct MainView: View {
  @Environment(Haiyin.self) private var desk
  @Environment(\.openWindow) private var openWindow
  @AppStorage(Theme.key) private var rawTheme = Theme.light.rawValue
  @State private var collab = Collab.shared
  @State private var configStore = ConfigStore.shared
  @State private var permissions = PermissionModel.shared
  @State private var windowHeight: CGFloat = 800
  @State private var sidebarVisible = true
  @State private var hoveredNav: Pane?
  @State private var hoverCollapse = false
  @State private var hoverNewChat = false
  @State private var hoverSettings = false
  @State private var hoverMode = false
  @State private var hoverTheme = false

  private var multiCollab: Bool { configStore.config.multiAgentCollab }

  private var currentTheme: Theme {
    Theme(rawValue: rawTheme) ?? .light
  }

  private var resolvedPane: Pane {
    AppShellLayoutPolicy.resolvedPane(current: desk.pane, multiAgentCollab: multiCollab)
  }

  private var isNewChatHighlighted: Bool {
    resolvedPane == .collab && (desk.showingNewChat || (desk.chatThread == nil && !desk.showingAsks && collab.row == nil))
  }

  var body: some View {
    @Bindable var desk = desk

    HStack(spacing: 0) {
      if sidebarVisible {
        singleSidebar
          .frame(width: 256)
          .transition(.move(edge: .leading).combined(with: .opacity))
      }

      VStack(spacing: 0) {
        if !sidebarVisible {
          collapsedTopStrip
        }
        mainCanvas
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .padding(.top, sidebarVisible ? 10 : 0)
          .padding(.bottom, 10)
          .padding(.trailing, 10)
          .padding(.leading, sidebarVisible ? 0 : 10)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(DS.windowChrome)
    .ignoresSafeArea(.container, edges: .top)
    .overlay {
      if desk.showSettingsModal {
        SettingsModalOverlay(initialTab: desk.settingsTab) {
          desk.closeSettingsModal()
        }
        .transition(.opacity)
        .zIndex(100)
      }
    }
    .animation(.easeOut(duration: 0.16), value: desk.showSettingsModal)
    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { windowHeight = $0 }
    .modifier(CollabSessionLifecycleModifier())
    .environment(collab)
    .sheet(item: $desk.request) { r in RunSheet(request: r) }
    .sheet(item: $desk.newSessionTarget) { ws in
      NewSessionSheet(
        initialProject: ws.name.isEmpty ? nil : ws.name,
        initialPath: ws.fullPath,
        availableWindowHeight: windowHeight
      )
      .environment(collab)
      .environment(desk)
    }
    .sheet(isPresented: $desk.showOnboarding, onDismiss: {
      if configStore.config.onboardingCompleted { desk.openSettingsTab(.permissions) }
    }) {
      OnboardingView()
        .environment(desk)
    }
    .task { await collab.loop() }
    .task { await previewControlLoop() }
    // 群聊列表常驻读盘（1 秒看一次目录签名，没变化不解析），左栏与未读角标都靠它
    .task { await ChatThreadsModel.shared.pollLoop() }
    .onChange(of: configStore.config.multiAgentCollab) { _, enabled in
      if !enabled {
        desk.collapseAllBoards()
        let next = AppShellLayoutPolicy.resolvedPane(current: desk.pane, multiAgentCollab: false)
        if desk.pane != next { desk.pane = next }
      }
    }
    .onAppear {
      desk.openMain = { openWindow(id: "main") }
      applyLaunchArguments()
    }
  }

  // MARK: - 单左栏（256pt 可折叠）

  private var singleSidebar: some View {
    VStack(spacing: 0) {
      // 顶部 40pt 交通灯安全区 + 收起侧栏按钮
      HStack(spacing: 0) {
        Color.clear.frame(width: 74, height: 1)
        Spacer(minLength: 4)
        Button {
          withAnimation(.easeInOut(duration: 0.18)) { sidebarVisible = false }
        } label: {
          Image(systemName: "sidebar.left")
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(hoverCollapse ? .primary : .secondary)
            .frame(width: 28, height: 26)
            .background(
              RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hoverCollapse ? DS.hoverFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoverCollapse = $0 }
        .instantTooltip("收起侧栏", placement: .bottomTrailing)
      }
      .padding(.trailing, 10)
      .frame(height: 40)

      // 醒目白底圆角「+ 新建对话」主按钮
      newChatButton
        .padding(.horizontal, 12)
        .padding(.top, 2)
        .padding(.bottom, 10)

      // 主导航项（知识工作：技能与卡片 / 工作区；软件工程：全景 / 技能与卡片 / 工作区）
      VStack(spacing: 2) {
        ForEach(AppShellLayoutPolicy.primaryNavItems(multiAgentCollab: multiCollab)) { item in
          primaryNavRow(item)
        }
      }
      .padding(.horizontal, 8)
      .padding(.bottom, 8)

      Rectangle()
        .fill(DS.divider)
        .frame(height: 1)
        .padding(.horizontal, 12)
        .padding(.bottom, 4)

      // 中间弹性会话列表区（按知识工作 / 软件工程双模式切换）
      CollabSessionSidebar()
        .frame(maxWidth: .infinity, maxHeight: .infinity)

      // 底部固定栏：设置 + 布局模式胶囊 + 主题切换
      sidebarFooter
    }
    .frame(maxHeight: .infinity)
    .background(DS.windowChrome)
  }

  private var newChatButton: some View {
    let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
    let emphasized = isNewChatHighlighted || hoverNewChat
    return Button {
      openNewChatFromSidebar()
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "plus")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.primary)
        Text("新建对话")
          .font(.system(size: 12.5, weight: .medium))
          .foregroundStyle(.primary)
        Spacer(minLength: 4)
        Text("⌘N")
          .font(.system(size: 10.5, weight: .medium))
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 11)
      .frame(height: 34)
      .frame(maxWidth: .infinity)
      .background(shape.fill(DS.surface))
      .overlay(
        shape.strokeBorder(
          emphasized ? DS.borderStrong : DS.border,
          lineWidth: 1
        )
      )
      .shadow(color: DS.shadow, radius: 2, y: 1)
      .contentShape(shape)
    }
    .buttonStyle(.plain)
    .onHover { hoverNewChat = $0 }
    .help("新建对话（⌘N）")
  }

  private func primaryNavTitle(for pane: Pane) -> String {
    switch pane {
    case .assistant: "全景"
    case .desk: "技能与卡片"
    case .projects: "工作区"
    default: pane.title
    }
  }

  private func primaryNavRow(_ item: Pane) -> some View {
    let active = resolvedPane == item
    let hovered = hoveredNav == item
    return Button {
      withAnimation(.easeInOut(duration: 0.14)) {
        desk.pane = item
      }
    } label: {
      HStack(spacing: 9) {
        Image(systemName: item.icon)
          .font(.system(size: 13, weight: active ? .semibold : .regular))
          .foregroundStyle(active ? .primary : (hovered ? .primary : .secondary))
          .frame(width: 18)

        Text(primaryNavTitle(for: item))
          .font(.system(size: 12.5, weight: active ? .semibold : .medium))
          .foregroundStyle(active ? .primary : (hovered ? .primary : .secondary))
          .lineLimit(1)

        Spacer(minLength: 4)

        if item == .desk && desk.activeCount > 0 {
          Text("\(desk.activeCount)")
            .font(.system(size: 10, weight: .semibold).monospacedDigit())
            .foregroundStyle(DS.primaryActionFg)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(DS.primaryActionBg))
        } else if item == .projects && !desk.projects.isEmpty {
          Text("\(desk.projects.count)")
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.tertiary)
        }
      }
      .padding(.horizontal, 10)
      .frame(height: 30)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(active ? DS.selectedFill : (hovered ? DS.hoverFill : Color.clear))
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { isOn in hoveredNav = isOn ? item : (hoveredNav == item ? nil : hoveredNav) }
  }

  private var sidebarFooter: some View {
    let mode = InterfaceLayoutMode(multiAgentCollab: multiCollab)
    return VStack(spacing: 0) {
      Rectangle()
        .fill(DS.divider)
        .frame(height: 1)

      HStack(spacing: 6) {
        // 左下「⚙ 设置」按钮（权限需关注时亮小红点）
        Button {
          desk.openSettingsTab(.general)
        } label: {
          HStack(spacing: 5.5) {
            ZStack(alignment: .topTrailing) {
              Image(systemName: "gearshape")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(hoverSettings ? .primary : .secondary)
              if permissions.needsAttention {
                Circle()
                  .fill(Color.red)
                  .frame(width: 6, height: 6)
                  .offset(x: 2, y: -2)
              }
            }
            Text("设置")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(hoverSettings ? .primary : .secondary)
          }
          .padding(.horizontal, 8)
          .frame(height: 26)
          .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .fill(hoverSettings ? DS.hoverFill : Color.clear)
          )
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoverSettings = $0 }
        .help("打开设置（⌘,）")

        Spacer(minLength: 4)

        // 当前布局模式轻胶囊（点击打开设置浮窗快速切换）
        Button {
          desk.openSettingsTab(.general)
        } label: {
          HStack(spacing: 4.5) {
            Image(systemName: mode.icon)
              .font(.system(size: 10.5, weight: .medium))
            Text(mode.title)
              .font(.system(size: 11, weight: .medium))
              .lineLimit(1)
          }
          .foregroundStyle(hoverMode ? .primary : .secondary)
          .padding(.horizontal, 9)
          .frame(height: 26)
          .background(
            Capsule()
              .fill(hoverMode ? DS.selectedFill : DS.subtleFill)
          )
          .overlay(
            Capsule()
              .strokeBorder(DS.border, lineWidth: 0.75)
          )
          .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hoverMode = $0 }
        .help("当前界面模式：\(mode.title)（点击在设置中切换）")

        // 主题切换小图标按钮
        Button {
          let next: Theme = currentTheme == .light ? .dark : .light
          rawTheme = next.rawValue
          Theme.apply(next)
        } label: {
          Image(systemName: currentTheme == .light ? "moon" : "sun.max")
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(hoverTheme ? .primary : .secondary)
            .frame(width: 26, height: 26)
            .background(
              RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hoverTheme ? DS.hoverFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoverTheme = $0 }
        .help(currentTheme == .light ? "切换到暗夜模式" : "切换到浅色模式")
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
    }
    .background(DS.windowChrome)
  }

  /// 左栏收起时的顶部轻量外圈行：安全避开交通灯并提供「展开侧栏」与「新建对话」入口
  private var collapsedTopStrip: some View {
    HStack(spacing: 6) {
      Color.clear.frame(width: 74, height: 1)

      Button {
        withAnimation(.easeInOut(duration: 0.18)) { sidebarVisible = true }
      } label: {
        Image(systemName: "sidebar.left")
          .font(.system(size: 13.5, weight: .medium))
          .foregroundStyle(.secondary)
          .frame(width: 28, height: 26)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.subtleFill))
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("展开侧栏")

      Button {
        openNewChatFromSidebar()
      } label: {
        Image(systemName: "square.and.pencil")
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(.secondary)
          .frame(width: 28, height: 26)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.subtleFill))
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("新建对话（⌘N）")

      Spacer()
    }
    .padding(.trailing, 12)
    .frame(height: 38)
  }

  // MARK: - 右侧悬浮大圆角主画布

  private var mainCanvas: some View {
    let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
    return Group {
      switch resolvedPane {
      case .collab:
        CollabDetailCanvas()

      case .desk:
        VStack(spacing: 0) {
          deskCanvasHeader
          Rectangle().fill(DS.divider).frame(height: 1)
          switch desk.workbenchTab {
          case .actions: WorkbenchView()
          case .queue: TasksView()
          }
        }

      case .projects:
        VStack(spacing: 0) {
          projectsCanvasHeader
          Rectangle().fill(DS.divider).frame(height: 1)
          WorkspacesView()
        }

      case .assistant:
        VStack(spacing: 0) {
          assistantCanvasHeader
          Rectangle().fill(DS.divider).frame(height: 1)
          AssistantView()
        }

      case .accounts, .settings:
        CollabDetailCanvas()
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(DS.readingPane)
    .clipShape(shape)
    .overlay(shape.strokeBorder(DS.border, lineWidth: 1))
    .shadow(color: DS.shadow, radius: 10, y: 2)
  }

  private var deskCanvasHeader: some View {
    @Bindable var desk = desk
    return HStack(spacing: 10) {
      DSSegmentedControl(options: WorkbenchSubTab.allCases, selection: $desk.workbenchTab) { tab in
        switch tab {
        case .actions:
          return "技能与卡片"
        case .queue:
          return desk.activeCount > 0 ? "运行队列 (\(desk.activeCount))" : "运行队列"
        }
      }

      Spacer()

      HStack(spacing: 4) {
        if desk.workbenchTab == .actions {
          canvasIconButton(symbol: "arrow.clockwise", help: "重新载入技能与配置（⇧⌘R）") {
            desk.reload()
          }
          canvasIconButton(symbol: "puzzlepiece.extension", help: "管理技能与卡片分组") {
            desk.openSettingsTab(.packs)
          }
          canvasIconButton(symbol: "folder", help: "打开 \(Paths.pretty(ConfigStore.cardsDir)) 目录") {
            Terminal.open(Paths.packsDir)
          }
        } else {
          Button("清除已结束") { desk.clearFinished() }
            .buttonStyle(DSButtonStyle(.secondary, size: .compact))
            .disabled(!desk.tasks.contains { !$0.status.isActive })
        }
      }
    }
    .padding(.horizontal, 16)
    .frame(height: 44)
    .background(DS.readingPane)
  }

  private var projectsCanvasHeader: some View {
    HStack(spacing: 8) {
      Text("工作区")
        .font(.system(size: 13.5, weight: .semibold))
      Text("\(desk.projects.count) 个文件夹")
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer()
      Button {
        addWorkspaceFolder()
      } label: {
        Label("添加文件夹", systemImage: "folder.badge.plus")
      }
      .buttonStyle(DSButtonStyle(.secondary, size: .compact))
      canvasIconButton(symbol: "slider.horizontal.3", help: "管理工作区") {
        desk.openSettingsTab(.workspaces)
      }
    }
    .padding(.horizontal, 16)
    .frame(height: 44)
    .background(DS.readingPane)
  }

  private var assistantCanvasHeader: some View {
    HStack(spacing: 8) {
      Text("全景")
        .font(.system(size: 13.5, weight: .semibold))
      Text("任务、成果、完成时间线、协作时间线、脑图与消息队列")
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
      Spacer()
      if collab.refreshing {
        ProgressView().controlSize(.mini).scaleEffect(0.8).padding(.trailing, 2)
      }
      canvasIconButton(symbol: "arrow.clockwise", help: "立即刷新全景数据") {
        NotificationCenter.default.post(name: .panoramaReload, object: nil)
        Task { await collab.refresh() }
      }
      canvasIconButton(symbol: "folder", help: "打开海印数据目录") {
        try? HaiyinPaths.ensureDir(HaiyinPaths.documentsDir)
        Terminal.open(HaiyinPaths.documentsDir)
      }
    }
    .padding(.horizontal, 16)
    .frame(height: 44)
    .background(DS.readingPane)
  }

  private func canvasIconButton(symbol: String, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(.secondary)
        .frame(width: 26, height: 24)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .instantTooltip(help, placement: .bottomTrailing)
  }

  // MARK: - 快捷动作

  private func openNewChatFromSidebar() {
    let p = collab.focusedProject ?? collab.projects.first
    let dir = p.map { collab.projectDirectory(for: $0) }
      ?? configStore.config.workspaces.first?.fullPath
      ?? Paths.home
    desk.openNewChatCanvas(project: p, path: dir)
  }

  private func openDefaultNewSession() {
    let p = collab.focusedProject ?? collab.projects.first
    let dir = p.map { collab.projectDirectory(for: $0) }
      ?? configStore.config.workspaces.first?.fullPath
      ?? Paths.home
    desk.openNewSession(project: p, path: dir)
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
      ConfigStore.shared.addWorkspace(item)
    }
    desk.reload()
  }

  private func applyLaunchArguments() {
    if let pName = UserDefaults.standard.string(forKey: "openPane") {
      switch pName {
      case "workspaces", "projects": desk.pane = .projects
      case "tasks", "queue": desk.pane = .desk; desk.workbenchTab = .queue
      case "chat":
        desk.pane = .collab
        desk.showingNewChat = false
        desk.chatThread = ChatThreadsModel.shared.threads.first?.id
      case "board":
        desk.pane = .assistant
        UserDefaults.standard.set(AssistantTab.mindmap.rawValue, forKey: AssistantTab.storageKey)
      case "mq":
        desk.pane = .assistant
        UserDefaults.standard.set(AssistantTab.mq.rawValue, forKey: AssistantTab.storageKey)
      case "accounts": desk.openSettingsTab(.accounts)
      case "settings": desk.openSettingsTab(.general)
      case "desk", "workbench": desk.pane = .desk; desk.workbenchTab = .actions
      case "collab", "sessions": desk.pane = .collab
      case "assistant", "panorama": desk.pane = .assistant
      default:
        if let p = Pane(rawValue: pName) {
          desk.pane = AppShellLayoutPolicy.resolvedPane(current: p, multiAgentCollab: multiCollab)
        }
      }
    }
    if let tName = UserDefaults.standard.string(forKey: "openCollabTab") {
      if tName == "chat" { desk.pane = .collab }
      else if tName == "board" || tName == "history" {
        desk.pane = .assistant
        UserDefaults.standard.set((tName == "board" ? AssistantTab.mindmap : .collab).rawValue, forKey: AssistantTab.storageKey)
      }
    }
    if let aID = UserDefaults.standard.string(forKey: "openAction"),
       let a = desk.actions.first(where: { $0.id == aID }) {
      desk.pane = .desk
      desk.ask(a)
    }
    if UserDefaults.standard.bool(forKey: "openSettings") {
      if let tabRaw = UserDefaults.standard.string(forKey: "openSettingsTab"),
         let tab = SettingsSection(rawValue: tabRaw) {
        desk.openSettingsTab(tab)
      } else {
        desk.openSettingsTab(.general)
      }
    }
    if UserDefaults.standard.bool(forKey: "openQuickLaunch") {
      desk.pane = .collab
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
        openDefaultNewSession()
      }
    }
    if configStore.firstLaunch { desk.openSettingsTab(.permissions) }
    if UserDefaults.standard.bool(forKey: "openOnboarding") || !ConfigStore.shared.config.onboardingCompleted {
      desk.showOnboarding = true
    }
  }

  /// 隔离截图自测专用：仅在环境变量 HAIYIN_PREVIEW_CMD_FILE 存在时生效（平时零开销）。
  /// 支持：`layout=knowledge|engineering`（仅内存态）、`newchat|newchat=off`、`settings-modal|settings-modal=off`、
  /// `tab=<general|permissions|...>`、`wallpaper=off|on`（仅内存态，不写 UserDefaults）。
  private func previewControlLoop() async {
    guard let cmdFile = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"], !cmdFile.isEmpty else {
      return
    }
    var last = ""
    while !Task.isCancelled {
      try? await Task.sleep(for: .milliseconds(250))
      guard let raw = try? String(contentsOfFile: cmdFile, encoding: .utf8) else { continue }
      let cmd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cmd.isEmpty, cmd != last else { continue }
      last = cmd
      if let win = NSApp.windows.first(where: { $0.styleMask.contains(.titled) && $0.frame.width >= 600 }) {
        win.title = "海印预览"
      }
      let parts = cmd.split(separator: ":").map(String.init)
      let extraOpts = parts.count >= 3 ? Array(parts.dropFirst(2)) : []
      let explicitlyRequestsSettingsModal = extraOpts.contains("settings-modal") || extraOpts.contains("settings-modal=on")
      let explicitlyClosesSettingsModal = extraOpts.contains("settings-modal=off")

      if let paneName = parts.first {
        switch paneName {
        case "collab", "sessions":
          desk.pane = .collab
          if !explicitlyRequestsSettingsModal { desk.showSettingsModal = false }
        case "asks":
          desk.pane = .collab
          desk.showingNewChat = false
          desk.chatThread = nil
          desk.showingAsks = true
          if !explicitlyRequestsSettingsModal { desk.showSettingsModal = false }
        case "chat":
          desk.pane = .collab
          desk.showingNewChat = false
          if !explicitlyRequestsSettingsModal { desk.showSettingsModal = false }
          if let sel = parts.first(where: { $0.hasPrefix("g-sel-") }) {
            desk.pendingChatJump = Haiyin.ChatJumpRequest(project: String(sel.dropFirst(6)), messageID: nil)
          } else {
            desk.pendingChatJump = Haiyin.ChatJumpRequest(project: ChatStore.globalRoomName, messageID: nil)
          }
        case "accounts":
          desk.settingsTab = .accounts
          desk.showSettingsModal = !explicitlyClosesSettingsModal
        case "permissions":
          desk.settingsTab = .permissions
          desk.showSettingsModal = !explicitlyClosesSettingsModal
        case "settings", "general":
          desk.settingsTab = .general
          desk.showSettingsModal = !explicitlyClosesSettingsModal
        case "desk", "skills", "workbench":
          desk.pane = .desk
          desk.workbenchTab = .actions
          if !explicitlyRequestsSettingsModal { desk.showSettingsModal = false }
          desk.reload()
        case "board":
          desk.pane = .assistant
          if !explicitlyRequestsSettingsModal { desk.showSettingsModal = false }
          UserDefaults.standard.set(AssistantTab.mindmap.rawValue, forKey: AssistantTab.storageKey)
        case "mq":
          desk.pane = .assistant
          if !explicitlyRequestsSettingsModal { desk.showSettingsModal = false }
          UserDefaults.standard.set(AssistantTab.mq.rawValue, forKey: AssistantTab.storageKey)
        case "assistant", "panorama":
          desk.pane = .assistant
          if !explicitlyRequestsSettingsModal { desk.showSettingsModal = false }
        case "workspaces", "projects":
          desk.pane = .projects
          if !explicitlyRequestsSettingsModal { desk.showSettingsModal = false }
        case "about":
          AboutPanel.show()
        default: break
        }
      }
      if parts.count >= 2, let t = Theme(rawValue: parts[1]) {
        UserDefaults.standard.set(t.rawValue, forKey: Theme.key)
        Theme.apply(t)
      }
      for opt in extraOpts {
        if opt == "layout=knowledge" {
          // 仅修改内存态与预览覆盖，绝不落盘到 ~/.haiyin/config.json
          configStore.previewMultiAgentCollabOverride = false
          configStore.config.multiAgentCollab = false
          if desk.pane == .assistant { desk.pane = .collab }
        } else if opt == "layout=engineering" {
          // 仅修改内存态与预览覆盖，绝不落盘到 ~/.haiyin/config.json
          configStore.previewMultiAgentCollabOverride = true
          configStore.config.multiAgentCollab = true
        } else if opt == "newchat" || opt == "newchat=on" {
          desk.pane = .collab
          desk.showingNewChat = true
          desk.showingAsks = false
          desk.chatThread = nil
        } else if opt == "newchat=off" {
          desk.showingNewChat = false
        } else if opt == "settings-modal" || opt == "settings-modal=on" {
          desk.showSettingsModal = true
        } else if opt == "settings-modal=off" {
          desk.showSettingsModal = false
        } else if opt == "wallpaper=off" {
          // 仅内存屏蔽背景图，绝不改动 UserDefaults 中的 wallpaperPath
          PreviewWallpaperOverride.shared.disabled = true
        } else if opt == "wallpaper=on" {
          PreviewWallpaperOverride.shared.disabled = false
        } else if opt == "sidebar=off" {
          sidebarVisible = false
        } else if opt == "sidebar=on" {
          sidebarVisible = true
        } else if opt == "inspector=off" {
          UserDefaults.standard.set(false, forKey: "sessionInspectorVisible")
          UserDefaults.standard.set(false, forKey: "chatInspectorVisible")
          UserDefaults.standard.set(false, forKey: "boardInspectorVisible")
        } else if opt == "inspector=on" {
          UserDefaults.standard.set(true, forKey: "sessionInspectorVisible")
          UserDefaults.standard.set(true, forKey: "chatInspectorVisible")
        } else if opt.hasPrefix("pick=") {
          UserDefaults.standard.set(String(opt.dropFirst(5)), forKey: "boardPick")
          UserDefaults.standard.set(true, forKey: "boardInspectorVisible")
        } else if opt.hasPrefix("compose=") {
          PreviewCompose.text = String(opt.dropFirst(8))
          NotificationCenter.default.post(name: PreviewCompose.notification, object: nil)
        } else if opt.hasPrefix("select=") {
          let id = String(opt.dropFirst(7))
          desk.pane = .collab
          desk.showingNewChat = false
          desk.chatThread = nil
          desk.showingAsks = false
          if id == "first" {
            let pick = collab.sortedRows.first(where: { $0.state != .missing }) ?? collab.sortedRows.first
            if let pick { collab.selected = pick.id }
          } else {
            collab.selected = id
          }
          collab.sessionMemberCard = false
          UserDefaults.standard.set(true, forKey: "sessionInspectorVisible")
        } else if opt.hasPrefix("s-card=") {
          let id = String(opt.dropFirst(7))
          if id == "off" {
            collab.sessionMemberCard = false
          } else {
            desk.showingNewChat = false
            collab.selected = id
            collab.sessionMemberCard = true
            UserDefaults.standard.set(true, forKey: "sessionInspectorVisible")
          }
        } else if opt.hasPrefix("disabled=") {
          let ids = opt.dropFirst(9).split(separator: ",").map(String.init)
          ConfigStore.shared.config.disabledTools = ids.sorted()
        } else if opt == "about=on" {
          AboutPanel.show()
        } else if opt == "update=check" {
          Task { await AppUpdater.shared.check() }
        } else if opt.hasPrefix("wp=") {
          let v = String(opt.dropFirst(3))
          UserDefaults.standard.set(v == "off" ? "" : v, forKey: Wallpaper.pathKey)
        } else if opt.hasPrefix("strength="), let v = Double(opt.dropFirst(9)) {
          UserDefaults.standard.set(v, forKey: Wallpaper.strengthKey)
        } else if opt.hasPrefix("q=") {
          UserDefaults.standard.set(String(opt.dropFirst(2)), forKey: "boardPreviewQuery")
        } else if opt == "done=open" || opt == "done=closed" {
          UserDefaults.standard.set(opt == "done=open", forKey: "boardPreviewDone")
        } else if opt == "demo=error" {
          collab.previewDemoError = true
          collab.rebuildVisibleRows()
          if let errRow = collab.rows.first(where: { $0.state == .error }) {
            desk.showingNewChat = false
            collab.selected = errRow.id
          }
        } else if opt == "demo=unhooked" {
          collab.previewDemoUnhooked = true
          collab.rebuildVisibleRows()
          if let row = collab.rows.first(where: { $0.unrecognized }) {
            desk.showingNewChat = false
            collab.selected = row.id
          }
        } else if opt == "demo=question" {
          if let qFile = ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_QUESTION_FILE"], !qFile.isEmpty {
            desk.showingNewChat = false
            desk.chatThread = nil
            desk.showingAsks = false
            collab.previewDemoQuestionFile = qFile
            collab.rebuildVisibleRows()
            collab.selected = "preview-agy-question"
          }
        } else if opt == "demo=off" {
          collab.previewDemoError = false
          collab.previewDemoUnhooked = false
          collab.previewDemoQuestionFile = nil
          collab.rebuildVisibleRows()
        } else if opt.hasPrefix("tab=") {
          let t = String(opt.dropFirst(4))
          if (desk.showSettingsModal || explicitlyRequestsSettingsModal),
             let sec = SettingsSection(rawValue: t) {
            desk.settingsTab = sec
          } else {
            switch t {
            case "tasks":
              UserDefaults.standard.set(AssistantTab.tasks.rawValue, forKey: AssistantTab.storageKey)
            case "results":
              UserDefaults.standard.set(AssistantTab.results.rawValue, forKey: AssistantTab.storageKey)
            case "done":
              UserDefaults.standard.set(AssistantTab.done.rawValue, forKey: AssistantTab.storageKey)
            case "overview", "mindmap":
              UserDefaults.standard.set(AssistantTab.mindmap.rawValue, forKey: AssistantTab.storageKey)
            case "timeline", "collab":
              UserDefaults.standard.set(AssistantTab.collab.rawValue, forKey: AssistantTab.storageKey)
            default:
              UserDefaults.standard.set(t, forKey: AssistantTab.storageKey)
            }
          }
        } else if opt.hasPrefix("pzoom=") {
          if let z = Double(opt.dropFirst(6)) { UserDefaults.standard.set(z, forKey: "assistantPanoramaZoom") }
        } else if opt.hasPrefix("timelineProject=") {
          let proj = String(opt.dropFirst(16))
          UserDefaults.standard.set(proj == "all" ? "" : proj, forKey: "assistantPreviewTimelineProject")
        } else if opt.hasPrefix("boardProject=") {
          let raw = String(opt.dropFirst(13))
          if raw == "all" || raw == "none" || raw.isEmpty {
            desk.collapseAllBoards()
          } else {
            let names = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            desk.expandedBoardProjects = Set(names)
            desk.focusedBoardProject = names.last
          }
        } else if opt.hasPrefix("boardRemove=") {
          let name = String(opt.dropFirst(12))
          UserDefaults.standard.set(name == "off" ? "" : name, forKey: "boardPreviewHideProject")
        } else if opt.hasPrefix("range=") {
          UserDefaults.standard.set(String(opt.dropFirst(6)), forKey: "assistantTimelineRange")
        } else if opt.hasPrefix("zoom=") {
          let val = String(opt.dropFirst(5))
          if val == "fit" {
            UserDefaults.standard.set("fit", forKey: "assistantTimelineZoomModeV2")
          } else if let s = Double(val), s > 0 {
            UserDefaults.standard.set("manual", forKey: "assistantTimelineZoomModeV2")
            UserDefaults.standard.set(s, forKey: "assistantTimelineZoomScaleV2")
          }
        } else if opt.hasPrefix("hide-confirm=") {
          let name = String(opt.dropFirst(13))
          UserDefaults.standard.set(name == "off" ? "" : name, forKey: "assistantPreviewHideProject")
        } else if opt == "about" {
          AboutPanel.show()
        } else if opt == "newsession-more=on" || opt == "newsession-more=off" {
          UserDefaults.standard.set(opt == "newsession-more=on", forKey: "newSessionPreviewShowMore")
        } else if opt.hasPrefix("newsession-tool=") {
          let t = String(opt.dropFirst(16))
          UserDefaults.standard.set(t == "off" ? "" : t, forKey: "newSessionPreviewTool")
        } else if opt.hasPrefix("cli-tool=") {
          let t = String(opt.dropFirst(9))
          PreviewModelChooserOverride.shared.tool = (t == "off" || t.isEmpty) ? nil : t
        } else if opt.hasPrefix("cli-model=") {
          let m = String(opt.dropFirst(10))
          PreviewModelChooserOverride.shared.model = (m == "off") ? nil : m
        } else if opt.hasPrefix("cli-effort=") {
          let e = String(opt.dropFirst(11))
          PreviewModelChooserOverride.shared.effort = (e == "off") ? nil : e
        } else if opt.hasPrefix("model-popover=") {
          let v = String(opt.dropFirst(14))
          PreviewModelChooserOverride.shared.popoverTarget = (v == "off" || v.isEmpty) ? nil : (v == "on" ? "chat" : v)
        } else if opt == "newsession=off" {
          desk.newSessionTarget = nil
        } else if opt == "newsession" || opt.hasPrefix("newsession=") {
          let target = opt == "newsession" ? "" : String(opt.dropFirst(11))
          if target.isEmpty {
            openDefaultNewSession()
          } else if let ws = configStore.config.workspaces.first(where: { $0.name == target || $0.displayName == target }) {
            desk.openNewSession(for: ws)
          } else {
            let dir = collab.projectDirectory(for: target)
            desk.openNewSession(project: target, path: dir)
          }
        } else if opt == "l-archived=open" || opt == "l-archived=closed" {
          UserDefaults.standard.set(opt == "l-archived=open", forKey: "previewArchivedExpanded")
        } else if opt.hasPrefix("inspector-tab=") {
          let t = String(opt.dropFirst(14))
          switch t {
          case "files":
            UserDefaults.standard.set(InspectorTab.files.rawValue, forKey: "discussionTab")
            UserDefaults.standard.set("files", forKey: "sessionPreviewAttachmentTab")
          case "project-docs":
            UserDefaults.standard.set(InspectorTab.files.rawValue, forKey: "discussionTab")
            UserDefaults.standard.set("project-docs", forKey: "sessionPreviewAttachmentTab")
          case "screenshots":
            UserDefaults.standard.set(InspectorTab.files.rawValue, forKey: "discussionTab")
            UserDefaults.standard.set("screenshots", forKey: "sessionPreviewAttachmentTab")
          case "members":
            UserDefaults.standard.set(InspectorTab.members.rawValue, forKey: "discussionTab")
            UserDefaults.standard.set("", forKey: "sessionPreviewAttachmentTab")
          case "events":
            UserDefaults.standard.set(InspectorTab.events.rawValue, forKey: "discussionTab")
          default:
            UserDefaults.standard.set("", forKey: "sessionPreviewAttachmentTab")
          }
        } else if opt.hasPrefix("project-docs=") {
          let target = String(opt.dropFirst(13))
          UserDefaults.standard.set(target == "off" ? "" : target, forKey: "workspacePreviewProjectDocs")
        } else if opt == "scroll=serve" {
          UserDefaults.standard.set(true, forKey: "scrollToServeCard")
        } else if opt == "scroll=off" {
          UserDefaults.standard.set(false, forKey: "scrollToServeCard")
        } else if opt.contains("x") {
          let wh = opt.split(separator: "x").compactMap { Double($0) }
          if wh.count == 2, let win = NSApp.windows.first(where: { $0.styleMask.contains(.titled) && $0.isVisible }) {
            win.setContentSize(NSSize(width: wh[0], height: wh[1]))
            win.center()
          }
        }
      }
    }
  }
}

// MARK: - 技能页（上：技能本体；下：快捷卡片）

struct WorkbenchView: View {
  @Environment(Haiyin.self) private var desk
  @State private var configStore = ConfigStore.shared
  @State private var selectedPack: String? = nil
  @State private var skillNotice: String? = nil
  @State private var skillError: String? = nil

  private var enabledPacks: [ActionPackInfo] {
    var list = configStore.packs.filter(\.enabled)
    // 内置卡片属于「通用」分组，即使 config/cards/通用 目录尚未创建也正常展示该分组
    let hasGeneralActions = desk.actions.contains { ($0.pack ?? "其他") == "通用" }
    if hasGeneralActions && !list.contains(where: { $0.name == "通用" }) {
      list.insert(ActionPackInfo(name: "通用", path: ConfigStore.cardsDir + "/通用", actionCount: actions(inPack: "通用").count, enabled: true), at: 0)
    }
    return list
  }

  private var visiblePacks: [ActionPackInfo] {
    if let sel = selectedPack, enabledPacks.contains(where: { $0.name == sel }) {
      return enabledPacks.filter { $0.name == sel }
    }
    return enabledPacks
  }

  private var healthySkillNames: Set<String> {
    Set(desk.skills.filter { $0.sourceExists && $0.skillFileExists }.map(\.name))
  }

  private func actions(inPack packName: String) -> [HaiyinAction] {
    desk.actions.filter { ($0.pack ?? "其他") == packName }
  }

  private func subgroups(for items: [HaiyinAction]) -> [String] {
    var seen: [String] = []
    for a in items {
      let g = a.group ?? "默认"
      if !seen.contains(g) { seen.append(g) }
    }
    return seen
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 26) {
        if !desk.loadErrors.isEmpty {
          VStack(alignment: .leading, spacing: 4) {
            Label("卡片配置有问题", systemImage: "exclamationmark.triangle.fill")
              .font(.callout.weight(.semibold))
              .foregroundStyle(.orange)
            ForEach(desk.loadErrors, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
          }
          .padding(12)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.08)))
          .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.orange.opacity(0.25), lineWidth: 1))
        }

        if desk.activeCount > 0 {
          Button { desk.openQueue() } label: {
            HStack(spacing: 10) {
              ProgressView().controlSize(.small)
              Text("\(desk.runningCount) 个任务在运行" + (desk.activeCount > desk.runningCount ? "，\(desk.activeCount - desk.runningCount) 个排队" : ""))
                .font(.callout.weight(.medium))
              Spacer()
              Text("查看队列").font(.callout).foregroundStyle(.secondary)
              Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .surfaceCard(radius: 10)
          }
          .buttonStyle(.plain)
        }

        // MARK: 区块一：技能（本体，含海印自带技能）
        skillsSection

        Rectangle()
          .fill(DS.divider)
          .frame(height: 1)

        // MARK: 区块二：卡片（快捷入口，按分组）
        cardsSection
      }
      .padding(24)
      .frame(maxWidth: 1120, alignment: .leading)
      .frame(maxWidth: .infinity)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(DS.canvas)
  }

  // MARK: - 上半部分：技能

  private var skillsSection: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .center, spacing: 10) {
        Image(systemName: "wrench.and.screwdriver.fill")
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(Color.teal)
        Text("技能")
          .font(.system(size: 17, weight: .bold))
          .foregroundStyle(.primary)
        Chip(text: "\(desk.skills.count) 个", tint: .teal)
        Text("含 SKILL.md 的项目文件夹，登记后三家 AI 都能用")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer()
        Button {
          handleAddSkill()
        } label: {
          Label("添加技能", systemImage: "plus")
        }
        .buttonStyle(DSButtonStyle(.primary, size: .compact))
      }

      if let skillNotice {
        HStack(spacing: 8) {
          Image(systemName: "checkmark.circle.fill")
            .font(.caption)
            .foregroundStyle(.green)
          Text(skillNotice)
            .font(.caption)
            .foregroundStyle(.primary)
          Spacer()
          Button {
            self.skillNotice = nil
          } label: {
            Image(systemName: "xmark")
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.green.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.green.opacity(0.24), lineWidth: 1))
      }

      if let skillError {
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.red)
            .padding(.top, 1)
          Text(skillError)
            .font(.caption)
            .foregroundStyle(.primary)
            .textSelection(.enabled)
          Spacer()
          Button {
            self.skillError = nil
          } label: {
            Image(systemName: "xmark")
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.red.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.red.opacity(0.28), lineWidth: 1))
      }

      if desk.skills.isEmpty {
        HStack(spacing: 14) {
          IconTile(symbol: "wrench.and.screwdriver", color: .teal, size: 38)
          VStack(alignment: .leading, spacing: 3) {
            Text("还没有登记技能")
              .font(.callout.weight(.semibold))
            Text("点右上角「添加技能」选择任意含 SKILL.md 的项目文件夹，或点下方「做一个新技能」让 AI 帮你写一个。")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer()
        }
        .padding(16)
        .surfaceCard(radius: 12)
      } else {
        VStack(spacing: 0) {
          ForEach(Array(desk.skills.enumerated()), id: \.element.id) { idx, item in
            skillRow(item)
            if idx < desk.skills.count - 1 {
              Rectangle().fill(DS.divider).frame(height: 1)
            }
          }
        }
        .surfaceCard(radius: 12)
      }
    }
  }

  private func skillRow(_ item: SkillLinks.SkillLinkStatus) -> some View {
    let usedByCards = desk.cardsUsingSkill(item.name)
    let tint: Color = {
      switch item.status {
      case .ok: return item.isBundled ? .desk : .teal
      case .broken: return .red
      case .partial, .missingSkillFile: return .orange
      }
    }()
    let symbol: String = {
      switch item.status {
      case .ok: return item.isBundled ? "sparkles" : "wrench.and.screwdriver"
      case .broken: return "exclamationmark.triangle.fill"
      case .partial, .missingSkillFile: return "exclamationmark.circle.fill"
      }
    }()

    return HStack(alignment: .top, spacing: 12) {
      IconTile(symbol: symbol, color: tint, size: 34)
        .padding(.top, 1)

      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 6) {
          if let zh = item.displayName, !zh.isEmpty {
            Text(zh)
              .font(.callout.weight(.semibold))
              .foregroundStyle(.primary)
            Text(item.name)
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.secondary)
          } else {
            Text(item.name)
              .font(.callout.weight(.semibold))
              .foregroundStyle(.primary)
          }

          if item.isBundled {
            Chip(text: "自带", tint: .desk)
          }
          if item.status != .ok {
            Chip(text: item.status.label, tint: tint)
          }
        }

        if let desc = item.descriptionText, !desc.isEmpty {
          Text(desc)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        } else if item.broken {
          Text("找不到原项目文件夹，请重新指定位置或移除这条登记。")
            .font(.caption)
            .foregroundStyle(.red.opacity(0.9))
        }

        HStack(spacing: 8) {
          HStack(spacing: 4) {
            Image(systemName: "folder")
              .font(.system(size: 10))
              .foregroundStyle(item.broken ? .red : .secondary)
            Text(SkillLinks.prettyPath(item.sourcePath))
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(item.broken ? Color.red.opacity(0.85) : Color.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
          .instantTooltip(item.sourcePath, placement: .bottom)

          if !usedByCards.isEmpty {
            Text("·")
              .foregroundStyle(.tertiary)
            HStack(spacing: 4) {
              Text("被卡片用到：")
                .font(.caption2)
                .foregroundStyle(.secondary)
              ForEach(usedByCards.prefix(4)) { card in
                Chip(text: card.name, tint: card.tint)
              }
              if usedByCards.count > 4 {
                Text("等 \(usedByCards.count) 张")
                  .font(.caption2)
                  .foregroundStyle(.secondary)
              }
            }
          }
        }
      }

      Spacer(minLength: 10)

      HStack(spacing: 6) {
        if item.broken {
          Button("重新指定位置…") {
            let res = desk.relocateSkill(item)
            skillNotice = res.notice
            skillError = res.error
          }
          .buttonStyle(DSButtonStyle(.primary, size: .compact))
        } else {
          if item.status == .partial {
            Button("修复链接") {
              let res = desk.repairSkill(item)
              skillNotice = res.notice
              skillError = res.error
            }
            .buttonStyle(DSButtonStyle(.secondary, size: .compact))
          }
          if item.sourceExists && item.skillFileExists {
            Button {
              desk.ask(HaiyinAction.fromSkill(item))
            } label: {
              HStack(spacing: 5) {
                Image(systemName: "play.fill")
                  .font(.system(size: 9.5, weight: .semibold))
                Text("开会话")
              }
            }
            .buttonStyle(DSButtonStyle(.secondary, size: .compact))
            .instantTooltip("带着「\(item.displayName ?? item.name)」技能打开 AI 会话", placement: .bottomTrailing)
          }
          if item.sourceExists {
            Button {
              Terminal.open(item.sourcePath)
            } label: {
              Image(systemName: "folder")
                .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(DSButtonStyle(.secondary, size: .compact, iconOnly: true))
            .instantTooltip("在访达打开技能项目文件夹", placement: .bottomTrailing)
          }
        }
      }
      .padding(.top, 2)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
    .contentShape(Rectangle())
    .contextMenu {
      if item.sourceExists && item.skillFileExists {
        Button {
          desk.ask(HaiyinAction.fromSkill(item))
        } label: {
          Label("用这个技能开会话", systemImage: "sparkles")
        }
        Button {
          Terminal.open(item.sourcePath + "/SKILL.md")
        } label: {
          Label("打开 SKILL.md", systemImage: "doc.text")
        }
      }
      if item.sourceExists {
        Button {
          Terminal.open(item.sourcePath)
        } label: {
          Label("在访达打开项目目录", systemImage: "folder")
        }
      }
      if !item.isBundled {
        Divider()
        Button {
          let res = desk.relocateSkill(item)
          skillNotice = res.notice
          skillError = res.error
        } label: {
          Label("重新指定位置…", systemImage: "folder.badge.questionmark")
        }
        Button(role: .destructive) {
          let res = desk.unlinkSkill(item)
          skillNotice = res.notice
          skillError = res.error
        } label: {
          Label("移除登记…", systemImage: "link.badge.plus")
        }
      } else if item.status != .ok {
        Divider()
        Button {
          let res = desk.repairSkill(item)
          skillNotice = res.notice
          skillError = res.error
        } label: {
          Label("修复自带技能软链", systemImage: "arrow.triangle.2.circlepath")
        }
      }
    }
  }

  // MARK: - 下半部分：卡片（按分组）

  private var cardsSection: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(alignment: .center, spacing: 10) {
        Image(systemName: "square.stack.3d.up.fill")
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(Color.desk)
        Text("卡片")
          .font(.system(size: 17, weight: .bold))
          .foregroundStyle(.primary)
        Chip(text: "\(desk.actions.count) 张", tint: .desk)
        Text("快捷入口，可包装一个或多个技能，也可是纯提示词")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer()
        if !configStore.config.hiddenBuiltinCards.isEmpty {
          Button("恢复隐藏的内置卡片") {
            configStore.restoreAllHiddenBuiltinCards()
            desk.reload()
          }
          .buttonStyle(DSButtonStyle(.secondary, size: .compact))
        }
      }

      if enabledPacks.count > 1 {
        HStack(spacing: 8) {
          packFilterChip(title: "全部分组", count: desk.actions.count, isSelected: selectedPack == nil) {
            selectedPack = nil
          }
          ForEach(enabledPacks) { p in
            packFilterChip(title: p.name, count: actions(inPack: p.name).count, isSelected: selectedPack == p.name) {
              selectedPack = (selectedPack == p.name) ? nil : p.name
            }
          }
          Spacer()
        }
      }

      if visiblePacks.isEmpty || desk.actions.isEmpty {
        VStack(spacing: 12) {
          IconTile(symbol: "puzzlepiece.extension", color: .desk, size: 46)
          Text("当前没有启用的卡片")
            .font(.headline)
          Text("卡片按分组存放在 \(Paths.pretty(ConfigStore.cardsDir))/，可在设置里启用分组、新建分组或导入卡片。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 420)
          HStack(spacing: 8) {
            Button("管理卡片分组…") { desk.openSettingsTab(.packs) }
              .buttonStyle(DSButtonStyle(.primary, size: .compact))
            Button("打开 cards 目录") { Terminal.open(Paths.packsDir) }
              .buttonStyle(DSButtonStyle(.secondary, size: .compact))
          }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .surfaceCard(radius: 12)
      } else {
        ForEach(visiblePacks) { pack in
          let packActions = actions(inPack: pack.name)
          let groups = subgroups(for: packActions)
          VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
              Image(systemName: pack.name == "通用" ? "sparkles.rectangle.stack" : "puzzlepiece.extension.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(pack.name == "通用" ? Color.desk : Color.accentColor)
              Text(pack.name)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(.primary)
              Chip(text: "\(packActions.count) 张")
              if pack.name == "通用" {
                Chip(text: "不限文件类型", tint: .desk)
              }
              Spacer()
              if FileManager.default.fileExists(atPath: pack.path) {
                Button {
                  Terminal.open(pack.path)
                } label: {
                  Label("打开目录", systemImage: "folder")
                    .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("在访达打开 \(Paths.pretty(pack.path))/，放入卡片 JSON 即可生效")
              }
            }
            .padding(.bottom, 2)

            if packActions.isEmpty {
              Text("这个分组里还没有卡片，可以把 .json 放进 \(Paths.pretty(pack.path)) 后点右上角刷新。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .surfaceCard(radius: 10)
            } else if groups.count == 1 {
              LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 12)], spacing: 12) {
                ForEach(packActions) { a in
                  card(a)
                }
              }
            } else {
              ForEach(groups, id: \.self) { g in
                VStack(alignment: .leading, spacing: 9) {
                  Text(g)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 2)
                  LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 12)], spacing: 12) {
                    ForEach(packActions.filter { ($0.group ?? "默认") == g }) { a in
                      card(a)
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }

  private func handleAddSkill() {
    skillNotice = nil
    skillError = nil
    let res = desk.addSkillFromPanel()
    skillNotice = res.notice
    skillError = res.error
  }

  private func card(_ a: HaiyinAction) -> some View {
    ActionCard(action: a, healthySkills: healthySkillNames) { desk.ask(a) }
      .contextMenu {
        if a.isBuiltin {
          Button {
            desk.ask(a)
          } label: {
            Label("打开", systemImage: "sparkles")
          }
          Divider()
          Button {
            desk.hideBuiltinCard(a)
          } label: {
            Label("隐藏这张内置卡片", systemImage: "eye.slash")
          }
        } else {
          if let file = a.file {
            Button {
              Terminal.open(file)
            } label: {
              Label("编辑这张卡片", systemImage: "pencil")
            }
            Button {
              NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file)])
            } label: {
              Label("在访达中显示", systemImage: "folder")
            }
          }
          if let cwd = a.cwd, !cwd.isEmpty {
            Button {
              Terminal.open(Paths.expand(cwd))
            } label: {
              Label("打开工作目录", systemImage: "folder.badge.gearshape")
            }
          }
          if a.file != nil {
            Divider()
            Button(role: .destructive) {
              desk.trashCard(a)
            } label: {
              Label("移进废纸篓…", systemImage: "trash")
            }
          }
        }
      }
  }

  private func packFilterChip(title: String, count: Int, isSelected: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 5) {
        Text(title)
          .font(.caption.weight(isSelected ? .semibold : .medium))
        Text("\(count)")
          .font(.system(size: 10, weight: .semibold).monospacedDigit())
          .foregroundStyle(isSelected ? .primary : .secondary)
          .padding(.horizontal, 5)
          .padding(.vertical, 1)
          .background(Capsule().fill(DS.subtleFill))
      }
      .foregroundStyle(isSelected ? .primary : .secondary)
      .padding(.horizontal, 11)
      .padding(.vertical, 5.5)
      .background(Capsule().fill(isSelected ? DS.selectedFill : DS.surface))
      .overlay(Capsule().strokeBorder(isSelected ? DS.selectedStroke : DS.border, lineWidth: isSelected ? 1 : 0.75))
    }
    .buttonStyle(.plain)
  }
}

struct ActionCard: View {
  var action: HaiyinAction
  var healthySkills: Set<String> = []
  var onTap: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: onTap) {
      HStack(alignment: .top, spacing: 12) {
        IconTile(symbol: action.symbol, color: action.tint, size: 32)
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            Text(action.name).font(.callout.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
            if action.isBuiltin {
              Chip(text: "内置", tint: .desk)
            }
          }
          if let s = action.summary {
            Text(s)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(2)
              .multilineTextAlignment(.leading)
              .fixedSize(horizontal: false, vertical: true)
          }
          if !action.normalizedSkills.isEmpty || !action.tags.isEmpty {
            FlowLayout(spacing: 4) {
              ForEach(action.normalizedSkills, id: \.self) { skill in
                let missing = !healthySkills.isEmpty && !healthySkills.contains(skill)
                HStack(spacing: 3) {
                  Image(systemName: missing ? "exclamationmark.triangle.fill" : "wrench.and.screwdriver")
                    .font(.system(size: 9))
                  Text(skill)
                    .font(.system(size: 10.5, weight: .medium))
                }
                .padding(.horizontal, 6.5)
                .padding(.vertical, 2)
                .background(Capsule().fill((missing ? Color.orange : Color.teal).opacity(0.13)))
                .foregroundStyle(missing ? Color.orange : Color.teal)
                .help(missing ? "技能「\(skill)」未登记或未找到" : "这张卡片包装了技能「\(skill)」")
              }
              ForEach(action.tags, id: \.self) { t in
                Chip(text: t, tint: t == "AI" ? action.tint : nil)
              }
            }
            .padding(.top, 2)
          }
        }
        Spacer(minLength: 0)
      }
      .padding(13)
      .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
      .surfaceCard(radius: 10, hovered: hover)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
    .help(action.summary ?? action.name)
  }
}
