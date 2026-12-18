import AccountCore
import HaiyinCore
import Foundation

/// 新建 AI CLI 会话的角色预设（存放在 `~/Documents/海印/config/presets.json`）。
/// 完整保留并升级现有的双栏卡片配置体验：自由勾选任意守则 `.md`（含本地外部文件）+ 精简提示词。
struct LaunchPreset: Codable, Hashable, Identifiable {
  var id: String
  var name: String
  var summary: String
  var enabled: Bool
  var role: AgentRole
  var prompt: String
  /// 勾选的守则引用列表（如 ["BRAIN.md", "关于我.md", "专题/对账口径.md", "~/Documents/规范.md"]）
  var ruleFiles: [String]
  var tools: [String]
  var codexYolo: Bool
  var isDefaultForRole: Bool

  static let allTools: [(id: String, name: String, icon: String)] = [
    ("claude", "Claude Code", "brain.head.profile"),
    ("agy", "agy", "sparkles"),
    ("codex", "Codex", "chevron.left.forwardslash.chevron.right"),
  ]

  /// 本机已安装的 AI 工具（若一个都没检测到，兜底返回全部三项以免界面空洞）
  static var installedTools: [(id: String, name: String, icon: String)] {
    let installed = Set(AccountManager.installedTools().map(\.rawValue))
    let filtered = allTools.filter { installed.contains($0.id) }
    return filtered.isEmpty ? allTools : filtered
  }

