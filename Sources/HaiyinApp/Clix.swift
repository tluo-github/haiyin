import AccountCore
import HaiyinCore
import Foundation

/// 内置多账号启动器（已切换至 AccountCore + haiyin，不再依赖外部安装 clix，不再解析纯文本）。
/// 干净新电脑未配置多账号/代理时保持惰性，直接启动原 AI CLI，不碰钥匙串、不联网。
enum Clix {
  typealias Profile = AccountProfileInfo

  /// 启动计划：`command` 是写入 iTerm 的启动命令；
  /// `agy` 不走命令行 `-i`（避免首条消息早于实验开关刷新导致 hooks 被剥离），
  /// 开场白通过 `deferredAgyPrompt` 交给 `AgyStartupDelivery` 读启动日志就绪后再投递。
  struct LaunchPlan: Equatable, Sendable {
    var command: String
    var deferredAgyPrompt: String?
  }

  /// 内置 haiyin 路径（优先 ~/.haiyin/bin/haiyin，其次 App Bundle 内）
  static var binary: String? {
    AccountManager.haiyinCLIBinary()
  }

  /// 本机是否已启用多账号或代理（惰性检查，单账号干净新电脑返回 false，界面零噪音）
  static var isInstalled: Bool {
    binary != nil && AccountManager.hasMultiAccountOrProxySetup()
  }

  private static func resolvedHaiyinCLIUsage(tool: String, account: String?) -> (selector: String, hasNamedAccount: Bool, needsProxy: Bool) {
    let rawAcc = account?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let selector = tool == "agy" && !rawAcc.contains("@") ? (AgyAccounts.resolveProfile(rawAcc)?.name ?? "") : rawAcc
    let hasNamedAccount = !selector.isEmpty && selector != "default"
    let needsProxy = (tool == "agy" || tool == "codex") && !AccountConfig.effectiveProxy().isEmpty
    return (selector, hasNamedAccount, needsProxy)
  }

  private static func cleanDirectory(_ directory: String?) -> String? {
    guard let raw = directory?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
    return Paths.expand(raw)
  }

  /// 构造工具启动前缀：
  /// - `opencode`：本地模型（`lmstudio:<id>`）与 API 模型（`<provider>/<model>`）统一走 `haiyin account model`（零配置注入环境与代理）；
  /// - `claude` / `codex` / `agy`：保留原有云端账号与代理入口。
  private static func toolPrefix(
    tool: String,
    account: String?,
    model: String? = nil,
    directory: String? = nil,
    lmContext: Int? = nil,
    lmStudioConfig: LMStudioConfig? = nil
  ) -> [String] {
    if tool == "opencode" {
      let launcher = shq(binary ?? Paths.home + "/.haiyin/bin/haiyin")
      if let lmID = LMStudioConfig.parseModelID(model) {
        let cfg = lmStudioConfig ?? AccountManager.lmStudioConfig()
        let ctx = (lmContext ?? 0) > 0 ? lmContext! : cfg.preferredContextLength
        return [launcher, "account", "model", "lmstudio", shq(lmID), String(ctx)]
      }
      if let mdl = model?.trimmingCharacters(in: .whitespacesAndNewlines), !mdl.isEmpty {
        return [launcher, "account", "model", "api", shq(mdl)]
      }
      let path = ModelRunner.openCode ?? "opencode"
      return [WorkerLaunch.openCodeCommand(binary: path, model: nil, prompt: "")]
    }
    let usage = resolvedHaiyinCLIUsage(tool: tool, account: account)
    if let bin = binary, usage.hasNamedAccount || usage.needsProxy {
      let prettyBin = bin.hasPrefix(Paths.home + "/") ? ("~" + bin.dropFirst(Paths.home.count)) : bin
      if usage.hasNamedAccount {
        return [prettyBin, tool, shq(usage.selector)]
      }
      if tool == "codex" {
        return [prettyBin, tool, "default"]
      }
      return [prettyBin, tool]
    }
    if tool == "codex" {
      var parts = ["codex", "-c", "check_for_update_on_startup=false"]
      if let dir = cleanDirectory(directory) {
        parts += WorkspaceTrust.codexTrustShellArgs(directory: dir)
      }
      return parts
    }
    if tool == "agy" {
      var parts = ["agy"]
      if let dir = cleanDirectory(directory) {
        parts += WorkspaceTrust.agyTrustShellArgs(directory: dir, profile: nil)
      }
      return parts
    }
    return [tool]
  }

