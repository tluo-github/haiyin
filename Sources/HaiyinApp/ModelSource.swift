import AccountCore
import AppKit
import SwiftUI

enum ModelSource: String, CaseIterable, Identifiable {
  case cli, local, api
  var id: Self { self }

  var title: String {
    switch self {
    case .cli: "CLI 账号"
    case .local: "本地模型"
    case .api: "API"
    }
  }

  var icon: String {
    switch self {
    case .cli: "terminal"
    case .local: "desktopcomputer"
    case .api: "network"
    }
  }

  /// 可选来源：OpenCode 在「设置 → 权限」里停用时，「本地模型」「API」都靠它跑，一并隐藏
  static func available(disabledTools: [String]) -> [ModelSource] {
    disabledTools.contains("opencode") ? [.cli] : allCases
  }

  static var available: [ModelSource] { available(disabledTools: ConfigStore.shared.config.disabledTools) }

  func allowsLaunch(runnerInstalled: Bool, localEnabled: Bool, hasModel: Bool) -> Bool {
    switch self {
    case .cli: true
    case .local: runnerInstalled && localEnabled && hasModel
    case .api: runnerInstalled && hasModel
    }
  }
}

struct ModelSourcePicker: View {
  @Binding var selection: ModelSource
  var localDetail = "LM Studio"
  var compact = false
  var sources: [ModelSource] = ModelSource.allCases

  var body: some View {
    HStack(spacing: compact ? 6 : 12) {
      ForEach(sources) { source in
        let selected = selection == source
        Button {
          if !selected { selection = source }
        } label: {
          HStack(spacing: compact ? 6 : 10) {
            Image(systemName: source.icon)
              .font(.system(size: compact ? 13 : 16, weight: .medium))
              .foregroundStyle(selected ? .primary : .secondary)
            VStack(alignment: .leading, spacing: 2.5) {
              Text(source.title)
                .font(.system(size: compact ? 12.5 : 13, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? .primary : .secondary)
              Text(detail(source)).font(.caption).foregroundStyle(.tertiary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)
          }
          .padding(.horizontal, compact ? 6 : 14)
          .padding(.vertical, compact ? 7 : 12)
          .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
          .background(selected ? DS.selectedFill : DS.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
          .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .strokeBorder(selected ? DS.selectedStroke : DS.border, lineWidth: selected ? 1 : 0.75)
          )
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
      }
    }
  }

  private func detail(_ source: ModelSource) -> String {
    switch source {
    case .cli: compact ? "云端账号" : "登录与额度"
    case .local: localDetail
    case .api: "OpenCode"
    }
  }
}

struct OpenCodeInstallCard: View {
  var subtitle: String
  var onInstalled: (() -> Void)? = nil

  @State private var copied = false
  @State private var installing = false
  @State private var watchTask: Task<Void, Never>?

  var body: some View {
    let plan = ToolInstaller.plan(for: .opencode)
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Label("需要安装 OpenCode", systemImage: "terminal").font(.headline)
        Spacer()
        if installing {
          HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("等待终端安装完成…").font(.caption).foregroundStyle(.secondary)
          }
        }
      }
      Text(subtitle)
        .font(.callout).foregroundStyle(.secondary)
      HStack(spacing: 8) {
        Button(installing ? "重新打开安装终端" : "一键安装 OpenCode") {
          startInstall(plan: plan)
        }
        .buttonStyle(DSButtonStyle(.primary, size: .compact))
        Text(plan.displayCommand)
          .font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
          .padding(.horizontal, 8)
          .padding(.vertical, 5)
          .background(DS.subtleFill, in: RoundedRectangle(cornerRadius: 6))
        Button(copied ? "已复制" : "复制命令") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(plan.displayCommand, forType: .string)
          copied = true
        }
        .buttonStyle(DSButtonStyle(.secondary, size: .compact))
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .surfaceCard(radius: 12)
    .onDisappear { watchTask?.cancel() }
  }

  private func startInstall(plan: ToolInstallPlan) {
    Terminal.run(plan.terminalCommand, in: Paths.home)
    installing = true
    watchTask?.cancel()
    watchTask = Task {
      for _ in 0..<90 {
        try? await Task.sleep(for: .seconds(2))
        if Task.isCancelled { return }
        let ok = await Task.detached(priority: .utility) { ToolInstaller.isInstalled(.opencode) }.value
        if ok {
          installing = false
          onInstalled?()
          return
        }
      }
      installing = false
    }
  }
}

struct APIProviderInfo: View {
  @State private var openCodePath = ModelRunner.openCode

