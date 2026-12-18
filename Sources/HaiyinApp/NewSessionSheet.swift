import AccountCore
import AppKit
import HaiyinCore
import SwiftUI
import UniformTypeIdentifiers

/// 新建会话面板尺寸计算：按弹窗形态、展开项、账号数量与当前窗口/屏幕可用高度自适应夹紧，
/// 避免在矮窗口、小屏幕或左栏底部唤起时把顶栏与底部「打开」按钮裁出视野。
enum NewSessionSheetLayout {
  static let minUsableHeight: CGFloat = 260
  static let popoverMaxHeight: CGFloat = 520
  static let defaultMaxSheetHeight: CGFloat = 640

  static func width(isPopover: Bool) -> CGFloat {
    isPopover ? 420 : 460
  }

  static func maxAllowedHeight(
    isPopover: Bool,
    windowHeight: CGFloat?,
    screenVisibleHeight: CGFloat?
  ) -> CGFloat {
    var caps: [CGFloat] = []
    if isPopover {
      caps.append(popoverMaxHeight)
      if let windowHeight, windowHeight > 0 {
        caps.append(windowHeight - 100)
      }
      if let screenVisibleHeight, screenVisibleHeight > 0 {
        caps.append(floor(screenVisibleHeight * 0.65))
      }
    } else {
      if let windowHeight, windowHeight > 0 {
        caps.append(windowHeight - 80)
      }
      if let screenVisibleHeight, screenVisibleHeight > 0 {
        caps.append(screenVisibleHeight - 120)
      }
      if caps.isEmpty {
        caps.append(defaultMaxSheetHeight)
      }
    }
    let rawCap = caps.min() ?? defaultMaxSheetHeight
    return max(minUsableHeight, rawCap)
  }

  static func resolvedHeight(
    isPopover: Bool,
    hasRepo: Bool,
    showMore: Bool,
    accountCount: Int,
    windowHeight: CGFloat?,
    screenVisibleHeight: CGFloat?
  ) -> CGFloat {
    var desired: CGFloat = hasRepo ? 515 : 410
    if accountCount >= 3 {
      desired += 34
    }
    if showMore {
      desired += 125
    }
    let cap = maxAllowedHeight(
      isPopover: isPopover,
      windowHeight: windowHeight,
      screenVisibleHeight: screenVisibleHeight
    )
    return max(minUsableHeight, min(desired, cap))
  }
}

/// 极简新建 AI 会话面板（居中 Sheet 为主，也兼容 Popover 展示）：
/// 核心三秒流程：选 AI 与账号（带额度） → 点选角色（默认自由对话） → 回车即在 iTerm 打开。
struct NewSessionSheet: View {
  @Environment(Collab.self) private var collab
  @Environment(Haiyin.self) private var desk
  @Environment(\.dismiss) private var dismiss

  var initialProject: String?
  var initialPath: String
  var initialTool: String? = nil
  var initialRole: AgentRole? = nil
  var isPopover: Bool = false
  var availableWindowHeight: CGFloat? = nil

  @State private var presetStore = PresetStore.shared
  @State private var ruleStore = RuleStore.shared
  @State private var configStore = ConfigStore.shared

  @State private var path = ""
  @State private var project = ""
  @State private var tool = "claude"
  @State private var account = ""
  @State private var source: ModelSource = .cli
  @State private var previousCLI: (tool: String, account: String)?
  @State private var openCodeInstalled = ModelRunner.openCode != nil
  @State private var apiModels: [String] = []
  @AppStorage("modelSource.apiModel") private var apiModel = ""
  @State private var loadingModels = false
  @State private var modelError: String?
  @State private var lmConfig = AccountManager.lmStudioConfig()
  @State private var lmProbe: LMStudioProbeResult?
  private var lmModels: [String] { lmProbe?.models ?? [] }
  @State private var lmModel = ""
  @State private var lmProbing = false
  @State private var selectedPresetId = "" // "" 表示「自由对话」（一字不加）
  @State private var taskPrompt = ""
  @State private var attachedFiles: [String] = []
  @State private var dropTargeted = false

  // 更多选项（默认收起，不干扰主流程）
  @State private var showMore = false
  @State private var role: AgentRole = .none
  @State private var customRuleIds: Set<String> = []
  @State private var rulesTouched = false
  @State private var codexYolo = false
  @State private var label = ""
  @State private var portText = ""
  @State private var register = false
  @State private var registerTouched = false

  // 在哪干活（仅 git 仓库）：主文件夹 / 已有副本 / 新副本
  @State private var repo: RepoLocation?
  @State private var worktrees: [WorktreeInfo] = []
  @State private var repoLoading = false
  @State private var workplace: Workplace = .main
  @State private var workplaceTouched = false
  @State private var selectedWorktreePath = ""
  @State private var newTask = ""
  @State private var newPlan: WorktreePlan?
  @State private var planError: String?
  @State private var launching = false
  @State private var launchError: String?

  enum Workplace: String, CaseIterable, Identifiable {
    case main, existing, new
    var id: String { rawValue }
    var title: String {
      switch self {
      case .main: "主文件夹"
      case .existing: "已有副本"
      case .new: "新副本"
      }
    }
  }

  private var installedTools: [(id: String, name: String, icon: String)] {
    let list = LaunchPreset.installedTools
    if !list.isEmpty { return list }
    return [
      ("claude", "Claude", "sparkles"),
      ("agy", "agy", "wand.and.stars"),
      ("codex", "Codex", "chevron.left.forwardslash.chevron.right"),
    ]
  }