  /// 在真正打开 iTerm 启动会话前调用（绝不用于预览）：
  /// 直连 `claude`（不经过 `haiyin`）时，复用 AccountCore 公共逻辑把当前目录写入 `.claude.json` 的信任标记。
  static func prepareWorkspaceTrustBeforeLaunch(tool: String, account: String?, directory: String) {
    guard tool == "claude", let dir = cleanDirectory(directory) else { return }
    let usage = resolvedHaiyinCLIUsage(tool: tool, account: account)
    if binary != nil && (usage.hasNamedAccount || usage.needsProxy) {
      return
    }
    _ = try? WorkspaceTrust.ensureClaudeWorkspaceTrust(directory: dir, profile: nil)
  }

  /// 为 CLI 工具（claude / agy / codex）追加 `--model` / `-m` 与 `--effort` 参数（务必位于开关参数区、位置参数之前）
  private static func appendCLIModelAndEffort(
    to parts: inout [String],
    tool: String,
    model: String?,
    effort: String?
  ) {
    let mdl = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let eff = effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    switch tool {
    case "claude":
      if !mdl.isEmpty { parts += ["--model", shq(mdl)] }
      if !eff.isEmpty { parts += ["--effort", shq(eff)] }
    case "agy":
      if !mdl.isEmpty { parts += ["--model", shq(mdl)] }
      if !eff.isEmpty, mdl.isEmpty || !CLIModelCatalog.hasEffortSuffix(mdl) {
        parts += ["--effort", shq(eff)]
      }
    case "codex":
      if !mdl.isEmpty { parts += ["-m", shq(mdl)] }
    default:
      break
    }
  }

  /// 拼装新开启动计划：支持直接传角色预设（LaunchPreset）、临时微调守则（overrideDocs）与本次任务（extraPrompt）。
  /// 自由对话（无预设、无守则、无任务）时一字不加，直接空白启动；
  /// 有守则与本次任务时：Claude 守则/预设走 --append-system-prompt、本次任务作为位置参数；
  /// Codex 合成同一条首条消息；agy 不走命令行 `-i`，把合成后的开场白放入 `deferredAgyPrompt` 延后投递。
  static func launchPlan(tool: String, account: String?, role: AgentRole? = nil,
                         preset: LaunchPreset? = nil, extraPrompt: String? = nil,
                         useDefaultRulesWhenNoPreset: Bool = true,
                         overrideDocs: [RuleDoc]? = nil,
                         overrideCodexYolo: Bool? = nil,
                         directory: String? = nil,
                         model: String? = nil,
                         effort: String? = nil,
                         lmContext: Int? = nil,
                         lmStudioConfig: LMStudioConfig? = nil) -> LaunchPlan {
    var parts = toolPrefix(tool: tool, account: account, model: model, directory: directory, lmContext: lmContext, lmStudioConfig: lmStudioConfig)
    var deferredAgyPrompt: String?

    let docs: [RuleDoc]
    if let overrideDocs {
      docs = overrideDocs
    } else if let preset {
      docs = preset.orderedRuleDocs
    } else if let role, useDefaultRulesWhenNoPreset {
      docs = RuleDoc.docs(for: role)
    } else {
      docs = []
    }

    let presetText = preset?.prompt.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let userTask = extraPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    let effectiveRole = preset?.role ?? role
    let enableCodexYolo: Bool = {
      guard tool == "codex" else { return false }
      if let overrideCodexYolo { return overrideCodexYolo }
      if let preset { return preset.codexYolo }
      return effectiveRole == .worker && useDefaultRulesWhenNoPreset
    }()

    switch tool {
    case "opencode":
      let text = [presetText, userTask].filter { !$0.isEmpty }.joined(separator: "\n\n")
      let msg = buildInitialMessage(docs: docs, customText: text)
      if !msg.isEmpty { parts.append("--prompt=" + shq(msg)) }
    case "claude":
      appendCLIModelAndEffort(to: &parts, tool: tool, model: model, effort: effort)
      if !docs.isEmpty || !presetText.isEmpty {
        parts.append("--append-system-prompt")
        if docs.isEmpty {
          parts.append(shq(presetText))
        } else {
          var shellPieces = docs.map { "cat \(shq($0.path)) 2>/dev/null" }
          if !presetText.isEmpty {
            shellPieces.append("printf '%s' \(shq(presetText))")
          }
          parts.append("\"$(\(shellPieces.joined(separator: "; printf '\\n\\n'; ")))\"")
        }
      }
      if !userTask.isEmpty {
        parts.append(shq(userTask))
      }
    case "agy":
      // 避免 --mode auto 强制开启终端沙箱并覆盖 --sandbox=false
      parts.append("--dangerously-skip-permissions")
      appendCLIModelAndEffort(to: &parts, tool: tool, model: model, effort: effort)
      let combined = [presetText, userTask].filter { !$0.isEmpty }.joined(separator: "\n\n")
      let msg = buildInitialMessage(docs: docs, customText: combined)
      if !msg.isEmpty {
        deferredAgyPrompt = msg
      }
    case "codex":
      if enableCodexYolo {
        parts.append("--dangerously-bypass-approvals-and-sandbox")
      }
      appendCLIModelAndEffort(to: &parts, tool: tool, model: model, effort: effort)
      let combined = [presetText, userTask].filter { !$0.isEmpty }.joined(separator: "\n\n")
      let msg = buildInitialMessage(docs: docs, customText: combined)
      if !msg.isEmpty {
        parts.append(shq(msg))
      }
    default:
      break
    }

    return LaunchPlan(command: parts.joined(separator: " "), deferredAgyPrompt: deferredAgyPrompt)
  }

