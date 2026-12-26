import AccountCore
import AppKit
import HaiyinCore
import SwiftUI
import UniformTypeIdentifiers

/// 界面布局模式：与 Config.multiAgentCollab 一一对应，一键在极简日常界面与完整多智能体调度界面间切换。
enum InterfaceLayoutMode: String, CaseIterable, Identifiable, Sendable {
  case knowledge
  case engineering

  var id: String { rawValue }

  init(multiAgentCollab: Bool) {
    self = multiAgentCollab ? .engineering : .knowledge
  }

  var enablesMultiAgentCollab: Bool {
    self == .engineering
  }

  var title: String {
    switch self {
    case .knowledge: "知识工作"
    case .engineering: "软件工程"
    }
  }

  var subtitle: String {
    switch self {
    case .knowledge: "用于研究、写作与日常任务的极简界面（隐藏多智能体协作与全景看板）。"
    case .engineering: "用于编程、开发者工具与多智能体调度的完整界面（开启 AI 群、全景与角色）。"
    }
  }

  var icon: String {
    switch self {
    case .knowledge: "briefcase"
    case .engineering: "wrench.and.screwdriver"
    }
  }
}

/// 设置左侧三大分组
enum SettingsCategory: String, CaseIterable, Identifiable, Sendable {
  case preferences
  case agents
  case system

  var id: String { rawValue }

  var title: String {
    switch self {
    case .preferences: "偏好设置"
    case .agents: "智能体与协作"
    case .system: "工作区与系统"
    }
  }

  var sections: [SettingsSection] {
    switch self {
    case .preferences: [.general, .shot]
    case .agents: [.accounts, .presets, .packs, .permissions]
    case .system: [.workspaces]
    }
  }
}

enum SettingsSection: String, CaseIterable, Identifiable, Sendable {
  case presets
  case accounts
  case workspaces
  case packs
  case shot
  case permissions
  case general

  var id: String { rawValue }
  var title: String {
    switch self {
    case .presets: "角色"
    case .accounts: "账号与模型源"
    case .workspaces: "工作区"
    case .packs: "技能"
    case .shot: "海印截图"
    case .permissions: "权限"
    case .general: "常规"
    }
  }
  var icon: String {
    switch self {
    case .presets: "square.stack.3d.up"
    case .accounts: "person.badge.key"
    case .workspaces: "folder"
    case .packs: "puzzlepiece.extension"
    case .shot: "camera.viewfinder"
    case .permissions: "checkmark.shield"
    case .general: "slider.horizontal.3"
    }
  }

  var category: SettingsCategory {
    switch self {
    case .general, .shot: .preferences
    case .accounts, .presets, .packs, .permissions: .agents
    case .workspaces: .system
    }
  }

  var searchKeywords: [String] {
    switch self {
    case .general:
      [
        "常规", "通用", "界面布局", "布局", "知识工作", "软件工程", "多智能体",
        "外观", "主题", "浅色", "暗夜", "默认工具", "背景图", "壁纸",
        "通知", "桌面通知", "同步", "翻译", "本机翻译", "更新", "检查更新",
        "数据迁移", "导入", "导出", "引导", "向导", "数据目录",
      ]
    case .shot:
      ["海印截图", "截图", "截屏", "快捷键", "标注", "shot"]
    case .accounts:
      [
        "账号与模型源", "账号", "登录", "额度", "代理", "模型", "模型源",
        "本地模型", "lm studio", "api", "claude", "codex", "agy", "opencode",
      ]
    case .presets:
      ["角色", "预设", "大脑", "工人", "守则", "提示词", "模板", "身份", "yolo"]
    case .packs:
      ["技能", "skill", "快捷卡片", "卡片", "软链接"]
    case .permissions:
      ["权限", "授权", "自动化", "屏幕录制", "hooks", "cli", "命令行"]
    case .workspaces:
      ["工作区", "目录", "项目", "仓库", "副本", "worktree", "关于我"]
    }
  }

  /// 按查询词过滤分组后的设置项：空查询返回完整三分组；有查询时按标题与关键词大小写不敏感匹配并隐藏空分组。
  static func filteredSections(
    query: String,
    includeAccounts: Bool = true
  ) -> [(category: SettingsCategory, items: [SettingsSection])] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return SettingsCategory.allCases.compactMap { category in
      var items = category.sections
      if !includeAccounts {
        items.removeAll { $0 == .accounts }
      }
      if !trimmed.isEmpty {
        items = items.filter { section in
          section.title.lowercased().contains(trimmed)
            || section.rawValue.lowercased().contains(trimmed)
            || section.searchKeywords.contains { $0.lowercased().contains(trimmed) }
        }
      }
      guard !items.isEmpty else { return nil }
      return (category: category, items: items)
    }
  }
}

/// Antigravity 风格居中圆角设置浮窗：挂在主窗口顶层，支持点击蒙层、Esc 或右上角 × 关闭。
struct SettingsModalOverlay: View {
  var initialTab: SettingsSection? = nil
  var onClose: () -> Void

