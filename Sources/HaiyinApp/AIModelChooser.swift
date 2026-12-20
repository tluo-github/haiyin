import AccountCore
import AppKit
import HaiyinCore
import Observation
import SwiftUI

@MainActor @Observable
final class AIModelChooserState {
  var source: ModelSource = .cli
  var tool = "claude"
  var account = ""
  var previousCLI: (tool: String, account: String)?
  var openCodeInstalled = ModelRunner.openCode != nil
  var apiModels: [String] = []
  var apiModel = UserDefaults.standard.string(forKey: "modelSource.apiModel") ?? "" {
    didSet { UserDefaults.standard.set(apiModel, forKey: "modelSource.apiModel") }
  }
  var loadingModels = false
  var modelError: String?
  var lmConfig = AccountManager.lmStudioConfig()
  var lmProbe: LMStudioProbeResult?
  var lmModel = ""
  var lmProbing = false
  var scope = ""

  var lmModels: [String] { lmProbe?.models ?? [] }
  var effectiveLMStudioModel: String {
    let trimmed = lmModel.trimmingCharacters(in: .whitespacesAndNewlines)
    for id in [trimmed, lmConfig.defaultModel] where LMStudioClient.isChatModelID(id) {
      if lmProbe?.reachable != true || lmModels.contains(id) { return id }
    }
    return lmModels.first ?? ""
  }
  var selectedModel: String? {
    switch source {
    case .cli: nil
    case .local: LMStudioConfig.prefixedModel(effectiveLMStudioModel)
    case .api: apiModel.isEmpty ? nil : apiModel
    }
  }
  var lmContext: Int? { source == .local ? lmProbe?.contextLength(for: effectiveLMStudioModel) : nil }
  var hasModel: Bool {
    switch source {
    case .cli: true
    case .local: !lmProbing && lmProbe?.reachable == true && !effectiveLMStudioModel.isEmpty
    case .api: !loadingModels && apiModels.contains(apiModel)
    }
  }
  var canLaunch: Bool { source.allowsLaunch(runnerInstalled: openCodeInstalled, localEnabled: lmConfig.enabled, hasModel: hasModel) }