  /// 拼装新开命令（委托给 `launchPlan`，保证预览与实际执行命令一致）
  static func launchCommand(tool: String, account: String?, role: AgentRole? = nil,
                            preset: LaunchPreset? = nil, extraPrompt: String? = nil,
                            useDefaultRulesWhenNoPreset: Bool = true,
                            overrideDocs: [RuleDoc]? = nil,
                            overrideCodexYolo: Bool? = nil,
                            directory: String? = nil,
                            model: String? = nil,
                            effort: String? = nil,
                            lmContext: Int? = nil,
                            lmStudioConfig: LMStudioConfig? = nil) -> String {
    launchPlan(
      tool: tool,
      account: account,
      role: role,
      preset: preset,
      extraPrompt: extraPrompt,
      useDefaultRulesWhenNoPreset: useDefaultRulesWhenNoPreset,
      overrideDocs: overrideDocs,
      overrideCodexYolo: overrideCodexYolo,
      directory: directory,
      model: model,
      effort: effort,
      lmContext: lmContext,
      lmStudioConfig: lmStudioConfig
    ).command
  }

  private static func buildInitialMessage(docs: [RuleDoc], customText: String) -> String {
    var segments: [String] = []
    if !docs.isEmpty {
      let list = docs.map(\.tildePath).joined(separator: " 和 ")
      if customText.isEmpty {
        segments.append("请先阅读 \(list) 并严格遵守其中的全部守则，读完回复「已读守则，待命中」。")
      } else {
        segments.append("请先阅读 \(list) 并严格遵守其中的全部守则。")
      }
    }
    if !customText.isEmpty {
      segments.append(customText)
    }
    return segments.joined(separator: "\n\n")
  }

  /// 面向「工作台 AI 快捷动作 / 项目带提示词启动」的启动计划
  static func promptLaunchPlan(tool: String, account: String?, prompt: String,
                               preset: LaunchPreset? = nil,
                               directory: String? = nil,
                               model: String? = nil,
                               effort: String? = nil,
                               lmContext: Int? = nil,
                               lmStudioConfig: LMStudioConfig? = nil) -> LaunchPlan {
    var parts = toolPrefix(tool: tool, account: account, model: model, directory: directory, lmContext: lmContext, lmStudioConfig: lmStudioConfig)
    var deferredAgyPrompt: String?

    let docs = preset?.orderedRuleDocs ?? []
    let presetText = preset?.prompt.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let userPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)

