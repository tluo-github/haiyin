import Foundation

/// 技能与卡片静态校验器（供 `haiyin skill check [路径…]` 与测试使用）
public enum SkillChecker {
  public struct Issue: Codable, Hashable, Sendable {
    public var file: String
    public var kind: String      // "skill" | "card" | "path"
    public var message: String
    public var suggestion: String

    public init(file: String, kind: String, message: String, suggestion: String) {
      self.file = file
      self.kind = kind
      self.message = message
      self.suggestion = suggestion
    }
  }

  public struct Report: Codable, Hashable, Sendable {
    public var ok: Bool
    public var summary: String
    public var checkedSkills: Int
    public var checkedCards: Int
    public var issues: [Issue]

    public init(checkedSkills: Int, checkedCards: Int, issues: [Issue]) {
      self.ok = issues.isEmpty
      self.checkedSkills = checkedSkills
      self.checkedCards = checkedCards
      self.issues = issues
      self.summary = issues.isEmpty
        ? "全部通过（检查了 \(checkedSkills) 个技能、\(checkedCards) 张卡片）"
        : "发现 \(issues.count) 个问题（检查了 \(checkedSkills) 个技能、\(checkedCards) 张卡片）"
    }
  }

  /// 检查技能与卡片：
  /// - `paths` 为空时：检查全部已登记技能（`skills.json`）与 `config/cards/` 下全部卡片
  /// - `paths` 非空时：按传入路径（技能文件夹、`SKILL.md`、卡片 `.json` 或卡片分组文件夹）逐项检查
  public static func check(
    paths: [String] = [],
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> Report {
    let registered = SkillLinks.list(env: env)
    var registeredByName: [String: SkillLinks.SkillLinkStatus] = [:]
    for item in registered { registeredByName[item.name] = item }

    var issues: [Issue] = []
    var checkedSkills = 0
    var checkedCards = 0

    if paths.isEmpty {
      // 1. 检查全部已登记技能
      for item in registered {
        checkedSkills += 1
        issues.append(contentsOf: checkRegisteredSkill(item, env: env))
      }

      // 2. 检查 config/cards/ 下的全部卡片
      let cardsDir = CardStore.effectiveCardsDir(env: env)
      let knownSkills = Set(registered.filter { $0.sourceExists && $0.skillFileExists }.map(\.name))
      let cardResult = checkCardsDirectory(cardsDir, knownSkills: knownSkills, registeredByName: registeredByName, env: env)
      checkedCards += cardResult.count
      issues.append(contentsOf: cardResult.issues)
      return Report(checkedSkills: checkedSkills, checkedCards: checkedCards, issues: issues)
    }

    // 带路径检查：先收集所有显式传入的技能名，允许「技能目录 + 引用它的卡片」同一次一起校验
    var skillTargets: [(dir: String, registeredEntry: SkillLinks.SkillLinkStatus?)] = []
    var cardFiles: [String] = []
    var seenSkillDirs = Set<String>()
    var seenCardFiles = Set<String>()
    let fm = FileManager.default
    let cardsRoot = URL(fileURLWithPath: CardStore.effectiveCardsDir(env: env)).standardizedFileURL.path

    for raw in paths {
      let expanded = SkillLinks.expandPath(raw, env: env)
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: expanded, isDirectory: &isDir) else {
        issues.append(Issue(
          file: SkillLinks.prettyPath(expanded, env: env),
          kind: "path",
          message: "路径不存在",
          suggestion: "检查路径拼写是否正确，或确认文件/文件夹已创建。"
        ))
        continue
      }

      if isDir.boolValue {
        let skillMD = expanded + "/SKILL.md"
        if fm.fileExists(atPath: skillMD) {
          if seenSkillDirs.insert(expanded).inserted {
            let match = registered.first { samePath($0.sourcePath, expanded) }
            skillTargets.append((expanded, match))
          }
          continue
        }
        // 目录里不含 SKILL.md：查找其下及一层子目录下的 .json 卡片
        let jsons = collectJSONFiles(in: expanded)
        if !jsons.isEmpty {
          for f in jsons where seenCardFiles.insert(f).inserted {
            cardFiles.append(f)
          }
        } else {
          issues.append(Issue(
            file: SkillLinks.prettyPath(expanded, env: env),
            kind: "path",
            message: "目录里既没有 SKILL.md，也没有卡片 .json 文件",
            suggestion: "如果是技能项目，请在目录根创建 SKILL.md；如果是卡片分组，请放入 .json 卡片文件。"
          ))
        }
      } else {
        let url = URL(fileURLWithPath: expanded)
        if url.lastPathComponent == "SKILL.md" {
          let dir = url.deletingLastPathComponent().path
          if seenSkillDirs.insert(dir).inserted {
            let match = registered.first { samePath($0.sourcePath, dir) }
            skillTargets.append((dir, match))
          }
        } else if url.pathExtension.lowercased() == "json" {
          if seenCardFiles.insert(expanded).inserted {
            cardFiles.append(expanded)
          }
        } else {
          issues.append(Issue(
            file: SkillLinks.prettyPath(expanded, env: env),
            kind: "path",
            message: "不支持检查该文件类型（仅支持技能目录、SKILL.md 或卡片 .json）",
            suggestion: "请传入含 SKILL.md 的技能文件夹，或卡片 .json 文件路径。"
          ))
        }
      }
    }

    // 合并已知技能名（已登记的健康技能 + 本次显式检查的技能）
    var knownSkills = Set(registered.filter { $0.sourceExists && $0.skillFileExists }.map(\.name))
    for target in skillTargets {
      if let name = SkillLinks.parseNameFromSkillMD(at: target.dir + "/SKILL.md") {
        knownSkills.insert(name)
      }
    }

    for target in skillTargets {
      checkedSkills += 1
      if let reg = target.registeredEntry {
        issues.append(contentsOf: checkRegisteredSkill(reg, env: env))
      } else {
        issues.append(contentsOf: checkSkillMarkdown(in: target.dir, env: env))
      }
    }

    for file in cardFiles {
      checkedCards += 1
      let parent = URL(fileURLWithPath: file).deletingLastPathComponent().standardizedFileURL.path
      if samePath(parent, cardsRoot) {
        issues.append(Issue(
          file: SkillLinks.prettyPath(file, env: env),
          kind: "card",
          message: "卡片直接放在了 config/cards/ 根目录里，海印不会加载它",
          suggestion: "请移进一个分组子文件夹，例如 \(SkillLinks.prettyPath(cardsRoot, env: env))/通用/\(URL(fileURLWithPath: file).lastPathComponent)。"
        ))
      }
      issues.append(contentsOf: checkCardFile(at: file, knownSkills: knownSkills, registeredByName: registeredByName, env: env))
    }

    return Report(checkedSkills: checkedSkills, checkedCards: checkedCards, issues: issues)
  }

