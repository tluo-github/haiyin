import AccountCore
import Foundation
import HaiyinCore
import SwiftUI

extension RoleColor {
  /// 双主题自适应角色色（对齐 DS 语义色盘）
  var tint: Color {
    switch self {
    case .rose: DS.roleBrain
    case .cyan: DS.roleWorker
    case .indigo: DS.roleAssistant
    case .amber: DS.roleQA
    case .emerald: DS.roleEmerald
    case .purple: DS.rolePurple
    case .slate: DS.roleSlate
    }
  }

  /// 角色颜色中文名
  var displayName: String {
    switch self {
    case .rose: "玫红"
    case .cyan: "青绿"
    case .indigo: "靛蓝"
    case .amber: "琥珀"
    case .emerald: "翠绿"
    case .purple: "紫罗兰"
    case .slate: "石板灰"
    }
  }
}

/// 统一角色模型（平滑映射 `HaiyinCore.RoleRecord`，持久化在 `~/.haiyin/haiyin.sqlite` `roles` 表）。
/// 合二为一替代旧版「协作身份 + presets.json」，同时保留现有预览、守则与启动命令辅助方法。
struct LaunchPreset: Codable, Hashable, Identifiable {
  var id: String
  var name: String
  var summary: String
  /// 所属项目；`nil` 表示全局通用
  var project: String?
  /// 语义头像色（7 色盘）
  var color: RoleColor
  /// 为 true 时作为调度大脑（置顶并接收 `role:brain` 通知）
  var isBrain: Bool
  /// 勾选的守则引用列表（如 ["BRAIN.md", "关于我.md", "专题/对账口径.md", "~/Documents/规范.md"]）
  var ruleFiles: [String]
  var prompt: String
  var tools: [String]
  var codexYolo: Bool
  var enabled: Bool
  /// 内置兜底角色（`brain` / `worker`）不可改 ID、不可删除，可编辑
  var isBuiltin: Bool
  var sortOrder: Int
  var updatedAt: String

  /// 仅用于临时 ad-hoc / 兼容测试（例如 `role: .none`）时显式覆写协作身份；正常落库角色恒为 `nil`
  private var explicitRole: AgentRole?

  /// 角色对应的协作身份（直接映射为 `CollabRole(rawValue: id)`）
  var role: AgentRole {
    get { explicitRole ?? CollabRole(id) }
    set { explicitRole = newValue }
  }

  /// 角色图标
  var roleIcon: String {
    if isBrain || role == .brain { return "brain.head.profile" }
    switch role {
    case .worker: return "hammer"
    case .qa: return "checkmark.seal.fill"
    case .none: return "person"
    default: return "person.crop.circle"
    }
  }

  /// 角色语义色
  var tint: Color { color.tint }

  /// 角色管理与启动预览支持的全部 4 个工具
  static let allTools: [(id: String, name: String, icon: String)] = [
    ("claude", "Claude Code", "brain.head.profile"),
    ("agy", "agy", "sparkles"),
    ("codex", "Codex", "chevron.left.forwardslash.chevron.right"),
    ("opencode", "OpenCode", "terminal"),
  ]

  /// 账号制 CLI 工具（Claude / agy / Codex）
  static let cliTools: [(id: String, name: String, icon: String)] = [
    ("claude", "Claude Code", "brain.head.profile"),
    ("agy", "agy", "sparkles"),
    ("codex", "Codex", "chevron.left.forwardslash.chevron.right"),
  ]

  /// 本机已安装且没在「设置 → 权限」里停用的 CLI 工具（一个都没检测到时兜底全部三项以免界面空洞，停用的仍去掉）。
  /// 全 App 选工具的统一入口（选 AI、快捷按钮、默认工具）。
  static var installedTools: [(id: String, name: String, icon: String)] {
    availableTools(
      installed: Set(AccountManager.installedTools().map(\.rawValue)),
      disabled: Set(ConfigStore.shared.config.disabledTools)
    )
  }