  var body: some View {
    GeometryReader { geo in
      let cardWidth = min(max(780, geo.size.width - 120), 960)
      let cardHeight = min(max(540, geo.size.height - 96), 700)

      ZStack {
        Color.black.opacity(0.38)
          .ignoresSafeArea()
          .contentShape(Rectangle())
          .onTapGesture { onClose() }

        SettingsView(
          embedded: false,
          modal: true,
          initialTab: initialTab,
          onClose: onClose
        )
        .frame(width: cardWidth, height: cardHeight)
        .background(DS.canvas)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(DS.border, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.24), radius: 28, y: 12)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .onExitCommand { onClose() }
    .background {
      // 焦点不在文本输入时也能通过 Esc 关闭浮窗
      Button("") { onClose() }
        .keyboardShortcut(.cancelAction)
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
  }
}

/// 设置视图：支持居中圆角浮窗（modal）、独立设置窗口（⌘,）与旧嵌入式主窗口右侧浏览。
struct SettingsView: View {
  var embedded: Bool = false
  var modal: Bool = false
  var initialTab: SettingsSection? = nil
  var onClose: (() -> Void)? = nil

  @State private var desk = Haiyin.shared
  @State private var configStore = ConfigStore.shared
  @State private var collab = Collab.shared
  @State private var permissions = PermissionModel.shared
  @State private var section: SettingsSection
  @State private var searchQuery = ""
  @State private var hoveredSection: SettingsSection?
  @State private var closeHovered = false
  @State private var accountCardHovered = false
  @State private var cachedProfiles: [String: [Clix.Profile]] = [:]

  init(
    embedded: Bool = false,
    modal: Bool = false,
    initialTab: SettingsSection? = nil,
    onClose: (() -> Void)? = nil
  ) {
    self.embedded = embedded
    self.modal = modal
    self.initialTab = initialTab
    self.onClose = onClose
    _section = State(initialValue: Self.resolveInitialSection(initialTab: initialTab))
  }

  static func resolveInitialSection(
    initialTab: SettingsSection? = nil,
    savedRaw: String? = UserDefaults.standard.string(forKey: "openSettingsTab")
  ) -> SettingsSection {
    if let initialTab { return initialTab }
    if let savedRaw, let parsed = SettingsSection(rawValue: savedRaw) {
      return parsed
    }
    return .general
  }

  private var includeAccounts: Bool {
    modal || !embedded
  }

  private var filteredGroups: [(category: SettingsCategory, items: [SettingsSection])] {
    SettingsSection.filteredSections(query: searchQuery, includeAccounts: includeAccounts)
  }

  var body: some View {
    HStack(spacing: 0) {
      sidebar
      Rectangle().fill(DS.divider).frame(width: 1)
      VStack(spacing: 0) {
        if let onClose {
          modalTopBar(onClose: onClose)
        }
        Group {
          switch section {
          case .presets:
            PresetsSettingsPane()
          case .accounts:
            AccountsSettingsPane()
          case .workspaces:
            WorkspacesSettingsPane()
          case .packs:
            PacksSettingsPane()
          case .shot:
            ShotSettingsPane()
          case .permissions:
            PermissionsPane()
          case .general:
            GeneralSettingsPane()
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(DS.canvas)
    }
    .modifier(SettingsFrameModifier(embedded: embedded, modal: modal))
    .background(DS.canvas)
    .onAppear {
      if modal {
        if let initialTab {
          section = initialTab
        }
      } else if embedded {
        section = desk.settingsTab == .accounts ? .general : desk.settingsTab
      }
      loadSidebarAccountsIfNeeded()
    }
    .onChange(of: desk.settingsTab) { _, next in
      if modal || !embedded {
        section = next
      } else if next != .accounts {
        section = next
      }
    }
    .task {
      guard includeAccounts else { return }
      await LiveQuota.shared.loop()
    }
  }

  private func modalTopBar(onClose: @escaping () -> Void) -> some View {
    HStack(spacing: 8) {
      Text("\(section.category.title) / \(section.title)")
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(.tertiary)
      Spacer()
      Button(action: onClose) {
        Image(systemName: "xmark")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(closeHovered ? .primary : .secondary)
          .frame(width: 26, height: 26)
          .background(
            Circle()
              .fill(closeHovered ? DS.hoverFill : Color.clear)
          )
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .onHover { closeHovered = $0 }
      .help("关闭（Esc）")
    }
    .padding(.horizontal, 18)
    .padding(.top, 12)
    .padding(.bottom, 2)
  }

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 10) {
      searchField

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if filteredGroups.isEmpty {
            Text("没有匹配的设置项")
              .font(.caption)
              .foregroundStyle(.tertiary)
              .frame(maxWidth: .infinity, alignment: .center)
              .padding(.vertical, 24)
          } else {
            ForEach(filteredGroups, id: \.category.id) { group in
              VStack(alignment: .leading, spacing: 3) {
                Text(group.category.title)
                  .font(.system(size: 11, weight: .medium))
                  .foregroundStyle(.tertiary)
                  .padding(.horizontal, 10)
                  .padding(.bottom, 2)

                ForEach(group.items) { item in
                  sidebarRow(item)
                }
              }
            }
          }
        }
        .padding(.vertical, 2)
      }

      if includeAccounts {
        sidebarAccountCard
      }
    }
    .padding(.horizontal, 12)
    .padding(.top, 14)
    .padding(.bottom, 12)
    .frame(width: 224)
    .background(DS.listBg)
  }

  private var searchField: some View {
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 12))
        .foregroundStyle(.tertiary)
      TextField("搜索设置", text: $searchQuery)
        .textFieldStyle(.plain)
        .font(.system(size: 12.5))
      if !searchQuery.isEmpty {
        Button {
          searchQuery = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 12))
            .foregroundStyle(.tertiary)
        }
        .buttonStyle(.plain)
        .help("清除搜索")
      }
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(DS.subtleFill)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(DS.border, lineWidth: 1)
    )
  }

  private func sidebarRow(_ item: SettingsSection) -> some View {
    let active = section == item
    let hovered = hoveredSection == item
    return Button {
      withAnimation(.easeInOut(duration: 0.14)) {
        section = item
        if embedded || modal { desk.settingsTab = item }
      }
    } label: {
      HStack(spacing: 9) {
        Image(systemName: item.icon)
          .font(.system(size: 13, weight: active ? .semibold : .regular))
          .foregroundStyle(active ? .primary : .secondary)
          .frame(width: 18)
        Text(item.title)
          .font(.system(size: 13, weight: active ? .semibold : .regular))
          .foregroundStyle(active ? .primary : .secondary)
          .lineLimit(1)
        Spacer(minLength: 4)
        if item == .permissions && permissions.needsAttention {
          Circle()
            .fill(DS.stateError)
            .frame(width: 6, height: 6)
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(active ? DS.selectedFill : (hovered ? DS.hoverFill : Color.clear))
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { isOver in
      hoveredSection = isOver ? item : (hoveredSection == item ? nil : hoveredSection)
    }
  }

  private struct ActiveAccountSummary {
    var tool: AccountTool
    var name: String
    var initial: String
    var quotaText: String
    var tint: Color
  }

  private var activeAccountSummary: ActiveAccountSummary? {
    let byTool = collab.clixProfiles.isEmpty ? cachedProfiles : collab.clixProfiles
    var order: [AccountTool] = []
    if let preferred = AccountTool(rawValue: configStore.config.defaultTool) {
      order.append(preferred)
    }
    for fallback in [AccountTool.agy, .claude, .codex] where !order.contains(fallback) {
      order.append(fallback)
    }

    for tool in order {
      let list = byTool[tool.rawValue] ?? []
      let loggedIn = list.filter { $0.loginEmail != nil || $0.email != nil }
      guard let profile = loggedIn.first(where: \.isDefault) ?? loggedIn.first else { continue }
      let displayName = profile.displayName(in: list)
      let initial = displayName.trimmingCharacters(in: .whitespacesAndNewlines).first.map {
        String($0).uppercased()
      } ?? "?"
      let cached = collab.cachedUsage[tool]?.accounts.first { $0.profile == profile.name }
      let quotaInfo = LiveQuota.shared.info(tool: tool, profile: profile, fallback: cached)
      let quotaText = formatQuotaSummary(info: quotaInfo, tool: tool, plan: profile.plan)
      return ActiveAccountSummary(
        tool: tool,
        name: displayName,
        initial: initial,
        quotaText: quotaText,
        tint: toolTint(tool)
      )
    }
    return nil
  }

  private func toolTint(_ tool: AccountTool) -> Color {
    switch tool {
    case .claude: DS.toolClaude
    case .codex: DS.toolCodex
    case .agy: DS.toolAgy
    }
  }

  private func formatQuotaSummary(info: QuotaInfo?, tool: AccountTool, plan: String?) -> String {
    if let info {
      let windows = LiveQuota.primaryWindows(from: info.windows, tool: tool.rawValue)
      let five = windows.first { $0.kind == .fiveHour }
      let week = windows.first { $0.kind == .week }
      let fiveRem = five.map { Int(min(max(100 - $0.usedPercent, 0), 100).rounded()) }
      let weekRem = week.map { Int(min(max(100 - $0.usedPercent, 0), 100).rounded()) }
      switch (fiveRem, weekRem) {
      case let (f?, w?): return "5h \(f)% · 周 \(w)%"
      case let (f?, nil): return "5h \(f)%"
      case let (nil, w?): return "周 \(w)%"
      case (nil, nil): break
      }
    }
    if let plan, !plan.isEmpty {
      return "\(tool.rawValue) · \(plan)"
    }
    return "\(tool.rawValue) · 查看额度"
  }

  private func loadSidebarAccountsIfNeeded() {
    guard includeAccounts else { return }
    LiveQuota.shared.reloadNow()
    if collab.clixProfiles.isEmpty && cachedProfiles.isEmpty {
      Task.detached(priority: .utility) {
        let loaded = Clix.loadProfiles()
        await MainActor.run {
          cachedProfiles = loaded
        }
      }
    }
  }

  private var sidebarAccountCard: some View {
    Button {
      withAnimation(.easeInOut(duration: 0.14)) {
        searchQuery = ""
        section = .accounts
        if embedded || modal { desk.settingsTab = .accounts }
      }
    } label: {
      HStack(spacing: 9) {
        if let summary = activeAccountSummary {
          Circle()
            .fill(summary.tint)
            .frame(width: 28, height: 28)
            .overlay(
              Text(summary.initial)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
            )
          VStack(alignment: .leading, spacing: 2) {
            Text(summary.name)
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(.primary)
              .lineLimit(1)
            Text(summary.quotaText)
              .font(.system(size: 10.5).monospacedDigit())
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        } else {
          Circle()
            .fill(DS.subtleFill)
            .frame(width: 28, height: 28)
            .overlay(
              Image(systemName: "person")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            )
          VStack(alignment: .leading, spacing: 2) {
            Text("未登录账号")
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(.primary)
              .lineLimit(1)
            Text("点此配置")
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
        Spacer(minLength: 4)
        Image(systemName: "chevron.right")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .background(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(section == .accounts ? DS.selectedFill : (accountCardHovered ? DS.hoverFill : DS.surface))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(DS.border, lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { accountCardHovered = $0 }
    .help("查看账号与额度")
  }
}

private struct SettingsFrameModifier: ViewModifier {
  var embedded: Bool
  var modal: Bool
  func body(content: Content) -> some View {
    if modal {
      content.frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if embedded {
      content
        .frame(minWidth: 600, minHeight: 480)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      content
        .frame(minWidth: 940, minHeight: 620)
        .frame(width: 1080, height: 710)
    }
  }
}

// MARK: - 一、角色管理（直连 HaiyinCore.RoleStore / SQLite roles 表，合二为一替代旧预设与固定身份）

private struct PresetsSettingsPane: View {
  @State private var store = PresetStore.shared
  @State private var ruleStore = RuleStore.shared
  @State private var configStore = ConfigStore.shared
  @State private var selectedId: String?
  @State private var searchText = ""
  @State private var previewTool = "claude"
  @State private var importHint: String?
  @State private var showCommand = false
  @State private var draftIdText = ""
  @State private var idError: String?
  @State private var showNewRoleSheet = false

  private var filtered: [LaunchPreset] {
    let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !q.isEmpty else { return store.presets }
    return store.presets.filter {
      $0.name.lowercased().contains(q)
      || $0.id.lowercased().contains(q)
      || ($0.project?.lowercased().contains(q) ?? false)
      || $0.summary.lowercased().contains(q)
      || $0.prompt.lowercased().contains(q)
    }
  }

  private var globalRoles: [LaunchPreset] {
    filtered.filter { ($0.project ?? "").isEmpty }
  }

  /// 按项目名分组的项目专属角色
  private var projectRoleGroups: [(project: String, roles: [LaunchPreset])] {
    var order: [String] = []
    var grouped: [String: [LaunchPreset]] = [:]
    for item in filtered {
      guard let p = item.project, !p.isEmpty else { continue }
      if grouped[p] == nil { order.append(p) }
      grouped[p, default: []].append(item)
    }
    return order.map { ($0, grouped[$0] ?? []) }
  }

  /// 已登记工作区名称列表（去重保序）
  private var workspaceNames: [String] {
    var seen = Set<String>()
    var out: [String] = []
    for ws in configStore.config.workspaces {
      let n = ws.name.trimmingCharacters(in: .whitespacesAndNewlines)
      if !n.isEmpty, seen.insert(n).inserted {
        out.append(n)
      }
    }
    return out
  }

  private var current: LaunchPreset? {
    if let id = selectedId, let hit = store.presets.first(where: { $0.id == id }) { return hit }
    return store.presets.first
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 4) {
        Text("角色")
          .font(.system(size: 22, weight: .bold))
        Text("统一管理全局与项目专属角色的颜色、大脑能力、守则与开场提示词；新会话不选角色时默认为零注入的「自由对话」。")
          .font(.callout)
          .foregroundStyle(.secondary)
      }

      HStack(alignment: .top, spacing: 16) {
        listCard
          .frame(width: 276)
          .frame(maxHeight: .infinity)

        detailCard
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .padding(22)
    .onAppear {
      store.reload()
      ruleStore.reload()
      if selectedId == nil { selectedId = store.presets.first?.id }
      syncDraftId(for: current)
    }
    .onChange(of: selectedId) { _, _ in
      syncDraftId(for: current)
    }
    .sheet(isPresented: $showNewRoleSheet) {
      NewRoleSheet(workspaceNames: workspaceNames) { created in
        selectedId = created.id
        syncDraftId(for: created)
      }
    }
  }

  private func syncDraftId(for role: LaunchPreset?) {
    draftIdText = role?.id ?? ""
    idError = nil
  }

  private var listCard: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        Text("角色")
          .font(.system(size: 14, weight: .semibold))
        Text("\(store.presets.count) 个")
          .font(.caption)
          .foregroundStyle(.secondary)
        Spacer()
        Menu {
          Button("自定义新建角色…") {
            showNewRoleSheet = true
          }
          Button("快速新建空白角色") {
            let p = store.addNew(role: .worker)
            selectedId = p.id
          }
          Button("快速新建大脑角色") {
            let p = store.addNew(isBrain: true, role: .brain)
            selectedId = p.id
          }
          Divider()
          Menu("从模板库新建") {
            ForEach(LaunchPreset.templates) { tpl in
              Button("\(tpl.name) — \(tpl.summary)") {
                let p = store.addFromTemplate(tpl)
                selectedId = p.id
              }
            }
          }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "plus").font(.system(size: 11, weight: .bold))
            Text("新建").font(.system(size: 12, weight: .semibold))
          }
          .foregroundStyle(.white)
          .padding(.horizontal, 10)
          .padding(.vertical, 5)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.green))
        } primaryAction: {
          showNewRoleSheet = true
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
      }
      .padding(.horizontal, 14)
      .padding(.top, 14)
      .padding(.bottom, 10)

      TextField("搜索角色名、ID 或项目", text: $searchText)
        .textFieldStyle(.roundedBorder)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)

      ScrollView {
        LazyVStack(alignment: .leading, spacing: 4) {
          if !globalRoles.isEmpty {
            roleGroupHeader("全局角色", count: globalRoles.count)
            ForEach(globalRoles) { p in
              roleRow(p)
            }
          }
          ForEach(projectRoleGroups, id: \.project) { group in
            roleGroupHeader("项目 · \(group.project)", count: group.roles.count)
              .padding(.top, globalRoles.isEmpty && group.project == projectRoleGroups.first?.project ? 0 : 6)
            ForEach(group.roles) { p in
              roleRow(p)
            }
          }
          if filtered.isEmpty {
            Text("没有匹配的角色")
              .font(.caption)
              .foregroundStyle(.tertiary)
              .frame(maxWidth: .infinity, alignment: .center)
              .padding(.vertical, 24)
          }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
      }

      Rectangle().fill(DS.divider).frame(height: 1)

      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 10) {
          Button("导入 JSON") { importPresetFile() }
            .buttonStyle(.plain)
            .font(.caption.weight(.medium))
            .foregroundStyle(Color.accentColor)
          Spacer()
          Button("定位数据库") { Terminal.reveal(PresetStore.databasePath) }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        if let hint = importHint {
          Text(hint).font(.caption2).foregroundStyle(.secondary)
        } else {
          Text("角色存于本地数据库 roles 表，不改动原守则 md。")
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
    }
    .surfaceCard(radius: 12)
  }

  private func roleGroupHeader(_ title: String, count: Int) -> some View {
    HStack(spacing: 6) {
      Text(title)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
      Text("\(count)")
        .font(.system(size: 10, weight: .medium).monospacedDigit())
        .foregroundStyle(.tertiary)
      Spacer()
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 4)
  }

  private func roleRow(_ p: LaunchPreset) -> some View {
    let active = current?.id == p.id
    return Button {
      selectedId = p.id
      if !p.tools.contains(previewTool), let first = p.tools.first {
        previewTool = first
      }
    } label: {
      HStack(alignment: .top, spacing: 8) {
        Circle()
          .fill(p.enabled ? p.tint : p.tint.opacity(0.32))
          .frame(width: 8, height: 8)
          .padding(.top, 5)
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 5) {
            Text(p.name.isEmpty ? "未命名角色" : p.name)
              .font(.system(size: 13, weight: .semibold))
              .foregroundStyle(p.enabled ? .primary : .secondary)
              .lineLimit(1)
            if p.isBrain {
              Text("大脑")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(p.tint)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(p.tint.opacity(0.14)))
            }
            Spacer(minLength: 4)
            Text(p.id)
              .font(.system(size: 10, design: .monospaced))
              .foregroundStyle(.tertiary)
              .lineLimit(1)
          }
          if !p.summary.isEmpty {
            Text(p.summary)
              .font(.system(size: 11.5))
              .foregroundStyle(.secondary)
              .lineLimit(2)
              .multilineTextAlignment(.leading)
          }
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 9, style: .continuous)
          .fill(active ? DS.selectedFill : Color.clear)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 9, style: .continuous)
          .strokeBorder(active ? p.tint.opacity(0.35) : Color.clear, lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  @ViewBuilder
  private var detailCard: some View {
    if let p = current {
      let binding = Binding<LaunchPreset>(
        get: { store.preset(id: p.id) ?? p },
        set: { store.update($0) }
      )
      let currentRole = binding.wrappedValue
      VStack(spacing: 0) {
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            // 顶部标题栏
            HStack(alignment: .center, spacing: 10) {
              IconTile(symbol: currentRole.roleIcon, color: currentRole.tint, size: 34)
              VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                  Text(currentRole.name.isEmpty ? "未命名角色" : currentRole.name)
                    .font(.system(size: 18, weight: .bold))
                  Text(currentRole.id)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(DS.subtleFill))
                  if currentRole.isBuiltin {
                    Chip(text: "内置", tint: .secondary)
                  }
                  if currentRole.isBrain {
                    Chip(text: "调度大脑", tint: currentRole.tint)
                  }
                }
                Text(currentRole.enabled ? "已启用 · 新建会话与切换身份时可选用" : "已停用")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer()
              Toggle("", isOn: binding.enabled)
                .toggleStyle(.switch)
                .labelsHidden()
              Menu {
                Button("复制角色") {
                  let copy = store.duplicate(currentRole)
                  selectedId = copy.id
                }
                Divider()
                Button("删除角色", role: .destructive) {
                  let idx = store.presets.firstIndex(where: { $0.id == p.id })
                  store.delete(p.id)
                  if let idx, !store.presets.isEmpty {
                    selectedId = store.presets[min(idx, store.presets.count - 1)].id
                  } else {
                    selectedId = store.presets.first?.id
                  }
                }
                .disabled(currentRole.isBuiltin || RoleRecord.builtinIds.contains(currentRole.id))
              } label: {
                Image(systemName: "ellipsis.circle")
                  .font(.system(size: 16))
                  .foregroundStyle(.secondary)
              }
              .menuStyle(.borderlessButton)
              .fixedSize()
            }

            // 名称 + 英文 ID
            HStack(alignment: .top, spacing: 14) {
              VStack(alignment: .leading, spacing: 6) {
                fieldLabel("角色名称")
                styledTextField("例如：调度大脑 / 运维值班 / 前端工人", text: binding.name)
              }
              .frame(maxWidth: .infinity)

              VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                  fieldLabel("英文 ID")
                  if currentRole.isBuiltin || RoleRecord.builtinIds.contains(currentRole.id) {
                    Text("内置不可改")
                      .font(.caption2)
                      .foregroundStyle(.tertiary)
                  }
                }
                if currentRole.isBuiltin || RoleRecord.builtinIds.contains(currentRole.id) {
                  HStack {
                    Text(currentRole.id)
                      .font(.system(size: 13, design: .monospaced))
                      .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "lock.fill")
                      .font(.system(size: 11))
                      .foregroundStyle(.tertiary)
                  }
                  .padding(.horizontal, 12)
                  .padding(.vertical, 8)
                  .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill.opacity(0.6)))
                  .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
                } else {
                  HStack(spacing: 6) {
                    TextField("小写字母/数字/-/_", text: $draftIdText)
                      .textFieldStyle(.plain)
                      .font(.system(size: 13, design: .monospaced))
                      .padding(.horizontal, 10)
                      .padding(.vertical, 8)
                      .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
                      .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(idError != nil ? DS.stateError.opacity(0.6) : DS.border, lineWidth: 1))
                      .onSubmit { applyDraftId(for: currentRole) }
                    if RoleStore.normalizeId(draftIdText) != currentRole.id {
                      Button("应用") { applyDraftId(for: currentRole) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                  }
                  if let idError {
                    Text(idError)
                      .font(.caption2)
                      .foregroundStyle(DS.stateError)
                  }
                }
              }
              .frame(width: 220)
            }

            // 简介
            VStack(alignment: .leading, spacing: 6) {
              fieldLabel("简介")
              styledTextField("一句话描述这个角色的职责或适用场景", text: binding.summary)
            }

            // 所属项目 + 头像颜色
            HStack(alignment: .top, spacing: 18) {
              VStack(alignment: .leading, spacing: 6) {
                fieldLabel("所属项目")
                HStack(spacing: 8) {
                  Picker("", selection: Binding<String>(
                    get: { currentRole.project ?? "" },
                    set: { next in
                      var updated = currentRole
                      updated.project = next.isEmpty ? nil : next
                      binding.wrappedValue = updated
                    }
                  )) {
                    Text("全部项目（全局）").tag("")
                    if !workspaceNames.isEmpty {
                      Divider()
                      ForEach(workspaceNames, id: \.self) { ws in
                        Text(ws).tag(ws)
                      }
                    }
                    if let p = currentRole.project, !p.isEmpty, !workspaceNames.contains(p) {
                      Divider()
                      Text(p).tag(p)
                    }
                  }
                  .pickerStyle(.menu)
                  .labelsHidden()
                  .frame(width: 190)

                  if currentRole.project != nil {
                    Button("设为全局") {
                      var updated = currentRole
                      updated.project = nil
                      binding.wrappedValue = updated
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                  }
                }
                Text("绑定项目后，在该项目新开会话时会自动置前展示。")
                  .font(.caption2)
                  .foregroundStyle(.tertiary)
              }

              VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                  fieldLabel("头像颜色")
                  Text(currentRole.color.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                HStack(spacing: 9) {
                  ForEach(RoleColor.allCases, id: \.self) { c in
                    let picked = currentRole.color == c
                    Button {
                      var updated = currentRole
                      updated.color = c
                      binding.wrappedValue = updated
                    } label: {
                      ZStack {
                        Circle()
                          .fill(c.tint)
                          .frame(width: 22, height: 22)
                        if picked {
                          Circle()
                            .strokeBorder(Color.primary.opacity(0.75), lineWidth: 2)
                            .frame(width: 28, height: 28)
                          Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                        }
                      }
                      .frame(width: 28, height: 28)
                      .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(c.displayName)
                  }
                }
              }
              Spacer(minLength: 0)
            }

            // 调度大脑开关 + Codex 权限
            VStack(alignment: .leading, spacing: 8) {
              Toggle(isOn: binding.isBrain) {
                VStack(alignment: .leading, spacing: 2) {
                  Text("作为调度大脑（置顶并接收 role:brain 通知）")
                    .font(.callout.weight(.medium))
                  Text("开启后，此角色会话在左侧列表置顶展示，并纳入大脑路由与收件箱机制。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
              }
              .disabled(currentRole.id == "brain")

              if currentRole.supports(tool: "codex") {
                Toggle("Codex 新开会话启用 YOLO mode（不 resume、不弹批准框）", isOn: binding.codexYolo)
                  .font(.callout)
              }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(DS.subtleFill))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(DS.border, lineWidth: 1))

            // 附带守则文件
            VStack(alignment: .leading, spacing: 8) {
              HStack {
                fieldLabel("附带守则文件（可选）")
                Spacer()
                Button("+ 添加守则 .md") {
                  let panel = NSOpenPanel()
                  panel.allowsMultipleSelection = false
                  panel.canChooseDirectories = false
                  panel.canChooseFiles = true
                  panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
                  panel.directoryURL = URL(fileURLWithPath: Paths.expand("~/Downloads"))
                  NSApp.activate()
                  guard panel.runModal() == .OK, let picked = panel.url else { return }
                  let pretty = Paths.pretty(picked.path)
                  var next = currentRole
                  if !next.ruleFiles.contains(where: { Paths.pretty(Paths.expand($0)) == pretty }) {
                    next.ruleFiles.append(pretty)
                    binding.wrappedValue = next
                  }
                }
                  .buttonStyle(.plain)
                  .font(.caption)
                  .foregroundStyle(Color.accentColor)
              }

              let docs = currentRole.orderedRuleDocs
              if docs.isEmpty {
                Text("未附带守则文件，可点击右上角添加项目 docs/rules/*.md")
                  .font(.caption)
                  .foregroundStyle(.tertiary)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .padding(.vertical, 4)
              } else {
                VStack(spacing: 0) {
                  ForEach(Array(docs.enumerated()), id: \.element.id) { index, doc in
                    HStack(spacing: 10) {
                      VStack(alignment: .leading, spacing: 3) {
                        Text(doc.fileName)
                          .font(.callout.weight(.medium))
                          .lineLimit(1)
                        Text(doc.tildePath)
                          .font(.system(size: 11, design: .monospaced))
                          .foregroundStyle(.secondary)
                          .lineLimit(1)
                          .truncationMode(.middle)
                      }
                      if !FileManager.default.fileExists(atPath: doc.path) {
                        Text("未找到")
                          .font(.caption2.weight(.medium))
                          .foregroundStyle(.orange)
                      }
                      Spacer(minLength: 4)
                      Button("打开") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: doc.path))
                      }
                      .buttonStyle(.bordered)
                      .controlSize(.small)
                      Button("移除", role: .destructive) {
                        var next = currentRole
                        next.ruleFiles.removeAll { RuleDoc.normalizeId($0) == doc.id }
                        binding.wrappedValue = next
                      }
                      .buttonStyle(.bordered)
                      .controlSize(.small)
                    }
                    .padding(.vertical, 8)
                    if index < docs.count - 1 {
                      Rectangle().fill(DS.divider).frame(height: 1)
                    }
                  }
                }
                .padding(.horizontal, 10)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(DS.subtleFill))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
              }
            }

            // 开场提示词
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                fieldLabel("开场提示词")
                Spacer()
                Text("保持精简即可，留空则只注入上方勾选的守则文件")
                  .font(.caption2)
                  .foregroundStyle(.tertiary)
              }
              ZStack(alignment: .topLeading) {
                PlainRuleEditor(text: binding.prompt, inset: NSSize(width: 10, height: 8))
                  .frame(minHeight: 105, maxHeight: 155)
                if currentRole.prompt.isEmpty {
                  Text("写下每次新开这个角色时想交代的精简要求（可留空）…")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .allowsHitTesting(false)
                }
              }
              .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
              .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
            }

            // 适用工具（4 个工具：Claude / agy / Codex / OpenCode）
            VStack(alignment: .leading, spacing: 8) {
              fieldLabel("适用工具")
              Text("仅在已勾选的工具新建会话时展示并使用此角色。")
                .font(.caption)
                .foregroundStyle(.secondary)
              LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(LaunchPreset.allTools, id: \.id) { item in
                  agentToggleCard(item: item, preset: binding)
                }
              }
            }

            // 启动提示词预览
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                fieldLabel("启动提示词预览")
                Spacer()
                Picker("", selection: $previewTool) {
                  ForEach(LaunchPreset.allTools, id: \.id) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .frame(width: 148)
              }

              Text(currentRole.renderedPreview(for: previewTool))
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 1))

              DisclosureGroup("查看真实启动命令", isExpanded: $showCommand) {
                let cmd = Clix.launchCommand(
                  tool: previewTool,
                  account: nil,
                  role: currentRole.role,
                  preset: currentRole
                )
                HStack(alignment: .top, spacing: 8) {
                  CodeBox(text: cmd)
                  Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cmd, forType: .string)
                  } label: {
                    Image(systemName: "doc.on.doc")
                  }
                  .buttonStyle(.bordered)
                  .controlSize(.small)
                }
                .padding(.top, 4)
              }
              .font(.caption)
              .foregroundStyle(.secondary)
            }
          }
          .padding(20)
        }

        Rectangle().fill(DS.divider).frame(height: 1)

        HStack {
          if let err = store.lastError {
            Label(err, systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(DS.stateError)
          } else {
            Text("修改自动保存到本地数据库，新建会话与 CLI 即时生效。")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button("复制为新角色") {
            let copy = store.duplicate(currentRole)
            selectedId = copy.id
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
      }
      .surfaceCard(radius: 12)
    } else {
      ContentUnavailableView("还没有角色", systemImage: "square.stack.3d.up",
                             description: Text("点击左侧「+ 新建」创建你的第一个角色"))
        .surfaceCard(radius: 12)
    }
  }

  private func applyDraftId(for role: LaunchPreset) {
    do {
      let updated = try store.renameId(from: role.id, to: draftIdText, updating: role)
      idError = nil
      selectedId = updated.id
      draftIdText = updated.id
    } catch {
      idError = error.localizedDescription
    }
  }

  private func agentToggleCard(item: (id: String, name: String, icon: String), preset: Binding<LaunchPreset>) -> some View {
    let selected = preset.wrappedValue.tools.contains(item.id)
    let tint: Color = MemberVisual.toolTint(item.id)
    return Button {
      var next = preset.wrappedValue
      if selected {
        if next.tools.count > 1 { next.tools.removeAll { $0 == item.id } }
      } else {
        next.tools.append(item.id)
      }
      preset.wrappedValue = next
    } label: {
      HStack(spacing: 9) {
        IconTile(symbol: item.icon, color: tint, size: 28)
        Text(item.name)
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(.primary)
        Spacer(minLength: 4)
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
          .font(.system(size: 16))
          .foregroundStyle(selected ? Color.green : Color.secondary.opacity(0.35))
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 10)
      .frame(maxWidth: .infinity)
      .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(selected ? Color.green.opacity(0.05) : DS.surface))
      .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(selected ? Color.green.opacity(0.65) : DS.border, lineWidth: selected ? 1.2 : 1))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func fieldLabel(_ text: String) -> some View {
    Text(text).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.primary)
  }

  private func styledTextField(_ placeholder: String, text: Binding<String>) -> some View {
    TextField(placeholder, text: text)
      .textFieldStyle(.plain)
      .font(.system(size: 13))
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
      .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 1))
  }

  private func importPresetFile() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowedContentTypes = [.json]
    NSApp.activate()
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let n = try store.importJSON(from: url.path)
      importHint = "已导入 \(n) 个角色"
      selectedId = store.presets.last?.id
    } catch {
      importHint = "导入失败：\(error.localizedDescription)"
    }
  }
}