    switch tool {
    case "opencode":
      let text = [presetText, userPrompt].filter { !$0.isEmpty }.joined(separator: "\n\n")
      let msg = buildInitialMessage(docs: docs, customText: text)
      if !msg.isEmpty { parts.append("--prompt=" + shq(msg)) }
    case "claude":
      appendCLIModelAndEffort(to: &parts, tool: tool, model: model, effort: effort)
      if !docs.isEmpty || !presetText.isEmpty {
        parts.append("--append-system-prompt")
        if docs.isEmpty {
          parts.append(shq(presetText))
        } else {
          var shellPieces = docs.map { "cat \(shq($0.path)) 2>/dev/null" }
          if !presetText.isEmpty {
            shellPieces.append("printf '%s' \(shq(presetText))")
          }
          parts.append("\"$(\(shellPieces.joined(separator: "; printf '\\n\\n'; ")))\"")
        }
      }
      if !userPrompt.isEmpty {
        parts.append(shq(userPrompt))
      }
    case "agy":
      // 避免 --mode auto 强制开启终端沙箱并覆盖 --sandbox=false
      parts.append("--dangerously-skip-permissions")
      appendCLIModelAndEffort(to: &parts, tool: tool, model: model, effort: effort)
      let combinedCustom = [presetText, userPrompt].filter { !$0.isEmpty }.joined(separator: "\n\n")
      let msg = buildInitialMessage(docs: docs, customText: combinedCustom)
      if !msg.isEmpty {
        deferredAgyPrompt = msg
      }
    case "codex":
      if preset?.codexYolo == true {
        parts.append("--dangerously-bypass-approvals-and-sandbox")
      }
      appendCLIModelAndEffort(to: &parts, tool: tool, model: model, effort: effort)
      let combinedCustom = [presetText, userPrompt].filter { !$0.isEmpty }.joined(separator: "\n\n")
      let msg = buildInitialMessage(docs: docs, customText: combinedCustom)
      if !msg.isEmpty {
        parts.append(shq(msg))
      }
    default:
      break
    }

    return LaunchPlan(command: parts.joined(separator: " "), deferredAgyPrompt: deferredAgyPrompt)
  }

  /// 面向「工作台 AI 快捷动作 / 项目带提示词启动」的命令拼装（委托给 `promptLaunchPlan`）
  static func promptLaunchCommand(tool: String, account: String?, prompt: String,
                                  preset: LaunchPreset? = nil,
                                  directory: String? = nil,
                                  model: String? = nil,
                                  effort: String? = nil,
                                  lmContext: Int? = nil,
                                  lmStudioConfig: LMStudioConfig? = nil) -> String {
    promptLaunchPlan(
      tool: tool,
      account: account,
      prompt: prompt,
      preset: preset,
      directory: directory,
      model: model,
      effort: effort,
      lmContext: lmContext,
      lmStudioConfig: lmStudioConfig
    ).command
  }

  /// 拼装恢复会话命令：有 account 时自动通过内置 haiyin 切号恢复，避免串号
  static func resumeCommand(tool: String, sessionId: String, account: String?, directory: String? = nil) -> String {
    let base: String = {
      switch tool {
      case "agy": "--dangerously-skip-permissions -r \(sessionId)"
      case "codex": "resume \(sessionId)"
      default: "-r \(sessionId)"
      }
    }()
    let prefix = toolPrefix(tool: tool, account: account, directory: directory).joined(separator: " ")
    return "\(prefix) \(base)"
  }

  /// 直接从内置 AccountCore 结构化读取各工具账号档案（零子进程、零钥匙串弹窗）
  static func loadProfiles(usage: [AccountTool: ToolUsageReport] = AccountManager.loadCachedUsage()) -> [String: [Profile]] {
    let snap = AccountManager.listAll(checkKeychain: false)
    // 「设置 → 权限」里停用的工具不出账号（收件面板、左栏额度、选 AI 账号胶囊都读这里）
    let disabled = HaiyinPaths.disabledTools()
    return Dictionary(uniqueKeysWithValues: AccountTool.allCases.filter { !disabled.contains($0.rawValue) }.map { tool in
      let profiles = AccountManager.withCachedIdentity(snap.profiles(for: tool), usage: usage[tool], allowCachedEmail: true)
      let current = usage[tool]?.keychainProfile
      return (tool.rawValue, profiles.map { profile in
        var result = profile
        if tool == .agy && profile.name == current { result.isCurrent = true }
        return result
      })
    })
  }

  static func defaultProfile(in profiles: [Profile]) -> Profile? {
    profiles.first { $0.isDefault || $0.isCurrent }
  }
}

/// 记住工作台/项目 AI 快捷启动时上次选的工具、账号和预设，省得每次重选
enum AILaunchPrefs {
  private static let defaults = UserDefaults.standard
  private static let globalToolKey = "aiLaunch.lastTool"
  private static func toolKey(_ scope: String) -> String { "aiLaunch.tool.\(scope)" }
  private static func accountKey(_ scope: String, _ tool: String) -> String { "aiLaunch.account.\(scope).\(tool)" }
  private static func globalAccountKey(_ tool: String) -> String { "aiLaunch.lastAccount.\(tool)" }
  private static func presetKey(_ scope: String) -> String { "aiLaunch.preset.\(scope)" }
  private static func lmStudioModelKey(_ scope: String) -> String { "aiLaunch.lmStudioModel.\(scope)" }
  private static let globalLMStudioModelKey = "aiLaunch.lastLMStudioModel"
  private static func sourceKey(_ scope: String) -> String { "aiLaunch.source.\(scope)" }
  private static func apiModelKey(_ scope: String) -> String { "aiLaunch.apiModel.\(scope)" }
  private static func cliModelKey(_ scope: String, _ tool: String) -> String { "aiLaunch.cliModel.\(scope).\(tool)" }
  private static func globalCLIModelKey(_ tool: String) -> String { "aiLaunch.lastCLIModel.\(tool)" }
  private static func cliEffortKey(_ scope: String, _ tool: String) -> String { "aiLaunch.cliEffort.\(scope).\(tool)" }
  private static func globalCLIEffortKey(_ tool: String) -> String { "aiLaunch.lastCLIEffort.\(tool)" }

