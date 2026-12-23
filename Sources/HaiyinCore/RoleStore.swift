import Foundation

/// 角色语义色名（App 层映射到主题色盘）
public enum RoleColor: String, Codable, CaseIterable, Sendable {
  case rose
  case cyan
  case indigo
  case amber
  case emerald
  case purple
  case slate

  public static let defaultColor: RoleColor = .cyan

  public static func isValid(_ raw: String) -> Bool {
    let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return RoleColor(rawValue: clean) != nil
  }

  public static func normalize(_ raw: String?) -> String {
    guard let raw else { return defaultColor.rawValue }
    let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return RoleColor(rawValue: clean)?.rawValue ?? defaultColor.rawValue
  }
}

/// SQLite `roles` 表中的动态角色定义（统一替代旧版静态 `CollabRole` 枚举与 `presets.json`）。
public struct RoleRecord: Codable, Hashable, Identifiable, Sendable {
  public var id: String
  public var name: String
  public var summary: String
  /// 所属项目；`nil` 表示全局通用
  public var project: String?
  /// 语义色名：`rose` / `cyan` / `indigo` / `amber` / `emerald` / `purple` / `slate`
  public var color: String
  /// 为 true 时享受大脑置顶、`role:brain` 路由与大脑收件箱机制
  public var isBrain: Bool
  /// 关联守则文件列表（如 `["BRAIN.md"]` 或外部路径）
  public var ruleFiles: [String]
  public var prompt: String
  public var tools: [String]
  public var codexYolo: Bool
  public var enabled: Bool
  /// 内置兜底角色（`brain` / `worker`）不可删除，可编辑
  public var isBuiltin: Bool
  public var sortOrder: Int
  public var updatedAt: String

  public static let defaultTools: [String] = ["claude", "agy", "codex", "opencode"]
  public static let builtinIds: Set<String> = ["brain", "worker"]

  public var collabRole: CollabRole { CollabRole(id) }

  public init(
    id: String,
    name: String,
    summary: String = "",
    project: String? = nil,
    color: String = RoleColor.defaultColor.rawValue,
    isBrain: Bool = false,
    ruleFiles: [String] = [],
    prompt: String = "",
    tools: [String] = RoleRecord.defaultTools,
    codexYolo: Bool = true,
    enabled: Bool = true,
    isBuiltin: Bool = false,
    sortOrder: Int = 0,
    updatedAt: String = HaiyinTime.nowISO()
  ) {
    self.id = RoleStore.normalizeId(id)
    self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    self.summary = summary
    let trimmedProj = project?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.project = (trimmedProj?.isEmpty == false) ? trimmedProj : nil
    self.color = RoleColor.normalize(color)
    self.isBrain = isBrain
    self.ruleFiles = RoleStore.normalizeStringList(ruleFiles)
    self.prompt = prompt
    let cleanTools = RoleStore.normalizeStringList(tools).map { $0.lowercased() }
    self.tools = cleanTools.isEmpty ? Self.defaultTools : cleanTools
    self.codexYolo = codexYolo
    self.enabled = enabled
    self.isBuiltin = isBuiltin
    self.sortOrder = sortOrder
    self.updatedAt = updatedAt.isEmpty ? HaiyinTime.nowISO() : updatedAt
  }
}

/// 动态角色持久化仓库：读写 `~/.haiyin/haiyin.sqlite` 的 `roles` 表，
/// 首次初始化写入内置 `brain` / `worker` 并按需从 `presets.json` 迁移（不删除原文件）。
public enum RoleStore {
  private struct CacheEntry {
    var stamp: String
    var roles: [RoleRecord]
  }

  private static let cacheLock = NSLock()
  nonisolated(unsafe) private static var cacheByPath: [String: CacheEntry] = [:]
  nonisolated(unsafe) private static var initializedPaths: Set<String> = []

