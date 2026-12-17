import Foundation

/// 文件种类：文件夹是 `"folder"`，其余是小写扩展名
public func haiyinFileKind(_ path: String) -> String {
  var isDir: ObjCBool = false
  FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
  return isDir.boolValue ? "folder" : URL(fileURLWithPath: path).pathExtension.lowercased()
}

/// 卡片参数定义（普通命令行动作使用）
public struct ActionParam: Codable, Hashable, Identifiable, Sendable {
  public var key: String
  public var label: String
  public var placeholder: String?
  public var defaultValue: String?
  /// 有 flag 时：填了值渲染成 `flag '值'`，没填整段省略（用于可选参数，如 --to）
  public var flag: String?
  public var required: Bool?
  public var help: String?
  public var id: String { key }

  public enum CodingKeys: String, CodingKey, CaseIterable {
    case key, label, placeholder, defaultValue = "default", flag, required, help
  }

  public init(
    key: String,
    label: String,
    placeholder: String? = nil,
    defaultValue: String? = nil,
    flag: String? = nil,
    required: Bool? = nil,
    help: String? = nil
  ) {
    self.key = key
    self.label = label
    self.placeholder = placeholder
    self.defaultValue = defaultValue
    self.flag = flag
    self.required = required
    self.help = help
  }

  public static var knownJSONKeys: Set<String> {
    Set(CodingKeys.allCases.map(\.rawValue))
  }
}

/// 技能页卡片（`~/Documents/海印/config/cards/<分组>/<序号>-<名字>.json`）
/// - 可包装一个或多个已登记技能（`skills`），也可不填 `skills` 做纯提示词或普通命令卡片。
public struct HaiyinAction: Codable, Hashable, Identifiable, Sendable {
  /// 所属卡片分组名（来自 `config/cards/<分组名>/`，加载时填，不写进 JSON）
  public var pack: String? = nil
  /// 唯一标识（一般为 `<分组名>/<文件名去掉.json>`，加载时填，不写进 JSON）
  public var id: String = ""
  /// 来源文件路径（分组里的 `.json`，或临时技能的 `SKILL.md`；加载时填，不写进 JSON）
  public var file: String? = nil
  /// 由技能直接启动时记录的技能名（不写进 JSON）
  public var skillName: String? = nil
  /// 是否为随 App 提供的内置卡片（不写进 `config/cards/`，可隐藏不可删）
  public var isBuiltin: Bool = false

  // MARK: - JSON 字段

  public var name: String
  public var group: String?
  public var icon: String?
  public var color: String?
  public var summary: String?
  /// 可选：这张卡片正式引用的技能名列表；填了的话开会话时自动在开场白加上「请使用以下技能：…」
  public var skills: [String]?
  /// 接受的文件：小写扩展名、`"folder"`、`\"*\"`（任意）；不写表示不需要文件
  public var accept: [String]?
  /// true：可接受拖入文件，但不强制选文件（AI 动作可直接输入文字让 AI 自己找）
  public var filesOptional: Bool?
  /// true：每个文件单独一个任务（模板里用 `{file}`）；否则所有文件一个任务（`{files}`）
  public var perFile: Bool?
  public var cwd: String?
  public var command: String
  public var params: [ActionParam]?
  /// 同一队列的任务依次跑，不同队列可以同时跑；默认 `"default"`
  public var queue: String?
  /// true：在 iTerm 新标签页里跑（交互式，比如命令行工具）
  public var terminal: Bool?
  /// true：AI 对话型卡片——在弹窗里选工具/账号并输入提示词，在 iTerm 中进 cwd 启动 AI CLI
  public var ai: Bool?
  /// AI 卡片的默认推荐工具（`"claude"` / `"codex"` / `"agy"`），用户选过之后会优先记住用户上次的选择
  public var defaultTool: String?
  /// AI 卡片预埋的上下文提示词（自动附在用户输入前面，帮用户省去重复交代背景与规矩）
  public var contextPrompt: String?
  /// AI 卡片的输入框标题（例如「集号或一句话」）
  public var inputLabel: String?
  /// AI 卡片的预填提示词模板（可含 `{file}` `{files}` `{name}` `{stem}` `{dir}`）
  public var prompt: String?
  /// AI 卡片的提示词输入框占位说明
  public var promptPlaceholder: String?
  /// AI 卡片的常用快捷提示词按钮
  public var quickPrompts: [String]?
  /// true：直接在后台跑，不进任务列表（比如打开某个文件夹）
  public var quiet: Bool?
  /// 运行前提醒的话（比如会花钱）
  public var confirm: String?
  /// 显示在菜单栏面板的快捷动作里
  public var pinned: Bool?

