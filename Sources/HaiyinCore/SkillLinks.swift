import Darwin
import Foundation

/// 管理装到各家 AI 的 Skill 软链接：
/// - Codex / Gemini CLI / agy 共用 `~/.agents/skills/<名字>`
/// - Claude Code 使用 `~/.claude/skills/<名字>`
/// - OpenCode 使用 `~/.config/opencode/skills/<名字>`
/// - 清单记录在 `~/.haiyin/haiyin.sqlite` 的 `skills` 表（路径以 `~/` 开头保存，读时展开；首次自动从旧 `skills.json` 迁移一次；只认我们建的软链接，绝不碰目录里的其他内容如 `synced/`）
/// - 仅在环境变量 `HAIYIN_SKILL_HOME` 非空时覆盖家目录，供隔离测试使用（使用 `<HAIYIN_SKILL_HOME>/.haiyin/haiyin.sqlite`）
public enum SkillLinks {
  public static let homeOverrideEnvKey = "HAIYIN_SKILL_HOME"

  /// 单个 Skill 链接的健康状态
  public enum HealthStatus: String, Codable, Hashable, Sendable {
    /// 原件存在且含 SKILL.md，两处软链接均正常指向原件
    case ok
    /// 原件目录不存在（断链）
    case broken
    /// 原件目录存在，但两处软链接不完整（缺失或存在冲突）
    case partial
    /// 原件目录存在，但里面缺少 SKILL.md
    case missingSkillFile = "missing_skill_file"

    public var label: String {
      switch self {
      case .ok: "正常"
      case .broken: "未找到"
      case .partial: "链接不完整"
      case .missingSkillFile: "缺少 SKILL.md"
      }
    }
  }

  /// 持久化到 SQLite `skills` 表的登记项（`sourcePath` 存 `~/` 开头路径，读时展开）
  public struct RegistryEntry: Codable, Hashable, Sendable {
    public var name: String
    public var sourcePath: String
    public var installedAt: String

    public init(name: String, sourcePath: String, installedAt: String = HaiyinTime.nowISO()) {
      self.name = name
      self.sourcePath = sourcePath
      self.installedAt = installedAt
    }
  }

  private struct RegistryFile: Codable {
    var version: Int = 1
    var skills: [RegistryEntry] = []
  }

  /// 实时检测后的 Skill 软链接状态（供 `haiyin skill list` 和设置页共用）
  public struct SkillLinkStatus: Codable, Hashable, Identifiable, Sendable {
    public var id: String { name }
    public var workspace: String? {
      SkillLinks.parseFrontmatterField("metadata.workspace", fromSkillMDAt: sourcePath + "/SKILL.md")
    }
    public var descriptionText: String? {
      SkillLinks.parseFrontmatterField("description", fromSkillMDAt: sourcePath + "/SKILL.md")
    }
    public var displayName: String? {
      SkillLinks.parseFrontmatterField("metadata.displayName", fromSkillMDAt: sourcePath + "/SKILL.md")
        ?? BundledSkills.displayName(for: name)
    }
    public var isBundled: Bool {
      BundledSkills.isBundled(name)
    }
    public var name: String
    public var sourcePath: String
    public var agentsPath: String
    public var claudePath: String
    public var openCodePath: String
    public var agentsLinked: Bool
    public var claudeLinked: Bool
    public var openCodeLinked: Bool
    public var agentsIssue: String?
    public var claudeIssue: String?
    public var openCodeIssue: String?
    public var sourceExists: Bool
    public var skillFileExists: Bool
    public var broken: Bool
    public var status: HealthStatus
    public var installedAt: String

    public init(
      name: String,
      sourcePath: String,
      agentsPath: String,
      claudePath: String,
      openCodePath: String = "",
      agentsLinked: Bool,
      claudeLinked: Bool,
      openCodeLinked: Bool = true,
      agentsIssue: String? = nil,
      claudeIssue: String? = nil,
      openCodeIssue: String? = nil,
      sourceExists: Bool,
      skillFileExists: Bool,
      broken: Bool,
      status: HealthStatus,
      installedAt: String
    ) {
      self.name = name
      self.sourcePath = sourcePath
      self.agentsPath = agentsPath
      self.claudePath = claudePath
      self.openCodePath = openCodePath
      self.agentsLinked = agentsLinked
      self.claudeLinked = claudeLinked
      self.openCodeLinked = openCodeLinked
      self.agentsIssue = agentsIssue
      self.claudeIssue = claudeIssue
      self.openCodeIssue = openCodeIssue
      self.sourceExists = sourceExists
      self.skillFileExists = skillFileExists
      self.broken = broken
      self.status = status
      self.installedAt = installedAt
    }
  }

  /// 卸载操作结果
  public struct UnlinkResult: Codable, Hashable, Sendable {
    public var name: String
    public var sourcePath: String
    public var removedAgentsLink: Bool
    public var removedClaudeLink: Bool
    public var removedOpenCodeLink: Bool
    public var skippedNotes: [String]