  static func availableTools(installed: Set<String>, disabled: Set<String>) -> [(id: String, name: String, icon: String)] {
    let filtered = cliTools.filter { installed.contains($0.id) }
    return (filtered.isEmpty ? cliTools : filtered).filter { !disabled.contains($0.id) }
  }

  enum CodingKeys: String, CodingKey {
    case id, name, summary, project, color, isBrain, ruleFiles, prompt, tools, codexYolo, enabled, isBuiltin, sortOrder, updatedAt
    case role // 仅用于兼容导入旧版 presets.json
  }

  init(record: RoleRecord) {
    self.id = record.id
    self.name = record.name
    self.summary = record.summary
    self.project = record.project
    self.color = RoleColor(rawValue: RoleColor.normalize(record.color)) ?? .defaultColor
    self.isBrain = record.isBrain
    self.ruleFiles = record.ruleFiles.map(RuleDoc.normalizeId)
    self.prompt = record.prompt
    self.tools = record.tools.isEmpty ? RoleRecord.defaultTools : record.tools
    self.codexYolo = record.codexYolo
    self.enabled = record.enabled
    self.isBuiltin = record.isBuiltin
    self.sortOrder = record.sortOrder
    self.updatedAt = record.updatedAt
    self.explicitRole = nil
  }

  init(
    id: String,
    name: String,
    summary: String = "",
    project: String? = nil,
    color: RoleColor = .defaultColor,
    isBrain: Bool = false,
    ruleFiles: [String] = [],
    prompt: String = "",
    tools: [String] = RoleRecord.defaultTools,
    codexYolo: Bool = false,
    enabled: Bool = true,
    isBuiltin: Bool = false,
    sortOrder: Int = 0,
    updatedAt: String = HaiyinTime.nowISO()
  ) {
    self.id = id
    self.name = name
    self.summary = summary
    let trimmedProj = project?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.project = (trimmedProj?.isEmpty == false) ? trimmedProj : nil
    self.color = color
    self.isBrain = isBrain
    self.ruleFiles = ruleFiles.map(RuleDoc.normalizeId)
    self.prompt = prompt
    self.tools = tools.isEmpty ? RoleRecord.defaultTools : tools
    self.codexYolo = codexYolo
    self.enabled = enabled
    self.isBuiltin = isBuiltin
    self.sortOrder = sortOrder
    self.updatedAt = updatedAt
    self.explicitRole = nil
  }