  func selectSource(_ next: ModelSource) {
    guard source != next else { return }
    if source == .cli { previousCLI = (tool, account) }
    source = next
    switch next {
    case .cli:
      tool = previousCLI?.tool ?? (LaunchPreset.installedTools.first?.id ?? "claude")
      account = previousCLI?.account ?? ""
      previousCLI = nil
    case .local:
      tool = "opencode"
      account = ""
      lmConfig = AccountManager.lmStudioConfig()
      lmModel = AILaunchPrefs.preferredLMStudioModel(scope: scope)
      probeLMStudioModels()
    case .api:
      tool = "opencode"
      account = ""
      if apiModels.isEmpty && openCodeInstalled { refreshAPIModels() }
    }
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

struct AIModelChooser: View {
  @Bindable var state: AIModelChooserState
  @Environment(Collab.self) private var collab
  var disabled = false
  var onManage: (ModelSource) -> Void
  var onToolChanged: (String) -> Void = { _ in }

  private var installedTools: [(id: String, name: String, icon: String)] {
    let list = LaunchPreset.installedTools
    return list.isEmpty ? [("claude", "Claude", "sparkles"), ("agy", "agy", "wand.and.stars"), ("codex", "Codex", "chevron.left.forwardslash.chevron.right")] : list
  }
  private var profiles: [Clix.Profile] { collab.clixProfiles[state.tool] ?? [] }
  private var currentProfile: Clix.Profile? {
    state.account.isEmpty ? collab.defaultAccount(for: state.tool) : profiles.first { $0.name == state.account }
  }
  private var mergedCurrent: Clix.Profile? {
    guard !profiles.contains(where: \.isDefault), let current = collab.defaultAccount(for: state.tool) else { return nil }
    guard let email = current.loginEmail else { return profiles.first { $0.name == current.name } }
    return profiles.first {
      $0.name == current.name && $0.loginEmail?.caseInsensitiveCompare(email) == .orderedSame
    } ?? profiles.first { $0.loginEmail?.caseInsensitiveCompare(email) == .orderedSame }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      ModelSourcePicker(selection: Binding(get: { state.source }, set: { state.selectSource($0); onToolChanged(state.tool) }), compact: true)
        .disabled(disabled)
      switch state.source {
      case .cli: cliSection
      case .local:
        openCodeHeader("管理本地模型")
        if !state.openCodeInstalled { installRow }
        else if !state.lmConfig.enabled { Text("请在「管理本地模型」中启用 LM Studio。").font(.callout) }
        else { lmStudioModelRow }
      case .api: apiControls
      }
    }
    .disabled(disabled)
  }

  private func openCodeHeader(_ title: String) -> some View {
    HStack(spacing: 8) {
      Label("执行工具：OpenCode", systemImage: "terminal").font(.caption).foregroundStyle(.secondary)
      Spacer(minLength: 0)
      Button(title) { onManage(state.source) }.buttonStyle(.link).font(.caption).fixedSize()
    }
  }

  private var installRow: some View {
    HStack(spacing: 8) {
      Text("尚未安装 OpenCode。").font(.callout)
      Spacer()
      Button("一键安装 OpenCode") {
        let plan = ToolInstaller.plan(for: .opencode)
        Terminal.run(plan.terminalCommand, in: Paths.home)
      }.buttonStyle(.borderedProminent).controlSize(.small)
    }
  }

  private var cliSection: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack {
        Text("AI 工具与账号").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        Spacer()
        if let p = currentProfile, let summary = quota(for: p) {
          Text(summary.text).font(.caption2.weight(.medium).monospacedDigit()).foregroundStyle(quotaColor(summary.level)).help(summary.tooltip)
        }
      }
      HStack(spacing: 8) {
        ForEach(installedTools, id: \.id) { item in
          let active = state.tool == item.id
          Button {
            state.tool = item.id
            state.account = AILaunchPrefs.preferredAccount(scope: state.scope, tool: item.id)
            onToolChanged(item.id)
          } label: {
            HStack(spacing: 6) {
              Image(systemName: item.icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(active ? tint(item.id) : .secondary)
              Text(shortName(item.id)).font(.callout.weight(active ? .semibold : .medium)).foregroundStyle(active ? .primary : .secondary)
            }.frame(maxWidth: .infinity).padding(.vertical, 7)
              .background(RoundedRectangle(cornerRadius: 8).fill(active ? DS.surface : DS.subtleFill))
              .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(active ? tint(item.id).opacity(0.75) : DS.border, lineWidth: active ? 1.4 : 0.75))
          }.buttonStyle(.plain)
        }
      }
      if !profiles.isEmpty {
        FlowLayout(spacing: 6) {
          if !profiles.contains(where: \.isDefault) && mergedCurrent == nil {
            let current = collab.defaultAccount(for: state.tool)
            let title = current.map { "\($0.displayName(in: profiles))（当前）" } ?? "未登录"
            accountChip(name: "", title: title, profile: current)
          }
          ForEach(profiles) { p in
            let name = p.isDefault ? "" : p.name
            let active = state.account == name
            let isMergedCurrent = mergedCurrent?.id == p.id
            let baseTitle = p.displayName(in: profiles)
            let title = isMergedCurrent ? "\(baseTitle)（当前）" : baseTitle
            Button { state.account = name } label: {
              HStack(spacing: 5) {
                Image(systemName: active ? "largecircle.fill.circle" : "circle").font(.system(size: 10.5)).foregroundStyle(active ? Color.accentColor : .secondary)
                Text(title).font(.caption.weight(active ? .semibold : .medium)).foregroundStyle(.primary)
                if let summary = quota(for: p) { Text(summary.text).font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(quotaColor(summary.level)) }
              }.padding(.horizontal, 9).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(active ? DS.selectedFill : DS.surface))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(active ? Color.accentColor.opacity(0.6) : DS.border, lineWidth: active ? 1 : 0.75))
            }.buttonStyle(.plain).help(quota(for: p)?.tooltip ?? "内部档案：\(p.name)")
          }
        }
      }
    }
  }

  private var lmStudioModelRow: some View {
    HStack(spacing: 8) {
      Text("本地模型").font(.caption.weight(.medium)).foregroundStyle(.secondary)
      if !state.lmModels.isEmpty {
        Picker("", selection: $state.lmModel) { ForEach(state.lmModels, id: \.self) { Text($0).tag($0) } }.pickerStyle(.menu).labelsHidden().controlSize(.small)
        if let status = state.lmProbe?.loadStatus(for: state.effectiveLMStudioModel) { Text(status).font(.caption).foregroundStyle(.secondary) }
      } else {
        Text(state.lmProbe?.reachable == true ? "未发现可用对话模型" : (state.lmProbing ? "正在读取模型…" : "未连接，请检查本机服务")).font(.caption).foregroundStyle(.secondary)
      }
      Spacer(minLength: 4)
      Button { state.probeLMStudioModels() } label: { if state.lmProbing { ProgressView().controlSize(.mini) } else { Image(systemName: "arrow.clockwise").font(.caption) } }
        .buttonStyle(.borderless).disabled(state.lmProbing).help("从本机 LM Studio 重新拉取模型列表")
    }.padding(.horizontal, 10).padding(.vertical, 7).background(RoundedRectangle(cornerRadius: 8).fill(DS.subtleFill))
  }

  private var apiControls: some View {
    VStack(alignment: .leading, spacing: 8) {
      openCodeHeader("管理 API")
      if !state.openCodeInstalled { installRow }
      else {
        HStack(spacing: 8) {
          Text("API 模型").font(.caption.weight(.medium)).foregroundStyle(.secondary)
          if !state.apiModels.isEmpty {
            Picker("模型", selection: $state.apiModel) { ForEach(state.apiModels, id: \.self) { Text($0).tag($0) } }.pickerStyle(.menu).labelsHidden().controlSize(.small)
          } else { Text(state.loadingModels ? "正在读取 OpenCode 模型…" : (state.modelError ?? "暂无可用 API 模型")).font(.caption).foregroundStyle(.secondary) }
          Spacer(minLength: 4)
          Button { state.refreshAPIModels() } label: { if state.loadingModels { ProgressView().controlSize(.mini) } else { Image(systemName: "arrow.clockwise").font(.caption) } }.buttonStyle(.borderless).disabled(state.loadingModels).help("刷新 OpenCode 模型列表")
        }.padding(.horizontal, 10).padding(.vertical, 7).background(RoundedRectangle(cornerRadius: 8).fill(DS.subtleFill))
        if !state.apiModels.isEmpty { Text("由海印钥匙串临时注入密钥，通过 OpenCode 运行。").font(.caption).foregroundStyle(.secondary) }
      }
    }
  }

  private func quota(for profile: Clix.Profile) -> (text: String, tooltip: String, level: QuotaLevel)? {
    guard ConfigStore.shared.config.showUsageInSidebar, let tool = AccountTool(rawValue: state.tool) else { return nil }
    let cached = collab.cachedUsage[tool]?.accounts.first { $0.profile == profile.name }
    guard let info = LiveQuota.shared.info(tool: tool, profile: profile, fallback: cached),
          let summary = LiveQuota.remainingSummary(info, now: LiveQuota.shared.checkedAt) else { return nil }
    return summary
  }
  private func shortName(_ tool: String) -> String { tool == "claude" ? "Claude" : tool == "codex" ? "Codex" : tool }
  private func tint(_ tool: String) -> Color { tool == "claude" ? .orange : tool == "codex" ? .blue : .purple }
  private func quotaColor(_ level: QuotaLevel) -> Color {
    switch level {
    case .critical: DS.quotaCritical
    case .warning: DS.quotaWarning
    case .normal: .secondary
    }
  }
  private func accountChip(name: String, title: String, profile: Clix.Profile?) -> some View {
    let active = state.account == name
    let usage = profile.flatMap { quota(for: $0) }
    return Button { state.account = name } label: {
      HStack(spacing: 5) {
        Image(systemName: active ? "largecircle.fill.circle" : "circle").font(.system(size: 10.5)).foregroundStyle(active ? Color.accentColor : .secondary)
        Text(title).font(.caption.weight(active ? .semibold : .medium)).foregroundStyle(.primary)
        if let usage { Text(usage.text).font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(quotaColor(usage.level)) }
      }.padding(.horizontal, 9).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).fill(active ? DS.selectedFill : DS.surface))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(active ? Color.accentColor.opacity(0.6) : DS.border, lineWidth: active ? 1 : 0.75))
    }.buttonStyle(.plain).help(usage?.tooltip ?? profile.map { "内部档案：\($0.name)" } ?? title)
  }
}
