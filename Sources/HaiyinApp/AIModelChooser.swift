import AccountCore
import AppKit
import HaiyinCore
import Observation
import SwiftUI

/// 隔离预览专用内存覆盖：用于展示 CLI 模型胶囊选中态与 Popover 展开态，绝不写入 UserDefaults
@MainActor @Observable
final class PreviewModelChooserOverride {
  static let shared = PreviewModelChooserOverride()
  var tool: String? = nil
  var model: String? = nil
  var effort: String? = nil
  /// 仅隔离预览指定目标弹出 popover（如 "chat" / "sheet"），避免主画布与弹窗同时弹出
  var popoverTarget: String? = nil
}

/// 开会话「选 AI」共用状态：来源（CLI 账号 / 本地模型 / API）、工具与账号、CLI 模型与思考强度、本地模型探测、API 模型列表。
/// 直聊页底栏（`NewChatCanvasView`）、新建会话（`NewSessionSheet`）与技能 / 卡片开会话（`RunSheet`）共用。
@MainActor @Observable
final class AIModelChooserState {
  static let apiModelDefaultsKey = "modelSource.apiModel"

  var source: ModelSource = .cli
  var tool = "claude"
  var account = ""
  /// 当前 CLI 工具选定的模型 ID（空串表示跟随 CLI 默认模型）
  var cliModel = ""
  /// 当前 CLI 工具选定的思考强度（空串表示默认）
  var cliEffort = ""
  /// 当前 CLI 工具可选模型分组（冷启动立即可用，agy 优先本地缓存）
  var cliModelGroups: [CLIModelGroup] = CLIModelCatalog.groups(for: "claude")
  var refreshingCLIModels = false
  var cliModelError: String?
  /// 离开 CLI 来源前记下的工具、账号、模型与思考强度，切回 CLI 时恢复
  var previousCLI: (tool: String, account: String, model: String, effort: String)?
  var openCodeInstalled = ModelRunner.openCode != nil
  var apiModels: [String] = []
  /// 全局记住上次的 API 模型（与原 `@AppStorage("modelSource.apiModel")` 同一个键）
  var apiModel = UserDefaults.standard.string(forKey: AIModelChooserState.apiModelDefaultsKey) ?? "" {
    didSet { UserDefaults.standard.set(apiModel, forKey: Self.apiModelDefaultsKey) }
  }
  var loadingModels = false
  var modelError: String?
  var lmConfig = AccountManager.lmStudioConfig()
  var lmProbe: LMStudioProbeResult?
  var lmModel = ""
  var lmProbing = false
  /// 偏好范围（`AILaunchPrefs` 的 scope），由调用方设置
  var scope = ""

  var lmModels: [String] { lmProbe?.models ?? [] }

  var effectiveLMStudioModel: String {
    let trimmed = lmModel.trimmingCharacters(in: .whitespacesAndNewlines)
    for id in [trimmed, lmConfig.defaultModel] where LMStudioClient.isChatModelID(id) {
      if lmProbe?.reachable != true || lmModels.contains(id) { return id }
    }
    return lmModels.first ?? ""
  }

  /// 当前 CLI 工具是否支持模型 + 思考强度选择器（agy / claude）
  var supportsCLIModelPicker: Bool {
    source == .cli && !cliModelGroups.isEmpty
  }

  /// CLI 来源返回非空 cliModel（空串为 nil）；本地模型带 `lmstudio:` 前缀；API 直接给模型 id
  var selectedModel: String? {
    switch source {
    case .cli:
      let trimmed = cliModel.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    case .local:
      return LMStudioConfig.prefixedModel(effectiveLMStudioModel)
    case .api:
      return apiModel.isEmpty ? nil : apiModel
    }
  }