  /// 清空内存缓存（仅单测隔离清理用）
  public static func resetCache() {
    cacheLock.lock()
    cacheByPath.removeAll()
    initializedPaths.removeAll()
    cacheLock.unlock()
  }

  // MARK: - ID 归一化与校验

  public static func normalizeId(_ raw: String) -> String {
    raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  /// 合法角色 ID：非空、非 `none`，且只允许 `[a-z0-9_-]`
  public static func isValidRoleId(_ raw: String) -> Bool {
    let clean = normalizeId(raw)
    guard !clean.isEmpty, clean != CollabRole.none.rawValue else { return false }
    return clean.unicodeScalars.allSatisfy { s in
      (s.value >= 97 && s.value <= 122)
        || (s.value >= 48 && s.value <= 57)
        || s == "_" || s == "-"
    }
  }

  /// 将任意字符串清洗为合法 `[a-z0-9_-]` 角色 ID（用于迁移旧预设）
  static func sanitizeRoleId(_ raw: String) -> String {
    let lower = normalizeId(raw)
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
    let trimmed = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
    return trimmed
  }

  static func normalizeStringList(_ items: [String]) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for raw in items {
      let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty, seen.insert(clean).inserted else { continue }
      out.append(clean)
    }
    return out
  }

  // MARK: - 内置兜底角色与 presets.json 首次迁移

  public static func builtinDefaults(now: String = HaiyinTime.nowISO()) -> [RoleRecord] {
    [
      RoleRecord(
        id: "brain",
        name: "调度大脑",
        summary: "多 AI 协作总控角色，自动注入大脑守则。",
        project: nil,
        color: RoleColor.rose.rawValue,
        isBrain: true,
        ruleFiles: ["BRAIN.md"],
        prompt: "",
        tools: RoleRecord.defaultTools,
        codexYolo: false,
        enabled: true,
        isBuiltin: true,
        sortOrder: 0,
        updatedAt: now
      ),
      RoleRecord(
        id: "worker",
        name: "开发工人",
        summary: "代码开发与任务执行角色，自动注入工人守则。",
        project: nil,
        color: RoleColor.cyan.rawValue,
        isBrain: false,
        ruleFiles: ["WORKER.md"],
        prompt: "",
        tools: RoleRecord.defaultTools,
        codexYolo: true,
        enabled: true,
        isBuiltin: true,
        sortOrder: 1,
        updatedAt: now
      ),
    ]
  }

  private struct LegacyPresetsFile: Decodable {
    struct Entry: Decodable {
      var id: String
      var name: String?
      var summary: String?
      var enabled: Bool?
      var role: String?
      var prompt: String?
      var ruleFiles: [String]?
      var tools: [String]?
      var codexYolo: Bool?
    }
    var presets: [Entry]
  }