  private var validPath: Bool {
    !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// 副本列表（去掉主文件夹）
  private var linkedWorktrees: [WorktreeInfo] {
    worktrees.filter { !$0.isMain }
  }

  private var cleanNewTask: String {
    newTask.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// 只认和当前任务号、工具对得上的预览（改字时旧结果作废）
  private var currentPlan: WorktreePlan? {
    guard let p = newPlan, p.task == cleanNewTask, p.tool == tool else { return nil }
    return p
  }

  /// 本次真正 cd 进去的目录：非 git 文件夹就是所选目录；git 仓库按「在哪干活」算
  private var effectiveDir: String? {
    let base = Paths.expand(path.trimmingCharacters(in: .whitespacesAndNewlines))
    guard let repo else { return base.isEmpty ? nil : base }
    switch workplace {
    case .main:
      return repo.mainRoot
    case .existing:
      return selectedWorktreePath.isEmpty ? nil : selectedWorktreePath
    case .new:
      guard planError == nil, !cleanNewTask.isEmpty else { return nil }
      return currentPlan?.path ?? WorktreeManager.worktreePath(project: worktreeProject, task: cleanNewTask, tool: tool)
    }
  }

  /// 副本目录里的项目名：用工作区名（与 haiyin start 一致）
  private var worktreeProject: String {
    project.isEmpty ? (repo?.project ?? "") : project
  }

  private var canLaunch: Bool {
    guard validPath, !launching, effectiveDir != nil else { return false }
    let hasModel: Bool
    switch source {
    case .cli:
      hasModel = true
    case .local:
      hasModel = !lmProbing && lmProbe?.reachable == true && !effectiveLMStudioModel.isEmpty
    case .api:
      hasModel = !loadingModels && apiModels.contains(apiModel)
    }
    guard source.allowsLaunch(runnerInstalled: openCodeInstalled, localEnabled: lmConfig.enabled, hasModel: hasModel) else { return false }
    if repo != nil && workplace == .new { return currentPlan != nil && planError == nil }
    return true
  }

  /// 按角色给默认干活位置：开发工人默认新副本，其余（大脑、自由对话）默认主文件夹
  private var defaultWorkplace: Workplace {
    activePreset?.role == .worker ? .new : .main
  }

  /// 选了带身份的预设时默认打开「登记到成员名单」，自由对话或无身份预设默认关闭
  static func defaultRegister(for preset: LaunchPreset?) -> Bool {
    guard let role = preset?.role else { return false }
    return role != .none
  }

  /// 登记到成员名单时解析显示名：手填优先；留空且选了预设时默认「工具 · 预设名」
  static func resolvedRegisterLabel(
    register: Bool,
    customLabel: String,
    tool: String,
    preset: LaunchPreset?
  ) -> String? {
    guard register else { return nil }
    let trimmed = customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { return trimmed }
    guard let presetName = preset?.name.trimmingCharacters(in: .whitespacesAndNewlines), !presetName.isEmpty else {
      return nil
    }
    let toolName = MemberVisual.toolName(tool) ?? tool
    return "\(toolName) · \(presetName)"
  }

  private var currentProjectName: String? {
    let p = project.trimmingCharacters(in: .whitespacesAndNewlines)
    if !p.isEmpty { return p }
    let base = Paths.expand(path.trimmingCharacters(in: .whitespacesAndNewlines))
    guard !base.isEmpty else { return nil }
    if let ws = configStore.config.workspaces.first(where: { $0.fullPath == base }) {
      return ws.name
    }
    let last = URL(fileURLWithPath: base).lastPathComponent
    return last.isEmpty ? nil : last
  }

  private var availablePresets: [LaunchPreset] {
    presetStore.roles(forProject: currentProjectName, tool: tool)
  }

  private var activePreset: LaunchPreset? {
    guard !selectedPresetId.isEmpty else { return nil }
    return presetStore.preset(id: selectedPresetId)
  }

  private var effectiveDocs: [RuleDoc] {
    if rulesTouched {
      return ruleStore.docs.filter { customRuleIds.contains($0.id) }
    }
    return activePreset?.orderedRuleDocs ?? []
  }

  private var accountProfiles: [Clix.Profile] {
    collab.clixProfiles[tool] ?? []
  }

  /// 当列表里没有 isDefault 档案（如 agy）时，若当前登录账号的邮箱已在档案列表中，
  /// 返回列表中对应的那个档案（由它承担「（当前）」标记，不再单独画一个重复胶囊）。
  static func mergedCurrentProfile(
    in profiles: [Clix.Profile],
    current: Clix.Profile?
  ) -> Clix.Profile? {
    guard !profiles.contains(where: \.isDefault), let current else { return nil }
    guard let email = current.loginEmail else {
      return profiles.first { $0.name == current.name }
    }
    if let exact = profiles.first(where: {
      $0.name == current.name && $0.loginEmail?.caseInsensitiveCompare(email) == .orderedSame
    }) {
      return exact
    }
    return profiles.first { $0.loginEmail?.caseInsensitiveCompare(email) == .orderedSame }
  }

  private struct AccountQuotaDisplay {
    let text: String
    let tooltip: String
    let level: QuotaLevel

    var color: Color {
      switch level {
      case .critical: DS.quotaCritical
      case .warning: DS.quotaWarning
      case .normal: .secondary
      }
    }
  }

  private func selectSource(_ next: ModelSource) {
    guard next != source else { return }
    if source == .cli { previousCLI = (tool, account) }
    source = next
    switch next {
    case .cli:
      tool = previousCLI?.tool ?? (installedTools.first?.id ?? "claude")
      syncAfterToolChange()
      if let previousCLI { account = previousCLI.account }
      previousCLI = nil
    case .local:
      tool = "opencode"
      account = ""
      syncAfterToolChange()
      lmModel = AILaunchPrefs.preferredLMStudioModel(scope: scopeKey())
      probeLMStudioModels()
    case .api:
      tool = "opencode"
      account = ""
      syncAfterToolChange()
      if apiModels.isEmpty && openCodeInstalled { refreshAPIModels() }
    }
  }

  private var selectedModel: String? {
    switch source {
    case .cli: nil
    case .local: LMStudioConfig.prefixedModel(effectiveLMStudioModel)
    case .api: apiModel.isEmpty ? nil : apiModel
    }
  }

  private func refreshAPIModels() {
    guard !loadingModels else { return }
    loadingModels = true
    modelError = nil
    Task {
      let result = await Task.detached { Result { try ModelRunner.openCodeModels() } }.value
      loadingModels = false
      switch result {
      case .success(let ids):
        apiModels = ids
        if !ids.contains(apiModel) { apiModel = ids.first ?? "" }
        if ids.isEmpty { modelError = "请先点右上角「管理 API」配置供应商密钥，再刷新模型。" }
      case .failure(let error):
        apiModels = []
        apiModel = ""
        modelError = error.localizedDescription
      }
    }
  }

  private func manageSource() {
    dismiss()
    desk.openAccounts(source)
  }

  private var effectiveLMStudioModel: String {
    let trimmed = lmModel.trimmingCharacters(in: .whitespacesAndNewlines)
    for id in [trimmed, lmConfig.defaultModel] where LMStudioClient.isChatModelID(id) {
      if lmProbe?.reachable != true || lmModels.contains(id) { return id }
    }
    return lmModels.first ?? ""
  }

  private var selectedAccountProfile: Clix.Profile? {
    guard source == .cli else { return nil }
    if account.isEmpty {
      return collab.defaultAccount(for: tool)
    }
    return accountProfiles.first { $0.name == account } ?? collab.defaultAccount(for: tool)
  }

  private func quotaDisplay(for profile: Clix.Profile?) -> AccountQuotaDisplay? {
    guard configStore.config.showUsageInSidebar,
          let profile,
          let accountTool = AccountTool(rawValue: tool) else { return nil }
    let cached = collab.cachedUsage[accountTool]?.accounts.first { $0.profile == profile.name }
    guard let info = LiveQuota.shared.info(tool: accountTool, profile: profile, fallback: cached),
          let summary = LiveQuota.remainingSummary(info, now: LiveQuota.shared.checkedAt) else { return nil }
    return AccountQuotaDisplay(text: summary.text, tooltip: summary.tooltip, level: summary.level)
  }

  private func restoreAccount(scope: String) {
    guard source == .cli else { account = ""; return }
    let saved = AILaunchPrefs.preferredAccount(scope: scope, tool: tool)
    let profile = try? Clix.Profile.find(saved, in: accountProfiles, allowAgyShorthand: tool == "agy")
    let selected = profile ?? collab.defaultAccount(for: tool)
    account = selected?.isDefault == false ? (selected?.name ?? "") : ""
  }

  private var finalExtraPrompt: String? {
    SessionOpening.prompt(taskPrompt, files: attachedFiles, preset: activePreset)
  }

  private var openingHint: String {
    if let opening = activePreset?.defaultOpening {
      return "说一句要做什么（留空会自动发默认开场白「\(opening)」）"
    }
    return "说一句要做什么（可留空，直接按回车打开）…"
  }

  private var previewCommand: String {
    let acc = account.isEmpty ? nil : account
    let targetDir = effectiveDir
    let launchModel = selectedModel
    let lmCtx = source == .local ? lmProbe?.contextLength(for: effectiveLMStudioModel) : nil
    if activePreset == nil && !rulesTouched {
      return Clix.promptLaunchCommand(
        tool: tool,
        account: acc,
        prompt: finalExtraPrompt ?? "",
        preset: nil,
        directory: targetDir,
        model: launchModel,
        lmContext: lmCtx,
        lmStudioConfig: lmConfig
      )
    }
    var effective = activePreset ?? LaunchPreset(
      id: "ad-hoc",
      name: "自定义",
      summary: "",
      enabled: true,
      role: role,
      prompt: "",
      ruleFiles: [],
      tools: [tool],
      codexYolo: codexYolo,
      isDefaultForRole: false
    )
    if rulesTouched {
      effective.ruleFiles = effectiveDocs.map(\.id)
    }
    effective.codexYolo = (tool == "codex") ? codexYolo : effective.codexYolo
    return Clix.launchCommand(
      tool: tool,
      account: acc,
      role: role,
      preset: effective,
      extraPrompt: finalExtraPrompt,
      useDefaultRulesWhenNoPreset: false,
      directory: targetDir,
      model: launchModel,
      lmContext: lmCtx,
      lmStudioConfig: lmConfig
    )
  }

  private var roleSummaryHint: String {
    if let p = activePreset {
      let docs = effectiveDocs.map(\.fileName)
      let scopePrefix = p.project.map { "「\($0)」专属角色 · " } ?? ""
      if docs.isEmpty && p.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return "\(scopePrefix)使用「\(p.name)」角色"
      }
      if !docs.isEmpty {
        return "\(scopePrefix)自动附带守则：\(docs.joined(separator: "、"))"
      }
      return scopePrefix + (p.summary.isEmpty ? "自动附带「\(p.name)」开场提示词" : p.summary)
    }
    if rulesTouched && !effectiveDocs.isEmpty {
      return "已手动附带守则：\(effectiveDocs.map(\.fileName).joined(separator: "、"))"
    }
    return "一字不加，直接进入干净对话"
  }

  private var effectiveWindowHeight: CGFloat? {
    if let availableWindowHeight, availableWindowHeight > 0 {
      return availableWindowHeight
    }
    return (NSApp.keyWindow?.sheetParent ?? NSApp.mainWindow)?.frame.height
  }

  private var currentScreenVisibleHeight: CGFloat? {
    (NSApp.keyWindow?.sheetParent?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main)?.visibleFrame.height
  }

  private var panelHeight: CGFloat {
    let height = NewSessionSheetLayout.resolvedHeight(
      isPopover: isPopover,
      hasRepo: repo != nil,
      showMore: showMore,
      accountCount: accountProfiles.count,
      windowHeight: effectiveWindowHeight,
      screenVisibleHeight: currentScreenVisibleHeight
    )
    return min(height + 58, NewSessionSheetLayout.maxAllowedHeight(
      isPopover: isPopover, windowHeight: effectiveWindowHeight, screenVisibleHeight: currentScreenVisibleHeight))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      topFolderBar
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.surface)
        .fixedSize(horizontal: false, vertical: true)

      Rectangle().fill(DS.divider).frame(height: 1)

      ScrollViewReader { scrollProxy in
        ScrollView(.vertical) {
          VStack(alignment: .leading, spacing: 14) {
            toolAndAccountSection
            if source == .cli || openCodeInstalled {
              roleSection
              if repo != nil {
                workplaceSection
              }
              promptSection
              if showMore {
                moreOptionsSection
                  .id("moreOptionsAnchor")
              }
            }
          }
          .padding(16)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DS.canvas)
        .onChange(of: showMore) { _, expanded in
          guard expanded else { return }
          withAnimation(.easeInOut(duration: 0.16)) {
            scrollProxy.scrollTo("moreOptionsAnchor", anchor: .bottom)
          }
        }
      }

      Rectangle().fill(DS.divider).frame(height: 1)

      footerBar
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.surface)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(width: NewSessionSheetLayout.width(isPopover: isPopover), height: panelHeight)
    .animation(.easeInOut(duration: 0.16), value: showMore)
    .animation(.easeInOut(duration: 0.16), value: workplace)
    .animation(.easeInOut(duration: 0.16), value: repo != nil)
    .onAppear { setupInitialState() }
    .onChange(of: accountProfiles) { _, profiles in
      if source == .cli && account.isEmpty && !profiles.isEmpty && !profiles.contains(where: \.isDefault) {
        restoreAccount(scope: scopeKey())
      }
    }
    .task { await LiveQuota.shared.loop() }
    .task(id: path) { await loadRepo() }
    .task(id: "\(repo?.mainRoot ?? "")|\(tool)|\(cleanNewTask)|\(workplace.rawValue)") { await refreshPlan() }
  }

  // MARK: - 顶行：所在文件夹（紧凑可切换）

  private var topFolderBar: some View {
    HStack(spacing: 8) {
      Image(systemName: "folder.fill")
        .font(.system(size: 13))
        .foregroundStyle(Color.accentColor)

      VStack(alignment: .leading, spacing: 1) {
        Text(project.isEmpty ? URL(fileURLWithPath: Paths.expand(path)).lastPathComponent : project)
          .font(.callout.weight(.semibold))
          .lineLimit(1)
        Text(Paths.pretty(effectiveDir ?? Paths.expand(path)))
          .font(.system(size: 10.5, design: .monospaced))
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }

      Spacer(minLength: 8)

      Menu {
        if !configStore.config.workspaces.isEmpty {
          ForEach(configStore.config.workspaces) { ws in
            Button {
              path = ws.fullPath
              project = ws.name
              workplaceTouched = false
              restorePrefsForScope()
            } label: {
              if Paths.expand(path) == ws.fullPath || repo?.mainRoot == ws.fullPath {
                Label(ws.name, systemImage: "checkmark")
              } else {
                Text(ws.name)
              }
            }
          }
          Divider()
        }
        Button("选择其他文件夹…") { pickFolder() }
      } label: {
        HStack(spacing: 3) {
          Text(repo != nil ? "切换项目" : "切换目录")
          Image(systemName: "chevron.up.chevron.down").font(.system(size: 9))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.subtleFill))
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
    }
  }

  // MARK: - 第一核心：选 AI 与账号（附带实时缓存额度）

  private var toolAndAccountSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      ModelSourcePicker(selection: Binding(get: { source }, set: selectSource), compact: true)
        .disabled(launching)
      switch source {
      case .cli:
        cliSection
      case .local:
        openCodeHeader(manageTitle: "管理本地模型")
        if !openCodeInstalled {
          HStack(spacing: 8) {
            Text("尚未安装 OpenCode。").font(.callout)
            Spacer()
            Button("一键安装 OpenCode") {
              let plan = ToolInstaller.plan(for: .opencode)
              Terminal.run(plan.terminalCommand, in: Paths.home)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
          }
        } else if !lmConfig.enabled {
          Text("请在「管理本地模型」中启用 LM Studio。").font(.callout)
        } else {
          lmStudioModelRow
        }
      case .api:
        apiControls
      }
    }
  }

  private func openCodeHeader(manageTitle: String) -> some View {
    HStack(spacing: 8) {
      Label("执行工具：OpenCode", systemImage: "terminal")
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer(minLength: 0)
      Button(manageTitle, action: manageSource)
        .buttonStyle(.link).font(.caption).fixedSize()
    }
  }

  private var apiControls: some View {
    VStack(alignment: .leading, spacing: 8) {
      openCodeHeader(manageTitle: "管理 API")
      if !openCodeInstalled {
        HStack(spacing: 8) {
          Text("尚未安装 OpenCode。").font(.callout)
          Spacer()
          Button("一键安装 OpenCode") {
            let plan = ToolInstaller.plan(for: .opencode)
            Terminal.run(plan.terminalCommand, in: Paths.home)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      } else {
        HStack(spacing: 8) {
          Text("API 模型")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
          if !apiModels.isEmpty {
            Picker("模型", selection: $apiModel) {
              if !apiModels.contains(apiModel) { Text("选择模型").tag("") }
              ForEach(apiModels, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.small)
          } else {
            Text(loadingModels ? "正在读取 OpenCode 模型…" : (modelError ?? "暂无可用 API 模型"))
              .font(.caption).foregroundStyle(.secondary)
          }
          Spacer(minLength: 4)
          Button { refreshAPIModels() } label: {
            if loadingModels {
              ProgressView().controlSize(.mini)
            } else {
              Image(systemName: "arrow.clockwise").font(.caption)
            }
          }
          .buttonStyle(.borderless)
          .disabled(loadingModels)
          .help("刷新 OpenCode 模型列表")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))

        if !apiModels.isEmpty {
          Text("由海印钥匙串临时注入密钥，通过 OpenCode 运行。").font(.caption).foregroundStyle(.secondary)
        }
      }
    }.disabled(launching)
  }

  private var cliSection: some View {
    let currentAccount = collab.defaultAccount(for: tool)
    let mergedCurrent = Self.mergedCurrentProfile(in: accountProfiles, current: currentAccount)
    let showSeparateCurrent = !accountProfiles.contains(where: \.isDefault) && mergedCurrent == nil

    return VStack(alignment: .leading, spacing: 9) {
      HStack {
        Text("AI 工具与账号")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        if let summary = quotaDisplay(for: selectedAccountProfile) {
          Text(summary.text)
            .font(.caption2.weight(.medium).monospacedDigit())
            .foregroundStyle(summary.color)
            .help(summary.tooltip)
        }
      }

      // AI 工具横排大胶囊
      HStack(spacing: 8) {
        ForEach(installedTools, id: \.id) { item in
          let active = tool == item.id
          Button {
            tool = item.id
            syncAfterToolChange()
          } label: {
            HStack(spacing: 6) {
              Image(systemName: item.icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(active ? toolTint(item.id) : .secondary)
              Text(shortToolName(item.id))
                .font(.callout.weight(active ? .semibold : .medium))
                .foregroundStyle(active ? .primary : .secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(active ? DS.surface : DS.subtleFill)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(active ? toolTint(item.id).opacity(0.75) : DS.border, lineWidth: active ? 1.4 : 0.75)
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }

      if !accountProfiles.isEmpty {
        FlowLayout(spacing: 6) {
          if showSeparateCurrent {
            let title = currentAccount.map { "\($0.displayName(in: accountProfiles))（当前）" } ?? "未登录"
            accountChip(name: "", title: title,
                        profileName: currentAccount?.name, usage: quotaDisplay(for: currentAccount))
          }
          ForEach(accountProfiles) { p in
            let isMergedCurrent = mergedCurrent?.id == p.id
            let baseTitle = p.displayName(in: accountProfiles)
            let title = isMergedCurrent ? "\(baseTitle)（当前）" : baseTitle
            accountChip(name: p.isDefault ? "" : p.name, title: title,
                        profileName: p.name, usage: quotaDisplay(for: p))
          }
        }
      }
    }
  }

  private var lmStudioModelRow: some View {
    HStack(spacing: 8) {
      Text("本地模型")
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
      if !lmModels.isEmpty {
        Picker("", selection: Binding(
          get: { effectiveLMStudioModel },
          set: { lmModel = $0 }
        )) {
          ForEach(lmModels, id: \.self) { m in
            Text(m).tag(m)
          }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .controlSize(.small)
        if let status = lmProbe?.loadStatus(for: effectiveLMStudioModel) {
          Text(status).font(.caption).foregroundStyle(.secondary)
        }
      } else if lmProbe?.reachable == true {
        Text("未发现可用对话模型").font(.caption).foregroundStyle(.secondary)
      } else {
        Text(lmProbing ? "正在读取模型…" : "未连接，请检查本机服务").font(.caption).foregroundStyle(.secondary)
      }
      Spacer(minLength: 4)
      Button {
        probeLMStudioModels()
      } label: {
        if lmProbing {
          ProgressView().controlSize(.mini)
        } else {
          Image(systemName: "arrow.clockwise").font(.caption)
        }
      }
      .buttonStyle(.borderless)
      .disabled(lmProbing)
      .help("从本机 LM Studio 重新拉取模型列表")
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
  }

  private func probeLMStudioModels() {
    guard lmConfig.enabled, !lmProbing else { return }
    lmProbing = true
    let baseURL = lmConfig.baseURL
    Task {
      let result = await LMStudioClient.fetchModels(baseURL: baseURL, timeout: 1.5)
      lmProbing = false
      lmProbe = result
      if result.reachable { lmModel = effectiveLMStudioModel }
    }
  }

  private func accountChip(name: String, title: String, profileName: String?, usage: AccountQuotaDisplay?) -> some View {
    let active = account == name
    return Button {
      account = name
    } label: {
      HStack(spacing: 5) {
        Image(systemName: active ? "largecircle.fill.circle" : "circle")
          .font(.system(size: 10.5))
          .foregroundStyle(active ? Color.accentColor : .secondary)
        Text(title)
          .font(.caption.weight(active ? .semibold : .medium))
          .foregroundStyle(.primary)
        if let usage {
          Text(usage.text)
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(usage.color)
        }
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(active ? DS.selectedFill : DS.surface)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .strokeBorder(active ? Color.accentColor.opacity(0.6) : DS.border, lineWidth: active ? 1 : 0.75)
      )
    }
    .buttonStyle(.plain)
    .help(usage?.tooltip ?? profileName.map { "内部档案：\($0)" } ?? title)
  }

  // MARK: - 第二核心：选角色（按当前项目置前专属角色 + 全局角色 + 自由对话）

  private var roleSection: some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack {
        Text("角色")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        if let proj = currentProjectName, availablePresets.contains(where: { $0.project != nil }) {
          Text("已置前「\(proj)」专属")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.tertiary)
        }
        Spacer()
        Button {
          dismiss()
          desk.openSettingsTab(.presets)
        } label: {
          HStack(spacing: 3) {
            Image(systemName: "slider.horizontal.3").font(.system(size: 9.5))
            Text("管理角色")
          }
          .font(.caption2)
          .foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.plain)
      }

      FlowLayout(spacing: 6) {
        ForEach(availablePresets) { p in
          roleChip(
            id: p.id,
            title: p.name,
            icon: p.roleIcon,
            tint: p.tint,
            projectTag: p.project != nil ? "专属" : nil
          )
        }
        roleChip(id: "", title: "自由对话（无角色）", icon: "bubble.left", tint: .secondary, projectTag: nil)
      }

      Text(roleSummaryHint)
        .font(.caption2)
        .foregroundStyle(.tertiary)
        .lineLimit(2)
    }
  }

  private func roleChip(id: String, title: String, icon: String, tint: Color, projectTag: String?) -> some View {
    let active = selectedPresetId == id
    return Button {
      selectedPresetId = id
      rulesTouched = false
      if let p = activePreset {
        role = CollabRole(rawValue: p.id) ?? p.role
        codexYolo = p.codexYolo
      } else {
        role = .none
        codexYolo = false
      }
      if !workplaceTouched { workplace = defaultWorkplace }
      if !registerTouched { register = Self.defaultRegister(for: activePreset) }
    } label: {
      HStack(spacing: 4.5) {
        Image(systemName: icon)
          .font(.system(size: 10.5))
          .foregroundStyle(active ? tint : tint.opacity(0.75))
        Text(title)
          .font(.caption.weight(active ? .semibold : .regular))
          .foregroundStyle(active ? .primary : .secondary)
        if let projectTag {
          Text(projectTag)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 4)
            .padding(.vertical, 0.5)
            .background(Capsule().fill(tint.opacity(0.14)))
        }
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background(Capsule().fill(active ? tint.opacity(0.14) : DS.surface))
      .overlay(Capsule().strokeBorder(active ? tint.opacity(0.6) : DS.border, lineWidth: active ? 1 : 0.75))
    }
    .buttonStyle(.plain)
  }

  // MARK: - 在哪干活（git 仓库：主文件夹 / 已有副本 / 新副本）

  private var workplaceSection: some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack {
        Text("在哪干活")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        if repoLoading {
          ProgressView().controlSize(.mini)
        }
      }

      Picker("", selection: Binding(
        get: { workplace },
        set: { newValue in
          workplace = newValue
          workplaceTouched = true
          launchError = nil
          if newValue == .existing, selectedWorktreePath.isEmpty {
            selectedWorktreePath = linkedWorktrees.first?.path ?? ""
          }
        }
      )) {
        ForEach(Workplace.allCases) { w in
          Text(w == .existing && !linkedWorktrees.isEmpty ? "\(w.title)（\(linkedWorktrees.count)）" : w.title).tag(w)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()

      switch workplace {
      case .main:
        workplaceHint(
          icon: "folder",
          text: "直接在主文件夹干活" + (repo?.branch.map { " · 当前分支 \($0)" } ?? ""),
          detail: repo.map { Paths.pretty($0.mainRoot) }
        )
      case .existing:
        existingWorktreeList
      case .new:
        newWorktreeEditor
      }

      if let err = launchError {
        Label(err, systemImage: "exclamationmark.triangle.fill")
          .font(.caption2)
          .foregroundStyle(.orange)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func workplaceHint(icon: String, text: String, detail: String?, tint: Color = .secondary) -> some View {
    HStack(alignment: .top, spacing: 6) {
      Image(systemName: icon)
        .font(.system(size: 10.5))
        .foregroundStyle(tint)
        .frame(width: 14)
      VStack(alignment: .leading, spacing: 1.5) {
        Text(text)
          .font(.caption)
          .foregroundStyle(tint == .secondary ? .primary : tint)
          .fixedSize(horizontal: false, vertical: true)
        if let detail {
          Text(detail)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 7)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
  }

  @ViewBuilder
  private var existingWorktreeList: some View {
    if linkedWorktrees.isEmpty {
      workplaceHint(icon: "tray", text: repoLoading ? "正在读取副本…" : "这个项目还没有副本，可以选「新副本」建一个", detail: nil)
    } else {
      VStack(spacing: 0) {
        ForEach(Array(linkedWorktrees.enumerated()), id: \.element.id) { idx, wt in
          let active = selectedWorktreePath == wt.path
          Button {
            selectedWorktreePath = wt.path
            workplaceTouched = true
          } label: {
            HStack(spacing: 7) {
              Image(systemName: active ? "largecircle.fill.circle" : "circle")
                .font(.system(size: 10.5))
                .foregroundStyle(active ? Color.accentColor : .secondary)
              Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
              Text(wt.label)
                .font(.system(size: 11.5, weight: active ? .semibold : .medium, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
              Spacer(minLength: 6)
              worktreeStatusChip(wt)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(active ? DS.selectedFill : Color.clear)
          }
          .buttonStyle(.plain)
          .disabled(!wt.exists)
          .help(Paths.pretty(wt.path))
          if idx < linkedWorktrees.count - 1 {
            Rectangle().fill(DS.divider).frame(height: 1)
          }
        }
      }
      .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.surface))
      .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.border, lineWidth: 0.75))
    }
  }

  @ViewBuilder
  private func worktreeStatusChip(_ wt: WorktreeInfo) -> some View {
    if !wt.exists {
      Chip(text: "目录不见了", tint: .orange)
    } else if wt.dirtyCount > 0 {
      Chip(text: "\(wt.dirtyCount) 改动", tint: .orange)
    } else if wt.merged {
      Chip(text: "已合并", tint: .green)
    } else {
      Chip(text: "干净")
    }
  }

  private var newWorktreeEditor: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Text("任务编号")
          .font(.caption)
          .foregroundStyle(.secondary)
        TextField("如 T9", text: $newTask)
          .textFieldStyle(.roundedBorder)
          .controlSize(.small)
          .font(.system(size: 12, design: .monospaced))
          .frame(width: 110)
          .onChange(of: newTask) { _, _ in
            workplaceTouched = true
            launchError = nil
          }
        Text("副本与分支按工具 + 任务号自动起名")
          .font(.caption2)
          .foregroundStyle(.tertiary)
          .lineLimit(1)
      }

      if cleanNewTask.isEmpty {
        workplaceHint(
          icon: "plus.square.on.square",
          text: "填好任务号后，会建副本 \(Paths.pretty(WorktreeManager.worktreePath(project: worktreeProject, task: "<任务>", tool: tool)))",
          detail: "分支 \(WorktreeManager.branchName(task: "<任务>", tool: tool))"
        )
      } else if let err = planError {
        workplaceHint(icon: "exclamationmark.triangle.fill", text: err, detail: nil, tint: .orange)
      } else if let plan = currentPlan {
        switch plan.action {
        case .createBranch:
          workplaceHint(icon: "plus.square.on.square", text: "将新建副本，从 \(plan.baseBranch) 切出新分支 \(plan.branch)", detail: Paths.pretty(plan.path))
        case .attachBranch:
          workplaceHint(icon: "plus.square.on.square", text: "将新建副本，接上已有分支 \(plan.branch)", detail: Paths.pretty(plan.path))
        case .reuse, .reuseOtherPath:
          workplaceHint(icon: "arrow.uturn.forward", text: "副本已存在，直接复用（分支 \(plan.branch)）", detail: Paths.pretty(plan.path), tint: .green)
        }
      } else {
        workplaceHint(icon: "hourglass", text: "正在核对…", detail: nil)
      }
    }
  }

  /// 读目标目录的仓库信息与副本列表（后台跑 git，不卡界面）
  private func loadRepo() async {
    let target = Paths.expand(path.trimmingCharacters(in: .whitespacesAndNewlines))
    guard !target.isEmpty else {
      repo = nil
      worktrees = []
      return
    }
    repoLoading = true
    let loaded = await Task.detached(priority: .userInitiated) { () -> (RepoLocation?, [WorktreeInfo]) in
      guard let loc = WorktreeManager.resolveMainRepo(for: target) else { return (nil, []) }
      let list = (try? WorktreeManager.listWorktrees(repoPath: loc.mainRoot)) ?? []
      return (loc, list)
    }.value
    repoLoading = false
    // 期间切了目录就丢弃这次结果
    guard Paths.expand(path.trimmingCharacters(in: .whitespacesAndNewlines)) == target else { return }
    repo = loaded.0
    worktrees = loaded.1
    guard let loc = loaded.0 else { return }
    if loc.isLinkedWorktree {
      // 直接选了某个副本文件夹：默认就在这个副本里干活
      selectedWorktreePath = worktrees.first { WorktreeManager.normalize($0.path) == WorktreeManager.normalize(loc.worktreeRoot) }?.path
        ?? loc.worktreeRoot
      workplace = .existing
      workplaceTouched = true
      if project.isEmpty || project == URL(fileURLWithPath: loc.worktreeRoot).lastPathComponent {
        project = ConfigStore.shared.config.workspaces.first {
          WorktreeManager.normalize($0.fullPath) == WorktreeManager.normalize(loc.mainRoot)
        }?.name ?? loc.project
      }
    } else {
      if !linkedWorktrees.contains(where: { $0.path == selectedWorktreePath }) {
        selectedWorktreePath = linkedWorktrees.first?.path ?? ""
      }
      if !workplaceTouched { workplace = defaultWorkplace }
    }
  }

  /// 「新副本」预览：只算不建
  private func refreshPlan() async {
    guard let repo, workplace == .new, !cleanNewTask.isEmpty else {
      newPlan = nil
      planError = nil
      return
    }
    let mainRoot = repo.mainRoot
    let proj = worktreeProject
    let task = cleanNewTask
    let toolName = tool
    let result = await Task.detached(priority: .userInitiated) {
      Result { try WorktreeManager.planWorktree(repoPath: mainRoot, project: proj, task: task, tool: toolName) }
    }.value
    guard task == cleanNewTask, toolName == tool else { return }
    switch result {
    case .success(let plan):
      newPlan = plan
      planError = nil
    case .failure(let error):
      newPlan = nil
      planError = error.localizedDescription
    }
  }

  // MARK: - 可选开场一句话（支持拖文件）

  private var promptSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      TextField(openingHint, text: $taskPrompt, axis: .vertical)
        .textFieldStyle(.plain)
        .font(.callout)
        .lineLimit(1...3)
        .onSubmit {
          if canLaunch { launch() }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.surface))
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(dropTargeted ? Color.accentColor : DS.border, lineWidth: dropTargeted ? 1.5 : 1)
        )
        .dropDestination(for: URL.self) { urls, _ in
          let incoming = urls.filter(\.isFileURL).map(\.path)
          guard !incoming.isEmpty else { return false }
          for f in incoming where !attachedFiles.contains(f) { attachedFiles.append(f) }
          return true
        } isTargeted: { dropTargeted = $0 }

      if !attachedFiles.isEmpty {
        FlowLayout(spacing: 5) {
          ForEach(attachedFiles, id: \.self) { f in
            HStack(spacing: 4) {
              Image(systemName: "paperclip").font(.system(size: 9.5))
              Text(URL(fileURLWithPath: f).lastPathComponent).font(.caption2).lineLimit(1)
              Button { attachedFiles.removeAll { $0 == f } } label: {
                Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold))
              }
              .buttonStyle(.plain)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(DS.subtleFill))
          }
        }
      }
    }
  }

  // MARK: - 折叠更多选项

  private var moreOptionsSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      Rectangle().fill(DS.divider).frame(height: 1)

      if !ruleStore.docs.isEmpty {
        VStack(alignment: .leading, spacing: 5) {
          Text("微调附带守则").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
          FlowLayout(spacing: 5) {
            ForEach(ruleStore.docs) { doc in
              let on = effectiveDocs.contains(where: { $0.id == doc.id })
              Button {
                if !rulesTouched {
                  customRuleIds = Set(effectiveDocs.map(\.id))
                  rulesTouched = true
                }
                if on { customRuleIds.remove(doc.id) } else { customRuleIds.insert(doc.id) }
              } label: {
                HStack(spacing: 3.5) {
                  Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 10))
                    .foregroundStyle(on ? Color.green : .secondary)
                  Text(doc.title).font(.caption2)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(on ? Color.green.opacity(0.1) : DS.surface))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(on ? Color.green.opacity(0.45) : DS.border, lineWidth: 0.75))
              }
              .buttonStyle(.plain)
            }
          }
        }
      }

      if configStore.config.multiAgentCollab {
        let dynamicRoles = presetStore.selectableRoles(forProject: currentProjectName)
        HStack(spacing: 10) {
          VStack(alignment: .leading, spacing: 3) {
            Text("成员角色").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Picker("", selection: $role) {
              Text("无角色（普通）").tag(AgentRole.none)
              if !dynamicRoles.isEmpty {
                Divider()
                ForEach(dynamicRoles) { item in
                  Text(item.name).tag(CollabRole(item.id))
                }
              }
              if role != .none && !dynamicRoles.contains(where: { $0.id == role.rawValue }) {
                Text(MemberVisual.roleLabel(role) ?? role.rawValue).tag(role)
              }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 136)
          }
          VStack(alignment: .leading, spacing: 3) {
            Text("开发端口").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            TextField("可选，如 4178", text: $portText)
              .textFieldStyle(.roundedBorder)
              .controlSize(.small)
          }
          VStack(alignment: .leading, spacing: 3) {
            Text("显示名").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            TextField("留空自动", text: $label)
              .textFieldStyle(.roundedBorder)
              .controlSize(.small)
          }
        }
      }

      if tool == "codex" {
        Toggle("Codex 启用 YOLO mode（不弹批准框）", isOn: $codexYolo)
          .font(.caption)
      }

      Toggle("登记到成员名单（固定显示名与工作区归属）", isOn: Binding(
        get: { register },
        set: { newValue in
          register = newValue
          registerTouched = true
        }
      ))
        .font(.caption)

      VStack(alignment: .leading, spacing: 4) {
        Text("启动命令预览").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
        Text(previewCommand)
          .font(.system(size: 10.5, design: .monospaced))
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
          .padding(8)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(DS.subtleFill))
      }
    }
  }

  // MARK: - 底部动作栏

  private var footerBar: some View {
    HStack(spacing: 8) {
      Button {
        showMore.toggle()
      } label: {
        HStack(spacing: 3) {
          Image(systemName: showMore ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold))
          Text("更多选项")
            .font(.caption)
        }
        .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .disabled(launching)

      Spacer()

      Button("取消") { dismiss() }
        .keyboardShortcut(.cancelAction)
        .controlSize(.small)

      if launching {
        ProgressView().controlSize(.small)
      }

      Button(repo != nil && workplace == .new && (currentPlan?.action == .createBranch || currentPlan?.action == .attachBranch) ? "建副本并打开" : "打开") { launch() }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .controlSize(.small)
        .disabled(!canLaunch)
    }
  }

  // MARK: - 辅助逻辑

  private func shortToolName(_ id: String) -> String {
    switch id {
    case "claude": "Claude"
    case "agy": "agy"
    case "codex": "Codex"
    default: id
    }
  }

  private func toolTint(_ id: String) -> Color {
    switch id {
    case "claude": .orange
    case "agy": .blue
    case "codex": .green
    default: .accentColor
    }
  }

  private func pickFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "选择文件夹"
    let exp = Paths.expand(path)
    if FileManager.default.fileExists(atPath: exp) {
      panel.directoryURL = URL(fileURLWithPath: exp)
    }
    if panel.runModal() == .OK, let u = panel.url {
      path = u.path
      project = u.lastPathComponent
      workplaceTouched = false
      restorePrefsForScope()
    }
  }

  private func scopeKey() -> String {
    "quicklaunch:\(Paths.pretty(Paths.expand(path)))"
  }

  private func setupInitialState() {
    LiveQuota.shared.reloadNow()
    presetStore.reload()
    ruleStore.reload()
    lmConfig = AccountManager.lmStudioConfig()
    openCodeInstalled = ModelRunner.openCode != nil
    path = initialPath.isEmpty ? (configStore.config.workspaces.first?.fullPath ?? Paths.home) : initialPath
    project = initialProject ?? URL(fileURLWithPath: Paths.expand(path)).lastPathComponent

    if let t = initialTool {
      tool = t
    } else {
      let remembered = AILaunchPrefs.preferredTool(scope: scopeKey(), fallback: configStore.config.defaultTool)
      tool = installedTools.contains(where: { $0.id == remembered }) ? remembered : (installedTools.first?.id ?? "claude")
    }

    restorePrefsForScope()

    if let r = initialRole {
      role = r
      if let def = presetStore.defaultPreset(for: r, tool: tool, project: currentProjectName) {
        selectedPresetId = def.id
        role = CollabRole(rawValue: def.id) ?? def.role
        codexYolo = def.codexYolo
      }
      if !workplaceTouched { workplace = defaultWorkplace }
      if !registerTouched { register = Self.defaultRegister(for: activePreset) }
    }

    // 隔离截图预览专用：允许预设展开「更多选项」或指定展示工具（平时不生效）
    if ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"] != nil {
      if let previewTool = UserDefaults.standard.string(forKey: "newSessionPreviewTool"), !previewTool.isEmpty {
        tool = previewTool
        syncAfterToolChange()
      }
      if UserDefaults.standard.bool(forKey: "newSessionPreviewShowMore") {
        showMore = true
      }
    }
  }

  private func restorePrefsForScope() {
    let sc = scopeKey()
    previousCLI = nil
    switch source {
    case .cli:
      restoreAccount(scope: sc)
    case .local:
      account = ""
      lmModel = AILaunchPrefs.preferredLMStudioModel(scope: sc)
    case .api:
      account = ""
    }

    let savedPreset = AILaunchPrefs.preferredPresetID(scope: sc)
    if let p = availablePresets.first(where: { $0.id == savedPreset }) {
      selectedPresetId = p.id
      role = CollabRole(rawValue: p.id) ?? p.role
      codexYolo = p.codexYolo
    } else {
      selectedPresetId = ""
      role = .none
      codexYolo = false
    }
    rulesTouched = false
    if !workplaceTouched { workplace = defaultWorkplace }
    if !registerTouched { register = Self.defaultRegister(for: activePreset) }
  }

  private func syncAfterToolChange() {
    restoreAccount(scope: scopeKey())

    if let p = activePreset, !p.supports(tool: tool) {
      selectedPresetId = ""
      role = .none
      if !registerTouched { register = Self.defaultRegister(for: activePreset) }
    }
    if tool == "codex", let p = activePreset {
      codexYolo = p.codexYolo
    }
  }

  private func launch() {
    guard canLaunch, let dir = effectiveDir else { return }
    launchError = nil
    guard let repo, workplace == .new else {
      openSession(in: dir)
      return
    }
    // 新副本：先在后台建好（或复用）副本，再打开会话
    launching = true
    let mainRoot = repo.mainRoot
    let proj = worktreeProject
    let task = cleanNewTask
    let toolName = tool
    Task {
      let result = await Task.detached(priority: .userInitiated) {
        Result { try WorktreeManager.ensureWorktree(repoPath: mainRoot, project: proj, task: task, tool: toolName) }
      }.value
      launching = false
      switch result {
      case .success(let plan):
        openSession(in: plan.path, task: task)
      case .failure(let error):
        launchError = error.localizedDescription
      }
    }
  }

  private func openSession(in dir: String, task: String? = nil) {
    let base = Paths.expand(path.trimmingCharacters(in: .whitespacesAndNewlines))
    let proj = project.isEmpty ? URL(fileURLWithPath: repo?.mainRoot ?? base).lastPathComponent : project
    let acc = account.isEmpty ? nil : account

    // 记住本次在该工作区的选择，下次点 + 直接回车即可
    if source == .cli {
      AILaunchPrefs.save(scope: scopeKey(), tool: tool, account: account, presetID: selectedPresetId)
    }
    let launchModel = selectedModel
    if source == .local {
      let m = effectiveLMStudioModel
      if !m.isEmpty {
        AILaunchPrefs.saveLMStudioModel(scope: scopeKey(), model: m)
      }
    }

    let effectivePreset: LaunchPreset?
    if activePreset == nil && !rulesTouched {
      effectivePreset = nil
    } else {
      var p = activePreset ?? LaunchPreset(
        id: "ad-hoc",
        name: "自定义",
        summary: "",
        enabled: true,
        role: role,
        prompt: "",
        ruleFiles: [],
        tools: [tool],
        codexYolo: codexYolo,
        isDefaultForRole: false
      )
      if rulesTouched { p.ruleFiles = effectiveDocs.map(\.id) }
      p.codexYolo = (tool == "codex") ? codexYolo : p.codexYolo
      effectivePreset = p
    }

    let port = (register && configStore.config.multiAgentCollab) ? Int(portText.trimmingCharacters(in: .whitespaces)) : nil
    let resolvedLabel = Self.resolvedRegisterLabel(
      register: register,
      customLabel: label,
      tool: tool,
      preset: activePreset
    )
    collab.launchCLI(
      tool: tool,
      role: role,
      path: dir,
      project: proj,
      task: task,
      label: resolvedLabel,
      account: acc,
      model: launchModel,
      lmContext: source == .local ? lmProbe?.contextLength(for: effectiveLMStudioModel) : nil,
      port: port,
      register: register,
      preset: effectivePreset,
      extraPrompt: finalExtraPrompt,
      useDefaultPreset: false
    )
    dismiss()
  }
}