  // MARK: - 技能检查

  private static func checkRegisteredSkill(
    _ item: SkillLinks.SkillLinkStatus,
    env: [String: String]
  ) -> [Issue] {
    var issues: [Issue] = []
    let displayDir = SkillLinks.prettyPath(item.sourcePath, env: env)

    if !item.sourceExists {
      issues.append(Issue(
        file: displayDir,
        kind: "skill",
        message: "已登记技能「\(item.name)」的项目文件夹未找到",
        suggestion: "如果文件夹移动了位置，在海印技能页点「重新指定位置」，或先运行 `haiyin skill unlink \(item.name)` 再重新 `haiyin skill link <新目录>`。"
      ))
      return issues
    }

    if !item.skillFileExists {
      issues.append(Issue(
        file: displayDir + "/SKILL.md",
        kind: "skill",
        message: "已登记技能「\(item.name)」目录里缺少 SKILL.md",
        suggestion: "在 \(displayDir) 下创建 SKILL.md（可运行 `haiyin skill guide` 查看写法）。"
      ))
      return issues
    }

    issues.append(contentsOf: checkSkillMarkdown(in: item.sourcePath, env: env))

    if let agentsIssue = item.agentsIssue {
      issues.append(Issue(
        file: SkillLinks.prettyPath(item.agentsPath, env: env),
        kind: "skill",
        message: "技能「\(item.name)」在 ~/.agents/skills 的软链接异常：\(agentsIssue)",
        suggestion: "运行 `haiyin skill link \(HaiyinPaths.shellQuote(item.sourcePath))` 补齐或修复软链接。"
      ))
    }
    if let claudeIssue = item.claudeIssue {
      issues.append(Issue(
        file: SkillLinks.prettyPath(item.claudePath, env: env),
        kind: "skill",
        message: "技能「\(item.name)」在 ~/.claude/skills 的软链接异常：\(claudeIssue)",
        suggestion: "运行 `haiyin skill link \(HaiyinPaths.shellQuote(item.sourcePath))` 补齐或修复软链接。"
      ))
    }
    if let openCodeIssue = item.openCodeIssue {
      issues.append(Issue(
        file: SkillLinks.prettyPath(item.openCodePath, env: env),
        kind: "skill",
        message: "技能「\(item.name)」在 ~/.config/opencode/skills 的软链接异常：\(openCodeIssue)",
        suggestion: "运行 `haiyin skill link \(HaiyinPaths.shellQuote(item.sourcePath))` 补齐或修复软链接。"
      ))
    }

    return issues
  }

