import HaiyinCore
import SwiftUI

/// 海印 主窗口骨架：
/// 顶部 38pt 极简无缝标题栏（承接 macOS 交通灯 + 当前视图标题/快捷操作）
/// 左侧 54pt 极窄图标轨（会话 / 全景 / 技能 / 工作区 ── 账号 / 设置 / 主题）
/// 右侧宽敞一体化内容区（彻底消除 v1 两排导航撞车与重复「任务」页）
struct MainView: View {
  @Environment(Haiyin.self) private var desk
  @Environment(\.openWindow) private var openWindow
  @State private var collab = Collab.shared
  @State private var configStore = ConfigStore.shared
  @State private var windowHeight: CGFloat = 800

  var body: some View {
    @Bindable var desk = desk

    VStack(spacing: 0) {
      topChromeBar
        .zIndex(60)
      Rectangle().fill(DS.divider).frame(height: 1)

      HStack(spacing: 0) {
        IconRail(
          selection: $desk.pane,
          activeTaskCount: desk.activeCount,
          workingAgentCount: collab.rows.filter { $0.state == .working }.count,
          waitingAgentCount: collab.rows.filter { $0.state == .waiting }.count,
          errorAgentCount: collab.rows.filter { $0.state == .error }.count,
          chatUnread: ChatThreadsModel.shared.unread
            .filter { $0.key != desk.chatThread || desk.pane != .collab }.values.reduce(0, +)
        )
        .zIndex(50)

        Rectangle().fill(DS.divider).frame(width: 1)

        contentArea
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { windowHeight = $0 }
    .environment(collab)
    .ignoresSafeArea(.container, edges: .top)
    .background(DS.canvas)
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
    // 群聊列表常驻读盘（1 秒看一次目录签名，没变化不解析），会话左栏和图标未读角标都靠它
    .task { await ChatThreadsModel.shared.pollLoop() }
    .onChange(of: configStore.config.multiAgentCollab) { _, enabled in
      if !enabled { desk.collapseAllBoards() }
    }
    .onAppear {
      desk.openMain = { openWindow(id: "main") }
      applyLaunchArguments()
    }
  }

  // MARK: - 顶部 38pt 极简无缝顶条（对齐现代桌面工作台审美）

  private var topChromeBar: some View {
    @Bindable var desk = desk

    return HStack(spacing: 12) {
      // 左侧为红黄绿交通灯留白
      Color.clear.frame(width: 72, height: 1)

      // 当前页标题 / 轻量内嵌分段
      switch desk.pane {
      case .collab:
        HStack(spacing: 7) {
          Text("会话")
            .font(.system(size: 13, weight: .semibold))
          if desk.showingAsks {
            Text("· 等你拍板").foregroundStyle(.secondary)
          } else if let tid = desk.chatThread,
             let t = ChatThreadsModel.shared.threads.first(where: { $0.id == tid }) {
            Text("·")
              .foregroundStyle(.tertiary)
            let label: String = {
              if t.isGlobal { return ChatStore.globalRoomTitle }
              if t.isWechatflow { return "微信流" }
              let name = t.project.map(ProjectLabel.text) ?? t.title
              return "\(name)（归档）"
            }()
            Text(label)
              .font(.system(size: 12.5))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          } else if let row = collab.row {
            Text("·")
              .foregroundStyle(.tertiary)
            Text(row.title)
              .font(.system(size: 12.5))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
      case .desk:
        HStack(spacing: 8) {
          Picker("", selection: $desk.workbenchTab) {
            Text("技能").tag(WorkbenchSubTab.actions)
            Text(desk.activeCount > 0 ? "运行队列 (\(desk.activeCount))" : "运行队列")
              .tag(WorkbenchSubTab.queue)
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .controlSize(.small)
          .frame(width: 180)
        }
      case .projects:
        HStack(spacing: 7) {
          Text("工作区")
            .font(.system(size: 13, weight: .semibold))
          Text("\(desk.projects.count) 个文件夹")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      case .accounts:
        Text("账号与模型源")
          .font(.system(size: 13, weight: .semibold))
      case .settings:
        Text("设置")
          .font(.system(size: 13, weight: .semibold))
      case .assistant:
        HStack(spacing: 7) {
          Text("全景")
            .font(.system(size: 13, weight: .semibold))
          Text("任务、成果、完成时间线、协作时间线、脑图与消息队列")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }

      Spacer()

      // 右侧极简上下文小图标按钮
      HStack(spacing: 4) {
        switch desk.pane {
        case .collab:
          if collab.refreshing {
            ProgressView().controlSize(.mini).scaleEffect(0.8).padding(.trailing, 2)
          }
          Button {
            openDefaultNewSession()
          } label: {
            Label("新会话", systemImage: "square.and.pencil")
              .font(.caption.weight(.medium))
          }
          .buttonStyle(.bordered)
          .controlSize(.small)

          chromeIconButton(symbol: "arrow.clockwise", help: "立即刷新会话状态") {
            Task { await collab.refresh() }
          }
          chromeIconButton(symbol: "folder", help: "打开 ~/.haiyin 数据目录") {
            Terminal.open(AgentPaths.base)
          }

        case .desk:
          if desk.workbenchTab == .actions {
            chromeIconButton(symbol: "arrow.clockwise", help: "重新载入技能与配置（⇧⌘R）") {
              desk.reload()
            }
            chromeIconButton(symbol: "puzzlepiece.extension", help: "管理技能") {
              desk.openSettingsTab(.packs)
            }
            chromeIconButton(symbol: "folder", help: "打开 \(Paths.pretty(ConfigStore.cardsDir)) 目录") {
              Terminal.open(Paths.packsDir)
            }
          } else {
            Button("清除已结束") { desk.clearFinished() }
              .buttonStyle(.bordered)
              .controlSize(.small)
              .disabled(!desk.tasks.contains { !$0.status.isActive })
          }

        case .projects:
          Button {
            addWorkspaceFolder()
          } label: {
            Label("添加文件夹", systemImage: "folder.badge.plus")
              .font(.caption.weight(.medium))
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          chromeIconButton(symbol: "slider.horizontal.3", help: "管理工作区") {
            desk.openSettingsTab(.workspaces)
          }

        case .accounts, .settings:
          chromeIconButton(symbol: "folder", help: "打开 ~/.haiyin 数据目录") {
            Terminal.open(AgentPaths.base)
          }
        case .assistant:
          if collab.refreshing {
            ProgressView().controlSize(.mini).scaleEffect(0.8).padding(.trailing, 2)
          }
          chromeIconButton(symbol: "arrow.clockwise", help: "立即刷新全景数据") {
            NotificationCenter.default.post(name: .panoramaReload, object: nil)
            Task { await collab.refresh() }
          }
          chromeIconButton(symbol: "folder", help: "打开 ~/.haiyin 数据目录") {
            try? HaiyinPaths.ensureDir(HaiyinPaths.documentsDir)
            Terminal.open(HaiyinPaths.documentsDir)
          }
        }
      }
      .padding(.trailing, 12)
    }
    .frame(height: 38)
    .frame(maxWidth: .infinity)
    .background(DS.listBg)
  }

  private func chromeIconButton(symbol: String, help: String, action: @escaping () -> Void) -> some View {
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

  // MARK: - 右侧主内容区

  @ViewBuilder
  private var contentArea: some View {
    switch desk.pane {
    case .collab:
      CollabLiveView()
    case .desk:
      switch desk.workbenchTab {
      case .actions: WorkbenchView()
      case .queue: TasksView()
      }
    case .projects:
      WorkspacesView()
    case .accounts:
      AccountsSettingsPane()
        .background(DS.canvas)
    case .settings:
      SettingsView(embedded: true)
    case .assistant:
      AssistantView()
    }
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
      case "chat": desk.pane = .collab; desk.chatThread = ChatThreadsModel.shared.threads.first?.id
      case "board":
        desk.pane = .assistant
        UserDefaults.standard.set(AssistantTab.mindmap.rawValue, forKey: AssistantTab.storageKey)
      case "mq":
        desk.pane = .assistant
        UserDefaults.standard.set(AssistantTab.mq.rawValue, forKey: AssistantTab.storageKey)
      case "accounts": desk.pane = .accounts
      case "settings": desk.pane = .settings
      case "desk", "workbench": desk.pane = .desk; desk.workbenchTab = .actions
      case "collab", "sessions": desk.pane = .collab
      case "assistant", "panorama": desk.pane = .assistant
      default:
        if let p = Pane(rawValue: pName) { desk.pane = p }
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
        desk.pane = .settings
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
  /// 允许在单个隔离测试窗口内无鼠标键盘模拟地切换页面与浅色/暗夜主题（格式如 "collab:light" / "chat:dark"）。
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
      let parts = cmd.split(separator: ":").map(String.init)
      if let paneName = parts.first {
        switch paneName {
        case "collab", "sessions": desk.pane = .collab
        case "asks":
          desk.pane = .collab
          desk.chatThread = nil
          desk.showingAsks = true
        case "chat":
          // 原「AI 讨论」并进会话页：g-sel-<群名> 选中那个群（等群列表读出来再选；不写默认选全局 AI 群）
          desk.pane = .collab
          if let sel = parts.first(where: { $0.hasPrefix("g-sel-") }) {
            desk.pendingChatJump = Haiyin.ChatJumpRequest(project: String(sel.dropFirst(6)), messageID: nil)
          } else {
            desk.pendingChatJump = Haiyin.ChatJumpRequest(project: ChatStore.globalRoomName, messageID: nil)
          }
        case "accounts": desk.pane = .accounts
        case "permissions":
          desk.settingsTab = .permissions
          desk.pane = .settings
        case "desk", "skills", "workbench":
          desk.pane = .desk
          desk.workbenchTab = .actions
          desk.reload()
        case "board":
          desk.pane = .assistant
          UserDefaults.standard.set(AssistantTab.mindmap.rawValue, forKey: AssistantTab.storageKey)
        case "mq":
          desk.pane = .assistant
          UserDefaults.standard.set(AssistantTab.mq.rawValue, forKey: AssistantTab.storageKey)
        case "assistant", "panorama":
          desk.pane = .assistant
        case "workspaces", "projects":
          desk.pane = .projects
        default: break
        }
      }
      if parts.count >= 2, let t = Theme(rawValue: parts[1]) {
        UserDefaults.standard.set(t.rawValue, forKey: Theme.key)
        Theme.apply(t)
      }
      if parts.count >= 3 {
        for opt in parts.dropFirst(2) {
          if opt == "inspector=off" {
            UserDefaults.standard.set(false, forKey: "sessionInspectorVisible")
            UserDefaults.standard.set(false, forKey: "chatInspectorVisible")
            UserDefaults.standard.set(false, forKey: "boardInspectorVisible")
          } else if opt == "inspector=on" {
            UserDefaults.standard.set(true, forKey: "sessionInspectorVisible")
            UserDefaults.standard.set(true, forKey: "chatInspectorVisible")
          } else if opt.hasPrefix("pick=") {
            // 看板作战地图：直接打开某个成员（pick=member:<id>）或任务（pick=task:<编号>）的信息卡
            UserDefaults.standard.set(String(opt.dropFirst(5)), forKey: "boardPick")
            UserDefaults.standard.set(true, forKey: "boardInspectorVisible")
          } else if opt.hasPrefix("compose=") {
            // 会话页底栏输入框预填文字（只在内存里，截图用）
            PreviewCompose.text = String(opt.dropFirst(8))
            NotificationCenter.default.post(name: PreviewCompose.notification, object: nil)
          } else if opt.hasPrefix("select=") {
            // 会话页：直接选中指定成员（确保展示该成员的会话概览）
            let id = String(opt.dropFirst(7))
            desk.chatThread = nil
            desk.showingAsks = false
            collab.selected = id
            collab.sessionMemberCard = false
            UserDefaults.standard.set(true, forKey: "sessionInspectorVisible")
          } else if opt.hasPrefix("s-card=") {
            // 会话页：选中某个成员并把右栏换成它的信息卡（s-card=<成员ID>），s-card=off 回到会话概览
            let id = String(opt.dropFirst(7))
            if id == "off" {
              collab.sessionMemberCard = false
            } else {
              collab.selected = id
              collab.sessionMemberCard = true
              UserDefaults.standard.set(true, forKey: "sessionInspectorVisible")
            }
          } else if opt.hasPrefix("disabled=") {
            // 截图预览：只在内存里停用工具（disabled=codex,agy；disabled= 清空），不写 config.json
            let ids = opt.dropFirst(9).split(separator: ",").map(String.init)
            ConfigStore.shared.config.disabledTools = ids.sorted()
          } else if opt.hasPrefix("wp=") {
            // T159 背景图候选：wp=<图片路径>（wp=off 移除）、strength=<0.2…1>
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
              collab.selected = errRow.id
            }
          } else if opt == "demo=unhooked" {
            collab.previewDemoUnhooked = true
            collab.rebuildVisibleRows()
            if let row = collab.rows.first(where: { $0.unrecognized }) {
              collab.selected = row.id
            }
          } else if opt == "demo=off" {
            collab.previewDemoError = false
            collab.previewDemoUnhooked = false
            collab.rebuildVisibleRows()
          } else if opt.hasPrefix("tab=") {
            let t = String(opt.dropFirst(4))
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
            // 弹出系统「关于」面板（核对 App 显示名、版本与版权文字，T38）
            AboutPanel.show()
          } else if opt == "newsession-more=on" || opt == "newsession-more=off" {
            UserDefaults.standard.set(opt == "newsession-more=on", forKey: "newSessionPreviewShowMore")
          } else if opt.hasPrefix("newsession-tool=") {
            let t = String(opt.dropFirst(16))
            UserDefaults.standard.set(t == "off" ? "" : t, forKey: "newSessionPreviewTool")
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
          } else if opt.hasPrefix("offline=") {
            // 截图预览：展开指定工作区的「已结束（N）」折叠段（如 offline=haiyin、offline=off）
            let target = String(opt.dropFirst(8))
            if target == "off" || target.isEmpty {
              UserDefaults.standard.set("off", forKey: "previewOfflineExpanded")
            } else {
              for proj in target.split(separator: ",").map(String.init) where !proj.isEmpty {
                collab.collapsedProjects.remove(proj)
              }
              UserDefaults.standard.set(target, forKey: "previewOfflineExpanded")
            }
          } else if opt.hasPrefix("uncollapse=") {
            for proj in opt.dropFirst(11).split(separator: ",").map(String.init) where !proj.isEmpty {
              collab.collapsedProjects.remove(proj)
            }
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
}

// MARK: - 最左侧极窄图标轨（54pt，对齐 Codex / ChatGPT 桌面端审美）

private struct IconRail: View {
  @Binding var selection: Pane
  var activeTaskCount: Int
  var workingAgentCount: Int
  var waitingAgentCount: Int
  var errorAgentCount: Int
  /// 群聊未读总数（AI 讨论 12-14 并进会话页，红色数字挂在「会话」图标上）
  var chatUnread: Int = 0
  @AppStorage(Theme.key) private var rawTheme = Theme.light.rawValue
  @State private var hovered: Pane?
  @State private var hoverTheme = false

  private var primaryPanes: [Pane] {
    // 12-14 站长定（T63 / T68）：「会话」第一位，「全景」第二（不受多 AI 协作模式开关影响）
    [.collab, .assistant, .desk, .projects]
  }

  private var currentTheme: Theme {
    Theme(rawValue: rawTheme) ?? .light
  }

  var body: some View {
    VStack(spacing: 6) {
      ForEach(primaryPanes) { p in
        railButton(p)
      }

      Spacer()

      Rectangle()
        .fill(DS.divider)
        .frame(width: 24, height: 1)
        .padding(.vertical, 4)

      railButton(.accounts)
      railButton(.settings)

      // 主题一键切换
      Button {
        let next: Theme = currentTheme == .light ? .dark : .light
        rawTheme = next.rawValue
        Theme.apply(next)
      } label: {
        Image(systemName: currentTheme == .light ? "moon" : "sun.max")
          .font(.system(size: 14.5, weight: .regular))
          .foregroundStyle(hoverTheme ? .primary : .secondary)
          .frame(width: 36, height: 36)
          .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
              .fill(hoverTheme ? DS.hoverFill : Color.clear)
          )
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .onHoverAlways { hoverTheme = $0 }
      .instantTooltip(currentTheme == .light ? "切换到暗夜模式" : "切换到浅色模式", placement: .trailing)
    }
    .padding(.vertical, 10)
    .frame(width: 54)
    .frame(maxHeight: .infinity)
    .background(DS.listBg)
  }

  private func railButton(_ pane: Pane) -> some View {
    let active = selection == pane
    let isHovered = hovered == pane

    return Button {
      withAnimation(.easeInOut(duration: 0.14)) { selection = pane }
    } label: {
      ZStack(alignment: .topTrailing) {
        Image(systemName: pane.icon)
          .font(.system(size: 15.5, weight: active ? .semibold : .regular))
          .foregroundStyle(active ? .primary : (isHovered ? .primary : .secondary))
          .frame(width: 36, height: 36)
          .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
              .fill(active ? DS.selectedFill : (isHovered ? DS.hoverFill : Color.clear))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
              .strokeBorder(active ? DS.border : Color.clear, lineWidth: 0.75)
          )

        if pane == .settings && PermissionModel.shared.needsAttention {
          Circle().fill(Color.red).frame(width: 7, height: 7).offset(x: -4, y: 4)
        }

        // 会话状态微点（error 红最优先，其次 waiting 蓝、working 橙）
        if pane == .collab && (errorAgentCount > 0 || waitingAgentCount > 0 || workingAgentCount > 0) {
          Circle()
            .fill(errorAgentCount > 0 ? AgentState.error.color : (waitingAgentCount > 0 ? AgentState.waiting.color : AgentState.working.color))
            .frame(width: 7, height: 7)
            .offset(x: -4, y: 4)
        }

        // 群聊未读：红色数字（盖在状态微点上面）
        if pane == .collab && chatUnread > 0 {
          Text(chatUnread > 99 ? "99+" : "\(chatUnread)")
            .font(.system(size: 9, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.red))
            .offset(x: 2, y: -2)
        }

        // 动作工作台运行队列角标
        if pane == .desk && activeTaskCount > 0 {
          Text("\(activeTaskCount)")
            .font(.system(size: 9, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.accentColor))
            .offset(x: -1, y: 2)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHoverAlways { isOn in hovered = isOn ? pane : (hovered == pane ? nil : hovered) }
    .instantTooltip(pane.title, placement: .trailing)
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
            .font(.caption.weight(.medium))
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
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
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        } else {
          if item.status == .partial {
            Button("修复链接") {
              let res = desk.repairSkill(item)
              skillNotice = res.notice
              skillError = res.error
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
          if item.sourceExists && item.skillFileExists {
            Button {
              desk.ask(HaiyinAction.fromSkill(item))
            } label: {
              Label("开会话", systemImage: "play.fill")
                .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .instantTooltip("带着「\(item.displayName ?? item.name)」技能打开 AI 会话", placement: .bottomTrailing)
          }
          if item.sourceExists {
            Button {
              Terminal.open(item.sourcePath)
            } label: {
              Image(systemName: "folder")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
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
          .buttonStyle(.bordered)
          .controlSize(.small)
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
              .buttonStyle(.borderedProminent)
            Button("打开 cards 目录") { Terminal.open(Paths.packsDir) }
              .buttonStyle(.bordered)
          }
          .controlSize(.small)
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
          .foregroundStyle(isSelected ? Color.accentColor : .secondary)
          .padding(.horizontal, 5)
          .padding(.vertical, 1)
          .background(Capsule().fill(isSelected ? Color.accentColor.opacity(0.14) : DS.subtleFill))
      }
      .foregroundStyle(isSelected ? .primary : .secondary)
      .padding(.horizontal, 11)
      .padding(.vertical, 5.5)
      .background(Capsule().fill(isSelected ? DS.selectedFill : DS.surface))
      .overlay(Capsule().strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : DS.border, lineWidth: isSelected ? 1 : 0.75))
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
