import AccountCore
import AppKit
import HaiyinCore
import Observation
import SwiftUI

/// 开会话「选 AI」共用状态：来源（CLI 账号 / 本地模型 / API）、工具与账号、本地模型探测、API 模型列表。
/// 新建会话（`NewSessionSheet`）与技能 / 卡片开会话（`RunSheet`）共用。
@MainActor @Observable
final class AIModelChooserState {
  static let apiModelDefaultsKey = "modelSource.apiModel"

  var source: ModelSource = .cli
  var tool = "claude"
  var account = ""
  /// 离开 CLI 来源前记下的工具与账号，切回 CLI 时恢复
  var previousCLI: (tool: String, account: String)?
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

  /// CLI 来源为 nil；本地模型带 `lmstudio:` 前缀；API 直接给模型 id
  var selectedModel: String? {
    switch source {
    case .cli: nil
    case .local: LMStudioConfig.prefixedModel(effectiveLMStudioModel)
    case .api: apiModel.isEmpty ? nil : apiModel
    }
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

  /// 切换来源。`afterToolChange` 在工具改完、恢复上次 CLI 账号之前调用（与原新建会话的顺序一致）。
  func selectSource(_ next: ModelSource, afterToolChange: () -> Void = {}) {
    let next = ModelSource.available.contains(next) ? next : .cli
    guard next != source else { return }
    if source == .cli { previousCLI = (tool, account) }
    source = next
    switch next {
    case .cli:
      tool = previousCLI?.tool ?? (AIModelChooser.installedTools.first?.id ?? "claude")
      afterToolChange()
      if let previousCLI { account = previousCLI.account }
      previousCLI = nil
    case .local:
      tool = "opencode"
      account = ""
      afterToolChange()
      lmModel = AILaunchPrefs.preferredLMStudioModel(scope: scope)
      probeLMStudioModels()
    case .api:
      tool = "opencode"
      account = ""
      afterToolChange()
      if apiModels.isEmpty && openCodeInstalled { refreshAPIModels() }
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
    state.tool = id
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
      .buttonStyle(.borderedProminent)
      .controlSize(.small)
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

      // AI 工具横排大胶囊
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
}