/// 新建角色弹窗（支持指定英文 ID、中文名称、所属项目、头像颜色与调度大脑开关）
private struct NewRoleSheet: View {
  @Environment(\.dismiss) private var dismiss
  var workspaceNames: [String]
  var onCreated: (LaunchPreset) -> Void

  @State private var store = PresetStore.shared
  @State private var name = ""
  @State private var idText = ""
  @State private var summary = ""
  @State private var project = ""
  @State private var color: RoleColor = .cyan
  @State private var isBrain = false
  @State private var errorMessage: String?

  private var cleanId: String { RoleStore.normalizeId(idText) }
  private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("新建角色")
        .font(.system(size: 17, weight: .bold))

      VStack(alignment: .leading, spacing: 5) {
        Text("角色名称").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        TextField("例如：前端专家 / 运维值班 / 海印大脑", text: $name)
          .textFieldStyle(.roundedBorder)
      }

      VStack(alignment: .leading, spacing: 5) {
        Text("英文 ID（用于 CLI `--role` 与成员身份标识）")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        TextField("例如：frontend / ops / haiyin-brain（小写字母、数字、-、_）", text: $idText)
          .textFieldStyle(.roundedBorder)
          .font(.system(size: 13, design: .monospaced))
      }

      VStack(alignment: .leading, spacing: 5) {
        Text("简介（可选）").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        TextField("一句话描述角色职责", text: $summary)
          .textFieldStyle(.roundedBorder)
      }