  /// 兼容旧构造器签名（用于临时 ad-hoc 角色与现有单测）
  init(
    id: String,
    name: String,
    summary: String,
    enabled: Bool,
    role: AgentRole,
    prompt: String,
    ruleFiles: [String],
    tools: [String],
    codexYolo: Bool,
    isDefaultForRole: Bool = false
  ) {
    let defaultColor: RoleColor = {
      switch role {
      case .brain: .rose
      case .worker: .cyan
      case .qa: .amber
      case .none: .slate
      default: .indigo
      }
    }()
    self.id = id
    self.name = name
    self.summary = summary
    self.project = nil
    self.color = defaultColor
    self.isBrain = (role == .brain)
    self.ruleFiles = ruleFiles.map(RuleDoc.normalizeId)
    self.prompt = prompt
    self.tools = tools.isEmpty ? RoleRecord.defaultTools : tools
    self.codexYolo = codexYolo
    self.enabled = enabled
    self.isBuiltin = RoleRecord.builtinIds.contains(RoleStore.normalizeId(id))
    self.sortOrder = 0
    self.updatedAt = HaiyinTime.nowISO()
    self.explicitRole = (CollabRole(id) == role) ? nil : role
    _ = isDefaultForRole
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
    let rawProject = try? c.decodeIfPresent(String.self, forKey: .project)
    let trimmedProj = rawProject?.trimmingCharacters(in: .whitespacesAndNewlines)
    project = (trimmedProj?.isEmpty == false) ? trimmedProj : nil
    let legacyRole = (try? c.decode(AgentRole.self, forKey: .role))
    let decodedIsBrain = (try? c.decode(Bool.self, forKey: .isBrain)) ?? (legacyRole == .brain || RoleStore.normalizeId(id) == "brain")
    isBrain = decodedIsBrain
    if let rawColor = try? c.decode(String.self, forKey: .color),
       let parsed = RoleColor(rawValue: RoleColor.normalize(rawColor)) {
      color = parsed
    } else if decodedIsBrain {
      color = .rose
    } else if legacyRole == .qa || RoleStore.normalizeId(id) == "qa" {
      color = .amber
    } else {
      color = .cyan
    }
    prompt = (try? c.decode(String.self, forKey: .prompt)) ?? ""
    ruleFiles = ((try? c.decode([String].self, forKey: .ruleFiles)) ?? []).map(RuleDoc.normalizeId)
    let decodedTools = (try? c.decode([String].self, forKey: .tools)) ?? RoleRecord.defaultTools
    tools = decodedTools.isEmpty ? RoleRecord.defaultTools : decodedTools
    codexYolo = (try? c.decode(Bool.self, forKey: .codexYolo)) ?? false
    enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
    isBuiltin = (try? c.decode(Bool.self, forKey: .isBuiltin)) ?? RoleRecord.builtinIds.contains(RoleStore.normalizeId(id))
    sortOrder = (try? c.decode(Int.self, forKey: .sortOrder)) ?? 0
    updatedAt = (try? c.decode(String.self, forKey: .updatedAt)) ?? HaiyinTime.nowISO()
    explicitRole = nil
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(summary, forKey: .summary)
    try c.encodeIfPresent(project, forKey: .project)
    try c.encode(color.rawValue, forKey: .color)
    try c.encode(isBrain, forKey: .isBrain)
    try c.encode(ruleFiles, forKey: .ruleFiles)
    try c.encode(prompt, forKey: .prompt)
    try c.encode(tools, forKey: .tools)
    try c.encode(codexYolo, forKey: .codexYolo)
    try c.encode(enabled, forKey: .enabled)
    try c.encode(isBuiltin, forKey: .isBuiltin)
    try c.encode(sortOrder, forKey: .sortOrder)
    try c.encode(updatedAt, forKey: .updatedAt)
  }

  /// 转为 `HaiyinCore.RoleRecord` 持久化记录
  var record: RoleRecord {
    RoleRecord(
      id: id,
      name: name,
      summary: summary,
      project: project,
      color: color.rawValue,
      isBrain: isBrain,
      ruleFiles: ruleFiles,
      prompt: prompt,
      tools: tools,
      codexYolo: codexYolo,
      enabled: enabled,
      isBuiltin: isBuiltin,
      sortOrder: sortOrder,
      updatedAt: updatedAt
    )
  }

  /// 按守则库顺序返回已勾选的守则文档（末尾附带外部引用文件）
  var orderedRuleDocs: [RuleDoc] {
    let knownOrder = RuleStore.shared.docs.map(\.id)
    var out: [RuleDoc] = []
    var seen = Set<String>()
    for k in knownOrder where ruleFiles.contains(k) {
      seen.insert(k)
      out.append(RuleDoc(id: k))
    }
    for raw in ruleFiles where !seen.contains(raw) {
      seen.insert(raw)
      out.append(RuleDoc(id: raw))
    }
    return out
  }

  func supports(tool: String) -> Bool {
    tools.contains(tool.lowercased())
  }