  public static func checkSkillMarkdown(
    in dir: String,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> [Issue] {
    let mdPath = dir + "/SKILL.md"
    let displayFile = SkillLinks.prettyPath(mdPath, env: env)
    guard let structure = SkillLinks.parseSkillMarkdownStructure(at: mdPath) else {
      return [Issue(
        file: displayFile,
        kind: "skill",
        message: "无法读取 SKILL.md（文件不存在或编码不是 UTF-8）",
        suggestion: "确认 \(displayFile) 存在并以 UTF-8 编码保存。"
      )]
    }

    var issues: [Issue] = []
    if !structure.hasFrontmatter {
      issues.append(Issue(
        file: displayFile,
        kind: "skill",
        message: "开头缺少 YAML 字段区（没有以 `---` 开头）",
        suggestion: "在文件最顶部添加由两条 `---` 包裹的 `name:` 和 `description:` 字段（运行 `haiyin skill guide` 看样例）。"
      ))
      return issues
    }
    if !structure.hasClosingFence {
      issues.append(Issue(
        file: displayFile,
        kind: "skill",
        message: "开头 YAML 字段区缺少闭合的 `---` 分隔行",
        suggestion: "在 `name:`、`description:` 字段下方补上一行 `---`，再写正文步骤。"
      ))
      return issues
    }

    let name = SkillLinks.parseFrontmatterField("name", fromSkillMDAt: mdPath)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if name.isEmpty {
      issues.append(Issue(
        file: displayFile,
        kind: "skill",
        message: "缺少必填字段 `name`",
        suggestion: "在开头 `---` 区域内加上 `name: <英文小写技能名>`（如 `name: bank-treasury-troubleshoot`）。"
      ))
    } else {
      let forbidden = CharacterSet(charactersIn: "/\\\0\n\r\t")
      if name == "." || name == ".." || name.rangeOfCharacter(from: forbidden) != nil {
        issues.append(Issue(
          file: displayFile,
          kind: "skill",
          message: "`name` 字段「\(name)」包含非法字符",
          suggestion: "把 `name` 改为只含英文字母、数字和连字符的名字（不要含斜杠或换行）。"
        ))
      }
    }

    let desc = SkillLinks.parseFrontmatterField("description", fromSkillMDAt: mdPath)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if desc.isEmpty {
      issues.append(Issue(
        file: displayFile,
        kind: "skill",
        message: "缺少必填字段 `description`",
        suggestion: "在开头 `---` 区域内加上 `description:`，一句话写清技能用途和用户常说的触发说法。"
      ))
    }

    if structure.body.isEmpty {
      issues.append(Issue(
        file: displayFile,
        kind: "skill",
        message: "`SKILL.md` 正文为空",
        suggestion: "在第二个 `---` 下面写清什么时候用、输入是什么、一步步怎么做、怎么汇报。"
      ))
    }

    return issues
  }

  // MARK: - 卡片检查

  private static func checkCardsDirectory(
    _ cardsDir: String,
    knownSkills: Set<String>,
    registeredByName: [String: SkillLinks.SkillLinkStatus],
    env: [String: String]
  ) -> (count: Int, issues: [Issue]) {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: cardsDir, isDirectory: &isDir), isDir.boolValue else {
      return (0, [])
    }

    var count = 0
    var issues: [Issue] = []

    let topItems = ((try? fm.contentsOfDirectory(atPath: cardsDir)) ?? [])
      .filter { !$0.hasPrefix(".") }
      .sorted()

    for item in topItems {
      let fullPath = cardsDir + "/" + item
      var childIsDir: ObjCBool = false
      guard fm.fileExists(atPath: fullPath, isDirectory: &childIsDir) else { continue }
      if !childIsDir.boolValue {
        if item.lowercased().hasSuffix(".json") {
          count += 1
          issues.append(Issue(
            file: SkillLinks.prettyPath(fullPath, env: env),
            kind: "card",
            message: "卡片直接放在了 config/cards/ 根目录里，海印不会加载它",
            suggestion: "把文件移进某个分组文件夹，例如 \(SkillLinks.prettyPath(cardsDir, env: env))/通用/\(item)。"
          ))
          issues.append(contentsOf: checkCardFile(at: fullPath, knownSkills: knownSkills, registeredByName: registeredByName, env: env))
        }
        continue
      }

      let jsons = ((try? fm.contentsOfDirectory(atPath: fullPath)) ?? [])
        .filter { $0.lowercased().hasSuffix(".json") && !$0.hasPrefix(".") }
        .sorted()
      for fileName in jsons {
        count += 1
        issues.append(contentsOf: checkCardFile(at: fullPath + "/" + fileName, knownSkills: knownSkills, registeredByName: registeredByName, env: env))
      }
    }

    return (count, issues)
  }