    public init(
      name: String,
      sourcePath: String,
      removedAgentsLink: Bool,
      removedClaudeLink: Bool,
      removedOpenCodeLink: Bool = false,
      skippedNotes: [String] = []
    ) {
      self.name = name
      self.sourcePath = sourcePath
      self.removedAgentsLink = removedAgentsLink
      self.removedClaudeLink = removedClaudeLink
      self.removedOpenCodeLink = removedOpenCodeLink
      self.skippedNotes = skippedNotes
    }
  }

  // MARK: - 路径计算（支持 HAIYIN_SKILL_HOME 隔离）

  public static func effectiveHome(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
    if let raw = env[homeOverrideEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
      return URL(fileURLWithPath: HaiyinPaths.expand(raw)).standardizedFileURL.path
    }
    return HaiyinPaths.home
  }

  public static func agentsSkillsDir(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
    effectiveHome(env: env) + "/.agents/skills"
  }

  public static func claudeSkillsDir(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
    effectiveHome(env: env) + "/.claude/skills"
  }

  public static func openCodeSkillsDir(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
    effectiveHome(env: env) + "/.config/opencode/skills"
  }

  public static func registryFilePath(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
    if let raw = env[homeOverrideEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
      let home = URL(fileURLWithPath: HaiyinPaths.expand(raw)).standardizedFileURL.path
      return home + "/Documents/海印/config/skills.json"
    }
    return HaiyinPaths.skillRegistryFile
  }

  /// 当前生效的 SQLite 数据库路径（`HAIYIN_SKILL_HOME` 隔离模式下使用 `<home>/.haiyin/haiyin.sqlite`）
  public static func databasePath(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
    if let raw = env[homeOverrideEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
      let home = URL(fileURLWithPath: HaiyinPaths.expand(raw)).standardizedFileURL.path
      return home + "/.haiyin/haiyin.sqlite"
    }
    return HaiyinPaths.databaseFile
  }

  /// 若目标数据库尚未完成首次技能迁移，从当前环境对应的旧 `skills.json` 自动导入（只迁一次，不删原文件）
  @discardableResult
  public static func migrateLegacyRegistryIfNeeded(
    database: HaiyinDatabase,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> Bool {
    (try? database.migrateSkillsIfNeeded {
      readLegacyRegistryEntries(env: env)
    }) ?? false
  }

  /// 按当前生效的家目录展开 `~/` 路径
  public static func expandPath(_ raw: String, env: [String: String] = ProcessInfo.processInfo.environment) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let home = effectiveHome(env: env)
    if trimmed == "~" { return home }
    if trimmed.hasPrefix("~/") {
      return URL(fileURLWithPath: home + "/" + String(trimmed.dropFirst(2))).standardizedFileURL.path
    }
    return URL(fileURLWithPath: HaiyinPaths.expand(trimmed)).standardizedFileURL.path
  }

  /// 按当前生效的家目录美化路径显示（隔离模式下不把真实家目录误缩成 `~/`，避免读回时展开到隔离目录里）
  public static func prettyPath(_ path: String, env: [String: String] = ProcessInfo.processInfo.environment) -> String {
    let home = effectiveHome(env: env)
    if path == home { return "~" }
    if path.hasPrefix(home + "/") {
      return "~" + path.dropFirst(home.count)
    }
    return path
  }

  // MARK: - 公开操作：list / link / unlink

  /// 列出已由 海印 安装的 Skill（只认清单里登记的软链接，不碰目录里其他文件）
  public static func list(env: [String: String] = ProcessInfo.processInfo.environment) -> [SkillLinkStatus] {
    let entries = loadRegistry(env: env)
    return entries.map { inspect(entry: $0, env: env) }
  }