      HStack(alignment: .top, spacing: 16) {
        VStack(alignment: .leading, spacing: 5) {
          Text("所属项目").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
          Picker("", selection: $project) {
            Text("全部项目（全局）").tag("")
            if !workspaceNames.isEmpty {
              Divider()
              ForEach(workspaceNames, id: \.self) { ws in
                Text(ws).tag(ws)
              }
            }
          }
          .pickerStyle(.menu)
          .labelsHidden()
          .frame(width: 170)
        }

        VStack(alignment: .leading, spacing: 5) {
          Text("头像颜色 · \(color.displayName)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
          HStack(spacing: 7) {
            ForEach(RoleColor.allCases, id: \.self) { c in
              let picked = color == c
              Button { color = c } label: {
                ZStack {
                  Circle().fill(c.tint).frame(width: 20, height: 20)
                  if picked {
                    Circle().strokeBorder(Color.primary.opacity(0.75), lineWidth: 1.8).frame(width: 25, height: 25)
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                  }
                }
                .frame(width: 25, height: 25)
              }
              .buttonStyle(.plain)
            }
          }
        }
      }

      Toggle("作为调度大脑（置顶并接收 role:brain 通知）", isOn: $isBrain)
        .font(.callout)
        .onChange(of: isBrain) { _, on in
          if on && color == .cyan { color = .rose }
        }

      if let errorMessage {
        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(DS.stateError)
      }

      HStack {
        Spacer()
        Button("取消") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("创建角色") { create() }
          .buttonStyle(.borderedProminent)
          .keyboardShortcut(.defaultAction)
          .disabled(cleanName.isEmpty || cleanId.isEmpty)
      }
      .padding(.top, 4)
    }
    .padding(20)
    .frame(width: 450)
  }

  private func create() {
    guard RoleStore.isValidRoleId(cleanId) else {
      errorMessage = "角色 ID「\(idText)」不合法：只允许小写字母、数字、下划线或连字符，且不能为 none"
      return
    }
    if store.presets.contains(where: { $0.id == cleanId }) {
      errorMessage = "角色 ID「\(cleanId)」已存在，请换一个"
      return
    }
    let nextOrder = (store.presets.map(\.sortOrder).max() ?? -1) + 1
    let newRole = LaunchPreset(
      id: cleanId,
      name: cleanName,
      summary: summary.trimmingCharacters(in: .whitespacesAndNewlines),
      project: project.isEmpty ? nil : project,
      color: color,
      isBrain: isBrain,
      ruleFiles: isBrain ? ["BRAIN.md"] : [],
      prompt: "",
      tools: RoleRecord.defaultTools,
      codexYolo: false,
      enabled: true,
      isBuiltin: false,
      sortOrder: nextOrder
    )
    do {
      let saved = try store.upsert(newRole)
      onCreated(saved)
      dismiss()
    } catch {
      errorMessage = error.localizedDescription
    }
  }
}

// MARK: - 三、账号与模型源（内置 AccountCore 可视化驾驶舱，惰性唤醒）

private struct PendingLoginState: Equatable {
  let tool: AccountTool
  let targetProfile: String?
  let label: String
  let baselineCount: Int
  let baselineEmails: [String: String]
  let baselineUpdatedAt: [String: Date]
}

/// 主账号「退出登录」确认框的对象（T160）
struct PendingLogout: Equatable {
  let tool: AccountTool
  let label: String

  static func message(for tool: AccountTool) -> String {
    switch tool {
    case .claude:
      "会运行 claude auth logout，清掉主账号（~/.claude）的登录凭据。会话记录、设置和附加账号不动，之后可随时「去登录」。"
    case .codex:
      "会运行 codex logout，清掉主账号（~/.codex）的 auth.json 和钥匙串凭据。会话记录、config.toml 和附加账号不动，之后可随时「去登录」。"
    case .agy:
      "会清掉 agy 在钥匙串里的当前登录（等同 agy logout）。已保存的账号档案和会话记录不动，用 haiyin agy <账号> 启动时会自动切回。"
    }
  }
}

struct AccountsSettingsPane: View {
  @State private var desk = Haiyin.shared
  @State private var proxyExpanded = false
  private var localDetail: String {
    guard let config = snapshot?.lmStudio, config.enabled else { return "LM Studio · 未启用" }
    let id = lmModels.contains(config.defaultModel) ? config.defaultModel : (lmModels.first ?? "")
    if let status = lmProbe?.loadStatus(for: id) { return "LM Studio · " + status }
    if lmProbe?.reachable == false { return "LM Studio · 未连接" }
    return "LM Studio"
  }

  @State private var snapshot: AccountListSnapshot?
  @State private var installedTools: Set<AccountTool> = Set(AccountTool.allCases)
  @State private var expandedUninstalled: Set<AccountTool> = []
  @State private var usageMap: [AccountTool: ToolUsageReport] = [:]
  @State private var proxyInput = ""
  @State private var lmBaseURLInput = LMStudioConfig.defaultBaseURL
  @State private var lmProbe: LMStudioProbeResult?
  private var lmModels: [String] { lmProbe?.models ?? [] }
  @State private var lmProbing = false
  @State private var lmActionBusy = false
  @State private var lmActionLabel: String?
  @State private var lmContextLength = 32768
  @State private var lmHasCLI = false
  @State private var lmAppInstalled = false
  @State private var lmHint: String?
  @State private var statusHint: String?
  @State private var errorMessage: String?
  @State private var refreshingUsage = false

  @State private var pendingLogin: PendingLoginState?
  /// 等站长在确认框里点「退出登录」的主账号（T160）
  @State private var pendingLogout: PendingLogout?
  @State private var loggingOut: AccountTool?
  @State private var store = ConfigStore.shared
  @State private var loginWatchTask: Task<Void, Never>?
  @State private var installingTools: Set<InstallableTool> = []
  @State private var installWatchTasks: [InstallableTool: Task<Void, Never>] = [:]
  @State private var openCodeInstalled = ToolInstaller.isInstalled(.opencode)

  private struct ToolSpec {
    let tool: AccountTool
    let title: String
    let icon: String
    let tint: Color
    let installCommand: String
    let installNote: String
  }

  private let toolSpecs: [ToolSpec] = [
    ToolSpec(
      tool: .codex,
      title: "Codex CLI",
      icon: "chevron.left.forwardslash.chevron.right",
      tint: .green,
      installCommand: "npm install -g @openai/codex",
      installNote: "安装后点「去登录」即可自动带代理拉起浏览器完成授权。"
    ),
    ToolSpec(
      tool: .claude,
      title: "Claude Code",
      icon: "brain.head.profile",
      tint: .orange,
      installCommand: "npm install -g @anthropic-ai/claude-code",
      installNote: "安装后点「去登录」即可自动带代理拉起浏览器完成授权。"
    ),
    ToolSpec(
      tool: .agy,
      title: "agy（Antigravity CLI）",
      icon: "sparkles",
      tint: .blue,
      installCommand: "brew install --cask antigravity",
      installNote: "安装后点「去登录」，浏览器授权完成会自动保存账号凭据。"
    ),
  ]