  public static func checkCardFile(
    at filePath: String,
    knownSkills: Set<String>,
    registeredByName: [String: SkillLinks.SkillLinkStatus] = [:],
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> [Issue] {
    let displayFile = SkillLinks.prettyPath(filePath, env: env)
    guard let data = FileManager.default.contents(atPath: filePath) else {
      return [Issue(
        file: displayFile,
        kind: "card",
        message: "无法读取卡片文件",
        suggestion: "确认文件存在且有读取权限。"
      )]
    }

    // 1. 先检查 JSON 语法与顶层结构
    let jsonObj: Any
    do {
      jsonObj = try JSONSerialization.jsonObject(with: data)
    } catch {
      return [Issue(
        file: displayFile,
        kind: "card",
        message: "JSON 格式错误：\(error.localizedDescription)",
        suggestion: "检查括号、引号和逗号（JSON 不允许末尾多余逗号或注释）。"
      )]
    }

    guard let dict = jsonObj as? [String: Any] else {
      return [Issue(
        file: displayFile,
        kind: "card",
        message: "卡片 JSON 顶层必须是对象 `{ ... }`",
        suggestion: "把文件内容改为合法的 JSON 对象（运行 `haiyin skill guide` 看卡片样例）。"
      )]
    }

    var issues: [Issue] = []

    // 2. 检查未知顶层字段（防止拼错字段名被静默忽略，例如把 skills 写成 skill）
    let unknownKeys = Set(dict.keys).subtracting(HaiyinAction.knownJSONKeys).sorted()
    for key in unknownKeys {
      let hint = unknownKeyHint(key, validKeys: HaiyinAction.knownJSONKeys)
      issues.append(Issue(
        file: displayFile,
        kind: "card",
        message: "包含海印不认识的字段 `\(key)`",
        suggestion: hint
      ))
    }

    // 检查 params 子项的未知字段
    if let rawParams = dict["params"] as? [[String: Any]] {
      for (idx, p) in rawParams.enumerated() {
        let unknownParamKeys = Set(p.keys).subtracting(ActionParam.knownJSONKeys).sorted()
        for key in unknownParamKeys {
          issues.append(Issue(
            file: displayFile,
            kind: "card",
            message: "`params[\(idx)]` 包含海印不认识的字段 `\(key)`",
            suggestion: unknownKeyHint(key, validKeys: ActionParam.knownJSONKeys)
          ))
        }
      }
    }

    // 3. 按真实解码器解码校验必填字段与类型
    let card: HaiyinAction
    do {
      card = try JSONDecoder().decode(HaiyinAction.self, from: data)
    } catch {
      issues.append(Issue(
        file: displayFile,
        kind: "card",
        message: "卡片字段解码失败：\(CardStore.describeDecodingError(error))",
        suggestion: "对照 `haiyin skill guide` 里的卡片字段表核对必填项（普通动作必填 `name` 和 `command`，AI 卡片设 `\"ai\": true` 并填 `name`）和字段类型。"
      ))
      return issues
    }

    // 4. 语义校验
    if card.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      issues.append(Issue(
        file: displayFile,
        kind: "card",
        message: "字段 `name` 不能为空",
        suggestion: "填一个清晰简短的中文卡片标题（如 `\"name\": \"银行司库排错\"`）。"
      ))
    }

    if !card.isAI && card.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      issues.append(Issue(
        file: displayFile,
        kind: "card",
        message: "普通命令行卡片的 `command` 不能为空（如果这是 AI 对话卡片，缺少 `\"ai\": true`）",
        suggestion: "AI 卡片请加上 `\"ai\": true`；普通动作请填要执行的命令模板。"
      ))
    }