  /// 面向用户的启动提示词预览
  func renderedPreview(for tool: String) -> String {
    var sections: [String] = []
    let docs = orderedRuleDocs
    let custom = prompt.trimmingCharacters(in: .whitespacesAndNewlines)

    if tool == "claude" {
      if !docs.isEmpty {
        let names = docs.map { "【自动读取 \($0.tildePath)】" }.joined(separator: " + ")
        sections.append(names + "\n（启动时通过 --append-system-prompt 动态读取磁盘最新内容）")
      }
      if !custom.isEmpty {
        sections.append(custom)
      }
    } else {
      if !docs.isEmpty {
        let list = docs.map(\.tildePath).joined(separator: " 和 ")
        if custom.isEmpty {
          sections.append("请先阅读 \(list) 并严格遵守其中的全部守则，读完回复「已读守则，待命中」。")
        } else {
          sections.append("请先阅读 \(list) 并严格遵守其中的全部守则。")
          sections.append(custom)
        }
      } else if !custom.isEmpty {
        sections.append(custom)
      }
      if tool == "codex" && codexYolo {
        sections.append("（权限：启用 YOLO mode，不弹批准框，不 resume 旧会话）")
      }
    }

    if sections.isEmpty {
      return "（当前未设置提示词，也未勾选守则文件，将直接空白启动）"
    }
    return sections.joined(separator: "\n\n")
  }

  /// 内置兜底默认角色（与 `HaiyinCore.RoleStore.builtinDefaults()` 对齐）
  static var defaults: [LaunchPreset] {
    RoleStore.builtinDefaults().map(LaunchPreset.init(record:))
  }

  /// 通用模板库（一键新建常用办公/运维/开发角色，内容保持精简）
  struct Template: Identifiable {
    var id: String
    var suggestedId: String
    var name: String
    var summary: String
    var color: RoleColor
    var isBrain: Bool
    var prompt: String
    var ruleFiles: [String]
    var codexYolo: Bool

    var role: AgentRole { isBrain ? .brain : CollabRole(suggestedId) }
  }

  static let templates: [Template] = [
    Template(
      id: "tpl-report-check",
      suggestedId: "report-check",
      name: "报表核对",
      summary: "核对资金头寸、台账差异与统计口径，先给结论再列差异表。",
      color: .emerald,
      isBrain: false,
      prompt: "你是严谨的报表核对助手。先给总体结论与差异汇总表，再逐条指出具体行列与原因；金额核对保留原始精度，不编造缺失数据。",
      ruleFiles: [],
      codexYolo: false
    ),
    Template(
      id: "tpl-ops-duty",
      suggestedId: "ops-duty",
      name: "运维值班",
      summary: "日志排障、变更单复核与告警分析，改操作前必须确认。",
      color: .amber,
      isBrain: false,
      prompt: "你是运维值班助手。排查问题先给根因判断和最小验证命令；涉及生产变更或删除操作必须先说明影响面并等我确认。",
      ruleFiles: [],
      codexYolo: false
    ),
    Template(
      id: "tpl-writing",
      suggestedId: "writing",
      name: "公文与汇报",
      summary: "起草工作汇报、邮件与制度说明，结构清晰、结论先行。",
      color: .indigo,
      isBrain: false,
      prompt: "帮我整理和起草中文汇报或说明：结论先行、分点清晰、语言克制专业，去掉空话套话。",
      ruleFiles: [],
      codexYolo: false
    ),
    Template(
      id: "tpl-meeting",
      suggestedId: "meeting",
      name: "会议纪要",
      summary: "把原始记录整理成结论、待办事项与负责人清单。",
      color: .purple,
      isBrain: false,
      prompt: "帮我将会议记录整理为：1) 核心结论 2) 待办事项（含负责人与时间节点） 3) 待确认风险。",
      ruleFiles: [],
      codexYolo: false
    ),
    Template(
      id: "tpl-research",
      suggestedId: "research",
      name: "资料调研",
      summary: "阅读多份文档并提炼对比结论与关键引用。",
      color: .slate,
      isBrain: false,
      prompt: "帮我梳理并对比多份资料：先用表格总结核心异同，所有结论标出对应出处文件或章节。",
      ruleFiles: [],
      codexYolo: false
    ),
    Template(
      id: "tpl-brain",
      suggestedId: "brain-custom",
      name: "项目大脑",
      summary: "多 AI 协作总控角色，附带大脑守则。",
      color: .rose,
      isBrain: true,
      prompt: "",
      ruleFiles: ["BRAIN.md"],
      codexYolo: false
    ),
    Template(
      id: "tpl-dev-worker",
      suggestedId: "dev-worker",
      name: "专项工人",
      summary: "代码开发执行角色，附带工人守则。",
      color: .cyan,
      isBrain: false,
      prompt: "",
      ruleFiles: ["WORKER.md"],
      codexYolo: true
    ),
    Template(
      id: "tpl-qa",
      suggestedId: "qa",
      name: "验收员",
      summary: "独立验收角色，附带验收员守则，只验不改。",
      color: .amber,
      isBrain: false,
      prompt: "",
      ruleFiles: ["QA.md"],
      codexYolo: false
    ),
  ]
}