  static func preferredCLIModel(scope: String, tool: String) -> String {
    let key = cliModelKey(scope, tool)
    if let saved = defaults.string(forKey: key) { return saved }
    if let global = defaults.string(forKey: globalCLIModelKey(tool)) { return global }
    return ""
  }

  static func preferredCLIEffort(scope: String, tool: String) -> String {
    let key = cliEffortKey(scope, tool)
    if let saved = defaults.string(forKey: key) { return saved }
    if let global = defaults.string(forKey: globalCLIEffortKey(tool)) { return global }
    return ""
  }

  /// 按 scope 与全局记住 CLI 模型与思考强度；允许传空串清空回「默认」，不忽略空值覆盖
  static func saveCLIModel(scope: String, tool: String, model: String, effort: String) {
    let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanEffort = effort.trimmingCharacters(in: .whitespacesAndNewlines)
    defaults.set(cleanModel, forKey: cliModelKey(scope, tool))
    defaults.set(cleanModel, forKey: globalCLIModelKey(tool))
    defaults.set(cleanEffort, forKey: cliEffortKey(scope, tool))
    defaults.set(cleanEffort, forKey: globalCLIEffortKey(tool))
  }

  static func preferredSource(scope: String) -> ModelSource {
    ModelSource(rawValue: defaults.string(forKey: sourceKey(scope)) ?? "cli") ?? .cli
  }

  static func preferredAPIModel(scope: String) -> String {
    defaults.string(forKey: apiModelKey(scope)) ?? ""
  }

  /// 记住来源；API 来源顺带记住模型（本地模型走 `saveLMStudioModel`）
  static func saveSource(scope: String, source: ModelSource, apiModel: String) {
    defaults.set(source.rawValue, forKey: sourceKey(scope))
    if source == .api, !apiModel.isEmpty { defaults.set(apiModel, forKey: apiModelKey(scope)) }
  }

  /// 只记角色预设（本地模型 / API 来源时用，不把 opencode 记成偏好工具）
  static func savePresetID(scope: String, presetID: String) {
    defaults.set(presetID, forKey: presetKey(scope))
  }

  static func preferredTool(scope: String, fallback: String?) -> String {
    if let saved = defaults.string(forKey: toolKey(scope)), !saved.isEmpty { return saved }
    if let fallback, !fallback.isEmpty { return fallback }
    if let global = defaults.string(forKey: globalToolKey), !global.isEmpty { return global }
    return "agy"
  }

  static func preferredAccount(scope: String, tool: String) -> String {
    if let saved = defaults.string(forKey: accountKey(scope, tool)) { return saved }
    if let global = defaults.string(forKey: globalAccountKey(tool)) { return global }
    return ""
  }

  static func preferredPresetID(scope: String) -> String {
    defaults.string(forKey: presetKey(scope)) ?? ""
  }

  static func preferredLMStudioModel(scope: String) -> String {
    if let saved = defaults.string(forKey: lmStudioModelKey(scope)), !saved.isEmpty { return saved }
    if let global = defaults.string(forKey: globalLMStudioModelKey), !global.isEmpty { return global }
    return ""
  }

  static func saveLMStudioModel(scope: String, model: String) {
    let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    defaults.set(trimmed, forKey: lmStudioModelKey(scope))
    defaults.set(trimmed, forKey: globalLMStudioModelKey)
  }

  static func save(scope: String, tool: String, account: String, presetID: String) {
    defaults.set(tool, forKey: toolKey(scope))
    defaults.set(tool, forKey: globalToolKey)
    defaults.set(account, forKey: accountKey(scope, tool))
    defaults.set(account, forKey: globalAccountKey(tool))
    defaults.set(presetID, forKey: presetKey(scope))
  }
}