    if let tool = card.defaultTool, !tool.isEmpty, !HaiyinAction.validTools.contains(tool) {
      issues.append(Issue(
        file: displayFile,
        kind: "card",
        message: "字段 `defaultTool` 的值「\(tool)」无效",
        suggestion: "改成 \(HaiyinAction.validTools.map { "\"\($0)\"" }.joined(separator: " / ")) 之一，或者直接删掉 `defaultTool` 让用户当场选。"
      ))
    }

    if let color = card.color, !color.isEmpty, !HaiyinAction.validColors.contains(color) {
      issues.append(Issue(
        file: displayFile,
        kind: "card",
        message: "字段 `color` 的值「\(color)」不支持",
        suggestion: "可选颜色：\(HaiyinAction.validColors.joined(separator: "、"))。"
      ))
    }

    if let accept = card.accept {
      for ext in accept {
        let trimmed = ext.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
          issues.append(Issue(
            file: displayFile,
            kind: "card",
            message: "字段 `accept` 里有空字符串",
            suggestion: "删掉空项，填小写扩展名（如 `\"md\"`）、`\"folder\"` 或 `\"*\"`。"
          ))
        } else if trimmed.hasPrefix(".") {
          let fixed = String(trimmed.dropFirst()).lowercased()
          issues.append(Issue(
            file: displayFile,
            kind: "card",
            message: "字段 `accept` 里的「\(trimmed)」不应带点号",
            suggestion: "改成小写不带点号的扩展名 `\"\(fixed)\"`。"
          ))
        } else if trimmed != trimmed.lowercased() {
          issues.append(Issue(
            file: displayFile,
            kind: "card",
            message: "字段 `accept` 里的「\(trimmed)」应为小写",
            suggestion: "改成小写 `\"\(trimmed.lowercased())\"`。"
          ))
        }
      }
    }

    if let rawSkills = card.skills {
      for rawSkill in rawSkills {
        let skillName = rawSkill.trimmingCharacters(in: .whitespacesAndNewlines)
        if skillName.isEmpty {
          issues.append(Issue(
            file: displayFile,
            kind: "card",
            message: "字段 `skills` 里有空的技能名",
            suggestion: "删掉空项，填写已登记的技能名（`SKILL.md` 里的 `name`）。"
          ))
          continue
        }
        if !knownSkills.contains(skillName) {
          if let broken = registeredByName[skillName] {
            issues.append(Issue(
              file: displayFile,
              kind: "card",
              message: "引用了状态异常的技能「\(skillName)」（\(broken.status.label)）",
              suggestion: "先修复技能「\(skillName)」的项目目录或 SKILL.md（当前路径：\(SkillLinks.prettyPath(broken.sourcePath, env: env))）。"
            ))
          } else {
            issues.append(Issue(
              file: displayFile,
              kind: "card",
              message: "引用了不存在或未登记的技能「\(skillName)」",
              suggestion: "先用 `haiyin skill link <技能目录>` 登记该技能，或检查 `skills` 里的拼写是否与 SKILL.md 的 `name` 一致。"
            ))
          }
        }
      }
    }

    return issues
  }

  // MARK: - 辅助

  private static func collectJSONFiles(in dir: String) -> [String] {
    let fm = FileManager.default
    var result: [String] = []
    let items = ((try? fm.contentsOfDirectory(atPath: dir)) ?? [])
      .filter { !$0.hasPrefix(".") }
      .sorted()
    for item in items {
      let full = dir + "/" + item
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
      if isDir.boolValue {
        let nested = ((try? fm.contentsOfDirectory(atPath: full)) ?? [])
          .filter { $0.lowercased().hasSuffix(".json") && !$0.hasPrefix(".") }
          .sorted()
        result.append(contentsOf: nested.map { full + "/" + $0 })
      } else if item.lowercased().hasSuffix(".json") {
        result.append(full)
      }
    }
    return result
  }

  private static func samePath(_ a: String, _ b: String) -> Bool {
    let sa = URL(fileURLWithPath: a).standardizedFileURL.path
    let sb = URL(fileURLWithPath: b).standardizedFileURL.path
    if sa == sb { return true }
    return URL(fileURLWithPath: sa).resolvingSymlinksInPath().path == URL(fileURLWithPath: sb).resolvingSymlinksInPath().path
  }

  private static func unknownKeyHint(_ key: String, validKeys: Set<String>) -> String {
    let lower = key.lowercased()
    let aliases: [String: String] = [
      "skill": "skills",
      "skillname": "skills",
      "skill_name": "skills",
      "context_prompt": "contextPrompt",
      "default_tool": "defaultTool",
      "files_optional": "filesOptional",
      "per_file": "perFile",
      "input_label": "inputLabel",
      "prompt_placeholder": "promptPlaceholder",
      "quick_prompts": "quickPrompts",
      "description": "summary",
      "title": "name",
    ]
    if let mapped = aliases[lower], validKeys.contains(mapped) {
      return "删掉 `\(key)`，改为正确的字段名 `\(mapped)`。"
    }
    let list = validKeys.sorted().joined(separator: "、")
    return "删掉 `\(key)`，合法字段为：\(list)（可运行 `haiyin skill guide` 查看说明）。"
  }
}