  enum CodingKeys: String, CodingKey {
    case id, name, summary, enabled, role, prompt, ruleFiles, tools, codexYolo, isDefaultForRole
  }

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
    isDefaultForRole: Bool
  ) {
    self.id = id
    self.name = name
    self.summary = summary
    self.enabled = enabled
    self.role = role
    self.prompt = prompt
    self.ruleFiles = ruleFiles
    self.tools = tools
    self.codexYolo = codexYolo
    self.isDefaultForRole = isDefaultForRole
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
    enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
    role = (try? c.decode(AgentRole.self, forKey: .role)) ?? .worker
    prompt = (try? c.decode(String.self, forKey: .prompt)) ?? ""
    ruleFiles = ((try? c.decode([String].self, forKey: .ruleFiles)) ?? []).map(RuleDoc.normalizeId)
    tools = (try? c.decode([String].self, forKey: .tools)) ?? ["claude", "agy", "codex"]
    codexYolo = (try? c.decode(Bool.self, forKey: .codexYolo)) ?? false
    isDefaultForRole = (try? c.decode(Bool.self, forKey: .isDefaultForRole)) ?? false
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(summary, forKey: .summary)
    try c.encode(enabled, forKey: .enabled)
    try c.encode(role, forKey: .role)
    try c.encode(prompt, forKey: .prompt)
    try c.encode(ruleFiles, forKey: .ruleFiles)
    try c.encode(tools, forKey: .tools)
    try c.encode(codexYolo, forKey: .codexYolo)
    try c.encode(isDefaultForRole, forKey: .isDefaultForRole)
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
    tools.contains(tool)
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

  /// 开箱默认预设（多 AI 协作模式，一角色一守则）
  static let defaults: [LaunchPreset] = [
    LaunchPreset(
      id: "default-brain",
      name: "调度大脑",
      summary: "新开大脑会话时自动注入大脑守则，也可在此直接补充精简提示词。",
      enabled: true,
      role: .brain,
      prompt: "",
      ruleFiles: ["BRAIN.md"],
      tools: ["claude", "agy", "codex"],
      codexYolo: false,
      isDefaultForRole: true
    ),
    LaunchPreset(
      id: "default-worker",
      name: "开发工人",
      summary: "新开工人会话时自动注入工人守则；Codex 工人默认以 YOLO mode 新开。",
      enabled: true,
      role: .worker,
      prompt: "",
      ruleFiles: ["WORKER.md"],
      tools: ["claude", "agy", "codex"],
      codexYolo: true,
      isDefaultForRole: true
    ),
    LaunchPreset(
      id: "default-qa",
      name: "验收员",
      summary: "新开验收员会话时自动注入验收员守则，只验不改并出具验收单。",
      enabled: true,
      role: .qa,
      prompt: "",
      ruleFiles: ["QA.md"],
      tools: ["claude", "agy", "codex"],
      codexYolo: false,
      isDefaultForRole: true
    ),
  ]

  /// 通用模板库（一键新建常用办公/运维/开发角色，内容保持精简）
  struct Template: Identifiable {
    var id: String
    var name: String
    var summary: String
    var role: AgentRole
    var prompt: String
    var ruleFiles: [String]
    var codexYolo: Bool
  }

  static let templates: [Template] = [
    Template(
      id: "tpl-report-check",
      name: "报表核对",
      summary: "核对资金头寸、台账差异与统计口径，先给结论再列差异表。",
      role: .worker,
      prompt: "你是严谨的报表核对助手。先给总体结论与差异汇总表，再逐条指出具体行列与原因；金额核对保留原始精度，不编造缺失数据。",
      ruleFiles: [],
      codexYolo: false
    ),
    Template(
      id: "tpl-ops-duty",
      name: "运维值班",
      summary: "日志排障、变更单复核与告警分析，改操作前必须确认。",
      role: .worker,
      prompt: "你是运维值班助手。排查问题先给根因判断和最小验证命令；涉及生产变更或删除操作必须先说明影响面并等我确认。",
      ruleFiles: [],
      codexYolo: false
    ),
    Template(
      id: "tpl-writing",
      name: "公文与汇报",
      summary: "起草工作汇报、邮件与制度说明，结构清晰、结论先行。",
      role: .worker,
      prompt: "帮我整理和起草中文汇报或说明：结论先行、分点清晰、语言克制专业，去掉空话套话。",
      ruleFiles: [],
      codexYolo: false
    ),
    Template(
      id: "tpl-meeting",
      name: "会议纪要",
      summary: "把原始记录整理成结论、待办事项与负责人清单。",
      role: .worker,
      prompt: "帮我将会议记录整理为：1) 核心结论 2) 待办事项（含负责人与时间节点） 3) 待确认风险。",
      ruleFiles: [],
      codexYolo: false
    ),
    Template(
      id: "tpl-research",
      name: "资料调研",
      summary: "阅读多份文档并提炼对比结论与关键引用。",
      role: .worker,
      prompt: "帮我梳理并对比多份资料：先用表格总结核心异同，所有结论标出对应出处文件或章节。",
      ruleFiles: [],
      codexYolo: false
    ),
    Template(
      id: "tpl-brain",
      name: "调度大脑",
      summary: "多 AI 协作总控角色，附带大脑守则。",
      role: .brain,
      prompt: "",
      ruleFiles: ["BRAIN.md"],
      codexYolo: false
    ),
    Template(
      id: "tpl-dev-worker",
      name: "开发工人",
      summary: "代码开发执行角色，附带工人守则。",
      role: .worker,
      prompt: "",
      ruleFiles: ["WORKER.md"],
      codexYolo: true
    ),
    Template(
      id: "tpl-qa",
      name: "验收员",
      summary: "独立验收角色，附带验收员守则，只验不改。",
      role: .qa,
      prompt: "",
      ruleFiles: ["QA.md"],
      codexYolo: false
    ),
  ]
}

private struct PresetsFile: Codable {
  var presets: [LaunchPreset]
}

/// 预设持久化仓库：读写 `~/Documents/海印/config/presets.json`，绝不改动守则 `.md` 文件。
@Observable final class PresetStore {
  static let shared = PresetStore()
  static var filePath: String { HaiyinPaths.presetsFile }

  private let customFilePath: String?
  private var activeFilePath: String { customFilePath ?? Self.filePath }

  var presets: [LaunchPreset] = []

  init(filePath: String? = nil) {
    self.customFilePath = filePath
    reload()
  }

  func reload() {
    let fm = FileManager.default
    if let data = fm.contents(atPath: activeFilePath),
       let decoded = try? JSONDecoder().decode(PresetsFile.self, from: data),
       !decoded.presets.isEmpty {
      presets = decoded.presets
    } else {
      presets = LaunchPreset.defaults
    }
  }