  var body: some View {
    @Bindable var desk = desk
    VStack(spacing: 0) {
      ModelSourcePicker(selection: $desk.accountSource, localDetail: localDetail)
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if let hint = statusHint {
            Text(hint).font(.caption).foregroundStyle(.secondary)
          }
          if let err = errorMessage { Banner(text: err) }
          switch desk.accountSource {
          case .cli:
            cloudAccounts
          case .local:
            if let snap = snapshot {
              lmStudioSection(config: snap.lmStudio)
                .padding(16)
                .surfaceCard(radius: 12)
              if !openCodeInstalled {
                OpenCodeInstallCard(
                  subtitle: "本地模型统一通过 OpenCode 运行，无需登录云端账号。",
                  onInstalled: {
                    openCodeInstalled = true
                    statusHint = "已检测到 OpenCode 安装完成"
                  }
                )
              }
            }
          case .api:
            APIProviderInfo()
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 22)
        .padding(.bottom, 22)
      }
      .id(desk.accountSource)
    }
    .frame(maxWidth: 1100)
    .frame(maxWidth: .infinity)
    .onChange(of: desk.accountSource) { _, next in
      statusHint = nil
      errorMessage = nil
      if next == .local, let config = snapshot?.lmStudio, config.enabled, !lmProbing {
        probeLMStudio(baseURL: config.baseURL)
      }
    }
    .onAppear { reloadLocal(probeLMStudioIfEnabled: true) }
    .onDisappear {
      stopLoginWatch()
      for task in installWatchTasks.values { task.cancel() }
      installWatchTasks.removeAll()
    }
    .task { await LiveQuota.shared.loop() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      reloadLocal(updateInputs: false)
    }
    .alert(
      "退出「\(pendingLogout?.label ?? "")」？",
      isPresented: Binding(get: { pendingLogout != nil }, set: { if !$0 { pendingLogout = nil } }),
      presenting: pendingLogout
    ) { target in
      Button("退出登录", role: .destructive) { logoutAccount(target) }
      Button("取消", role: .cancel) {}
    } message: { target in
      Text(PendingLogout.message(for: target.tool))
    }
  }

  @ViewBuilder private var cloudAccounts: some View {
    HStack {
      Text("账号与额度").font(.title3.bold())
      Spacer()
      Menu {
        Button("刷新 agy 与 Codex 额度（推荐，不触发 Claude 限流）") {
          refreshUsageNow(includeClaude: false)
        }
        Divider()
        Button("仅刷新 Claude 额度（容易触发 429 限流，谨慎使用）") {
          refreshUsageNow(tools: [.claude])
        }
        Button("刷新全部三家额度（含 Claude）") {
          refreshUsageNow(includeClaude: true)
        }
      } label: {
        if refreshingUsage {
          HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("查询中…")
          }
        } else {
          Label("刷新额度", systemImage: "arrow.clockwise")
        }
      } primaryAction: {
        refreshUsageNow(includeClaude: false)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.small)
      .fixedSize()
      .disabled(refreshingUsage)
      .help("默认只刷新 agy 与 Codex 额度，不访问易限流的 Claude 接口；点右侧小箭头可单独查 Claude")
    }
    DisclosureGroup(isExpanded: $proxyExpanded) {
      HStack(spacing: 8) {
        TextField("例如 http://127.0.0.1:7890（留空则走系统网络）", text: $proxyInput)
          .textFieldStyle(.roundedBorder)
        Button("保存并启用") {
          do {
            try AccountManager.setProxy(proxyInput)
            errorMessage = nil
            statusHint = "代理已设为 \(proxyInput)"
            reloadLocal()
          } catch {
            errorMessage = error.localizedDescription
          }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .disabled(proxyInput.trimmingCharacters(in: .whitespaces).isEmpty)

        Button("关闭代理") {
          do {
            try AccountManager.turnOffProxy()
            proxyInput = ""
            errorMessage = nil
            statusHint = "已关闭代理（跟随系统网络设置）"
            reloadLocal()
          } catch {
            errorMessage = error.localizedDescription
          }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
      .padding(.top, 8)
    } label: {
      HStack {
        Label("登录与 CLI 代理", systemImage: "point.3.connected.trianglepath.dotted")
        Spacer()
        Text(snapshot?.proxy.isEmpty == false ? "已启用" : "跟随系统")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
    .padding(12)
    .surfaceCard(radius: 10)

    // 三家 AI 工具卡片：已安装的完整展示，未安装的折叠收起
    if let snap = snapshot {
      let disabled = Set(store.config.disabledTools)
      let enabledSpecs = toolSpecs.filter { !disabled.contains($0.tool.rawValue) }
      let installedSpecs = enabledSpecs.filter { installedTools.contains($0.tool) }
      let uninstalledSpecs = enabledSpecs.filter { !installedTools.contains($0.tool) }
      let disabledTitles = toolSpecs.filter { disabled.contains($0.tool.rawValue) }.map(\.title)

      ForEach(installedSpecs, id: \.tool) { spec in
        toolCard(spec: spec, items: snap.profiles(for: spec.tool))
      }

      if !uninstalledSpecs.isEmpty {
        VStack(spacing: 8) {
          ForEach(uninstalledSpecs, id: \.tool) { spec in
            uninstalledToolCard(spec: spec)
          }
        }
      }

      if !disabledTitles.isEmpty {
        HStack(spacing: 6) {
          Image(systemName: "nosign").font(.caption)
          Text("已停用：\(disabledTitles.joined(separator: "、"))，不显示账号、不查额度。")
          Button("去「权限」重新打开") { Haiyin.shared.openSettingsTab(.permissions) }
            .buttonStyle(.link)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }
    }
  }

  private func uninstalledToolCard(spec: ToolSpec) -> some View {
    let expanded = expandedUninstalled.contains(spec.tool)
    let installTool = InstallableTool(accountTool: spec.tool) ?? .claude
    let plan = ToolInstaller.plan(for: installTool)
    let isInstalling = installingTools.contains(installTool)

    return VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Button {
          withAnimation(.easeInOut(duration: 0.15)) {
            if expanded {
              expandedUninstalled.remove(spec.tool)
            } else {
              expandedUninstalled.insert(spec.tool)
            }
          }
        } label: {
          HStack(spacing: 8) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)
              .frame(width: 12)
            IconTile(symbol: spec.icon, color: .secondary, size: 22)
            Text("\(spec.title)（未安装）")
              .font(.callout)
              .foregroundStyle(.secondary)
            Spacer(minLength: 8)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if isInstalling {
          ProgressView().controlSize(.mini)
          Text("等待安装完成…")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        if plan.canInstallDirectly {
          Button(isInstalling ? "重开终端" : "一键安装") {
            launchToolInstall(plan: plan)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        } else if let prereq = plan.prerequisiteCommand {
          Button("先装 Homebrew") {
            Terminal.run(prereq, in: Paths.home)
            statusHint = "已在终端启动 Homebrew 安装，装完后点此一键安装 \(spec.title)"
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }

      if expanded {
        VStack(alignment: .leading, spacing: 8) {
          if let missing = plan.missingPrerequisite {
            Text(missing)
              .font(.caption.weight(.medium))
              .foregroundStyle(.orange)
          }
          Text(spec.installNote)
            .font(.caption)
            .foregroundStyle(.secondary)
          HStack(spacing: 8) {
            Text(plan.displayCommand)
              .font(.system(size: 11.5, design: .monospaced))
              .foregroundStyle(.primary)
              .textSelection(.enabled)
              .padding(.horizontal, 10)
              .padding(.vertical, 6)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.subtleFill))
            Button("复制命令") {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(plan.displayCommand, forType: .string)
              statusHint = "已复制 \(spec.title) 安装命令"
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
        }
        .padding(.leading, 20)
      }
    }
    .padding(14)
    .surfaceCard(radius: 12)
  }

  private func launchToolInstall(plan: ToolInstallPlan) {
    Terminal.run(plan.terminalCommand, in: Paths.home)
    installingTools.insert(plan.tool)
    statusHint = "已在终端启动 \(plan.tool.displayName) 安装（自动带当前代理），完成后将自动刷新"
    installWatchTasks[plan.tool]?.cancel()
    installWatchTasks[plan.tool] = Task {
      for _ in 0..<90 {
        try? await Task.sleep(for: .seconds(2))
        if Task.isCancelled { return }
        let ok = await Task.detached(priority: .utility) { ToolInstaller.isInstalled(plan.tool) }.value
        if ok {
          installingTools.remove(plan.tool)
          installWatchTasks[plan.tool] = nil
          statusHint = "\(plan.tool.displayName) 已安装就绪"
          reloadLocal(updateInputs: false)
          return
        }
      }
      installingTools.remove(plan.tool)
      installWatchTasks[plan.tool] = nil
    }
  }

  private func toolCard(spec: ToolSpec, items: [AccountProfileInfo]) -> some View {
    let tool = spec.tool
    let tint = spec.tint
    let report = usageMap[tool]
    let profiles = AccountManager.withCachedIdentity(items, usage: report, allowCachedEmail: true)
    let isWaitingThisTool = pendingLogin?.tool == tool

    return VStack(alignment: .leading, spacing: 10) {
      HStack {
        IconTile(symbol: spec.icon, color: tint, size: 24)
        Text(spec.title).font(.callout.weight(.semibold))
        let loggedInCount = profiles.filter { $0.loginEmail != nil || $0.email != nil }.count
        if loggedInCount > 0 {
          Text("\(loggedInCount) 个已登录").font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        if tool == .agy && !items.isEmpty {
          logoutButton(tool: tool, label: "agy 当前登录")
            .help("清掉 agy 在钥匙串里的当前登录（等同 agy logout），已保存的账号档案保留")
        }
        if tool == .agy && items.isEmpty {
          Button("去登录") {
            startAccountLogin(tool: .agy, profile: nil, isAdd: true, label: "agy 账号")
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        } else {
          Button("+ 添加副账号") {
            startAccountLogin(tool: tool, profile: nil, isAdd: true, label: "\(spec.title) 副账号")
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }

      if let pending = pendingLogin, isWaitingThisTool {
        HStack(spacing: 8) {
          ProgressView().controlSize(.mini)
          Text("等待「\(pending.label)」在浏览器完成登录… 凭据落盘后会自动刷新")
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
          Button("取消等待") { stopLoginWatch() }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
      }

      if items.isEmpty {
        Text("还没有登录的 \(spec.title) 账号，点右上角「去登录」即可自动带代理拉起浏览器授权。")
          .font(.caption)
          .foregroundStyle(.tertiary)
      } else {
        VStack(spacing: 0) {
          ForEach(Array(profiles.enumerated()), id: \.element.id) { idx, item in
            let isLoggedIn = item.loginEmail != nil || item.email != nil
            let displayName = item.displayName(in: profiles)
            let rowTitle = (!isLoggedIn && item.isDefault) ? "主账号（未登录）" : displayName
            let usageItem = report?.accounts.first(where: { $0.profile == item.name })
            let quotaInfo = LiveQuota.shared.info(tool: tool, profile: item, fallback: usageItem)
            let windows = isLoggedIn ? (quotaInfo.map { LiveQuota.primaryWindows(from: $0.windows, tool: $0.tool) } ?? []) : []
            let now = LiveQuota.shared.checkedAt

            VStack(alignment: .leading, spacing: 10) {
              HStack(spacing: 10) {
                HStack(spacing: 6) {
                  Text(rowTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isLoggedIn ? .primary : .secondary)
                    .help("内部档案：\(item.name)")
                  if item.isDefault && isLoggedIn { Chip(text: "主账号") }
                  if displayName == item.loginEmail, let plan = item.plan { Chip(text: plan, tint: tint) }
                }
                Spacer(minLength: 8)
                if let until = quotaInfo?.pausedUntil, until > now {
                  Chip(text: "暂停刷新至 \(QuotaInfo.clock(until))", tint: .orange)
                } else if let err = usageItem?.error {
                  Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .frame(maxWidth: 220, alignment: .trailing)
                    .help(err)
                }

                if !isLoggedIn {
                  Button("去登录") {
                    startAccountLogin(
                      tool: tool,
                      profile: item.isDefault ? nil : item.name,
                      isAdd: false,
                      label: item.isDefault ? "\(spec.title) 主账号" : "\(spec.title)（\(item.name)）"
                    )
                  }
                  .buttonStyle(.borderedProminent)
                  .controlSize(.small)
                } else {
                  Button("重登") {
                    startAccountLogin(
                      tool: tool,
                      profile: item.isDefault ? nil : item.name,
                      isAdd: false,
                      label: displayName
                    )
                  }
                  .buttonStyle(.bordered)
                  .controlSize(.small)
                  if item.isDefault {
                    logoutButton(tool: tool, label: "\(spec.title) 主账号（\(displayName)）")
                  }
                }

                if !item.isDefault {
                  Button(role: .destructive) {
                    removeAccount(tool: tool, profile: item, displayName: displayName)
                  } label: {
                    Image(systemName: "trash").font(.caption)
                  }
                  .buttonStyle(.plain)
                  .foregroundStyle(.secondary)
                  .instantTooltip("删除账号 \(displayName)", placement: .bottomTrailing)
                }
              }

              if !windows.isEmpty {
                LazyVGrid(
                  columns: [
                    GridItem(.flexible(), spacing: 20, alignment: .topLeading),
                    GridItem(.flexible(), spacing: 20, alignment: .topLeading),
                  ],
                  alignment: .leading,
                  spacing: 10
                ) {
                  ForEach(Array(windows.enumerated()), id: \.offset) { _, w in
                    QuotaBar(window: w, now: now, barHeight: 5)
                  }
                }
                .help(quotaInfo?.tooltip ?? "")
              } else if isLoggedIn && usageItem?.error == nil {
                Text("暂无额度缓存，点击右上角「刷新额度」查询")
                  .font(.caption)
                  .foregroundStyle(.tertiary)
              }
            }
            .padding(.vertical, 10)
            if idx < items.count - 1 {
              Rectangle().fill(DS.divider).frame(height: 1)
            }
          }
        }
      }

    }
    .padding(16)
    .surfaceCard(radius: 12)
  }

  private func lmStudioSection(config: LMStudioConfig) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Image(systemName: "desktopcomputer")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(config.enabled ? .green : .secondary)
        Text("LM Studio")
          .font(.system(size: 13, weight: .semibold))
        if config.enabled {
          Chip(
            text: lmProbe?.reachable == true ? "已发现 \(lmModels.count) 个模型" : "已启用",
            tint: lmProbe?.reachable == true ? .green : nil
          )
        } else {
          Chip(text: "免登录", tint: nil)
        }
        Spacer()
        Button {
          probeLMStudio(baseURL: config.baseURL)
        } label: {
          if lmProbing {
            ProgressView().controlSize(.mini)
          } else {
            Label("刷新模型", systemImage: "arrow.clockwise")
          }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(!config.enabled || lmProbing)

        Toggle("", isOn: Binding(
          get: { config.enabled },
          set: { newValue in
            do {
              let updated = try AccountManager.setLMStudio(enabled: newValue, baseURL: lmBaseURLInput)
              errorMessage = nil
              statusHint = newValue ? "已启用本机 LM Studio 模型源" : "已关闭本机 LM Studio 模型源"
              reloadLocal(updateInputs: false)
              if newValue {
                probeLMStudio(baseURL: updated.baseURL)
              }
            } catch {
              errorMessage = error.localizedDescription
            }
          }
        ))
        .toggleStyle(.switch)
        .labelsHidden()
        .controlSize(.small)
      }

      if config.enabled {
        HStack(spacing: 8) {
          Text("本机地址")
            .font(.caption)
            .foregroundStyle(.secondary)
          TextField("http://127.0.0.1:1234", text: $lmBaseURLInput)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .frame(maxWidth: 260)
          Button("保存地址") {
            do {
              let updated = try AccountManager.setLMStudio(baseURL: lmBaseURLInput)
              lmBaseURLInput = updated.baseURL
              errorMessage = nil
              statusHint = "LM Studio 地址已保存为 \(updated.baseURL)"
              reloadLocal(updateInputs: false)
              probeLMStudio(baseURL: updated.baseURL)
            } catch {
              errorMessage = error.localizedDescription
            }
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        if lmActionBusy, let label = lmActionLabel {
          HStack(spacing: 8) {
            ProgressView().controlSize(.mini)
            Text(label)
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 7)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
        }

        if !lmModels.isEmpty {
          VStack(alignment: .leading, spacing: 8) {
            Text("默认对话模型")
              .font(.caption)
              .foregroundStyle(.secondary)
            FlowLayout(spacing: 6) {
              ForEach(lmModels, id: \.self) { modelID in
                let isSelected = config.defaultModel == modelID
                Button {
                  do {
                    _ = try AccountManager.setLMStudio(defaultModel: modelID)
                    errorMessage = nil
                    statusHint = "默认本地模型已设为 \(modelID)"
                    reloadLocal(updateInputs: false)
                  } catch {
                    errorMessage = error.localizedDescription
                  }
                } label: {
                  HStack(spacing: 5) {
                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                      .font(.system(size: 10))
                      .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    Text(modelID)
                      .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular, design: .monospaced))
                      .foregroundStyle(.primary)
                  }
                  .padding(.horizontal, 9)
                  .padding(.vertical, 5)
                  .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                      .fill(isSelected ? DS.selectedFill : DS.subtleFill)
                  )
                  .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                      .strokeBorder(isSelected ? Color.accentColor.opacity(0.6) : DS.border, lineWidth: isSelected ? 1 : 0.75)
                  )
                }
                .buttonStyle(.plain)
              }
            }

            // 一键配置模型上下文（避免默认 8K 爆上下文）
            let targetModel = lmModels.contains(config.defaultModel) ? config.defaultModel : (lmModels.first ?? "")
            if let status = lmProbe?.loadStatus(for: targetModel) {
              Text(status).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
              Text("重载目标")
                .font(.caption)
                .foregroundStyle(.secondary)
              Picker("", selection: $lmContextLength) {
                Text("16K").tag(16384)
                Text("32K（推荐）").tag(32768)
                Text("64K").tag(65536)
              }
              .pickerStyle(.menu)
              .labelsHidden()
              .controlSize(.small)
              .frame(width: 118)
              .onChange(of: lmContextLength) { _, next in
                _ = try? AccountManager.setLMStudio(preferredContextLength: next)
              }

              Button("一键按 \(lmContextLength / 1024)K 重载") {
                reloadLMStudioModelContext(modelID: targetModel, contextLength: lmContextLength, baseURL: config.baseURL)
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
              .disabled(lmActionBusy || targetModel.isEmpty)
            }
            Text("Claude Code 和 Codex 均可使用，建议至少 32K 上下文。重载会中断当前模型的推理。")
              .font(.caption2)
              .foregroundStyle(.tertiary)
          }
        } else {
          HStack(spacing: 10) {
            Text(lmHint ?? "未检测到本机 LM Studio 服务")
              .font(.caption)
              .foregroundStyle(.secondary)
            Spacer()
            if lmHasCLI {
              Button("一键启动服务") {
                startLMStudioServer(baseURL: lmBaseURLInput)
              }
              .buttonStyle(.borderedProminent)
              .controlSize(.small)
              .disabled(lmActionBusy || lmProbing)
            } else if lmAppInstalled {
              Button("打开 LM Studio") {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/LM Studio.app"))
                statusHint = "已打开 LM Studio，请在左侧 Model Server 打开运行开关后点「刷新模型」"
              }
              .buttonStyle(.borderedProminent)
              .controlSize(.small)
            }
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 8)
          .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
        }
      } else {
        Text("开启后自动读取本机 LM Studio（默认 127.0.0.1:1234）的模型列表，新建会话时选「本地模型」即可使用，无需登录。")
          .font(.caption)
          .foregroundStyle(.tertiary)
      }
    }
    .padding(.top, 4)
  }

  private func startAccountLogin(tool: AccountTool, profile: String?, isAdd: Bool, label: String) {
    let bin = AccountManager.haiyinCLIBinary() ?? Paths.home + "/.haiyin/bin/haiyin"
    let cmd: String
    if isAdd {
      cmd = "\(shq(bin)) account add \(tool.rawValue)"
    } else if let profile, !profile.isEmpty {
      cmd = "\(shq(bin)) account login \(tool.rawValue) \(shq(profile))"
    } else {
      cmd = "\(shq(bin)) account login \(tool.rawValue)"
    }

    let currentProfiles = snapshot?.profiles(for: tool) ?? []
    var baselineEmails: [String: String] = [:]
    var baselineUpdatedAt: [String: Date] = [:]
    for p in currentProfiles {
      if let e = p.loginEmail ?? p.email { baselineEmails[p.name] = e }
      if let d = p.updatedAt { baselineUpdatedAt[p.name] = d }
    }
    let state = PendingLoginState(
      tool: tool,
      targetProfile: profile,
      label: label,
      baselineCount: currentProfiles.count,
      baselineEmails: baselineEmails,
      baselineUpdatedAt: baselineUpdatedAt
    )

    Terminal.run(cmd, in: Paths.home)
    errorMessage = nil
    statusHint = "已在终端拉起「\(label)」登录流程，请在浏览器完成授权"
    pendingLogin = state
    beginLoginWatch(state)
  }

  private func beginLoginWatch(_ state: PendingLoginState) {
    loginWatchTask?.cancel()
    loginWatchTask = Task {
      let deadline = Date().addingTimeInterval(5 * 60)
      while !Task.isCancelled && Date() < deadline {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        if Task.isCancelled { return }
        let snap = await Task.detached(priority: .utility) {
          AccountManager.listAll(checkKeychain: false)
        }.value
        let profiles = snap.profiles(for: state.tool)
        if let detected = detectLoginCompletion(in: profiles, baseline: state) {
          snapshot = snap
          pendingLogin = nil
          statusHint = "已完成登录：\(detected)"
          await Collab.shared.refresh()
          return
        }
      }
      if !Task.isCancelled, pendingLogin == state {
        pendingLogin = nil
      }
    }
  }

  private func stopLoginWatch() {
    loginWatchTask?.cancel()
    loginWatchTask = nil
    pendingLogin = nil
  }

  private func detectLoginCompletion(in profiles: [AccountProfileInfo], baseline: PendingLoginState) -> String? {
    // 1. 新增了档案
    if profiles.count > baseline.baselineCount {
      if let newest = profiles.first(where: { baseline.baselineEmails[$0.name] == nil && ($0.loginEmail != nil || $0.email != nil) }) {
        return newest.loginEmail ?? newest.email ?? newest.name
      }
      if let added = profiles.last {
        return added.loginEmail ?? added.email ?? added.name
      }
    }
    // 2. 目标档案（或主账号）从无邮箱变为有邮箱，或邮箱/更新时间变化
    let targetName = baseline.targetProfile ?? "default"
    if let match = profiles.first(where: { $0.name == targetName }) {
      let nowEmail = match.loginEmail ?? match.email
      let oldEmail = baseline.baselineEmails[targetName]
      if let nowEmail, nowEmail != oldEmail {
        return nowEmail
      }
      if let nowUpdated = match.updatedAt, let oldUpdated = baseline.baselineUpdatedAt[targetName], nowUpdated > oldUpdated {
        return nowEmail ?? match.name
      }
    }
    return nil
  }

  private func startLMStudioServer(baseURL: String) {
    lmActionBusy = true
    lmActionLabel = "正在启动本机 LM Studio 服务…"
    errorMessage = nil
    Task {
      let result = await Task.detached(priority: .userInitiated) {
        LMStudioClient.startLocalServer(baseURL: baseURL)
      }.value
      lmActionBusy = false
      lmActionLabel = nil
      switch result {
      case .success(let msg):
        statusHint = msg
        probeLMStudio(baseURL: baseURL)
      case .failure(let err):
        errorMessage = err.localizedDescription
      }
    }
  }

  private func reloadLMStudioModelContext(modelID: String, contextLength: Int, baseURL: String) {
    lmActionBusy = true
    lmActionLabel = "正在按 \(contextLength / 1024)K 上下文重新加载 \(modelID)（可能需要十余秒）…"
    errorMessage = nil
    Task {
      let result = await Task.detached(priority: .userInitiated) {
        LMStudioClient.reloadModelWithContext(modelID: modelID, contextLength: contextLength, baseURL: baseURL)
      }.value
      lmActionBusy = false
      lmActionLabel = nil
      switch result {
      case .success(let msg):
        statusHint = msg
        probeLMStudio(baseURL: baseURL)
      case .failure(let err):
        errorMessage = err.localizedDescription
      }
    }
  }

  private func probeLMStudio(baseURL: String) {
    lmProbing = true
    lmHint = nil
    Task {
      let result = await LMStudioClient.fetchModels(baseURL: baseURL)
      lmProbing = false
      lmProbe = result
      if result.reachable {
        if result.models.isEmpty {
          lmHint = "已连上 LM Studio，未发现可用对话模型"
        } else {
          lmHint = nil
          // 修正旧版本误选的草稿或向量模型。
          if let currentDefault = snapshot?.lmStudio.defaultModel, (currentDefault.isEmpty || !LMStudioClient.isChatModelID(currentDefault)), let first = result.models.first {
            _ = try? AccountManager.setLMStudio(defaultModel: first)
            reloadLocal(updateInputs: false)
          }
        }
      } else {
        lmHint = result.error ?? "未检测到本机 LM Studio 服务"
      }
    }
  }

  private func reloadLocal(updateInputs: Bool = true, probeLMStudioIfEnabled: Bool = false) {
    Task {
      let (snap, cached, installed, hasLMS, hasApp, hasOpenCode) = await Task.detached(priority: .userInitiated) {
        (
          AccountManager.listAll(checkKeychain: false),
          AccountManager.loadCachedUsage(),
          Set(AccountManager.installedTools()),
          LMStudioClient.findLMSBinary() != nil,
          LMStudioClient.isAppInstalled(),
          ToolInstaller.isInstalled(.opencode)
        )
      }.value
      snapshot = snap
      usageMap = cached
      installedTools = installed
      lmHasCLI = hasLMS
      lmAppInstalled = hasApp
      openCodeInstalled = hasOpenCode
      if updateInputs {
        proxyInput = snap.proxy
        lmBaseURLInput = snap.lmStudio.baseURL
        lmContextLength = snap.lmStudio.preferredContextLength
      }
      if probeLMStudioIfEnabled && snap.lmStudio.enabled {
        probeLMStudio(baseURL: snap.lmStudio.baseURL)
      }
    }
  }

  private func refreshUsageNow(includeClaude: Bool = false, tools explicitTools: [AccountTool]? = nil) {
    let disabled = Set(store.config.disabledTools)
    let targetTools: [AccountTool] = (explicitTools ?? (includeClaude ? AccountTool.allCases : [.agy, .codex]))
      .filter { !disabled.contains($0.rawValue) }
    guard !targetTools.isEmpty else {
      statusHint = "要刷新的工具都已在「权限」里停用"
      return
    }
    refreshingUsage = true
    errorMessage = nil
    statusHint = nil
    Task {
      do {
        let reports = try await Task.detached(priority: .userInitiated) {
          try AccountManager.fetchUsage(tools: targetTools, maxAge: 0)
        }.value
        var map = usageMap
        for (t, r) in reports { map[t] = r }
        usageMap = map
        let names = targetTools.map(\.rawValue).joined(separator: " / ")
        statusHint = "已刷新 \(names) 额度（\(Date().formatted(date: .omitted, time: .shortened))）"
        await Collab.shared.refresh()
      } catch {
        errorMessage = "刷新额度失败：\(error.localizedDescription)"
      }
      refreshingUsage = false
    }
  }

  private func logoutButton(tool: AccountTool, label: String) -> some View {
    Button("退出登录") { pendingLogout = PendingLogout(tool: tool, label: label) }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .disabled(loggingOut != nil)
  }

  /// 退出主账号：只清这一家的登录凭据（官方 logout 命令优先），会话记录、配置、附加账号不动
  private func logoutAccount(_ target: PendingLogout) {
    loggingOut = target.tool
    errorMessage = nil
    statusHint = "正在退出「\(target.label)」…"
    Task {
      let result = await Task.detached(priority: .userInitiated) {
        Result {
          switch target.tool {
          case .claude: try ClaudeAccounts.logoutMain()
          case .codex: try CodexAccounts.logoutMain()
          case .agy: try AgyAccounts.logoutMain()
          }
        }
      }.value
      loggingOut = nil
      switch result {
      case .success:
        var map = usageMap
        map[target.tool]?.accounts.removeAll { $0.profile == "default" }
        usageMap = map
        statusHint = "已退出「\(target.label)」"
      case .failure(let error):
        statusHint = nil
        errorMessage = "退出登录失败：\(error.localizedDescription)"
      }
      reloadLocal(updateInputs: false)
      LiveQuota.shared.reloadNow()
      await Collab.shared.refresh()
    }
  }

  private func removeAccount(tool: AccountTool, profile: AccountProfileInfo, displayName: String) {
    do {
      switch tool {
      case .claude: try ClaudeAccounts.remove(profile.name)
      case .codex: try CodexAccounts.remove(profile.name)
      case .agy: try AgyAccounts.remove(profile.name)
      }
      statusHint = "已删除 \(tool.rawValue) 账号「\(displayName)」"
      reloadLocal()
      Task { await Collab.shared.refresh() }
    } catch {
      errorMessage = error.localizedDescription
    }
  }
}

// MARK: - 四、工作区管理（任意本地文件夹，不再需要手改 projects.json）

private struct WorkspacesSettingsPane: View {
  @State private var store = ConfigStore.shared

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        HStack {
          VStack(alignment: .leading, spacing: 4) {
            Text("工作区")
              .font(.system(size: 22, weight: .bold))
            Text("添加你常用的任意本地文件夹（文档夹、报表目录或代码仓库），协作页与工作区页会自动识别归组。")
              .font(.callout)
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button {
            if let picked = chooseFiles(directories: true, files: false, multiple: false)?.first {
              let name = URL(fileURLWithPath: picked).lastPathComponent
              let ws = HaiyinProject(
                name: name,
                path: Paths.pretty(picked),
                note: nil,
                icon: "folder.fill",
                color: "blue",
                pinned: false
              )
              store.addWorkspace(ws)
              Haiyin.shared.reload()
            }
          } label: {
            Label("添加文件夹…", systemImage: "folder.badge.plus")
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }

        if store.config.workspaces.isEmpty {
          ContentUnavailableView("还没有工作区", systemImage: "folder",
                                 description: Text("点击右上角「添加文件夹…」选择你日常工作的目录"))
            .padding(.top, 50)
        } else {
          VStack(spacing: 0) {
            ForEach(Array(store.config.workspaces.enumerated()), id: \.element.id) { idx, ws in
              HStack(spacing: 12) {
                IconTile(symbol: ws.icon ?? "folder.fill", color: .named(ws.color ?? "blue"), size: 30)
                VStack(alignment: .leading, spacing: 3) {
                  HStack(spacing: 8) {
                    TextField("名称", text: Binding(
                      get: { store.config.workspaces[idx].name },
                      set: { v in
                        var next = store.config.workspaces[idx]
                        next.name = v
                        store.updateWorkspace(at: idx, next)
                        Haiyin.shared.reload()
                      }
                    ))
                    .textFieldStyle(.plain)
                    .font(.callout.weight(.semibold))
                    .frame(maxWidth: 200)

                    TextField("中文名（可选）", text: Binding(
                      get: { store.config.workspaces[idx].displayName ?? "" },
                      set: { v in
                        var next = store.config.workspaces[idx]
                        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                        next.displayName = t.isEmpty ? nil : v
                        store.updateWorkspace(at: idx, next)
                        Haiyin.shared.reload()
                      }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 120)
                    .help("设了以后会话（含项目群）、全景里都只显示中文名")

                    Text(ws.path)
                      .font(.system(size: 11, design: .monospaced))
                      .foregroundStyle(.tertiary)
                      .lineLimit(1)
                      .truncationMode(.middle)
                  }
                  TextField("描述（可选，如名字的《楞严经》出处）", text: Binding(
                    get: { store.config.workspaces[idx].note ?? "" },
                    set: { v in
                      var next = store.config.workspaces[idx]
                      next.note = v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : v
                      store.updateWorkspace(at: idx, next)
                      Haiyin.shared.reload()
                    }
                  ), axis: .vertical)
                  .lineLimit(1...4)
                  .textFieldStyle(.plain)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("菜单栏", isOn: Binding(
                  get: { store.config.workspaces[idx].pinned == true },
                  set: { v in
                    var next = store.config.workspaces[idx]
                    next.pinned = v
                    store.updateWorkspace(at: idx, next)
                    Haiyin.shared.reload()
                  }
                ))
                .toggleStyle(.checkbox)
                .font(.caption)

                Button { Terminal.open(ws.fullPath) } label: { Image(systemName: "folder") }
                  .buttonStyle(.plain)
                  .foregroundStyle(.secondary)
                  .instantTooltip("在访达打开", placement: .bottomTrailing)

                Button(role: .destructive) {
                  store.removeWorkspace(path: ws.path)
                  Haiyin.shared.reload()
                } label: { Image(systemName: "trash") }
                  .buttonStyle(.plain)
                  .foregroundStyle(.secondary)
                  .instantTooltip("移除工作区（不删本地文件）", placement: .bottomTrailing)
              }
              .padding(.horizontal, 14)
              .padding(.vertical, 10)
              if idx < store.config.workspaces.count - 1 {
                Rectangle().fill(DS.divider).frame(height: 1)
              }
            }
          }
          .surfaceCard(radius: 12)
        }

        // 左栏已隐藏的工作区：在会话页左栏或工作区页隐藏的列在这里，可随时恢复显示
        VStack(alignment: .leading, spacing: 10) {
          VStack(alignment: .leading, spacing: 3) {
            Text("左栏已隐藏的工作区")
              .font(.system(size: 15, weight: .semibold))
            Text("在会话页左栏或工作区页右键隐藏的工作区，点「显示」恢复。")
              .font(.caption)
              .foregroundStyle(.secondary)
          }

          if store.config.hiddenProjects.isEmpty {
            HStack(spacing: 8) {
              Image(systemName: "eye.slash")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
              Text("目前没有隐藏的工作区。")
                .font(.caption)
                .foregroundStyle(.secondary)
              Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .surfaceCard(radius: 12)
          } else {
            VStack(spacing: 0) {
              ForEach(Array(store.config.hiddenProjects.enumerated()), id: \.element) { idx, name in
                HStack(spacing: 12) {
                  IconTile(symbol: "eye.slash", color: .secondary, size: 28)
                  VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                      .font(.callout.weight(.semibold))
                      .foregroundStyle(.primary)
                    Text("已在左栏隐藏")
                      .font(.caption)
                      .foregroundStyle(.secondary)
                  }
                  Spacer()
                  Button("显示") {
                    store.unhideProject(name)
                    Task { await Collab.shared.refresh() }
                  }
                  .buttonStyle(.bordered)
                  .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                if idx < store.config.hiddenProjects.count - 1 {
                  Rectangle().fill(DS.divider).frame(height: 1)
                }
              }
            }
            .surfaceCard(radius: 12)
          }
        }
        .padding(.top, 6)
      }
      .padding(22)
    }
    .onAppear { store.reload() }
  }
}

// MARK: - 五、动作包管理（不设限，自由启停与导入）

private struct PacksSettingsPane: View {
  @State private var store = ConfigStore.shared
  @State private var showNewPackAlert = false
  @State private var newPackName = ""
  @State private var hint: String?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        HStack {
          VStack(alignment: .leading, spacing: 4) {
            Text("技能")
              .font(.system(size: 22, weight: .bold))
            Text("每个分组是 \(Paths.pretty(ConfigStore.cardsDir))/ 下的一个文件夹，不限内容与文件类型，可自由启停、导入或分享给朋友。")
              .font(.callout)
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button("新建分组") {
            newPackName = ""
            showNewPackAlert = true
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          Button("打开目录") { Terminal.open(ConfigStore.packsDir) }
            .buttonStyle(.bordered)
            .controlSize(.small)
          if !store.config.hiddenBuiltinCards.isEmpty {
            Button("恢复内置卡片") {
              store.restoreAllHiddenBuiltinCards()
              Haiyin.shared.reload()
              hint = "已恢复隐藏的内置卡片"
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
        }

        if let hint { Text(hint).font(.caption).foregroundStyle(.green) }

        VStack(spacing: 10) {
          ForEach(store.packs) { pack in
            HStack(spacing: 12) {
              IconTile(symbol: "puzzlepiece.extension.fill", color: pack.enabled ? .accentColor : .gray, size: 32)
              VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                  Text(pack.name).font(.callout.weight(.semibold))
                  Chip(text: "\(pack.actionCount) 个 Skill", tint: pack.enabled ? .green : nil)
                }
                Text(Paths.pretty(pack.path))
                  .font(.system(size: 11, design: .monospaced))
                  .foregroundStyle(.tertiary)
              }
              Spacer()
              Button("导入 Skill JSON") {
                importAction(into: pack.name)
              }
              .buttonStyle(.bordered)
              .controlSize(.small)
              Button { Terminal.open(pack.path) } label: { Image(systemName: "folder") }
                .buttonStyle(.bordered)
                .controlSize(.small)
              Toggle("", isOn: Binding(
                get: { pack.enabled },
                set: { on in
                  store.setPack(pack.name, enabled: on)
                  Haiyin.shared.reload()
                }
              ))
              .toggleStyle(.switch)
              .labelsHidden()
            }
            .padding(14)
            .surfaceCard(radius: 12)
          }
        }

        Rectangle()
          .fill(DS.divider)
          .frame(height: 1)
          .padding(.vertical, 6)

        AISkillLinksSection()
      }
      .padding(22)
    }
    .onAppear { store.reload() }
    .alert("新建技能分组", isPresented: $showNewPackAlert) {
      TextField("例如：司库日常、财务工具", text: $newPackName)
      Button("取消", role: .cancel) { newPackName = "" }
      Button("创建") {
        let name = newPackName.trimmingCharacters(in: .whitespacesAndNewlines)
        newPackName = ""
        guard !name.isEmpty else { return }
        if let dir = try? store.createPack(named: name) {
          Haiyin.shared.reload()
          hint = "已创建技能分组「\(name)」：\(Paths.pretty(dir))"
        }
      }
    }
  }

  private func importAction(into pack: String) {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowedContentTypes = [.json]
    NSApp.activate()
    guard panel.runModal() == .OK else { return }
    var ok = 0
    for url in panel.urls {
      if (try? store.importActionJSON(from: url.path, intoPack: pack)) != nil { ok += 1 }
    }
    Haiyin.shared.reload()
    hint = "已导入 \(ok) 个 Skill 到「\(pack)」"
  }
}

/// 设置页「Skills」下的「AI 技能（装到各家 AI）」区块：管理 ~/.agents/skills 与 ~/.claude/skills 软链接
private struct AISkillLinksSection: View {
  @State private var items: [SkillLinks.SkillLinkStatus] = []
  @State private var statusHint: String?
  @State private var errorMessage: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .top, spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          Text("AI 技能（装到各家 AI）")
            .font(.system(size: 17, weight: .bold))
          Text("在 ~/.agents/skills（Codex / Gemini CLI / agy）与 ~/.claude/skills（Claude Code）放软链接，原件留在原处、绝不碰两处目录里的其他内容。")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button {
          reload()
        } label: {
          Image(systemName: "arrow.clockwise")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .instantTooltip("重新检查软链接状态", placement: .bottomTrailing)

        Button {
          pickAndLinkSkill()
        } label: {
          Label("添加…", systemImage: "plus")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }

      if let statusHint {
        HStack(spacing: 6) {
          Image(systemName: "checkmark.circle.fill")
            .font(.caption)
            .foregroundStyle(.green)
          Text(statusHint)
            .font(.caption)
            .foregroundStyle(.green)
          Spacer()
        }
      }

      if let errorMessage {
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.red)
            .padding(.top, 1)
          Text(errorMessage)
            .font(.caption)
            .foregroundStyle(.primary)
            .textSelection(.enabled)
          Spacer()
          Button {
            self.errorMessage = nil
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

      if items.isEmpty {
        HStack(spacing: 12) {
          IconTile(symbol: "link", color: .secondary, size: 32)
          VStack(alignment: .leading, spacing: 3) {
            Text("还没有安装到各家 AI 的技能")
              .font(.callout.weight(.medium))
            Text("点击右上角「添加…」选择包含 SKILL.md 的文件夹，或运行 haiyin skill link <文件夹>。")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer()
        }
        .padding(16)
        .surfaceCard(radius: 12)
      } else {
        VStack(spacing: 0) {
          ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
            skillRow(item)
            if idx < items.count - 1 {
              Rectangle().fill(DS.divider).frame(height: 1)
            }
          }
        }
        .surfaceCard(radius: 12)
      }
    }
    .onAppear { reload() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      reload()
    }
  }

  private func skillRow(_ item: SkillLinks.SkillLinkStatus) -> some View {
    HStack(alignment: .center, spacing: 12) {
      IconTile(symbol: statusSymbol(for: item), color: statusTint(for: item), size: 32)

      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 6) {
          Text(item.name)
            .font(.callout.weight(.semibold))
            .lineLimit(1)
          Chip(text: item.status.label, tint: statusTint(for: item))
          targetBadge(
            label: "agents",
            linked: item.agentsLinked,
            path: item.agentsPath,
            issue: item.agentsIssue
          )
          targetBadge(
            label: "claude",
            linked: item.claudeLinked,
            path: item.claudePath,
            issue: item.claudeIssue
          )
          targetBadge(label: "opencode", linked: item.openCodeLinked, path: item.openCodePath, issue: item.openCodeIssue)
        }

        HStack(spacing: 6) {
          Text(SkillLinks.prettyPath(item.sourcePath))
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(item.broken ? Color.red.opacity(0.85) : Color.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .instantTooltip(item.sourcePath, placement: .bottom)
          if item.broken {
            Text("未找到该目录（登记保留）")
              .font(.caption2.weight(.medium))
              .foregroundStyle(.red)
          }
        }

        if let detail = issueSummary(for: item) {
          Text(detail)
            .font(.caption2)
            .foregroundStyle(.orange)
            .lineLimit(2)
        }
      }

      Spacer(minLength: 8)

      if item.broken {
        Button("重新指定位置…") {
          relocateSkill(item)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .instantTooltip("重新选择这个技能所在的项目文件夹", placement: .bottomTrailing)
      } else if item.sourceExists {
        Button {
          Terminal.open(item.sourcePath)
        } label: {
          Image(systemName: "folder")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .instantTooltip("在访达打开原件目录", placement: .bottomTrailing)
      }

      if item.status == .partial {
        Button("修复") {
          repairSkill(item)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .instantTooltip("补齐缺失的软链接", placement: .bottomTrailing)
      }

      if !item.isBundled {
        Button("卸载", role: .destructive) {
          unlinkSkill(item)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .instantTooltip("只删除两处软链接，不删除原件", placement: .bottomTrailing)
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
  }

  private func targetBadge(label: String, linked: Bool, path: String, issue: String?) -> some View {
    let tip = linked
      ? "已链接：\(SkillLinks.prettyPath(path))"
      : "\(SkillLinks.prettyPath(path))：\(issue ?? "未链接")"
    return HStack(spacing: 3) {
      Image(systemName: linked ? "checkmark.circle.fill" : "xmark.circle.fill")
        .font(.system(size: 10))
        .foregroundStyle(linked ? Color.green : Color.orange)
      Text(label)
        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
        .foregroundStyle(linked ? Color.secondary : Color.orange)
    }
    .padding(.horizontal, 6)
    .padding(.vertical, 2)
    .background(Capsule().fill(linked ? DS.subtleFill : Color.orange.opacity(0.11)))
    .instantTooltip(tip, placement: .bottom)
  }

  private func statusSymbol(for item: SkillLinks.SkillLinkStatus) -> String {
    switch item.status {
    case .ok: "link"
    case .broken: "exclamationmark.triangle.fill"
    case .partial, .missingSkillFile: "exclamationmark.circle.fill"
    }
  }

  private func statusTint(for item: SkillLinks.SkillLinkStatus) -> Color {
    switch item.status {
    case .ok: .green
    case .broken: .red
    case .partial, .missingSkillFile: .orange
    }
  }

  private func issueSummary(for item: SkillLinks.SkillLinkStatus) -> String? {
    guard !item.broken else { return nil }
    var parts: [String] = []
    if !item.skillFileExists {
      parts.append("原件目录中缺少 SKILL.md")
    }
    if let a = item.agentsIssue {
      parts.append("~/.agents/skills：\(a)")
    }
    if let c = item.claudeIssue {
      parts.append("~/.claude/skills：\(c)")
    }
    if let o = item.openCodeIssue {
      parts.append("~/.config/opencode/skills：\(o)")
    }
    return parts.isEmpty ? nil : parts.joined(separator: "；")
  }

  private func reload() {
    items = SkillLinks.list()
    // Skills 页的「小工具」卡片由这里的列表自动生成，装卸后一起刷新
    Haiyin.shared.reload()
  }

  private func pickAndLinkSkill() {
    errorMessage = nil
    statusHint = nil
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.prompt = "安装"
    panel.message = "选择包含 SKILL.md 的技能文件夹（只在各家 AI 的 skills 目录建软链接，原件留在原处）"
    NSApp.activate()
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let linked = try SkillLinks.link(sourcePath: url.path)
      reload()
      statusHint = "已安装 Skill「\(linked.name)」到 ~/.agents/skills 与 ~/.claude/skills"
    } catch {
      errorMessage = error.localizedDescription
      reload()
    }
  }

  private func relocateSkill(_ item: SkillLinks.SkillLinkStatus) {
    errorMessage = nil
    statusHint = nil
    let res = Haiyin.shared.relocateSkill(item)
    items = SkillLinks.list()
    statusHint = res.notice
    errorMessage = res.error
  }

  private func repairSkill(_ item: SkillLinks.SkillLinkStatus) {
    errorMessage = nil
    statusHint = nil
    do {
      let fixed = try SkillLinks.link(sourcePath: item.sourcePath, name: item.name)
      reload()
      statusHint = "已补齐 Skill「\(fixed.name)」的软链接"
    } catch {
      errorMessage = error.localizedDescription
      reload()
    }
  }

  private func unlinkSkill(_ item: SkillLinks.SkillLinkStatus) {
    errorMessage = nil
    statusHint = nil
    do {
      let res = try SkillLinks.unlink(name: item.name)
      reload()
      if res.skippedNotes.isEmpty {
        statusHint = "已卸载 Skill「\(res.name)」（原件保留未动）"
      } else {
        statusHint = "已卸载 Skill「\(res.name)」（原件保留未动；\(res.skippedNotes.joined(separator: "；"))）"
      }
    } catch {
      errorMessage = error.localizedDescription
      reload()
    }
  }
}

// MARK: - 六、常规设置

private struct GeneralSettingsPane: View {
  @AppStorage(Theme.key) private var theme: Theme = .light
  @AppStorage(Wallpaper.pathKey) private var wallpaperPath = ""
  @AppStorage(Wallpaper.strengthKey) private var wallpaperStrength = Wallpaper.defaultStrength
  @AppStorage(SessionNotifier.enabledKey) private var sessionNotificationsEnabled = true
  @State private var store = ConfigStore.shared
  @State private var updater = AppUpdater.shared
  @State private var hoveredLayoutMode: InterfaceLayoutMode?

  private var currentLayoutMode: InterfaceLayoutMode {
    InterfaceLayoutMode(multiAgentCollab: store.config.multiAgentCollab)
  }

  private var versionTitle: String {
    let info = Bundle.main.infoDictionary
    let v = info?["CFBundleShortVersionString"] as? String ?? "—"
    let b = info?["CFBundleVersion"] as? String ?? ""
    return b.isEmpty ? "版本 \(v)" : "版本 \(v)（\(b)）"
  }

  private var isUpdaterFailed: Bool {
    if case .failed = updater.phase { return true }
    return false
  }

  var body: some View {
    ScrollViewReader { scrollProxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          VStack(alignment: .leading, spacing: 4) {
            Text("常规")
              .font(.system(size: 22, weight: .bold))
            Text("配置界面布局、外观主题、通知行为与应用偏好。")
              .font(.callout)
              .foregroundStyle(.secondary)
          }

          // 顶部：界面布局双大圆角选择卡（知识工作 vs 软件工程）
          VStack(alignment: .leading, spacing: 10) {
            sectionHeader("界面布局")
            HStack(alignment: .top, spacing: 12) {
              ForEach(InterfaceLayoutMode.allCases) { mode in
                layoutModeCard(mode)
              }
            }
          }

          // 外观与默认
          VStack(alignment: .leading, spacing: 10) {
            sectionHeader("外观与默认")

            VStack(alignment: .leading, spacing: 14) {
              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text("外观主题").font(.callout.weight(.semibold))
                  Text("全局同步主窗口、设置窗口与菜单栏面板。").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $theme) {
                  ForEach(Theme.allCases) { t in Text(t.title).tag(t) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)
              }

              Rectangle().fill(DS.divider).frame(height: 1)

              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text("默认 AI 工具").font(.callout.weight(.semibold))
                  Text("点击「自由对话」和新建会话时的首选工具。").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: Binding(
                  get: { store.config.defaultTool },
                  set: { v in store.config.defaultTool = v; store.save() }
                )) {
                  ForEach(LaunchPreset.installedTools, id: \.id) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .frame(width: 150)
              }
            }
            .padding(16)
            .surfaceCard(radius: 12)

            wallpaperCard
          }

          // 对话与同步
          VStack(alignment: .leading, spacing: 10) {
            sectionHeader("对话与同步")

            VStack(alignment: .leading, spacing: 14) {
              Toggle(isOn: Binding(
                get: { store.config.onlyShowConfiguredWorkspaces },
                set: { v in
                  store.config.onlyShowConfiguredWorkspaces = v
                  store.save()
                  Collab.shared.rebuildVisibleRows()
                }
              )) {
                VStack(alignment: .leading, spacing: 2) {
                  Text("只同步已添加的工作区下的 AI 会话").font(.callout.weight(.semibold))
                  Text("开启后只在左侧显示你在「工作区」里添加过的目录（及其副本）下的 AI 会话，不在 ~/Code 等目录随手开临时会话时自动冒出。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
              }
              .toggleStyle(.switch)

              Rectangle().fill(DS.divider).frame(height: 1)

              Toggle(isOn: Binding(
                get: { store.config.showUsageInSidebar },
                set: { v in store.config.showUsageInSidebar = v; store.save() }
              )) {
                VStack(alignment: .leading, spacing: 2) {
                  Text("侧栏会话也显示剩余额度").font(.callout.weight(.semibold))
                  Text("会话详情顶栏总会显示；这里控制侧栏列表要不要也显示。优先读知量（Quotlet）写出的实时估算，没有就读本地官方缓存，只读文件、绝不联网。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
              }
              .toggleStyle(.switch)

              Rectangle().fill(DS.divider).frame(height: 1)

              Toggle(isOn: $sessionNotificationsEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                  Text("会话桌面通知").font(.callout.weight(.semibold))
                  Text("AI 会话回复完成、等你确认或出错时，在后台或未查看该会话时弹出系统横幅通知。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
              }
              .toggleStyle(.switch)
            }
            .padding(16)
            .surfaceCard(radius: 12)

            ServeSettingsCard()
          }

          // 数据与更新
          VStack(alignment: .leading, spacing: 10) {
            sectionHeader("数据与更新")

            DataTransferSection()

            VStack(alignment: .leading, spacing: 12) {
              HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                  Text(versionTitle).font(.callout.weight(.semibold))
                  Text("手动检查 GitHub 上的新版，走海印代理；有新版时下载、校验后替换并重启。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("检查更新") {
                  Task { await updater.check() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(updater.isBusy)
              }

              if case .downloading(let progress) = updater.phase {
                HStack(spacing: 8) {
                  if let progress {
                    ProgressView(value: progress)
                      .progressViewStyle(.linear)
                      .frame(maxWidth: 220)
                  } else {
                    ProgressView()
                      .controlSize(.mini)
                  }
                  if let text = updater.statusText {
                    Text(text)
                      .font(.caption)
                      .foregroundStyle(.secondary)
                  }
                }
              } else if let text = updater.statusText {
                HStack(spacing: 6) {
                  if updater.isBusy {
                    ProgressView()
                      .controlSize(.mini)
                  }
                  Text(text)
                    .font(.caption)
                    .foregroundStyle(isUpdaterFailed ? DS.stateError : Color.secondary)
                    .lineLimit(2)
                }
              }
            }
            .padding(16)
            .surfaceCard(radius: 12)
            .id("versionUpdateCard")

            VStack(alignment: .leading, spacing: 12) {
              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text("首次使用引导").font(.callout.weight(.semibold))
                  Text("重新检测 iTerm2 与本机 AI 命令行环境、切换办公/开发场景，或快速添加常用工作区与「关于我.md」。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("重新打开向导…") {
                  Haiyin.shared.showOnboarding = true
                  Haiyin.shared.showMain()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
              }
            }
            .padding(16)
            .surfaceCard(radius: 12)

            VStack(alignment: .leading, spacing: 12) {
              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text("本地数据目录").font(.callout.weight(.semibold))
                  Text("全部本机数据统一存放在 ~/.haiyin/；核心配置与记录在 haiyin.sqlite，可通过导出/导入跨机迁移。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("在访达打开") { Terminal.open(AgentPaths.base) }
                  .buttonStyle(.bordered)
                  .controlSize(.small)
              }
            }
            .padding(16)
            .surfaceCard(radius: 12)
          }
        }
        .padding(22)
      }
      .onAppear {
        store.reload()
        if UserDefaults.standard.bool(forKey: "scrollToServeCard") {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            scrollProxy.scrollTo("serveSettingsCard", anchor: .center)
          }
        } else if UserDefaults.standard.bool(forKey: "scrollToVersionCard") {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            scrollProxy.scrollTo("versionUpdateCard", anchor: .center)
          }
        }
      }
    }
  }

  private func sectionHeader(_ title: String) -> some View {
    Text(title)
      .font(.system(size: 12, weight: .semibold))
      .foregroundStyle(.secondary)
      .padding(.horizontal, 2)
  }

  private func layoutModeCard(_ mode: InterfaceLayoutMode) -> some View {
    let selected = currentLayoutMode == mode
    let hovered = hoveredLayoutMode == mode
    return Button {
      withAnimation(.easeInOut(duration: 0.14)) {
        store.config.multiAgentCollab = mode.enablesMultiAgentCollab
        store.save()
      }
    } label: {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(selected ? Color.accentColor.opacity(0.16) : DS.subtleFill)
            .frame(width: 34, height: 34)
            .overlay(
              Image(systemName: mode.icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(selected ? Color.accentColor : .secondary)
            )

          Text(mode.title)
            .font(.system(size: 14.5, weight: .semibold))
            .foregroundStyle(.primary)

          Spacer(minLength: 4)

          Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 16, weight: selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.accentColor : .secondary.opacity(0.45))
        }

        Text(mode.subtitle)
          .font(.caption)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(14)
      .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
      .background(
        ZStack {
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(DS.surface)
          if selected {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
              .fill(Color.accentColor.opacity(0.08))
          }
        }
      )
      .overlay(
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .strokeBorder(
            selected ? Color.accentColor : (hovered ? DS.borderStrong : DS.border),
            lineWidth: selected ? 1.5 : 1
          )
      )
      .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    .buttonStyle(.plain)
    .onHover { isOver in
      hoveredLayoutMode = isOver ? mode : (hoveredLayoutMode == mode ? nil : hoveredLayoutMode)
    }
  }

  private var wallpaperCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .top, spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text("窗口背景图").font(.callout.weight(.semibold))
          Text("只在会话和群聊中间的对话区显示，左栏、顶栏、右栏不变；没选会话时清楚显示原图。只记录路径，不复制也不上传。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        if wallpaperPath.isEmpty {
          Button("选择图片…") { chooseWallpaperImage() }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else {
          Button("更换图片…") { chooseWallpaperImage() }
            .buttonStyle(.bordered)
            .controlSize(.small)
          Button("移除") { wallpaperPath = "" }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
      }

      if !wallpaperPath.isEmpty {
        Rectangle().fill(DS.divider).frame(height: 1)
        if Wallpaper.isActive(wallpaperPath) {
          HStack(alignment: .center, spacing: 12) {
            wallpaperThumbnail
            VStack(alignment: .leading, spacing: 4) {
              Text(URL(fileURLWithPath: Wallpaper.resolvedPath(wallpaperPath)).lastPathComponent)
                .font(.callout.weight(.medium))
                .lineLimit(1)
              Text(Paths.pretty(Wallpaper.resolvedPath(wallpaperPath)))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
            Spacer(minLength: 12)
          }
          HStack(spacing: 10) {
            Text("照片浓度")
              .font(.caption.weight(.medium))
              .foregroundStyle(.secondary)
            Slider(value: $wallpaperStrength, in: Wallpaper.strengthRange)
              .frame(maxWidth: 220)
            Text("\(Int((wallpaperStrength * 100).rounded()))%")
              .font(.caption.monospacedDigit())
              .foregroundStyle(.secondary)
              .frame(width: 38, alignment: .trailing)
            Spacer()
            Text("越高照片越清楚、卡片越透，越低照片越淡、卡片越实").font(.caption2).foregroundStyle(.tertiary)
          }
        } else {
          HStack(spacing: 8) {
            Label("找不到这张图片：\(Paths.pretty(Wallpaper.resolvedPath(wallpaperPath)))",
                  systemImage: "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(.orange)
              .lineLimit(1)
              .truncationMode(.middle)
            Spacer()
            Button("重新选择…") { chooseWallpaperImage() }
              .buttonStyle(.bordered)
              .controlSize(.small)
          }
        }
      }
    }
    .padding(16)
    .surfaceCard(radius: 12)
  }

  @ViewBuilder
  private var wallpaperThumbnail: some View {
    if let image = Wallpaper.loadImage(wallpaperPath) {
      Image(nsImage: image)
        .resizable()
        .aspectRatio(contentMode: .fill)
        .frame(width: 96, height: 60)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(DS.border, lineWidth: 1)
        )
    }
  }

  private func chooseWallpaperImage() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowedContentTypes = [.image]
    panel.directoryURL = URL(fileURLWithPath: Paths.expand("~/Pictures"))
    NSApp.activate()
    guard panel.runModal() == .OK, let picked = panel.url else { return }
    wallpaperPath = picked.path
  }
}

// MARK: - 纯文本编辑器（禁用智能引号 / 破折号替换）

struct PlainRuleEditor: NSViewRepresentable {
  @Binding var text: String
  var inset: NSSize = NSSize(width: 18, height: 16)

  func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = false
    scroll.borderType = .noBorder
    scroll.drawsBackground = false

    let tv = NSTextView()
    tv.delegate = context.coordinator
    tv.isEditable = true
    tv.isSelectable = true
    tv.allowsUndo = true
    tv.isRichText = false
    tv.importsGraphics = false
    tv.usesFontPanel = false
    tv.usesFindBar = true
    tv.isAutomaticQuoteSubstitutionEnabled = false
    tv.isAutomaticDashSubstitutionEnabled = false
    tv.isAutomaticTextReplacementEnabled = false
    tv.isAutomaticSpellingCorrectionEnabled = false
    tv.drawsBackground = false
    tv.textColor = .labelColor
    tv.insertionPointColor = .labelColor
    tv.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
    tv.textContainerInset = inset
    tv.isVerticallyResizable = true
    tv.isHorizontallyResizable = false
    tv.autoresizingMask = [.width]
    tv.textContainer?.widthTracksTextView = true
    tv.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)

    let style = NSMutableParagraphStyle()
    style.lineSpacing = 4.5
    tv.defaultParagraphStyle = style
    tv.typingAttributes = [
      .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
      .foregroundColor: NSColor.labelColor,
      .paragraphStyle: style,
    ]

    tv.string = text
    scroll.documentView = tv
    context.coordinator.textView = tv
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    guard let tv = scroll.documentView as? NSTextView else { return }
    context.coordinator.text = $text
    if tv.string != text {
      let sel = tv.selectedRanges
      context.coordinator.updating = true
      tv.string = text
      let maxLen = (text as NSString).length
      let safe = sel.compactMap { val -> NSValue? in
        let r = val.rangeValue
        guard r.location <= maxLen else { return nil }
        return NSValue(range: NSRange(location: r.location, length: min(r.length, maxLen - r.location)))
      }
      if !safe.isEmpty { tv.selectedRanges = safe }
      context.coordinator.updating = false
    }
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var text: Binding<String>
    weak var textView: NSTextView?
    var updating = false

    init(text: Binding<String>) {
      self.text = text
    }

    func textDidChange(_ notification: Notification) {
      guard !updating, let tv = textView else { return }
      text.wrappedValue = tv.string
    }
  }
}