  /// 将含 SKILL.md 的文件夹以软链接方式装到 `~/.agents/skills/<名字>` 与 `~/.claude/skills/<名字>`
  @discardableResult
  public static func link(
    sourcePath rawSource: String,
    name explicitName: String? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> SkillLinkStatus {
    let expanded = HaiyinPaths.expand(rawSource.trimmingCharacters(in: .whitespacesAndNewlines))
    guard !expanded.isEmpty else {
      throw HaiyinError.invalidArgument("请提供包含 SKILL.md 的文件夹路径")
    }
    let sourcePath = URL(fileURLWithPath: expanded).standardizedFileURL.path

    // 1. 校验原件是目录且含 SKILL.md 文件
    guard isExistingDirectory(sourcePath) else {
      throw HaiyinError.invalidArgument("原件路径不存在或不是文件夹：\(sourcePath)")
    }
    let skillMDPath = sourcePath + "/SKILL.md"
    guard isExistingRegularFile(skillMDPath) else {
      throw HaiyinError.invalidArgument("所选文件夹里没有找到 SKILL.md：\(sourcePath)")
    }

    // 2. 确定 Skill 名字：优先 --name，其次 SKILL.md 头部 name:，最后取文件夹名
    let resolvedName: String
    if let explicit = explicitName?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
      resolvedName = explicit
    } else if let fromFrontmatter = parseNameFromSkillMD(at: skillMDPath) {
      resolvedName = fromFrontmatter
    } else {
      resolvedName = URL(fileURLWithPath: sourcePath).lastPathComponent
    }
    try validateSkillName(resolvedName)

    // 3. 检查清单中是否已有同名但指向不同原件的登记
    let entries = loadRegistry(env: env)
    if let existing = entries.first(where: { $0.name == resolvedName }),
       !pathsReferToSameTarget(existing.sourcePath, sourcePath) {
      throw HaiyinError.invalidArgument(
        "已安装同名 Skill「\(resolvedName)」（原件：\(prettyPath(existing.sourcePath, env: env))），请先卸载或使用 --name 指定新名字"
      )
    }

    let agentsDir = agentsSkillsDir(env: env)
    let claudeDir = claudeSkillsDir(env: env)
    let agentsLink = agentsDir + "/" + resolvedName
    let claudeLink = claudeDir + "/" + resolvedName
    let openCodeDir = openCodeSkillsDir(env: env)
    let openCodeLink = openCodeDir + "/" + resolvedName

    // 4. 先检查两处目标位置，任何一处冲突都立刻拒绝，绝不覆盖、不留半成品
    let agentsNeedCreate = try checkLinkTarget(at: agentsLink, expectedSource: sourcePath, env: env)
    let claudeNeedCreate = try checkLinkTarget(at: claudeLink, expectedSource: sourcePath, env: env)
    let openCodeNeedCreate = try checkLinkTarget(at: openCodeLink, expectedSource: sourcePath, env: env)

    // 5. 确保父目录存在并创建软链接（如第二处失败则回滚第一处）
    try HaiyinPaths.ensureDir(agentsDir)
    try HaiyinPaths.ensureDir(claudeDir)
    try HaiyinPaths.ensureDir(openCodeDir)

    let fm = FileManager.default
    var createdAgents = false
    var createdClaude = false
    if agentsNeedCreate {
      try fm.createSymbolicLink(atPath: agentsLink, withDestinationPath: sourcePath)
      createdAgents = true
    }
    do {
      if claudeNeedCreate {
        try fm.createSymbolicLink(atPath: claudeLink, withDestinationPath: sourcePath)
        createdClaude = true
      }
      if openCodeNeedCreate { try fm.createSymbolicLink(atPath: openCodeLink, withDestinationPath: sourcePath) }
    } catch {
      if createdClaude { try? fm.removeItem(atPath: claudeLink) }
      if createdAgents { try? fm.removeItem(atPath: agentsLink) }
      throw error
    }

    // 6. 更新清单（写入 SQLite）
    let now = HaiyinTime.nowISO()
    let entry = RegistryEntry(name: resolvedName, sourcePath: sourcePath, installedAt: now)
    try upsertRegistryEntry(entry, env: env)
    return inspect(entry: entry, env: env)
  }