  /// 确保指定数据库中的 `roles` 表已完成首次初始化（表为空时写入内置默认角色并按需迁移 `presets.json`）。
  public static func ensureInitialized(
    db: HaiyinDatabase? = nil,
    presetsFile: String = HaiyinPaths.presetsFile
  ) {
    guard let database = resolveDB(db) else { return }
    cacheLock.lock()
    let alreadyInit = initializedPaths.contains(database.path)
    cacheLock.unlock()
    if alreadyInit { return }
    if database.roleCount() > 0 {
      cacheLock.lock()
      initializedPaths.insert(database.path)
      cacheLock.unlock()
      return
    }

    let now = HaiyinTime.nowISO()
    var seeded = builtinDefaults(now: now)
    var indexById: [String: Int] = ["brain": 0, "worker": 1]
    var nextOrder = seeded.count

    if let data = FileManager.default.contents(atPath: presetsFile),
       let legacy = try? JSONDecoder().decode(LegacyPresetsFile.self, from: data) {
      for item in legacy.presets {
        let rawId = normalizeId(item.id)
        if rawId == "default-brain" {
          mergeLegacyPreset(item, into: &seeded[0], forceBrain: true, now: now)
          continue
        }
        if rawId == "default-worker" {
          mergeLegacyPreset(item, into: &seeded[1], forceBrain: false, now: now)
          continue
        }

        let baseId: String = {
          if rawId == "default-qa" { return "qa" }
          let cleaned = sanitizeRoleId(item.id)
          if cleaned.isEmpty || cleaned == CollabRole.none.rawValue {
            return "role"
          }
          return cleaned
        }()

        var finalId = baseId
        if indexById[finalId] != nil {
          var suffix = 2
          while indexById["\(baseId)-\(suffix)"] != nil {
            suffix += 1
          }
          finalId = "\(baseId)-\(suffix)"
        }

        let legacyRole = CollabRole(item.role ?? "")
        let isBrain = (legacyRole == .brain)
        let color: String = {
          if isBrain { return RoleColor.rose.rawValue }
          if legacyRole == .qa || finalId == "qa" { return RoleColor.indigo.rawValue }
          return RoleColor.amber.rawValue
        }()
        let displayName = item.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rec = RoleRecord(
          id: finalId,
          name: (displayName?.isEmpty == false) ? displayName! : finalId,
          summary: item.summary ?? "",
          project: nil,
          color: color,
          isBrain: isBrain,
          ruleFiles: item.ruleFiles ?? [],
          prompt: item.prompt ?? "",
          tools: (item.tools?.isEmpty == false) ? item.tools! : RoleRecord.defaultTools,
          codexYolo: item.codexYolo ?? true,
          enabled: item.enabled ?? true,
          isBuiltin: false,
          sortOrder: nextOrder,
          updatedAt: now
        )
        indexById[finalId] = seeded.count
        seeded.append(rec)
        nextOrder += 1
      }
    }

    do {
      let inserted = try database.seedRolesIfEmpty(seeded)
      if inserted {
        invalidateCache(for: database.path)
      }
      cacheLock.lock()
      initializedPaths.insert(database.path)
      cacheLock.unlock()
    } catch {
      // 首次初始化失败时静默兜底，由后续读取走内置默认列表
    }
  }