  /// 仅 CLI 来源且选了思考强度时返回非空值
  var selectedEffort: String? {
    guard source == .cli else { return nil }
    let trimmed = cliEffort.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  var cliModelDisplayParts: (title: String, effortLabel: String?) {
    CLIModelCatalog.displayParts(tool: tool, modelID: cliModel, effort: cliEffort, groups: cliModelGroups)
  }

  var cliModelDisplayLabel: String {
    CLIModelCatalog.displayLabel(tool: tool, modelID: cliModel, effort: cliEffort, groups: cliModelGroups)
  }

  var lmContext: Int? {
    source == .local ? lmProbe?.contextLength(for: effectiveLMStudioModel) : nil
  }

  /// 只有本地模型来源才需要把 LM Studio 配置交给启动命令
  var launchLMStudioConfig: LMStudioConfig? { source == .local ? lmConfig : nil }

  var hasModel: Bool {
    switch source {
    case .cli: true
    case .local: !lmProbing && lmProbe?.reachable == true && !effectiveLMStudioModel.isEmpty
    case .api: !loadingModels && apiModels.contains(apiModel)
    }
  }

  var canLaunch: Bool {
    // 停用的工具不能从这里启动（三家 CLI 都停用时 CLI 来源无可选工具）
    if source == .cli && !AIModelChooser.installedTools.contains(where: { $0.id == tool }) { return false }
    if source != .cli && !ModelSource.available.contains(source) { return false }
    return source.allowsLaunch(runnerInstalled: openCodeInstalled, localEnabled: lmConfig.enabled, hasModel: hasModel)
  }

  /// 切换来源。`afterToolChange` 在工具改完、恢复上次 CLI 账号与模型之前调用（与原新建会话的顺序一致）。
  func selectSource(_ next: ModelSource, afterToolChange: () -> Void = {}) {
    let next = ModelSource.available.contains(next) ? next : .cli
    guard next != source else { return }
    if source == .cli { previousCLI = (tool, account, cliModel, cliEffort) }
    source = next
    switch next {
    case .cli:
      tool = previousCLI?.tool ?? (AIModelChooser.installedTools.first?.id ?? "claude")
      cliModelGroups = CLIModelCatalog.groups(for: tool)
      cliModelError = nil
      afterToolChange()
      if let previousCLI {
        account = previousCLI.account
        cliModel = previousCLI.model
        cliEffort = previousCLI.effort
      }
      previousCLI = nil
    case .local:
      tool = "opencode"
      account = ""
      cliModel = ""
      cliEffort = ""
      cliModelGroups = []
      cliModelError = nil
      afterToolChange()
      lmModel = AILaunchPrefs.preferredLMStudioModel(scope: scope)
      probeLMStudioModels()
    case .api:
      tool = "opencode"
      account = ""
      cliModel = ""
      cliEffort = ""
      cliModelGroups = []
      cliModelError = nil
      afterToolChange()
      if apiModels.isEmpty && openCodeInstalled { refreshAPIModels() }
    }
  }

  /// 切换 CLI 工具并自动切换对应模型目录、恢复该工具上次记住的模型与思考强度
  func selectTool(_ nextTool: String) {
    tool = nextTool
    restoreCLIModel()
  }

  /// 按 `scope` 与当前工具加载模型目录并恢复记住的模型与思考强度
  func restoreCLIModel(scope overrideScope: String? = nil) {
    let sc = overrideScope ?? scope
    cliModelGroups = CLIModelCatalog.groups(for: tool)
    cliModelError = nil
    guard source == .cli, !cliModelGroups.isEmpty else {
      cliModel = ""
      cliEffort = ""
      return
    }
    cliModel = AILaunchPrefs.preferredCLIModel(scope: sc, tool: tool)
    cliEffort = AILaunchPrefs.preferredCLIEffort(scope: sc, tool: tool)
  }

  /// 选定具体模型与思考强度
  func selectCLIModel(modelID: String, effort: CLIEffortLevel?) {
    cliModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
    cliEffort = effort?.rawValue ?? ""
  }

  /// 清空回「默认（跟随 CLI）」
  func clearCLIModel() {
    cliModel = ""
    cliEffort = ""
  }

  /// 手动调本机官方 `agy models` 刷新缓存（仅在用户点刷新时调用，App 不直接发 HTTP 请求）
  func refreshCLIModels() {
    guard tool == "agy", !refreshingCLIModels else { return }
    refreshingCLIModels = true
    cliModelError = nil
    Task {
      let result = await Task.detached(priority: .userInitiated) {
        Result {
          let binary = try AgyAccounts.binary()
          let env = AgyAccounts.environment()
          return try CLIModelCatalog.refreshAgyModels(binary: binary, environment: env)
        }
      }.value
      refreshingCLIModels = false
      switch result {
      case .success(let groups):
        if tool == "agy" {
          cliModelGroups = groups
        }
        cliModelError = nil
      case .failure(let error):
        cliModelError = error.localizedDescription
      }
    }
  }

  /// 按 `scope` 恢复当前工具上次用的账号；对不上就回到当前登录账号（非 CLI 来源清空账号）
  func restoreAccount(profiles: [Clix.Profile], current: Clix.Profile?) {
    guard source == .cli else { account = ""; return }
    let saved = AILaunchPrefs.preferredAccount(scope: scope, tool: tool)
    let profile = try? Clix.Profile.find(saved, in: profiles, allowAgyShorthand: tool == "agy")
    let selected = profile ?? current
    account = selected?.isDefault == false ? (selected?.name ?? "") : ""
  }

  func restoreAccount(in collab: Collab) {
    restoreAccount(profiles: collab.clixProfiles[tool] ?? [], current: collab.defaultAccount(for: tool))
  }

  func refreshAPIModels() {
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

  func probeLMStudioModels() {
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
}

/// 开会话「选 AI」共用视图：来源切换 + CLI 工具与账号胶囊（带额度）/ 本地模型行 / API 模型行
struct AIModelChooser: View {
  @Bindable var state: AIModelChooserState
  @Environment(Collab.self) private var collab
  /// 启动中锁住来源切换与 API 区（与原新建会话一致，CLI 胶囊不锁）
  var disabled = false
  /// 「管理本地模型 / 管理 API」
  var onManage: (ModelSource) -> Void
  /// 工具变了（点工具胶囊或切来源）之后，账号已按偏好恢复
  var onToolChanged: (String) -> Void = { _ in }

  /// 走统一入口：已去掉「设置 → 权限」里停用的工具（三家都停用时为空，只剩本地模型 / API）
  static var installedTools: [(id: String, name: String, icon: String)] {
    LaunchPreset.installedTools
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

  private var accountProfiles: [Clix.Profile] {
    collab.clixProfiles[state.tool] ?? []
  }

  private var selectedAccountProfile: Clix.Profile? {
    guard state.source == .cli else { return nil }
    if state.account.isEmpty {
      return collab.defaultAccount(for: state.tool)
    }
    return accountProfiles.first { $0.name == state.account } ?? collab.defaultAccount(for: state.tool)
  }

  private func quotaDisplay(for profile: Clix.Profile?) -> AccountQuotaDisplay? {
    guard ConfigStore.shared.config.showUsageInSidebar,
          let profile,
          let accountTool = AccountTool(rawValue: state.tool) else { return nil }
    let cached = collab.cachedUsage[accountTool]?.accounts.first { $0.profile == profile.name }
    guard let info = LiveQuota.shared.info(tool: accountTool, profile: profile, fallback: cached),
          let summary = LiveQuota.remainingSummary(info, now: LiveQuota.shared.checkedAt) else { return nil }
    return AccountQuotaDisplay(text: summary.text, tooltip: summary.tooltip, level: summary.level)
  }

  private func selectSource(_ next: ModelSource) {
    state.selectSource(next) {
      state.restoreAccount(in: collab)
      onToolChanged(state.tool)
    }
  }

  private func selectTool(_ id: String) {
    state.selectTool(id)
    state.restoreAccount(in: collab)
    onToolChanged(id)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      let sources = ModelSource.available
      if sources.count > 1 {
        ModelSourcePicker(selection: Binding(get: { state.source }, set: selectSource), compact: true, sources: sources)
          .disabled(disabled)
      }
      switch state.source {
      case .cli:
        cliSection
      case .local:
        openCodeHeader(manageTitle: "管理本地模型")
        if !state.openCodeInstalled {
          installOpenCodeRow
        } else if !state.lmConfig.enabled {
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
      Button(manageTitle) { onManage(state.source) }
        .buttonStyle(.link).font(.caption).fixedSize()
    }
  }

  private var installOpenCodeRow: some View {
    HStack(spacing: 8) {
      Text("尚未安装 OpenCode。").font(.callout)
      Spacer()
      Button("一键安装 OpenCode") {
        let plan = ToolInstaller.plan(for: .opencode)
        Terminal.run(plan.terminalCommand, in: Paths.home)
      }
      .buttonStyle(DSButtonStyle(.primary, size: .compact))
    }
  }

  private var apiControls: some View {
    VStack(alignment: .leading, spacing: 8) {
      openCodeHeader(manageTitle: "管理 API")
      if !state.openCodeInstalled {
        installOpenCodeRow
      } else {
        HStack(spacing: 8) {
          Text("API 模型")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
          if !state.apiModels.isEmpty {
            Picker("模型", selection: $state.apiModel) {
              if !state.apiModels.contains(state.apiModel) { Text("选择模型").tag("") }
              ForEach(state.apiModels, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.small)
          } else {
            Text(state.loadingModels ? "正在读取 OpenCode 模型…" : (state.modelError ?? "暂无可用 API 模型"))
              .font(.caption).foregroundStyle(.secondary)
          }
          Spacer(minLength: 4)
          Button { state.refreshAPIModels() } label: {
            if state.loadingModels {
              ProgressView().controlSize(.mini)
            } else {
              Image(systemName: "arrow.clockwise").font(.caption)
            }
          }
          .buttonStyle(.borderless)
          .disabled(state.loadingModels)
          .help("刷新 OpenCode 模型列表")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))

        if !state.apiModels.isEmpty {
          Text("由海印钥匙串临时注入密钥，通过 OpenCode 运行。").font(.caption).foregroundStyle(.secondary)
        }
      }
    }.disabled(disabled)
  }

  private var cliSection: some View {
    let currentAccount = collab.defaultAccount(for: state.tool)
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

      // AI 工具横排大胶囊（统一极简中性选中态）
      HStack(spacing: 8) {
        ForEach(Self.installedTools, id: \.id) { item in
          let active = state.tool == item.id
          Button {
            selectTool(item.id)
          } label: {
            HStack(spacing: 6) {
              Image(systemName: item.icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(active ? toolTint(item.id) : .secondary)
              Text(shortToolName(item.id))
                .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? .primary : .secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(active ? DS.selectedFill : DS.surface)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(active ? DS.selectedStroke : DS.border, lineWidth: active ? 1 : 0.75)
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

      if state.supportsCLIModelPicker {
        HStack(spacing: 8) {
          Text("模型与思考强度")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
          Spacer(minLength: 6)
          CLIModelPickerButton(state: state, compact: false, disabled: disabled, previewTag: "sheet")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
      }
    }
  }

  private var lmStudioModelRow: some View {
    HStack(spacing: 8) {
      Text("本地模型")
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
      if !state.lmModels.isEmpty {
        Picker("", selection: Binding(
          get: { state.effectiveLMStudioModel },
          set: { state.lmModel = $0 }
        )) {
          ForEach(state.lmModels, id: \.self) { m in
            Text(m).tag(m)
          }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .controlSize(.small)
        if let status = state.lmProbe?.loadStatus(for: state.effectiveLMStudioModel) {
          Text(status).font(.caption).foregroundStyle(.secondary)
        }
      } else if state.lmProbe?.reachable == true {
        Text("未发现可用对话模型").font(.caption).foregroundStyle(.secondary)
      } else {
        Text(state.lmProbing ? "正在读取模型…" : "未连接，请检查本机服务").font(.caption).foregroundStyle(.secondary)
      }
      Spacer(minLength: 4)
      Button {
        state.probeLMStudioModels()
      } label: {
        if state.lmProbing {
          ProgressView().controlSize(.mini)
        } else {
          Image(systemName: "arrow.clockwise").font(.caption)
        }
      }
      .buttonStyle(.borderless)
      .disabled(state.lmProbing)
      .help("从本机 LM Studio 重新拉取模型列表")
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.subtleFill))
  }

  private func accountChip(name: String, title: String, profileName: String?, usage: AccountQuotaDisplay?) -> some View {
    let active = state.account == name
    return Button {
      state.account = name
    } label: {
      HStack(spacing: 5) {
        Image(systemName: active ? "checkmark.circle.fill" : "circle")
          .font(.system(size: 11))
          .foregroundStyle(active ? .primary : .secondary)
        Text(title)
          .font(.caption.weight(active ? .semibold : .medium))
          .foregroundStyle(active ? .primary : .secondary)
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
          .strokeBorder(active ? DS.selectedStroke : DS.border, lineWidth: active ? 1 : 0.75)
      )
      .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
    .buttonStyle(.plain)
    .help(usage?.tooltip ?? profileName.map { "内部档案：\($0)" } ?? title)
  }

  private func shortToolName(_ id: String) -> String {
    switch id {
    case "claude": "Claude"
    case "agy": "agy"
    case "codex": "Codex"
    default: id
    }
  }

  private func toolTint(_ id: String) -> Color {
    MemberVisual.toolTint(id)
  }
}

// MARK: - Antigravity 风格「模型 + Thinking effort」二级选择器

/// 直聊页底栏、NewSessionSheet、RunSheet 共用的 CLI 模型与思考强度选择器胶囊 + 自定义二级 Popover
struct CLIModelPickerButton: View {
  @Bindable var state: AIModelChooserState
  /// `true` 为直聊页底栏紧凑胶囊；`false` 为弹窗表单内的常规按钮
  var compact: Bool = false
  var disabled: Bool = false
  var arrowEdge: Edge = .bottom
  var previewTag: String? = nil

  @State private var isPresented = false
  @State private var isHovered = false
  @State private var previewOverride = PreviewModelChooserOverride.shared

  private var parts: (title: String, effortLabel: String?) {
    state.cliModelDisplayParts
  }

  private var isDefaultSelection: Bool {
    state.cliModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && state.cliEffort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var activeProvider: CLIModelProvider? {
    let mdl = state.cliModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !mdl.isEmpty else { return nil }
    return state.cliModelGroups.first { group in
      group.variants.contains { $0.modelID == mdl }
    }?.provider
  }

  private var leadingIcon: String {
    guard let provider = activeProvider else { return "sparkles" }
    return Self.providerIcon(provider)
  }

  static func providerIcon(_ provider: CLIModelProvider) -> String {
    switch provider {
    case .gemini: "sparkles"
    case .orchestrator: "point.3.connected.trianglepath.dotted"
    case .claude: "asterisk"
    }
  }

  var body: some View {
    Button {
      isPresented.toggle()
    } label: {
      HStack(spacing: 5) {
        Image(systemName: leadingIcon)
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(isDefaultSelection ? .secondary : .primary)

        Text(parts.title)
          .font(.caption.weight(isDefaultSelection ? .regular : .medium))
          .foregroundStyle(isDefaultSelection ? .secondary : .primary)
          .lineLimit(1)
          .truncationMode(.tail)

        if let eff = parts.effortLabel, !eff.isEmpty {
          Text(eff)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(DS.selectedFill))
        }

        Image(systemName: "chevron.up.chevron.down")
          .font(.system(size: 8.5, weight: .semibold))
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, compact ? 9 : 8.5)
      .padding(.vertical, compact ? 5 : 4.5)
      .background(triggerBackground)
      .overlay(triggerBorder)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(disabled)
    .onHover { isHovered = $0 }
    .help("选择模型与思考强度（Thinking effort）：\(state.cliModelDisplayLabel)")
    .popover(isPresented: $isPresented, arrowEdge: arrowEdge) {
      CLIModelPickerPopover(state: state) {
        isPresented = false
      }
    }
    .onAppear {
      if ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"] != nil,
         let tag = previewTag, previewOverride.popoverTarget == tag {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
          isPresented = true
        }
      }
    }
    .onChange(of: previewOverride.popoverTarget) { _, target in
      if ProcessInfo.processInfo.environment["HAIYIN_PREVIEW_CMD_FILE"] != nil, let tag = previewTag {
        isPresented = (target == tag)
      }
    }
  }

  @ViewBuilder
  private var triggerBackground: some View {
    if compact {
      Capsule().fill(isHovered ? DS.hoverFill : DS.subtleFill)
    } else {
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(isHovered ? DS.hoverFill : DS.surface)
    }
  }

  @ViewBuilder
  private var triggerBorder: some View {
    if compact {
      Capsule().strokeBorder(isPresented ? DS.selectedStroke : DS.border, lineWidth: isPresented ? 1 : 0.75)
    } else {
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .strokeBorder(isPresented ? DS.selectedStroke : DS.border, lineWidth: isPresented ? 1 : 0.75)
    }
  }
}

/// Antigravity 黑白极简风格双栏 Popover：左侧一级模型列表，右侧「思考强度 / Thinking effort」二级卡片
private struct CLIModelPickerPopover: View {
  @Bindable var state: AIModelChooserState
  var onDismiss: () -> Void

  @State private var expandedGroupID: String? = nil
  @State private var hoveredRowID: String? = nil
  @State private var hoveredVariantID: String? = nil

  private var isDefaultSelected: Bool {
    state.cliModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && state.cliEffort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var expandedGroup: CLIModelGroup? {
    guard let id = expandedGroupID else { return nil }
    return state.cliModelGroups.first { $0.id == id && $0.hasMultipleEfforts }
  }

  private func selectedVariant(in group: CLIModelGroup) -> CLIModelVariant? {
    group.variants.first { isVariantSelected($0, in: group) }
  }

  private func isVariantSelected(_ variant: CLIModelVariant, in group: CLIModelGroup) -> Bool {
    let curModel = state.cliModel.trimmingCharacters(in: .whitespacesAndNewlines)
    let curEffort = state.cliEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !curModel.isEmpty, variant.modelID == curModel else { return false }
    if group.hasMultipleEfforts {
      let variantEffort = variant.effort?.rawValue ?? ""
      if !curEffort.isEmpty || variant.effort == nil {
        return curEffort == variantEffort
      }
      return CLIModelCatalog.inferredEffort(from: variant.modelID) == variant.effort
    }
    return true
  }

  var body: some View {
    HStack(alignment: .top, spacing: 0) {
      leftModelList
        .frame(width: 248)

      if let group = expandedGroup {
        Rectangle()
          .fill(DS.divider)
          .frame(width: 1)

        rightEffortPanel(for: group)
          .frame(width: 164)
          .transition(.opacity)
      }
    }
    .background(DS.elevated)
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(DS.border, lineWidth: 0.75)
    )
    .animation(.easeOut(duration: 0.12), value: expandedGroupID)
    .onAppear {
      // 若当前已选中某个多档强度模型，打开即展开对应的右侧思考强度栏
      if let active = state.cliModelGroups.first(where: { $0.hasMultipleEfforts && selectedVariant(in: $0) != nil }) {
        expandedGroupID = active.id
      } else {
        expandedGroupID = nil
      }
    }
  }

  private var leftModelList: some View {
    VStack(alignment: .leading, spacing: 0) {
      // 顶部栏：模型 + 右侧刷新（仅 agy）
      HStack(spacing: 6) {
        Text("模型")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer()
        if state.tool == "agy" {
          Button {
            state.refreshCLIModels()
          } label: {
            HStack(spacing: 4) {
              if state.refreshingCLIModels {
                ProgressView()
                  .controlSize(.mini)
              } else {
                Image(systemName: "arrow.clockwise")
                  .font(.system(size: 10.5, weight: .medium))
              }
              Text(state.refreshingCLIModels ? "刷新中" : "刷新")
                .font(.caption2.weight(.medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(DS.subtleFill))
          }
          .buttonStyle(.plain)
          .disabled(state.refreshingCLIModels)
          .help("调用本机 agy models 刷新模型列表并更新本地缓存")
        }
      }
      .padding(.horizontal, 12)
      .padding(.top, 10)
      .padding(.bottom, 7)

      if let err = state.cliModelError, !err.isEmpty {
        HStack(alignment: .top, spacing: 5) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 10))
            .foregroundStyle(.orange)
            .padding(.top, 1)
          Text(err)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
      }

      Rectangle()
        .fill(DS.divider)
        .frame(height: 1)

      ScrollView(.vertical, showsIndicators: false) {
        VStack(alignment: .leading, spacing: 2) {
          // 首项：默认（跟随 CLI）
          defaultRow

          Rectangle()
            .fill(DS.divider)
            .frame(height: 1)
            .padding(.vertical, 4)
            .padding(.horizontal, 6)

          ForEach(state.cliModelGroups) { group in
            modelGroupRow(group)
          }
        }
        .padding(6)
      }
      .frame(maxHeight: 340)
    }
  }

  private var defaultRow: some View {
    let hovered = hoveredRowID == "__default__"
    return Button {
      state.clearCLIModel()
      onDismiss()
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "circle.dashed")
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
          .frame(width: 15)
        Text("默认（跟随 CLI）")
          .font(.system(size: 12.5, weight: isDefaultSelected ? .semibold : .regular))
          .foregroundStyle(.primary)
          .lineLimit(1)
        Spacer(minLength: 6)
        if isDefaultSelected {
          Image(systemName: "checkmark")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.primary)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6.5)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(isDefaultSelected ? DS.selectedFill : (hovered ? DS.hoverFill : Color.clear))
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { over in
      if over {
        hoveredRowID = "__default__"
        expandedGroupID = nil
      } else if hoveredRowID == "__default__" {
        hoveredRowID = nil
      }
    }
  }

  private func modelGroupRow(_ group: CLIModelGroup) -> some View {
    let activeVariant = selectedVariant(in: group)
    let isSelected = activeVariant != nil
    let isExpanded = expandedGroupID == group.id
    let isHovered = hoveredRowID == group.id
    let effortSubtext: String? = {
      if let v = activeVariant {
        return v.effort?.displayName ?? (group.hasMultipleEfforts ? "默认" : nil)
      }
      if group.hasMultipleEfforts {
        return group.defaultVariant?.effort?.displayName
      }
      return nil
    }()

    return Button {
      if group.hasMultipleEfforts {
        expandedGroupID = group.id
      } else if let only = group.variants.first {
        state.selectCLIModel(modelID: only.modelID, effort: only.effort)
        onDismiss()
      }
    } label: {
      HStack(spacing: 8) {
        Image(systemName: CLIModelPickerButton.providerIcon(group.provider))
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(isSelected ? .primary : .secondary)
          .frame(width: 15)

        Text(group.title)
          .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.tail)

        if let sub = effortSubtext, !sub.isEmpty {
          Text(sub)
            .font(.system(size: 10.5, weight: isSelected ? .medium : .regular))
            .foregroundStyle(isSelected ? .secondary : .tertiary)
            .lineLimit(1)
        }

        Spacer(minLength: 4)

        if isSelected {
          Image(systemName: "checkmark")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.primary)
        }
        if group.hasMultipleEfforts {
          Image(systemName: "chevron.right")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(isExpanded ? .primary : .tertiary)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6.5)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(
            isSelected ? DS.selectedFill : (isExpanded || isHovered ? DS.hoverFill : Color.clear)
          )
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { over in
      if over {
        hoveredRowID = group.id
        expandedGroupID = group.hasMultipleEfforts ? group.id : nil
      } else if hoveredRowID == group.id {
        hoveredRowID = nil
      }
    }
  }

  private func rightEffortPanel(for group: CLIModelGroup) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 2) {
        Text("思考强度")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        Text(group.title)
          .font(.caption2)
          .foregroundStyle(.tertiary)
          .lineLimit(1)
      }
      .padding(.horizontal, 12)
      .padding(.top, 10)
      .padding(.bottom, 7)

      Rectangle()
        .fill(DS.divider)
        .frame(height: 1)

      VStack(alignment: .leading, spacing: 2) {
        ForEach(group.variants) { variant in
          let selected = isVariantSelected(variant, in: group)
          let hovered = hoveredVariantID == variant.id
          Button {
            state.selectCLIModel(modelID: variant.modelID, effort: variant.effort)
            onDismiss()
          } label: {
            HStack(spacing: 8) {
              Text(variant.effort?.displayName ?? "默认")
                .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(.primary)
              Spacer(minLength: 6)
              if selected {
                Image(systemName: "checkmark")
                  .font(.system(size: 10.5, weight: .semibold))
                  .foregroundStyle(.primary)
              }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .background(
              RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(selected ? DS.selectedFill : (hovered ? DS.hoverFill : Color.clear))
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .onHover { over in
            if over {
              hoveredVariantID = variant.id
            } else if hoveredVariantID == variant.id {
              hoveredVariantID = nil
            }
          }
        }
      }
      .padding(6)

      Spacer(minLength: 0)
    }
  }
}