private struct LegacyPresetsImportFile: Decodable {
  var presets: [LaunchPreset]
}

/// 统一角色仓库：直连 `HaiyinCore.RoleStore`（读写 `~/.haiyin/haiyin.sqlite` 的 `roles` 表），
/// 不再读写 `presets.json`，绝不改动守则 `.md` 文件。
@Observable final class PresetStore {
  static let shared = PresetStore()
  static var databasePath: String { HaiyinPaths.databaseFile }

  private let customDB: HaiyinDatabase?
  private let presetsFile: String

  var presets: [LaunchPreset] = []
  var lastError: String?

  init(db: HaiyinDatabase? = nil, presetsFile: String = HaiyinPaths.presetsFile) {
    self.customDB = db
    self.presetsFile = presetsFile
    reload()
  }

  func reload() {
    let records = RoleStore.list(db: customDB, presetsFile: presetsFile)
    presets = records.map(LaunchPreset.init(record:))
  }

  func preset(id: String?) -> LaunchPreset? {
    guard let id else { return nil }
    let clean = RoleStore.normalizeId(id)
    guard !clean.isEmpty else { return nil }
    return presets.first { $0.id == clean }
  }

  /// 按项目与工具筛选角色：指定项目时返回「该项目专属角色（置前）+ 全局角色」；未指定项目时全局置前 + 其余。
  func roles(
    forProject project: String?,
    tool: String? = nil,
    includeDisabled: Bool = false
  ) -> [LaunchPreset] {
    let base = presets.filter { item in
      (includeDisabled || item.enabled) && (tool.map { item.supports(tool: $0) } ?? true)
    }
    let cleanProject = project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if cleanProject.isEmpty {
      let globals = base.filter { ($0.project ?? "").isEmpty }
      let scoped = base.filter { !($0.project ?? "").isEmpty }
      return globals + scoped
    }
    let projectRoles = base.filter {
      $0.project?.caseInsensitiveCompare(cleanProject) == .orderedSame
    }
    let globalRoles = base.filter { ($0.project ?? "").isEmpty }
    return projectRoles + globalRoles
  }

  /// 全 App 切换身份菜单用：项目专属置前 + 全局角色（未指定项目时返回全部已启用角色）
  func selectableRoles(forProject project: String? = nil) -> [LaunchPreset] {
    let list = roles(forProject: project, tool: nil, includeDisabled: false)
    return list.isEmpty ? presets : list
  }

  func enabledPresets(for tool: String) -> [LaunchPreset] {
    roles(forProject: nil, tool: tool)
  }

  func defaultPreset(for role: AgentRole, tool: String, project: String? = nil) -> LaunchPreset? {
    let candidates = roles(forProject: project, tool: tool)
    if let exact = candidates.first(where: { $0.id == role.rawValue }) {
      return exact
    }
    if role == .brain {
      return candidates.first(where: \.isBrain)
    }
    return candidates.first(where: { $0.role == role })
  }