  /// 卸载指定 Skill：只删指向原件的那两个软链接，绝不删原件、绝不碰两处目录里其他东西
  @discardableResult
  public static func unlink(
    name rawName: String,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> UnlinkResult {
    let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    try validateSkillName(name)

    let entries = loadRegistry(env: env)
    guard let idx = entries.firstIndex(where: { $0.name == name }) else {
      throw HaiyinError.invalidArgument("未找到由海印安装的 Skill「\(name)」（为保护原有文件，仅卸载已登记的软链接）")
    }
    let entry = entries[idx]

    let agentsLink = agentsSkillsDir(env: env) + "/" + name
    let claudeLink = claudeSkillsDir(env: env) + "/" + name
    let openCodeLink = openCodeSkillsDir(env: env) + "/" + name

    var notes: [String] = []
    let removedAgents = try removeManagedSymlink(
      at: agentsLink,
      expectedSource: entry.sourcePath,
      label: prettyPath(agentsLink, env: env),
      notes: &notes
    )
    let removedClaude = try removeManagedSymlink(
      at: claudeLink,
      expectedSource: entry.sourcePath,
      label: prettyPath(claudeLink, env: env),
      notes: &notes
    )
    let removedOpenCode = try removeManagedSymlink(at: openCodeLink, expectedSource: entry.sourcePath, label: prettyPath(openCodeLink, env: env), notes: &notes)

    try deleteRegistryEntry(name: entry.name, env: env)

    return UnlinkResult(
      name: entry.name,
      sourcePath: entry.sourcePath,
      removedAgentsLink: removedAgents,
      removedClaudeLink: removedClaude,
      removedOpenCodeLink: removedOpenCode,
      skippedNotes: notes
    )
  }

  /// 为已登记（通常是「未找到」断链）的技能重新指定项目目录，并同步更新两处软链接
  @discardableResult
  public static func relocate(
    name rawName: String,
    to rawNewSource: String,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> SkillLinkStatus {
    let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    try validateSkillName(name)

    let expanded = HaiyinPaths.expand(rawNewSource.trimmingCharacters(in: .whitespacesAndNewlines))
    guard !expanded.isEmpty else {
      throw HaiyinError.invalidArgument("请提供新的包含 SKILL.md 的文件夹路径")
    }
    let newSource = URL(fileURLWithPath: expanded).standardizedFileURL.path
    guard isExistingDirectory(newSource) else {
      throw HaiyinError.invalidArgument("所选路径不存在或不是文件夹：\(newSource)")
    }
    guard isExistingRegularFile(newSource + "/SKILL.md") else {
      throw HaiyinError.invalidArgument("所选文件夹里没有找到 SKILL.md：\(newSource)")
    }

    let entries = loadRegistry(env: env)
    guard let idx = entries.firstIndex(where: { $0.name == name }) else {
      throw HaiyinError.invalidArgument("未找到已登记的技能「\(name)」")
    }
    let oldSource = entries[idx].sourcePath
    if pathsReferToSameTarget(oldSource, newSource) {
      return try link(sourcePath: newSource, name: name, env: env)
    }

    let agentsDir = agentsSkillsDir(env: env)
    let claudeDir = claudeSkillsDir(env: env)
    let agentsLink = agentsDir + "/" + name
    let claudeLink = claudeDir + "/" + name
    let openCodeDir = openCodeSkillsDir(env: env)
    let openCodeLink = openCodeDir + "/" + name

    // 先核对两处目标位置：缺失、指向旧原件、或已指向新原件才允许更新；真实文件夹/文件或指向无关位置则拒绝
    let agentsPlan = try planRelocateTarget(at: agentsLink, oldSource: oldSource, newSource: newSource, env: env)
    let claudePlan = try planRelocateTarget(at: claudeLink, oldSource: oldSource, newSource: newSource, env: env)
    let openCodePlan = try planRelocateTarget(at: openCodeLink, oldSource: oldSource, newSource: newSource, env: env)

    try HaiyinPaths.ensureDir(agentsDir)
    try HaiyinPaths.ensureDir(claudeDir)
    try HaiyinPaths.ensureDir(openCodeDir)

    let fm = FileManager.default
    func apply(_ plan: RelocatePlan, at linkPath: String) throws {
      switch plan {
      case .keep: return
      case .create:
        try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: newSource)
      case .replaceSymlink:
        try fm.removeItem(atPath: linkPath)
        try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: newSource)
      }
    }

    try apply(agentsPlan, at: agentsLink)
    try apply(claudePlan, at: claudeLink)
    do {
      try apply(openCodePlan, at: openCodeLink)
    } catch {
      if claudePlan == .create { try? fm.removeItem(atPath: claudeLink) }
      else if claudePlan == .replaceSymlink { try? fm.removeItem(atPath: claudeLink); try? fm.createSymbolicLink(atPath: claudeLink, withDestinationPath: oldSource) }
      // 尽量恢复第一处软链
      if agentsPlan == .create {
        try? fm.removeItem(atPath: agentsLink)
      } else if agentsPlan == .replaceSymlink {
        try? fm.removeItem(atPath: agentsLink)
        try? fm.createSymbolicLink(atPath: agentsLink, withDestinationPath: oldSource)
      }
      throw error
    }

    let updated = RegistryEntry(name: name, sourcePath: newSource, installedAt: HaiyinTime.nowISO())
    try upsertRegistryEntry(updated, env: env)
    return inspect(entry: updated, env: env)
  }