  public enum CodingKeys: String, CodingKey, CaseIterable {
    case name, group, icon, color, summary, skills, accept, filesOptional, perFile, cwd, command, params, queue, terminal
    case ai, defaultTool, contextPrompt, inputLabel, prompt, promptPlaceholder, quickPrompts
    case quiet, confirm, pinned
  }

  public static var knownJSONKeys: Set<String> {
    Set(CodingKeys.allCases.map(\.rawValue))
  }

  /// 支持的颜色名列表（与 `Color.named(_:)` 严格一致）
  public static let validColors: [String] = [
    "red", "orange", "yellow", "green", "mint", "teal", "cyan", "blue", "indigo", "purple", "pink", "brown",
  ]

  /// 支持的默认 AI 工具名列表
  public static let validTools: [String] = ["claude", "codex", "agy"]

  public init(
    id: String = "",
    name: String,
    group: String? = nil,
    icon: String? = nil,
    color: String? = nil,
    summary: String? = nil,
    skills: [String]? = nil,
    accept: [String]? = nil,
    filesOptional: Bool? = nil,
    perFile: Bool? = nil,
    cwd: String? = nil,
    command: String = "",
    params: [ActionParam]? = nil,
    queue: String? = nil,
    terminal: Bool? = nil,
    ai: Bool? = nil,
    defaultTool: String? = nil,
    contextPrompt: String? = nil,
    inputLabel: String? = nil,
    prompt: String? = nil,
    promptPlaceholder: String? = nil,
    quickPrompts: [String]? = nil,
    quiet: Bool? = nil,
    confirm: String? = nil,
    pinned: Bool? = nil,
    pack: String? = nil,
    file: String? = nil,
    skillName: String? = nil,
    isBuiltin: Bool = false
  ) {
    self.id = id
    self.name = name
    self.group = group
    self.icon = icon
    self.color = color
    self.summary = summary
    self.skills = skills
    self.accept = accept
    self.filesOptional = filesOptional
    self.perFile = perFile
    self.cwd = cwd
    self.command = command
    self.params = params
    self.queue = queue
    self.terminal = terminal
    self.ai = ai
    self.defaultTool = defaultTool
    self.contextPrompt = contextPrompt
    self.inputLabel = inputLabel
    self.prompt = prompt
    self.promptPlaceholder = promptPlaceholder
    self.quickPrompts = quickPrompts
    self.quiet = quiet
    self.confirm = confirm
    self.pinned = pinned
    self.pack = pack
    self.file = file
    self.skillName = skillName
    self.isBuiltin = isBuiltin
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    name = try c.decode(String.self, forKey: .name)
    group = try c.decodeIfPresent(String.self, forKey: .group)
    icon = try c.decodeIfPresent(String.self, forKey: .icon)
    color = try c.decodeIfPresent(String.self, forKey: .color)
    summary = try c.decodeIfPresent(String.self, forKey: .summary)
    skills = try c.decodeIfPresent([String].self, forKey: .skills)
    accept = try c.decodeIfPresent([String].self, forKey: .accept)
    filesOptional = try c.decodeIfPresent(Bool.self, forKey: .filesOptional)
    perFile = try c.decodeIfPresent(Bool.self, forKey: .perFile)
    cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
    ai = try c.decodeIfPresent(Bool.self, forKey: .ai)
    // AI 对话型卡片不需要手写 command；普通命令动作仍然要求提供 command
    if ai == true {
      command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
    } else {
      command = try c.decode(String.self, forKey: .command)
    }
    params = try c.decodeIfPresent([ActionParam].self, forKey: .params)
    queue = try c.decodeIfPresent(String.self, forKey: .queue)
    terminal = try c.decodeIfPresent(Bool.self, forKey: .terminal)
    defaultTool = try c.decodeIfPresent(String.self, forKey: .defaultTool)
    contextPrompt = try c.decodeIfPresent(String.self, forKey: .contextPrompt)
    inputLabel = try c.decodeIfPresent(String.self, forKey: .inputLabel)
    prompt = try c.decodeIfPresent(String.self, forKey: .prompt)
    promptPlaceholder = try c.decodeIfPresent(String.self, forKey: .promptPlaceholder)
    quickPrompts = try c.decodeIfPresent([String].self, forKey: .quickPrompts)
    quiet = try c.decodeIfPresent(Bool.self, forKey: .quiet)
    confirm = try c.decodeIfPresent(String.self, forKey: .confirm)
    pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned)
  }

  public var symbol: String { icon ?? (isAI ? "sparkles" : "terminal") }
  public var isAI: Bool { ai == true }
  public var isTerminal: Bool { terminal == true || isAI }
  public var supportsFiles: Bool { !(accept ?? []).isEmpty }
  public var needsFiles: Bool { supportsFiles && filesOptional != true }
  public var hasParams: Bool { !(params ?? []).isEmpty }

  /// 清理空白并去重后的正式引用技能列表
  public var normalizedSkills: [String] {
    var seen = Set<String>()
    var out: [String] = []
    for raw in skills ?? [] {
      let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleaned.isEmpty, seen.insert(cleaned).inserted else { continue }
      out.append(cleaned)
    }
    return out
  }

  /// 卡片填了 `skills` 时自动附在开场白最前面的技能说明
  public var skillOpeningPrefix: String? {
    let list = normalizedSkills
    guard !list.isEmpty else { return nil }
    return "请使用以下技能：\(list.joined(separator: "、"))。"
  }

  /// 检查拖入的一批文件是否全部满足 `accept`
  public func accepts(_ files: [String]) -> Bool {
    guard let acc = accept, !acc.isEmpty, !files.isEmpty else { return false }
    if acc.contains("*") { return true }
    let lowered = Set(acc.map { $0.lowercased() })
    return files.allSatisfy { lowered.contains(haiyinFileKind($0)) }
  }

  /// 检查收件的一批文件里是否至少有一个满足 `accept`（不设 `accept` 或含 `*` 时也视为匹配）
  public func matchesInboxFiles(_ files: [String]) -> Bool {
    guard let acc = accept, !acc.isEmpty else { return true }
    if acc.contains("*") { return true }
    guard !files.isEmpty else { return true }
    let lowered = Set(acc.map { $0.lowercased() })
    return files.contains { lowered.contains(haiyinFileKind($0)) }
  }

  public var tags: [String] {
    let raw = accept ?? []
    var t: [String] = []
    if raw.count > 4 {
      let audioExts = Set(["mp3", "m4a", "wav", "aac", "flac"])
      let imageExts = Set(["png", "jpg", "jpeg", "webp"])
      if raw.contains("md") { t.append("md") }
      if raw.contains(where: { audioExts.contains($0) }) { t.append("音频") }
      if raw.contains("srt") { t.append("srt") }
      if raw.contains(where: { imageExts.contains($0) }) { t.append("图片") }
      if raw.contains("folder") { t.append("文件夹") }
      if t.isEmpty { t = Array(raw.prefix(3)) + ["…"] }
    } else {
      t = raw.map { $0 == "*" ? "任意文件" : $0 == "folder" ? "文件夹" : $0 }
    }
    if !isAI && terminal == true {
      t.append("iTerm")
    }
    return t
  }

  // MARK: - 内置卡片与技能快捷启动

  /// 内置「做一个新技能」卡片 ID（随 App 提供，不写进 `config/cards/`，可隐藏不可删）
  public static let builtinCreateSkillID = "builtin/create-skill"

  /// 内置「做一个新技能」卡片：分组「通用」，不绑定哪家 AI（当场选工具和账号，默认记住上次选的）
  public static let builtinCreateSkillCard: HaiyinAction = HaiyinAction(
    id: builtinCreateSkillID,
    name: "做一个新技能",
    group: "通用",
    icon: "wand.and.stars",
    color: "indigo",
    summary: "说一句你想让 AI 学会做什么，它会自动按海印规范建好技能项目和快捷卡片",
    skills: [BundledSkills.haiyinSkillName],
    cwd: "~",
    ai: true,
    defaultTool: nil,
    contextPrompt: "请按 haiyin-skill 技能的流程，先问清我想要解决什么问题以及技能项目放在哪个文件夹，再帮我一步步写好技能（SKILL.md）并登记，需要时配好快捷卡片，最后运行 haiyin skill check 确认全部通过。",
    inputLabel: "我想要一个能……的技能",
    promptPlaceholder: "例如：我是银行司库运维，帮我做一个拿微信群聊天记录排查司库系统报错的技能",
    quickPrompts: [
      "把我的日常排错方法做成一个海印技能",
      "做一个处理微信群聊天记录的技能和卡片",
      "给现有技能配一张一键启动卡片",
    ],
    pack: "通用",
    isBuiltin: true
  )

  /// 直接从一个已登记技能构造临时 AI 动作（点技能立即开会话用）
  public static func fromSkill(_ s: SkillLinks.SkillLinkStatus) -> HaiyinAction {
    let md = s.sourcePath + "/SKILL.md"
    let desc = SkillLinks.parseFrontmatterField("description", fromSkillMDAt: md)
    let title = s.displayName ?? s.name
    return HaiyinAction(
      id: "skill/\(s.name)",
      name: title,
      group: "技能",
      icon: "wrench.and.screwdriver",
      color: "teal",
      summary: desc ?? "原件位置：\(SkillLinks.prettyPath(s.sourcePath))",
      skills: [s.name],
      accept: ["*"],
      filesOptional: true,
      cwd: s.workspace ?? s.sourcePath,
      ai: true,
      contextPrompt: "技能说明在本目录 SKILL.md，请按它帮我处理下面的需求。",
      inputLabel: "要做什么（可不填，直接回车开始）",
      promptPlaceholder: "说一句要做什么，按回车立刻开干",
      pack: nil,
      file: md,
      skillName: s.name
    )
  }

  // MARK: - 开场白与命令渲染

  /// 把正式引用的 `skills`、预埋上下文 `contextPrompt`、用户输入和本次文件合并成发给 AI 的完整首条消息
  /// （不加 shell 引号，最终由启动命令统一转义）
  public func renderPrompt(userPrompt: String, files: [String], contextOverride: String? = nil) -> String {
    let ctx = (contextOverride ?? contextPrompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let raw = userPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasFilePlaceholder = raw.contains("{file}") || raw.contains("{files}")
      || raw.contains("{dir}") || raw.contains("{name}") || raw.contains("{stem}")

    var userText = raw
    if hasFilePlaceholder {
      var vars: [String: String] = ["files": files.joined(separator: "\n")]
      if let f = files.first {
        let u = URL(fileURLWithPath: f)
        vars["file"] = f
        vars["dir"] = u.deletingLastPathComponent().path
        vars["name"] = u.lastPathComponent
        vars["stem"] = u.deletingPathExtension().lastPathComponent
      }
      let re = try! NSRegularExpression(pattern: "\\{(files|file|dir|name|stem)\\}")
      let ns = userText as NSString
      var out = ""
      var last = 0
      for m in re.matches(in: userText, range: NSRange(location: 0, length: ns.length)) {
        out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
        let key = ns.substring(with: m.range(at: 1))
        out += vars[key] ?? ns.substring(with: m.range)
        last = m.range.location + m.range.length
      }
      out += ns.substring(from: last)
      userText = out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var segments: [String] = []
    let hasUserContent = !userText.isEmpty || !files.isEmpty
    let isProjectQuickLaunch = id.hasPrefix("project:")
    let shouldIncludeContext = hasUserContent || !isProjectQuickLaunch

    if shouldIncludeContext, let prefix = skillOpeningPrefix {
      segments.append(prefix)
    }
    if !ctx.isEmpty && shouldIncludeContext {
      segments.append(ctx)
    }
    if !userText.isEmpty {
      if !files.isEmpty && !hasFilePlaceholder {
        let fileList = files.count == 1 ? files[0] : files.joined(separator: "\n")
        if files.count == 1 && (userText.hasSuffix("：") || userText.hasSuffix(":")) {
          segments.append(userText + fileList)
        } else {
          segments.append(userText + "\n\n文件：\n" + fileList)
        }
      } else {
        segments.append(userText)
      }
    } else if !files.isEmpty && !hasFilePlaceholder {
      let fileList = files.count == 1 ? files[0] : files.joined(separator: "\n")
      segments.append("文件：\n" + fileList)
    }
    return segments.joined(separator: "\n\n")
  }

  /// 把命令模板里的 `{变量}` 换成 POSIX 单引号转义好的值（`HaiyinPaths.shellQuote`）
  public func render(files: [String], values: [String: String]) -> String {
    var vars: [String: String] = ["files": files.map(HaiyinPaths.shellQuote).joined(separator: " ")]
    if let f = files.first {
      let u = URL(fileURLWithPath: f)
      vars["file"] = HaiyinPaths.shellQuote(f)
      vars["dir"] = HaiyinPaths.shellQuote(u.deletingLastPathComponent().path)
      vars["name"] = HaiyinPaths.shellQuote(u.lastPathComponent)
      vars["stem"] = HaiyinPaths.shellQuote(u.deletingPathExtension().lastPathComponent)
    }
    var template = command
    for p in params ?? [] {
      let v = (values[p.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if let flag = p.flag {
        vars[p.key] = v.isEmpty ? "" : flag + " " + HaiyinPaths.shellQuote(v)
        if v.isEmpty {
          template = template.replacingOccurrences(of: "{\(p.key)} ", with: "")
            .replacingOccurrences(of: " {\(p.key)}", with: "")
        }
      } else {
        vars[p.key] = HaiyinPaths.shellQuote(v)
      }
    }
    let re = try! NSRegularExpression(pattern: "\\{([A-Za-z_][A-Za-z0-9_]*)\\}")
    let ns = template as NSString
    var out = ""
    var last = 0
    for m in re.matches(in: template, range: NSRange(location: 0, length: ns.length)) {
      out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
      let key = ns.substring(with: m.range(at: 1))
      out += vars[key] ?? ns.substring(with: m.range)
      last = m.range.location + m.range.length
    }
    out += ns.substring(from: last)
    return out.trimmingCharacters(in: .whitespaces)
  }
}