  // 内置供应商状态（按需异步检查钥匙串，不阻塞主线程）
  @State private var configuredKeys: Set<String> = []
  @State private var envConfigured: Set<String> = []
  @State private var editingBuiltinID: String?
  @State private var builtinKeyInput = ""
  @State private var confirmDeleteID: String?
  @State private var confirmDeleteName = ""

  // 自定义 OpenAI 兼容供应商
  @State private var customProviders: [CustomAPIProvider] = []
  @State private var editingCustomKeyID: String?
  @State private var customInlineKeyInput = ""
  @State private var showCustomForm = false
  @State private var editingCustomID: String?
  @State private var customName = ""
  @State private var customBaseURL = ""
  @State private var customModelsText = ""
  @State private var customKeyInput = ""
  @State private var confirmDeleteCustom: CustomAPIProvider?

  @State private var busy = false
  @State private var hintMessage = ""
  @State private var errorMessage = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      if openCodePath == nil {
        openCodeInstallCard
      }

      if !hintMessage.isEmpty {
        Text(hintMessage).font(.caption).foregroundStyle(.secondary)
      }
      if !errorMessage.isEmpty {
        Text(errorMessage)
          .font(.callout)
          .foregroundStyle(.red)
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
      }

      builtinProvidersCard
      customProvidersCard
      openCodeAdvancedCard
    }
    .onAppear { reloadState() }
    .confirmationDialog("移除「\(confirmDeleteName)」的 API Key？", isPresented: Binding(
      get: { confirmDeleteID != nil },
      set: { if !$0 { confirmDeleteID = nil } }
    )) {
      Button("移除密钥", role: .destructive) {
        if let id = confirmDeleteID { removeBuiltinKey(id: id, name: confirmDeleteName) }
        confirmDeleteID = nil
      }
    }
    .confirmationDialog("删除自定义供应商「\(confirmDeleteCustom?.name ?? "")」？", isPresented: Binding(
      get: { confirmDeleteCustom != nil },
      set: { if !$0 { confirmDeleteCustom = nil } }
    )) {
      Button("删除", role: .destructive) {
        if let item = confirmDeleteCustom { removeCustomProvider(item) }
        confirmDeleteCustom = nil
      }
    }
  }

  private var openCodeInstallCard: some View {
    OpenCodeInstallCard(
      subtitle: "API 模型统一通过 OpenCode 运行。你可以先在下方配置 API Key，装好 OpenCode 后即可在「新建会话 → API」直接使用。",
      onInstalled: { reloadState() }
    )
  }

  private var builtinProvidersCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Label("常用 API 供应商", systemImage: "key").font(.headline)
        Spacer()
        Text("密钥仅存本机钥匙串，启动时临时注入 OpenCode")
          .font(.caption).foregroundStyle(.secondary)
      }

      VStack(spacing: 0) {
        ForEach(Array(BuiltinAPIProvider.all.enumerated()), id: \.element.id) { index, provider in
          if index > 0 { Divider() }
          builtinProviderRow(provider)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .surfaceCard(radius: 12)
  }

  private func builtinProviderRow(_ provider: BuiltinAPIProvider) -> some View {
    let hasKeychain = configuredKeys.contains(provider.id)
    let hasEnv = envConfigured.contains(provider.id)
    let isEditing = editingBuiltinID == provider.id

    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 2) {
          Text(provider.name).font(.callout.weight(.semibold))
          Text(provider.envVars.first ?? "")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 8)

        if hasKeychain {
          statusPill("已保存钥匙串", tint: .green)
        } else if hasEnv {
          statusPill("来自环境变量", tint: .blue)
        } else {
          statusPill("未配置", tint: nil)
        }

        if hasKeychain && !isEditing {
          Button("移除") {
            confirmDeleteID = provider.id
            confirmDeleteName = provider.name
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(busy)
        }

        Button(isEditing ? "收起" : (hasKeychain ? "更换 Key" : "配置 Key")) {
          if isEditing {
            editingBuiltinID = nil
            builtinKeyInput = ""
          } else {
            editingBuiltinID = provider.id
            builtinKeyInput = ""
            errorMessage = ""
          }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(busy)
      }

      if isEditing {
        HStack(spacing: 8) {
          SecureField(provider.placeholder, text: $builtinKeyInput)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .onSubmit {
              if !builtinKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !busy {
                saveBuiltinKey(provider: provider)
              }
            }
          Button("保存") {
            saveBuiltinKey(provider: provider)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .disabled(builtinKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
          Button("取消") {
            editingBuiltinID = nil
            builtinKeyInput = ""
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }
    }
    .padding(.vertical, 9)
  }

  private var customProvidersCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        Label("自定义兼容供应商（OpenAI 协议）", systemImage: "server.rack").font(.headline)
        Spacer()
        Button(showCustomForm ? "收起表单" : "添加供应商") {
          if showCustomForm {
            resetCustomForm()
          } else {
            editingCustomID = nil
            customName = ""
            customBaseURL = ""
            customModelsText = ""
            customKeyInput = ""
            showCustomForm = true
          }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      if customProviders.isEmpty && !showCustomForm {
        Text("支持中转站、阿里百炼、火山方舟、硅基流动等 OpenAI 兼容接口。添加后在「新建会话 → API」直接可选。")
          .font(.callout).foregroundStyle(.secondary)
      } else if !customProviders.isEmpty {
        VStack(spacing: 0) {
          ForEach(Array(customProviders.enumerated()), id: \.element.id) { index, item in
            if index > 0 { Divider() }
            customProviderRow(item)
          }
        }
      }

      if showCustomForm {
        customProviderForm
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .surfaceCard(radius: 12)
  }

  private func customProviderRow(_ item: CustomAPIProvider) -> some View {
    let hasKey = configuredKeys.contains(item.id)
    let isEditingKey = editingCustomKeyID == item.id

    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 6) {
            Text(item.name).font(.callout.weight(.semibold))
            Text(item.id)
              .font(.system(size: 10.5, design: .monospaced))
              .foregroundStyle(.secondary)
            statusPill(hasKey ? "已保存钥匙串" : "未配置", tint: hasKey ? .green : nil)
          }
          Text(item.baseURL)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
          Text("模型：\(item.models.joined(separator: "、"))")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        Spacer(minLength: 8)
        Button(isEditingKey ? "收起" : (hasKey ? "更换 Key" : "配置 Key")) {
          if isEditingKey {
            editingCustomKeyID = nil
            customInlineKeyInput = ""
          } else {
            editingCustomKeyID = item.id
            customInlineKeyInput = ""
            errorMessage = ""
          }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(busy)
        Button("编辑") {
          editingCustomKeyID = nil
          editingCustomID = item.id
          customName = item.name
          customBaseURL = item.baseURL
          customModelsText = item.models.joined(separator: ", ")
          customKeyInput = ""
          showCustomForm = true
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(busy)
        Button("删除") {
          confirmDeleteCustom = item
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(busy)
      }

      if isEditingKey {
        HStack(spacing: 8) {
          SecureField("sk-...", text: $customInlineKeyInput)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .onSubmit {
              if !customInlineKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !busy {
                saveCustomInlineKey(provider: item)
              }
            }
          Button("保存") {
            saveCustomInlineKey(provider: item)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .disabled(customInlineKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
          if hasKey {
            Button("移除密钥") {
              removeBuiltinKey(id: item.id, name: item.name)
              editingCustomKeyID = nil
              customInlineKeyInput = ""
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(busy)
          }
          Button("取消") {
            editingCustomKeyID = nil
            customInlineKeyInput = ""
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }
    }
    .padding(.vertical, 9)
  }

  private var customProviderForm: some View {
    VStack(alignment: .leading, spacing: 10) {
      Divider()
      Text(editingCustomID == nil ? "新增自定义供应商" : "编辑自定义供应商")
        .font(.callout.weight(.semibold))
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 4) {
          Text("名称").font(.caption).foregroundStyle(.secondary)
          TextField("例如：阿里百炼 / 我的中转站", text: $customName)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
        }
        VStack(alignment: .leading, spacing: 4) {
          Text("Base URL").font(.caption).foregroundStyle(.secondary)
          TextField("https://example.com/v1", text: $customBaseURL)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
        }
      }
      VStack(alignment: .leading, spacing: 4) {
        Text("模型 ID（多个用逗号分隔）").font(.caption).foregroundStyle(.secondary)
        TextField("例如：qwen-max, deepseek-v3", text: $customModelsText)
          .textFieldStyle(.roundedBorder)
          .controlSize(.small)
      }
      let canSaveCustom = !busy
        && !customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !customModelsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && (editingCustomID != nil || !customKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      VStack(alignment: .leading, spacing: 4) {
        Text(editingCustomID == nil ? "API Key（保存到钥匙串）" : "API Key（留空则保留原密钥）")
          .font(.caption).foregroundStyle(.secondary)
        SecureField("sk-...", text: $customKeyInput)
          .textFieldStyle(.roundedBorder)
          .controlSize(.small)
          .onSubmit {
            if canSaveCustom { saveCustomProvider() }
          }
      }
      HStack(spacing: 8) {
        Button("保存供应商") { saveCustomProvider() }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .disabled(!canSaveCustom)
        Button("取消") { resetCustomForm() }
          .buttonStyle(.bordered)
          .controlSize(.small)
      }
    }
  }

  private var openCodeAdvancedCard: some View {
    HStack(spacing: 10) {
      Image(systemName: "terminal").foregroundStyle(.secondary)
      Text("也兼容在 OpenCode 内通过 /connect 连接的其他供应商，新建会话时会自动合并显示。")
        .font(.caption).foregroundStyle(.secondary)
      Spacer()
      if let path = openCodePath {
        Button("打开 OpenCode") { Terminal.run(shq(path), in: Paths.home) }
          .buttonStyle(.bordered)
          .controlSize(.small)
      }
    }
    .padding(14)
    .surfaceCard(radius: 12)
  }

  private func statusPill(_ text: String, tint: Color?) -> some View {
    Text(text)
      .font(.caption2.weight(.medium))
      .foregroundStyle(tint ?? .secondary)
      .padding(.horizontal, 7)
      .padding(.vertical, 2)
      .background((tint ?? .secondary).opacity(0.12), in: Capsule())
  }

  private func reloadState() {
    openCodePath = ModelRunner.openCode
    let providers = AccountManager.customAPIProviders()
    customProviders = providers
    let env = ProcessInfo.processInfo.environment
    envConfigured = Set(BuiltinAPIProvider.all.filter { APIKeyStore.hasEnvKey(for: $0, env: env) }.map(\.id))

    let allIDs = BuiltinAPIProvider.all.map(\.id) + providers.map(\.id)
    Task {
      let found = await Task.detached(priority: .utility) {
        Set(allIDs.filter { APIKeyStore.hasKey(for: $0) })
      }.value
      configuredKeys = found
    }
  }

  private func saveCustomInlineKey(provider: CustomAPIProvider) {
    let raw = customInlineKeyInput
    customInlineKeyInput = ""
    busy = true
    errorMessage = ""
    hintMessage = ""
    Task {
      let result = await Task.detached {
        Result { try APIKeyStore.saveKey(raw, for: provider.id) }
      }.value
      busy = false
      switch result {
      case .success:
        configuredKeys.insert(provider.id)
        editingCustomKeyID = nil
        hintMessage = "已保存 \(provider.name) API Key 到钥匙串，在「新建会话 → API」刷新即可使用。"
      case .failure(let error):
        errorMessage = error.localizedDescription
      }
    }
  }

  private func saveBuiltinKey(provider: BuiltinAPIProvider) {
    let raw = builtinKeyInput
    builtinKeyInput = ""
    busy = true
    errorMessage = ""
    hintMessage = ""
    Task {
      let result = await Task.detached {
        Result { try APIKeyStore.saveKey(raw, for: provider.id) }
      }.value
      busy = false
      switch result {
      case .success:
        configuredKeys.insert(provider.id)
        editingBuiltinID = nil
        hintMessage = "已保存 \(provider.name) API Key 到钥匙串，在「新建会话 → API」刷新即可使用。"
      case .failure(let error):
        errorMessage = error.localizedDescription
      }
    }
  }

  private func removeBuiltinKey(id: String, name: String) {
    busy = true
    errorMessage = ""
    hintMessage = ""
    Task {
      await Task.detached { APIKeyStore.removeKey(for: id) }.value
      busy = false
      configuredKeys.remove(id)
      hintMessage = "已移除 \(name) 的钥匙串密钥。"
    }
  }

  private func saveCustomProvider() {
    let editID = editingCustomID
    let name = customName
    let baseURL = customBaseURL
    let models = CustomAPIProvider.parseModelList(customModelsText)
    let rawKey = customKeyInput
    busy = true
    errorMessage = ""
    hintMessage = ""
    Task {
      let result = await Task.detached {
        Result {
          try AccountManager.saveCustomAPIProvider(
            id: editID,
            name: name,
            baseURL: baseURL,
            models: models,
            apiKey: rawKey.isEmpty ? nil : rawKey
          )
        }
      }.value
      busy = false
      switch result {
      case .success(let saved):
        resetCustomForm()
        hintMessage = "已保存自定义供应商「\(saved.name)」，在「新建会话 → API」刷新即可使用。"
        reloadState()
      case .failure(let error):
        errorMessage = error.localizedDescription
      }
    }
  }

  private func removeCustomProvider(_ item: CustomAPIProvider) {
    busy = true
    errorMessage = ""
    hintMessage = ""
    Task {
      let result = await Task.detached {
        Result { try AccountManager.removeCustomAPIProvider(id: item.id) }
      }.value
      busy = false
      switch result {
      case .success:
        if editingCustomID == item.id { resetCustomForm() }
        hintMessage = "已删除自定义供应商「\(item.name)」。"
        reloadState()
      case .failure(let error):
        errorMessage = error.localizedDescription
      }
    }
  }

  private func resetCustomForm() {
    showCustomForm = false
    editingCustomID = nil
    customName = ""
    customBaseURL = ""
    customModelsText = ""
    customKeyInput = ""
  }
}