  /// 同步海印自带技能（如 `haiyin-skill`）到登记表与两处 AI 软链；
  /// App 换位置或升级后若旧软链仍指向旧包，会自动修正指向当前 App 内的资源目录。
  /// 目标位置若被用户放了真实文件夹/文件（非软链），绝不覆盖。
  @discardableResult
  public static func syncBundledSkills(
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> [SkillLinkStatus] {
    var synced: [SkillLinkStatus] = []
    for spec in BundledSkills.all {
      guard let bundledDir = BundledSkills.directory(for: spec.name, env: env) else { continue }
      if let status = try? syncSingleBundledSkill(name: spec.name, sourcePath: bundledDir, env: env) {
        synced.append(status)
      }
    }
    return synced
  }

  @discardableResult
  public static func syncSingleBundledSkill(
    name: String,
    sourcePath rawSource: String,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> SkillLinkStatus {
    let sourcePath = URL(fileURLWithPath: HaiyinPaths.expand(rawSource)).standardizedFileURL.path
    guard isExistingDirectory(sourcePath), isExistingRegularFile(sourcePath + "/SKILL.md") else {
      throw HaiyinError.invalidArgument("自带技能目录无效或缺少 SKILL.md：\(sourcePath)")
    }

    let agentsDir = agentsSkillsDir(env: env)
    let claudeDir = claudeSkillsDir(env: env)
    let openCodeDir = openCodeSkillsDir(env: env)
    let agentsLink = agentsDir + "/" + name
    let claudeLink = claudeDir + "/" + name
    let openCodeLink = openCodeDir + "/" + name
    try HaiyinPaths.ensureDir(agentsDir)
    try HaiyinPaths.ensureDir(claudeDir)
    try HaiyinPaths.ensureDir(openCodeDir)

    let fm = FileManager.default
    func syncSymlink(at linkPath: String) {
      switch inspectPath(linkPath) {
      case .missing:
        try? fm.createSymbolicLink(atPath: linkPath, withDestinationPath: sourcePath)
      case .symlink(let dest):
        let resolved = resolveLinkDestination(dest, linkPath: linkPath)
        if !pathsReferToSameTarget(resolved, sourcePath) {
          // 仅替换软链接（如 App 移动/升级后路径变化），不动真实目录或文件
          try? fm.removeItem(atPath: linkPath)
          try? fm.createSymbolicLink(atPath: linkPath, withDestinationPath: sourcePath)
        }
      case .directory, .file, .other:
        // 绝不覆盖用户真实文件或目录
        break
      }
    }

    syncSymlink(at: agentsLink)
    syncSymlink(at: claudeLink)
    syncSymlink(at: openCodeLink)

    let entries = loadRegistry(env: env)
    let now = HaiyinTime.nowISO()
    if var existing = entries.first(where: { $0.name == name }) {
      if !pathsReferToSameTarget(existing.sourcePath, sourcePath) {
        existing.sourcePath = sourcePath
        existing.installedAt = now
        try upsertRegistryEntry(existing, env: env)
      }
      return inspect(entry: existing, env: env)
    } else {
      let entry = RegistryEntry(name: name, sourcePath: sourcePath, installedAt: now)
      try upsertRegistryEntry(entry, env: env)
      return inspect(entry: entry, env: env)
    }
  }

  // MARK: - SKILL.md 头部解析

  /// 读取 SKILL.md 头部 YAML frontmatter 里的 `name:` 字段
  public static func parseNameFromSkillMD(at path: String) -> String? {
    parseFrontmatterField("name", fromSkillMDAt: path)
  }

  /// 读取 SKILL.md 头部 YAML frontmatter 里某个顶层单行字段（如 `name:`、`description:`）
  public static func parseFrontmatterField(_ key: String, fromSkillMDAt path: String) -> String? {
    guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    // 去掉可能存在的 UTF-8 BOM
    let text = raw.hasPrefix("\u{FEFF}") ? String(raw.dropFirst()) : raw
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .components(separatedBy: "\n")

    // 找到第一行非空行，确认以 frontmatter 分隔符 `---` 开头
    var i = 0
    while i < lines.count && lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
      i += 1
    }
    guard i < lines.count, lines[i].trimmingCharacters(in: .whitespaces) == "---" else {
      return nil
    }
    i += 1

    let prefix = key + ":"
    let isMetadataSubKey = key.hasPrefix("metadata.")
    let metadataSubKey = isMetadataSubKey ? String(key.dropFirst("metadata.".count)) : ""
    var inMetadata = false
    var childIndent: Int?
    while i < lines.count {
      let line = lines[i]
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed == "---" || trimmed == "..." {
        break
      }
      if isMetadataSubKey, !trimmed.isEmpty, !trimmed.hasPrefix("#") {
        let indent = line.count - line.drop(while: { $0.isWhitespace }).count
        if indent == 0 {
          inMetadata = trimmed == "metadata:" || trimmed.hasPrefix("metadata: #")
          childIndent = nil
        } else if inMetadata {
          if childIndent == nil { childIndent = indent }
          if indent == childIndent, trimmed.hasPrefix(metadataSubKey + ":") {
            let raw = String(trimmed.dropFirst((metadataSubKey + ":").count)).trimmingCharacters(in: .whitespaces)
            return unquoteYAMLValue(raw)
          }
        }
      }
      // 仅匹配顶层字段（不带前导空格，避免误读嵌套字段），支持多行块标量（>、|、>-、|-）
      if !isMetadataSubKey, line.hasPrefix(prefix) {
        let valueRaw = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        if valueRaw == "|" || valueRaw == ">" || valueRaw == "|-" || valueRaw == ">-" || valueRaw == "|+" || valueRaw == ">+" {
          let joiner = valueRaw.hasPrefix("|") ? "\n" : " "
          var blockLines: [String] = []
          var j = i + 1
          while j < lines.count {
            let next = lines[j]
            let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
            if nextTrimmed == "---" || nextTrimmed == "..." { break }
            if !next.isEmpty, !next.hasPrefix(" "), !next.hasPrefix("\t") { break }
            if !nextTrimmed.isEmpty {
              blockLines.append(nextTrimmed)
            }
            j += 1
          }
          let joined = blockLines.joined(separator: joiner).trimmingCharacters(in: .whitespacesAndNewlines)
          return joined.isEmpty ? nil : joined
        }
        if let extracted = unquoteYAMLValue(valueRaw), !extracted.isEmpty {
          return extracted
        }
      }
      i += 1
    }
    return nil
  }

  /// 检查 SKILL.md 的 frontmatter 是否成对闭合，并返回闭合后的正文文本
  public static func parseSkillMarkdownStructure(at path: String) -> (hasFrontmatter: Bool, hasClosingFence: Bool, body: String)? {
    guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    let text = raw.hasPrefix("\u{FEFF}") ? String(raw.dropFirst()) : raw
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .components(separatedBy: "\n")

    var i = 0
    while i < lines.count && lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
      i += 1
    }
    guard i < lines.count, lines[i].trimmingCharacters(in: .whitespaces) == "---" else {
      return (false, false, text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    i += 1
    while i < lines.count {
      let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
      if trimmed == "---" || trimmed == "..." {
        let body = lines[(i + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (true, true, body)
      }
      i += 1
    }
    return (true, false, "")
  }

  private static func unquoteYAMLValue(_ raw: String) -> String? {
    guard !raw.isEmpty else { return nil }
    if raw.hasPrefix("\"") {
      // 找结束双引号
      let rest = raw.dropFirst()
      if let endIdx = rest.firstIndex(of: "\"") {
        return String(rest[..<endIdx]).trimmingCharacters(in: .whitespaces)
      }
    }
    if raw.hasPrefix("'") {
      let rest = raw.dropFirst()
      if let endIdx = rest.firstIndex(of: "'") {
        return String(rest[..<endIdx]).trimmingCharacters(in: .whitespaces)
      }
    }
    // 非引号值：去掉可能的行内注释（` # ...`）
    let value: String
    if let range = raw.range(of: " #") {
      value = String(raw[..<range.lowerBound])
    } else {
      value = raw
    }
    let trimmed = value.trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? nil : trimmed
  }

  // MARK: - 内部检查与文件辅助

  private enum EntryKind {
    case missing
    case symlink(destination: String)
    case directory
    case file
    case other
  }

  /// 用 lstat 检查路径本身类型（断链也能准确识别为 .symlink，不跟随链接）
  private static func inspectPath(_ path: String) -> EntryKind {
    var st = stat()
    guard lstat(path, &st) == 0 else {
      return .missing
    }
    switch st.st_mode & S_IFMT {
    case S_IFLNK:
      let dest = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? ""
      return .symlink(destination: dest)
    case S_IFDIR:
      return .directory
    case S_IFREG:
      return .file
    default:
      return .other
    }
  }

  /// 目标路径（跟随链接）是否是已存在的目录
  private static func isExistingDirectory(_ path: String) -> Bool {
    var st = stat()
    guard stat(path, &st) == 0 else { return false }
    return (st.st_mode & S_IFMT) == S_IFDIR
  }

  /// 目标路径（跟随链接）是否是已存在的普通文件
  private static func isExistingRegularFile(_ path: String) -> Bool {
    var st = stat()
    guard stat(path, &st) == 0 else { return false }
    return (st.st_mode & S_IFMT) == S_IFREG
  }

  /// 将软链接的 destination 解析为标准化绝对路径（支持相对软链接）
  private static func resolveLinkDestination(_ destination: String, linkPath: String) -> String {
    if destination.hasPrefix("/") {
      return URL(fileURLWithPath: destination).standardizedFileURL.path
    }
    let parent = URL(fileURLWithPath: linkPath).deletingLastPathComponent()
    return parent.appendingPathComponent(destination).standardizedFileURL.path
  }

  /// 比较两个路径是否指向同一原件（兼容 /tmp 与 /private/tmp 等软链前缀，也兼容断链）
  private static func pathsReferToSameTarget(_ a: String, _ b: String) -> Bool {
    let stdA = URL(fileURLWithPath: a).standardizedFileURL.path
    let stdB = URL(fileURLWithPath: b).standardizedFileURL.path
    if stdA == stdB { return true }
    let realA = URL(fileURLWithPath: stdA).resolvingSymlinksInPath().path
    let realB = URL(fileURLWithPath: stdB).resolvingSymlinksInPath().path
    return realA == realB
  }

  private static func validateSkillName(_ name: String) throws {
    guard !name.isEmpty else {
      throw HaiyinError.invalidArgument("Skill 名字不能为空")
    }
    guard name != "." && name != ".." else {
      throw HaiyinError.invalidArgument("Skill 名字不能是「\(name)」")
    }
    let forbidden = CharacterSet(charactersIn: "/\\\0\n\r\t")
    if name.rangeOfCharacter(from: forbidden) != nil {
      throw HaiyinError.invalidArgument("Skill 名字「\(name)」包含非法路径字符，请通过 --name 指定一个合法名字")
    }
  }

  private enum RelocatePlan {
    case keep
    case create
    case replaceSymlink
  }

  private static func planRelocateTarget(
    at linkPath: String,
    oldSource: String,
    newSource: String,
    env: [String: String]
  ) throws -> RelocatePlan {
    let pretty = prettyPath(linkPath, env: env)
    switch inspectPath(linkPath) {
    case .missing:
      return .create
    case .symlink(let dest):
      let resolvedDest = resolveLinkDestination(dest, linkPath: linkPath)
      if pathsReferToSameTarget(resolvedDest, newSource) {
        return .keep
      }
      if pathsReferToSameTarget(resolvedDest, oldSource) {
        return .replaceSymlink
      }
      throw HaiyinError.invalidArgument(
        "目标位置 \(pretty) 已存在指向别处的软链接（\(prettyPath(resolvedDest, env: env))），已拒绝覆盖"
      )
    case .directory:
      throw HaiyinError.invalidArgument(
        "目标位置 \(pretty) 已存在真实文件夹（非软链接），已拒绝覆盖以保护原有内容"
      )
    case .file, .other:
      throw HaiyinError.invalidArgument(
        "目标位置 \(pretty) 已存在真实文件（非软链接），已拒绝覆盖以保护原有内容"
      )
    }
  }

  /// 检查目标软链接位置是否安全可建：返回 true 表示需要创建，false 表示已是指向同一原件的软链接
  private static func checkLinkTarget(
    at linkPath: String,
    expectedSource: String,
    env: [String: String]
  ) throws -> Bool {
    let pretty = prettyPath(linkPath, env: env)
    switch inspectPath(linkPath) {
    case .missing:
      return true
    case .symlink(let dest):
      let resolvedDest = resolveLinkDestination(dest, linkPath: linkPath)
      if pathsReferToSameTarget(resolvedDest, expectedSource) {
        return false
      }
      throw HaiyinError.invalidArgument(
        "目标位置 \(pretty) 已存在指向别处的软链接（\(prettyPath(resolvedDest, env: env))），已拒绝覆盖"
      )
    case .directory:
      throw HaiyinError.invalidArgument(
        "目标位置 \(pretty) 已存在真实文件夹（非软链接），已拒绝覆盖以保护原有内容"
      )
    case .file, .other:
      throw HaiyinError.invalidArgument(
        "目标位置 \(pretty) 已存在真实文件（非软链接），已拒绝覆盖以保护原有内容"
      )
    }
  }

  /// 安全移除由我们管理的软链接：仅当目标确实是软链接且指向原件时才删除
  private static func removeManagedSymlink(
    at linkPath: String,
    expectedSource: String,
    label: String,
    notes: inout [String]
  ) throws -> Bool {
    switch inspectPath(linkPath) {
    case .missing:
      return false
    case .symlink(let dest):
      let resolvedDest = resolveLinkDestination(dest, linkPath: linkPath)
      if pathsReferToSameTarget(resolvedDest, expectedSource) {
        try FileManager.default.removeItem(atPath: linkPath)
        return true
      }
      notes.append("\(label) 指向其他路径（\(resolvedDest)），已跳过未删")
      return false
    case .directory:
      notes.append("\(label) 是真实文件夹（非软链接），已保留未删")
      return false
    case .file, .other:
      notes.append("\(label) 是真实文件（非软链接），已保留未删")
      return false
    }
  }

  private static func inspect(entry: RegistryEntry, env: [String: String]) -> SkillLinkStatus {
    let agentsLink = agentsSkillsDir(env: env) + "/" + entry.name
    let claudeLink = claudeSkillsDir(env: env) + "/" + entry.name
    let openCodeLink = openCodeSkillsDir(env: env) + "/" + entry.name

    let (agentsOK, agentsIssue) = inspectLink(at: agentsLink, expectedSource: entry.sourcePath, env: env)
    let (claudeOK, claudeIssue) = inspectLink(at: claudeLink, expectedSource: entry.sourcePath, env: env)
    let (openCodeOK, openCodeIssue) = inspectLink(at: openCodeLink, expectedSource: entry.sourcePath, env: env)

    let sourceExists = isExistingDirectory(entry.sourcePath)
    let skillFileExists = sourceExists && isExistingRegularFile(entry.sourcePath + "/SKILL.md")
    let broken = !sourceExists

    let status: HealthStatus
    if broken {
      status = .broken
    } else if !skillFileExists {
      status = .missingSkillFile
    } else if !agentsOK || !claudeOK || !openCodeOK {
      status = .partial
    } else {
      status = .ok
    }

    return SkillLinkStatus(
      name: entry.name,
      sourcePath: entry.sourcePath,
      agentsPath: agentsLink,
      claudePath: claudeLink,
      openCodePath: openCodeLink,
      agentsLinked: agentsOK,
      claudeLinked: claudeOK,
      openCodeLinked: openCodeOK,
      agentsIssue: agentsIssue,
      claudeIssue: claudeIssue,
      openCodeIssue: openCodeIssue,
      sourceExists: sourceExists,
      skillFileExists: skillFileExists,
      broken: broken,
      status: status,
      installedAt: entry.installedAt
    )
  }

  private static func inspectLink(
    at linkPath: String,
    expectedSource: String,
    env: [String: String]
  ) -> (Bool, String?) {
    switch inspectPath(linkPath) {
    case .missing:
      return (false, "缺少软链接")
    case .symlink(let dest):
      let resolvedDest = resolveLinkDestination(dest, linkPath: linkPath)
      if pathsReferToSameTarget(resolvedDest, expectedSource) {
        return (true, nil)
      }
      return (false, "软链接指向别处：\(prettyPath(resolvedDest, env: env))")
    case .directory:
      return (false, "目标位置是真实文件夹（非软链接）")
    case .file, .other:
      return (false, "目标位置是真实文件（非软链接）")
    }
  }

  private static func openDatabase(env: [String: String]) throws -> HaiyinDatabase {
    if let raw = env[homeOverrideEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
      let home = URL(fileURLWithPath: HaiyinPaths.expand(raw)).standardizedFileURL.path
      return try HaiyinDatabase.open(path: home + "/.haiyin/haiyin.sqlite")
    }
    return try HaiyinDatabase.shared()
  }

  /// 首次迁移时检查的旧 `skills.json` 候选路径（隔离模式下严格限定在隔离目录内，绝不读真实家目录）
  private static func legacyRegistryCandidatePaths(env: [String: String]) -> [String] {
    let rawCandidates: [String]
    if let raw = env[homeOverrideEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
      let home = URL(fileURLWithPath: HaiyinPaths.expand(raw)).standardizedFileURL.path
      rawCandidates = [
        home + "/.haiyin/skills.json",
        home + "/Documents/海印/config/skills.json",
      ]
    } else if let baseOverride = env["HAIYIN_BASE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !baseOverride.isEmpty {
      rawCandidates = [
        HaiyinPaths.skillRegistryFile,
        HaiyinPaths.documentsDir + "/config/skills.json",
      ]
    } else {
      rawCandidates = [
        HaiyinPaths.skillRegistryFile,
        HaiyinPaths.home + "/Documents/海印/config/skills.json",
      ]
    }
    var seen = Set<String>()
    return rawCandidates.compactMap { path in
      let std = (path as NSString).standardizingPath
      return seen.insert(std).inserted ? std : nil
    }
  }

  private static func readLegacyRegistryEntries(env: [String: String]) -> [RegistryEntry] {
    var collected: [RegistryEntry] = []
    var seenNames = Set<String>()
    let decoder = JSONDecoder()
    for path in legacyRegistryCandidatePaths(env: env) {
      guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
            let file = try? decoder.decode(RegistryFile.self, from: data) else {
        continue
      }
      for entry in file.skills {
        guard seenNames.insert(entry.name).inserted else { continue }
        var normalized = entry
        let expanded = expandPath(entry.sourcePath, env: env)
        normalized.sourcePath = prettyPath(expanded, env: env)
        collected.append(normalized)
      }
    }
    return collected
  }

  private static func loadRegistry(env: [String: String]) -> [RegistryEntry] {
    guard let db = try? openDatabase(env: env) else {
      return []
    }
    migrateLegacyRegistryIfNeeded(database: db, env: env)
    return db.loadSkills().map { entry in
      var expanded = entry
      expanded.sourcePath = expandPath(entry.sourcePath, env: env)
      return expanded
    }
  }

  private static func upsertRegistryEntry(_ entry: RegistryEntry, env: [String: String]) throws {
    let db = try openDatabase(env: env)
    var stored = entry
    stored.sourcePath = prettyPath(entry.sourcePath, env: env)
    try db.upsertSkill(stored)
  }

  private static func deleteRegistryEntry(name: String, env: [String: String]) throws {
    let db = try openDatabase(env: env)
    try db.deleteSkill(name: name)
  }

  private static func saveRegistry(_ entries: [RegistryEntry], env: [String: String]) throws {
    let db = try openDatabase(env: env)
    let portable = entries.map { entry in
      var stored = entry
      stored.sourcePath = prettyPath(entry.sourcePath, env: env)
      return stored
    }
    try db.replaceSkills(portable)
  }
}