  private static func mergeLegacyPreset(
    _ item: LegacyPresetsFile.Entry,
    into target: inout RoleRecord,
    forceBrain: Bool,
    now: String
  ) {
    if let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
      target.name = name
    }
    if let summary = item.summary {
      target.summary = summary
    }
    if let prompt = item.prompt {
      target.prompt = prompt
    }
    if let ruleFiles = item.ruleFiles {
      target.ruleFiles = normalizeStringList(ruleFiles)
    }
    if let tools = item.tools, !tools.isEmpty {
      target.tools = normalizeStringList(tools).map { $0.lowercased() }
    }
    if let codexYolo = item.codexYolo {
      target.codexYolo = codexYolo
    }
    if let enabled = item.enabled {
      target.enabled = enabled
    }
    target.isBrain = forceBrain
    target.isBuiltin = true
    target.updatedAt = now
  }

  // MARK: - 查询与读写 API

  /// 列出角色。若指定 `project`，返回该项目专属角色（置前）+ 全局角色（当 `includeGlobal == true`）；未指定则返回全部。
  public static func list(
    project: String? = nil,
    includeGlobal: Bool = true,
    db: HaiyinDatabase? = nil,
    presetsFile: String = HaiyinPaths.presetsFile
  ) -> [RoleRecord] {
    let all = loadAll(db: db, presetsFile: presetsFile)
    let cleanProject = project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !cleanProject.isEmpty else {
      return all
    }
    let targetLow = cleanProject.lowercased()
    let projectRoles = all.filter { ($0.project?.lowercased() ?? "") == targetLow }
    if !includeGlobal {
      return projectRoles
    }
    let globalRoles = all.filter { ($0.project ?? "").isEmpty }
    return projectRoles + globalRoles
  }

  public static func get(
    id: String,
    db: HaiyinDatabase? = nil,
    presetsFile: String = HaiyinPaths.presetsFile
  ) -> RoleRecord? {
    let clean = normalizeId(id)
    guard !clean.isEmpty, clean != CollabRole.none.rawValue else { return nil }
    return loadAll(db: db, presetsFile: presetsFile).first(where: { $0.id == clean })
  }

  /// 新增或更新角色记录。
  @discardableResult
  public static func upsert(
    _ role: RoleRecord,
    db: HaiyinDatabase? = nil,
    presetsFile: String = HaiyinPaths.presetsFile
  ) throws -> RoleRecord {
    guard let database = resolveDB(db) else {
      throw HaiyinError.invalidArgument("无法打开海印数据库")
    }
    ensureInitialized(db: database, presetsFile: presetsFile)

    let cleanId = normalizeId(role.id)
    guard isValidRoleId(cleanId) else {
      throw HaiyinError.invalidArgument("角色 ID「\(role.id)」不合法：只允许小写字母、数字、下划线或连字符，且不能为 none")
    }
    let cleanName = role.name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanName.isEmpty else {
      throw HaiyinError.invalidArgument("角色中文显示名不能为空")
    }

    let existing = database.loadRole(id: cleanId)
    var normalized = role
    normalized.id = cleanId
    normalized.name = cleanName
    let trimmedProj = role.project?.trimmingCharacters(in: .whitespacesAndNewlines)
    normalized.project = (trimmedProj?.isEmpty == false) ? trimmedProj : nil
    normalized.color = RoleColor.normalize(role.color)
    normalized.ruleFiles = normalizeStringList(role.ruleFiles)
    let cleanTools = normalizeStringList(role.tools).map { $0.lowercased() }
    normalized.tools = cleanTools.isEmpty ? RoleRecord.defaultTools : cleanTools
    normalized.isBuiltin = existing?.isBuiltin ?? RoleRecord.builtinIds.contains(cleanId)
    normalized.updatedAt = HaiyinTime.nowISO()

    try database.upsertRole(normalized)
    invalidateCache(for: database.path)
    return normalized
  }

  /// 删除角色（禁止删除内置角色 `brain` / `worker`）。
  public static func delete(
    id: String,
    db: HaiyinDatabase? = nil,
    presetsFile: String = HaiyinPaths.presetsFile
  ) throws {
    guard let database = resolveDB(db) else {
      throw HaiyinError.invalidArgument("无法打开海印数据库")
    }
    ensureInitialized(db: database, presetsFile: presetsFile)

    let cleanId = normalizeId(id)
    guard !cleanId.isEmpty else {
      throw HaiyinError.invalidArgument("请指定要删除的角色 ID")
    }
    if RoleRecord.builtinIds.contains(cleanId) {
      throw HaiyinError.invalidArgument("内置角色「\(cleanId)」不可删除（可编辑）")
    }
    guard let existing = database.loadRole(id: cleanId) else {
      throw HaiyinError.invalidArgument("找不到角色「\(cleanId)」")
    }
    if existing.isBuiltin {
      throw HaiyinError.invalidArgument("内置角色「\(cleanId)」不可删除（可编辑）")
    }
    try database.deleteRole(id: cleanId)
    invalidateCache(for: database.path)
  }

  // MARK: - 大脑能力与显示名判定

  /// 判断角色是否具备大脑能力（`.brain` 静态快速返回 `true`；可传入已加载角色列表避免重复查库）。
  public static func isBrain(
    _ role: CollabRole,
    roles: [RoleRecord]? = nil,
    db: HaiyinDatabase? = nil
  ) -> Bool {
    if role == .brain { return true }
    if role == .none { return false }
    if let roles {
      return roles.first(where: { $0.id == role.rawValue })?.isBrain == true
    }
    return get(id: role.rawValue, db: db)?.isBrain == true
  }

  /// 获取角色显示名（优先查 `RoleStore`，未命中时内置角色兜底，否则回落 `rawValue`）。
  public static func displayLabel(
    for role: CollabRole,
    roles: [RoleRecord]? = nil,
    db: HaiyinDatabase? = nil
  ) -> String {
    if role == .none { return "普通" }
    let hit: RoleRecord? = {
      if let roles {
        return roles.first(where: { $0.id == role.rawValue })
      }
      return get(id: role.rawValue, db: db)
    }()
    if let name = hit?.name, !name.isEmpty {
      return name
    }
    switch role {
    case .brain: return "大脑"
    case .worker: return "工人"
    case .qa: return "验收员"
    default: return role.rawValue
    }
  }

  // MARK: - 开场白 / 守则拼接辅助（供 CLI 与 App 共用）

  /// 将守则文件名或外部路径解析为绝对路径。
  public static func resolveRulePath(_ ref: String, rulesDir: String = HaiyinPaths.rulesDir) -> String {
    let clean = ref.trimmingCharacters(in: .whitespacesAndNewlines)
    if clean.hasPrefix("~/") || clean.hasPrefix("/") {
      return HaiyinPaths.expand(clean)
    }
    let stripped = clean.hasPrefix("/") ? String(clean.dropFirst()) : clean
    return rulesDir + "/" + stripped
  }

  /// 按角色定义生成默认开场白（守则路径 + 角色提示词）。
  public static func renderOpeningPrompt(
    for role: RoleRecord,
    rulesDir: String = HaiyinPaths.rulesDir
  ) -> String {
    var sections: [String] = []
    let rulePaths = role.ruleFiles.map { HaiyinPaths.pretty(resolveRulePath($0, rulesDir: rulesDir)) }
    let customPrompt = role.prompt.trimmingCharacters(in: .whitespacesAndNewlines)

    if !rulePaths.isEmpty {
      let joined = rulePaths.joined(separator: " 和 ")
      sections.append("请先阅读 \(joined) 并严格遵守其中的全部守则。")
    }
    if !customPrompt.isEmpty {
      sections.append(customPrompt)
    }
    return sections.joined(separator: "\n\n")
  }

  /// 按角色 ID 查找并生成默认开场提示（供 `haiyin start` 未手传开场白时使用）。
  public static func defaultOpeningPrompt(
    for role: CollabRole,
    db: HaiyinDatabase? = nil,
    rulesDir: String = HaiyinPaths.rulesDir
  ) -> String {
    if role == .none { return "" }
    if let rec = get(id: role.rawValue, db: db) {
      return renderOpeningPrompt(for: rec, rulesDir: rulesDir)
    }
    if role == .qa {
      return "请按 \(HaiyinPaths.pretty(resolveRulePath("QA.md", rulesDir: rulesDir))) 开场"
    }
    return ""
  }

  // MARK: - 内部读取与缓存

  private static func resolveDB(_ db: HaiyinDatabase?) -> HaiyinDatabase? {
    if let db { return db }
    return try? HaiyinDatabase.shared()
  }

  private static func loadAll(
    db: HaiyinDatabase?,
    presetsFile: String
  ) -> [RoleRecord] {
    guard let database = resolveDB(db) else {
      return builtinDefaults()
    }
    ensureInitialized(db: database, presetsFile: presetsFile)
    let stamp = database.changeStamp()

    cacheLock.lock()
    if let cached = cacheByPath[database.path], cached.stamp == stamp {
      let roles = cached.roles
      cacheLock.unlock()
      return roles
    }
    cacheLock.unlock()

    let rows = database.loadRoles()
    cacheLock.lock()
    cacheByPath[database.path] = CacheEntry(stamp: stamp, roles: rows)
    cacheLock.unlock()
    return rows
  }

  private static func invalidateCache(for path: String) {
    cacheLock.lock()
    cacheByPath.removeValue(forKey: path)
    cacheLock.unlock()
  }
}