  func save() {
    let url = URL(fileURLWithPath: activeFilePath)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? enc.encode(PresetsFile(presets: presets)) else { return }
    try? data.write(to: url, options: .atomic)
  }

  func preset(id: String?) -> LaunchPreset? {
    guard let id else { return nil }
    return presets.first { $0.id == id }
  }

  func enabledPresets(for tool: String) -> [LaunchPreset] {
    presets.filter { $0.enabled && $0.supports(tool: tool) }
  }

  func defaultPreset(for role: AgentRole, tool: String) -> LaunchPreset? {
    let candidates = presets.filter { $0.enabled && $0.role == role && $0.supports(tool: tool) }
    return candidates.first(where: \.isDefaultForRole) ?? candidates.first
  }

  @discardableResult
  func addNew(role: AgentRole = .worker) -> LaunchPreset {
    let defaultName: String
    let defaultRules: [String]
    switch role {
    case .brain:
      defaultName = "新建大脑预设"
      defaultRules = ["BRAIN.md"]
    case .qa:
      defaultName = "新建验收员预设"
      defaultRules = ["QA.md"]
    case .worker, .none:
      defaultName = "新建角色预设"
      defaultRules = []
    default:
      defaultName = "新建\(RoleStore.displayLabel(for: role))预设"
      defaultRules = RoleStore.get(id: role.rawValue)?.ruleFiles ?? []
    }
    let item = LaunchPreset(
      id: UUID().uuidString.lowercased(),
      name: defaultName,
      summary: "新开 AI CLI 会话时按需附带此段精简提示词与守则。",
      enabled: true,
      role: role,
      prompt: "",
      ruleFiles: defaultRules,
      tools: ["claude", "agy", "codex"],
      codexYolo: false,
      isDefaultForRole: false
    )
    presets.append(item)
    save()
    return item
  }

  @discardableResult
  func addFromTemplate(_ tpl: LaunchPreset.Template) -> LaunchPreset {
    let item = LaunchPreset(
      id: UUID().uuidString.lowercased(),
      name: tpl.name,
      summary: tpl.summary,
      enabled: true,
      role: tpl.role,
      prompt: tpl.prompt,
      ruleFiles: tpl.ruleFiles,
      tools: ["claude", "agy", "codex"],
      codexYolo: tpl.codexYolo,
      isDefaultForRole: false
    )
    presets.append(item)
    save()
    return item
  }

  @discardableResult
  func duplicate(_ preset: LaunchPreset) -> LaunchPreset {
    var copy = preset
    copy.id = UUID().uuidString.lowercased()
    copy.name = preset.name + " 副本"
    copy.isDefaultForRole = false
    if let idx = presets.firstIndex(where: { $0.id == preset.id }) {
      presets.insert(copy, at: idx + 1)
    } else {
      presets.append(copy)
    }
    save()
    return copy
  }

  func setDefaultForRole(_ id: String) {
    guard let target = presets.first(where: { $0.id == id }) else { return }
    for i in presets.indices where presets[i].role == target.role {
      presets[i].isDefaultForRole = (presets[i].id == id)
    }
    save()
  }

  func delete(_ id: String) {
    presets.removeAll { $0.id == id }
    save()
  }

  func update(_ preset: LaunchPreset) {
    guard let idx = presets.firstIndex(where: { $0.id == preset.id }) else { return }
    presets[idx] = preset
    save()
  }

  @discardableResult
  func importJSON(from path: String) throws -> Int {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let dec = JSONDecoder()
    var incoming: [LaunchPreset] = []
    if let wrapped = try? dec.decode(PresetsFile.self, from: data) {
      incoming = wrapped.presets
    } else if let list = try? dec.decode([LaunchPreset].self, from: data) {
      incoming = list
    } else {
      let single = try dec.decode(LaunchPreset.self, from: data)
      incoming = [single]
    }
    for var p in incoming {
      if presets.contains(where: { $0.id == p.id }) {
        p.id = UUID().uuidString.lowercased()
        p.isDefaultForRole = false
      }
      presets.append(p)
    }
    if !incoming.isEmpty { save() }
    return incoming.count
  }
}