  @discardableResult
  func upsert(_ preset: LaunchPreset) throws -> LaunchPreset {
    let saved = try RoleStore.upsert(preset.record, db: customDB, presetsFile: presetsFile)
    lastError = nil
    reload()
    return LaunchPreset(record: saved)
  }

  func update(_ preset: LaunchPreset) {
    let normalized = preset
    if normalized.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      // 编辑中允许临时清空输入框，保留本地编辑态不立刻报落库错误
      if let idx = presets.firstIndex(where: { $0.id == preset.id }) {
        presets[idx] = normalized
      }
      lastError = "角色名称不能为空"
      return
    }
    do {
      _ = try upsert(normalized)
    } catch {
      lastError = error.localizedDescription
    }
  }

  /// 安全修改非内置角色的英文 ID（先校验并写入新记录，再删除旧记录）
  @discardableResult
  func renameId(from oldId: String, to rawNewId: String, updating current: LaunchPreset) throws -> LaunchPreset {
    let cleanOld = RoleStore.normalizeId(oldId)
    let cleanNew = RoleStore.normalizeId(rawNewId)
    if cleanOld == cleanNew {
      return try upsert(current)
    }
    guard !RoleRecord.builtinIds.contains(cleanOld), !current.isBuiltin else {
      throw HaiyinError.invalidArgument("内置角色「\(cleanOld)」不可修改 ID")
    }
    guard RoleStore.isValidRoleId(cleanNew) else {
      throw HaiyinError.invalidArgument("角色 ID「\(rawNewId)」不合法：只允许小写字母、数字、下划线或连字符，且不能为 none")
    }
    if presets.contains(where: { $0.id == cleanNew }) {
      throw HaiyinError.invalidArgument("角色 ID「\(cleanNew)」已存在")
    }
    var next = current
    next.id = cleanNew
    next.isBuiltin = false
    let saved = try RoleStore.upsert(next.record, db: customDB, presetsFile: presetsFile)
    try RoleStore.delete(id: cleanOld, db: customDB, presetsFile: presetsFile)
    lastError = nil
    reload()
    return LaunchPreset(record: saved)
  }

  @discardableResult
  func addNew(
    id: String? = nil,
    name: String? = nil,
    summary: String = "",
    project: String? = nil,
    color: RoleColor? = nil,
    isBrain: Bool? = nil,
    role: AgentRole = .worker
  ) -> LaunchPreset {
    let brainFlag = isBrain ?? (role == .brain)
    let resolvedColor: RoleColor = color ?? (brainFlag ? .rose : (role == .qa ? .amber : .cyan))
    let defaultName: String
    let defaultRules: [String]
    if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      defaultName = name
      defaultRules = brainFlag ? ["BRAIN.md"] : []
    } else if brainFlag {
      defaultName = "新建大脑角色"
      defaultRules = ["BRAIN.md"]
    } else if role == .qa {
      defaultName = "新建验收员角色"
      defaultRules = ["QA.md"]
    } else {
      defaultName = "新建角色"
      defaultRules = []
    }
    let baseId = id.flatMap { sanitizeId($0) } ?? (brainFlag ? "brain-role" : (role == .qa ? "qa" : "role"))
    let finalId = uniqueId(base: baseId)
    let nextOrder = (presets.map(\.sortOrder).max() ?? -1) + 1
    let item = LaunchPreset(
      id: finalId,
      name: defaultName,
      summary: summary.isEmpty ? "新开 AI 会话时按需附带此角色的守则与开场提示词。" : summary,
      project: project,
      color: resolvedColor,
      isBrain: brainFlag,
      ruleFiles: defaultRules,
      prompt: "",
      tools: RoleRecord.defaultTools,
      codexYolo: false,
      enabled: true,
      isBuiltin: false,
      sortOrder: nextOrder
    )
    do {
      return try upsert(item)
    } catch {
      lastError = error.localizedDescription
      return item
    }
  }

  @discardableResult
  func addFromTemplate(_ tpl: LaunchPreset.Template, project: String? = nil) -> LaunchPreset {
    let finalId = uniqueId(base: tpl.suggestedId)
    let nextOrder = (presets.map(\.sortOrder).max() ?? -1) + 1
    let item = LaunchPreset(
      id: finalId,
      name: tpl.name,
      summary: tpl.summary,
      project: project,
      color: tpl.color,
      isBrain: tpl.isBrain,
      ruleFiles: tpl.ruleFiles,
      prompt: tpl.prompt,
      tools: RoleRecord.defaultTools,
      codexYolo: tpl.codexYolo,
      enabled: true,
      isBuiltin: false,
      sortOrder: nextOrder
    )
    do {
      return try upsert(item)
    } catch {
      lastError = error.localizedDescription
      return item
    }
  }

  @discardableResult
  func duplicate(_ preset: LaunchPreset) -> LaunchPreset {
    let finalId = uniqueId(base: "\(preset.id)-copy")
    let nextOrder = (presets.map(\.sortOrder).max() ?? -1) + 1
    var copy = preset
    copy.id = finalId
    copy.name = preset.name + " 副本"
    copy.isBuiltin = false
    copy.sortOrder = nextOrder
    do {
      return try upsert(copy)
    } catch {
      lastError = error.localizedDescription
      return copy
    }
  }

  func delete(_ id: String) {
    do {
      try RoleStore.delete(id: id, db: customDB, presetsFile: presetsFile)
      lastError = nil
      reload()
    } catch {
      lastError = error.localizedDescription
    }
  }

  @discardableResult
  func importJSON(from path: String) throws -> Int {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let dec = JSONDecoder()
    var incoming: [LaunchPreset] = []
    if let wrapped = try? dec.decode(LegacyPresetsImportFile.self, from: data) {
      incoming = wrapped.presets
    } else if let list = try? dec.decode([LaunchPreset].self, from: data) {
      incoming = list
    } else {
      let single = try dec.decode(LaunchPreset.self, from: data)
      incoming = [single]
    }
    var count = 0
    var nextOrder = (presets.map(\.sortOrder).max() ?? -1) + 1
    for var p in incoming {
      let base = sanitizeId(p.id) ?? "role"
      p.id = uniqueId(base: base)
      p.isBuiltin = false
      p.sortOrder = nextOrder
      if p.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        p.name = p.id
      }
      _ = try RoleStore.upsert(p.record, db: customDB, presetsFile: presetsFile)
      nextOrder += 1
      count += 1
    }
    if count > 0 {
      lastError = nil
      reload()
    }
    return count
  }

  // MARK: - ID 清洗与去重

  func uniqueId(base raw: String) -> String {
    let base = sanitizeId(raw) ?? "role"
    let existing = Set(presets.map(\.id))
    if !existing.contains(base) && RoleStore.isValidRoleId(base) {
      return base
    }
    var suffix = 2
    while existing.contains("\(base)-\(suffix)") {
      suffix += 1
    }
    return "\(base)-\(suffix)"
  }

  private func sanitizeId(_ raw: String) -> String? {
    let lower = RoleStore.normalizeId(raw)
    var scalars: [UnicodeScalar] = []
    var lastWasDash = false
    for s in lower.unicodeScalars {
      if (s.value >= 97 && s.value <= 122)
          || (s.value >= 48 && s.value <= 57)
          || s == "_" || s == "-" {
        scalars.append(s)
        lastWasDash = (s == "-")
      } else if !lastWasDash {
        scalars.append("-")
        lastWasDash = true
      }
    }
    let cleaned = String(String.UnicodeScalarView(scalars))
      .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
    guard !cleaned.isEmpty, cleaned != CollabRole.none.rawValue else { return nil }
    return cleaned
  }
}
