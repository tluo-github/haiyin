import Foundation

/// 单个 AI 工具账号档案的结构化描述（App 与 haiyin 共用，彻底告别纯文本正则解析）
public struct AccountProfileInfo: Codable, Hashable, Identifiable, Sendable {
  public var tool: AccountTool
  public var name: String
  public var email: String?
  public var isDefault: Bool
  public var isCurrent: Bool
  public var directory: String?
  public var updatedAt: Date?
  public var plan: String? = nil

  private enum CodingKeys: String, CodingKey {
    case tool, name, email, isDefault, isCurrent, directory, updatedAt
  }

  public var id: String { "\(tool.rawValue)|\(name)" }
  public var loginEmail: String? { Self.normalizedEmail(email) }

  static func normalizedEmail(_ value: String?) -> String? {
    guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
          !value.contains(where: \.isWhitespace) else { return nil }
    let parts = value.split(separator: "@", omittingEmptySubsequences: false)
    guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
    return value
  }

  private var emailAndPlan: String {
    "\(loginEmail ?? "未登录") · \(plan ?? "套餐未知")"
  }

  public func displayName(in profiles: [AccountProfileInfo]) -> String {
    guard let email = loginEmail else { return "未登录" }
    let duplicates = profiles.filter { $0.loginEmail?.caseInsensitiveCompare(email) == .orderedSame }
    return duplicates.count > 1 ? emailAndPlan : email
  }

  /// 先认旧档案名，再认完整邮箱或列表里的「邮箱 · 套餐」。重名时请调用方补充信息。
  public static func find(_ raw: String, in profiles: [AccountProfileInfo], allowAgyShorthand: Bool = false) throws -> AccountProfileInfo? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let key = trimmed.lowercased()
    guard !key.isEmpty else { return nil }
    if let exact = profiles.first(where: { $0.name == trimmed }) { return exact }
    let names = profiles.filter { $0.name.lowercased() == key }
    if names.count == 1 { return names[0] }
    let emails = profiles.filter {
      $0.loginEmail?.lowercased() == key || ($0.loginEmail != nil && $0.emailAndPlan.lowercased() == key)
    }
    if emails.count == 1 { return emails[0] }
    if emails.count > 1 {
      let choices = Set(emails.map { $0.displayName(in: profiles) }).sorted()
      throw AccountError("有多个档案匹配该邮箱，请指定「邮箱 · 套餐」或内部档案名。可选：\(choices.joined(separator: "、"))")
    }
    guard allowAgyShorthand, names.isEmpty, !key.contains("@") else { return nil }
    for matches in [
      profiles.filter { $0.name.lowercased().hasPrefix(key) },
      profiles.filter { $0.loginEmail?.lowercased().hasPrefix(key) == true },
      profiles.filter { $0.loginEmail?.lowercased().contains(key) == true },
    ] where matches.count == 1 {
      return matches[0]
    }
    return nil
  }

  public init(
    tool: AccountTool,
    name: String,
    email: String? = nil,
    isDefault: Bool = false,
    isCurrent: Bool = false,
    directory: String? = nil,
    updatedAt: Date? = nil
  ) {
    self.tool = tool
    self.name = name
    self.email = email
    self.isDefault = isDefault
    self.isCurrent = isCurrent
    self.directory = directory
    self.updatedAt = updatedAt
  }
}

public struct AccountListSnapshot: Codable, Hashable, Sendable {
  public var claude: [AccountProfileInfo]
  public var codex: [AccountProfileInfo]
  public var agy: [AccountProfileInfo]
  public var agyCurrentProfile: String?
  public var agyHasUnsavedLogin: Bool
  public var proxy: String
  public var proxyFromEnv: Bool
  public var lmStudio: LMStudioConfig

  public func profiles(for tool: AccountTool) -> [AccountProfileInfo] {
    switch tool {
    case .claude: claude
    case .codex: codex
    case .agy: agy
    }
  }

  private enum CodingKeys: String, CodingKey {
    case claude, codex, agy, agyCurrentProfile, agyHasUnsavedLogin, proxy, proxyFromEnv, lmStudio
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.claude = try c.decode([AccountProfileInfo].self, forKey: .claude)
    self.codex = try c.decode([AccountProfileInfo].self, forKey: .codex)
    self.agy = try c.decode([AccountProfileInfo].self, forKey: .agy)
    self.agyCurrentProfile = try c.decodeIfPresent(String.self, forKey: .agyCurrentProfile)
    self.agyHasUnsavedLogin = try c.decode(Bool.self, forKey: .agyHasUnsavedLogin)
    self.proxy = try c.decode(String.self, forKey: .proxy)
    self.proxyFromEnv = try c.decode(Bool.self, forKey: .proxyFromEnv)
    self.lmStudio = try c.decodeIfPresent(LMStudioConfig.self, forKey: .lmStudio) ?? LMStudioConfig()
  }

  public init(
    claude: [AccountProfileInfo],
    codex: [AccountProfileInfo],
    agy: [AccountProfileInfo],
    agyCurrentProfile: String?,
    agyHasUnsavedLogin: Bool,
    proxy: String,
    proxyFromEnv: Bool,
    lmStudio: LMStudioConfig = LMStudioConfig()
  ) {
    self.claude = claude
    self.codex = codex
    self.agy = agy
    self.agyCurrentProfile = agyCurrentProfile
    self.agyHasUnsavedLogin = agyHasUnsavedLogin
    self.proxy = proxy
    self.proxyFromEnv = proxyFromEnv
    self.lmStudio = lmStudio
  }
}

/// AccountCore 统一高层入口（严格遵守惰性唤醒原则：默认不碰钥匙串、不联网）。
public enum AccountManager {

  /// 本机是否已启用多账号或代理配置（纯文件检查，绝不碰钥匙串、不联网）
  public static func hasMultiAccountOrProxySetup() -> Bool {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    if !ClaudeAccounts.profileNames().isEmpty { return true }
    if !CodexAccounts.profileNames().isEmpty { return true }
    if !AgyProfileStore.load().profiles.isEmpty { return true }
    if !AccountConfig.effectiveProxy().isEmpty { return true }
    return false
  }

  /// 检测本机安装了哪些 AI CLI（纯可执行文件存在性检查，不运行子进程）
  public static func installedTools() -> [AccountTool] {
    var out: [AccountTool] = []
    if AccountBinary.find("claude", override: "HAIYIN_CLAUDE", fallbackOverride: "CLIX_CLAUDE") != nil {
      out.append(.claude)
    }
    if AccountBinary.find("agy", override: "HAIYIN_AGY", fallbackOverride: "CLIX_AGY") != nil {
      out.append(.agy)
    }
    if AccountBinary.find("codex", override: "HAIYIN_CODEX", fallbackOverride: "CLIX_CODEX") != nil {
      out.append(.codex)
    }
    return out
  }

  /// 读取全部账号档案。App 默认传 `checkKeychain: false`（零钥匙串弹窗、零延迟）。
  public static func listAll(checkKeychain: Bool = false) -> AccountListSnapshot {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    let claude = ClaudeAccounts.listProfiles()
    let codex = CodexAccounts.listProfiles(checkKeychain: checkKeychain)
    let agy = AgyAccounts.listProfiles(checkKeychain: checkKeychain)
    let env = ProcessInfo.processInfo.environment
    let fromEnv = env["HAIYIN_PROXY"] != nil || env["CLIX_PROXY"] != nil
    let config = AccountConfig.load()
    let proxy = AccountConfig.effectiveProxy(env: env, config: config)
    return AccountListSnapshot(
      claude: claude,
      codex: codex,
      agy: agy.profiles,
      agyCurrentProfile: agy.currentKeychainName,
      agyHasUnsavedLogin: agy.hasUnsavedLogin,
      proxy: proxy,
      proxyFromEnv: fromEnv,
      lmStudio: config.lmStudio
    )
  }

  /// 用本地缓存补上套餐。Codex 凭据存在钥匙串时，界面可显示此前缓存的邮箱。
  public static func withCachedIdentity(
    _ profiles: [AccountProfileInfo], usage: ToolUsageReport?, allowCachedEmail: Bool = false
  ) -> [AccountProfileInfo] {
    profiles.map { profile in
      var result = profile
      guard let cached = usage?.accounts.first(where: { $0.profile == profile.name }) else { return result }
      if allowCachedEmail && profile.tool == .codex && profile.email == nil {
        result.email = AccountProfileInfo.normalizedEmail(cached.email)
      }
      if let email = result.loginEmail,
         cached.email?.caseInsensitiveCompare(email) == .orderedSame, let plan = cached.plan, !plan.isEmpty {
        result.plan = result.plan ?? plan
      }
      return result
    }
  }

  public static func profileForRemoval(
    _ selector: String, tool: AccountTool
  ) throws -> (profile: AccountProfileInfo, displayName: String) {
    let profiles: [AccountProfileInfo]
    switch tool {
    case .claude:
      profiles = withCachedIdentity(ClaudeAccounts.listProfiles(), usage: AccountUsageCache.load(.claude))
    case .codex:
      profiles = CodexAccounts.selectionProfiles(selector)
    case .agy:
      profiles = AgyAccounts.selectionProfiles()
    }
    guard let profile = try AccountProfileInfo.find(selector, in: profiles) else {
      throw AccountError("找不到指定的 \(tool.rawValue) 账号：\(selector)")
    }
    return (profile, profile.displayName(in: profiles))
  }

  /// 会话路径能认出隔离档案时优先用它，其次读成员登记。无登记时按工具取默认账号。
  public static func sessionProfile(
    tool: AccountTool, account: String?, paths: [String], profiles: [AccountProfileInfo], currentAgy: String?
  ) -> AccountProfileInfo? {
    let directory = AccountPaths.rootDir.appendingPathComponent(tool.rawValue, isDirectory: true)
    let roots = [directory.path, directory.standardizedFileURL.path, directory.resolvingSymlinksInPath().path]
      .map { $0 + "/" }
    for path in paths {
      let expanded = (path as NSString).expandingTildeInPath
      guard let root = roots.first(where: { expanded.hasPrefix($0) }),
            let name = expanded.dropFirst(root.count).split(separator: "/").first else { continue }
      if let match = profiles.first(where: { $0.name == name }) { return match }
    }
    if let account = account?.trimmingCharacters(in: .whitespacesAndNewlines),
       !account.isEmpty, !(tool == .agy && account == "default") {
      return try? AccountProfileInfo.find(account, in: profiles, allowAgyShorthand: tool == .agy)
    }
    if tool == .agy {
      return profiles.first { $0.isCurrent || $0.name == currentAgy }
    }
    return profiles.first(where: \.isDefault)
  }

  static func launchProfile(
    _ first: String?, tool: AccountTool, profiles: @autoclosure () -> [AccountProfileInfo]
  ) throws -> AccountProfileInfo? {
    guard let first, !first.hasPrefix("-") else { return nil }
    let match = try AccountProfileInfo.find(first, in: profiles(), allowAgyShorthand: tool == .agy)
    let email = first.components(separatedBy: " · ").first
    if match == nil, AccountProfileInfo.normalizedEmail(email) != nil {
      throw AccountError("找不到这个 \(tool.rawValue) 登录邮箱：\(first)。作为原工具参数时，请在前面加 --。")
    }
    return match
  }

  /// 读取本地已有缓存的额度（纯读磁盘，绝不发网络请求、不碰钥匙串，给 App 卡片展示用）
  public static func loadCachedUsage() -> [AccountTool: ToolUsageReport] {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    var map: [AccountTool: ToolUsageReport] = [:]
    for tool in AccountTool.allCases {
      if let report = AccountUsageCache.load(tool) {
        map[tool] = report
      }
    }
    return map
  }

  /// 主动拉取指定工具的额度报告（带缓存与并发锁；Claude OAuth usage 接口限流极严，非强制时至少复用 10 分钟缓存）
  public static func fetchUsage(tools: [AccountTool] = AccountTool.allCases, maxAge: TimeInterval = 90) throws -> [(AccountTool, ToolUsageReport)] {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    var reports: [(AccountTool, ToolUsageReport)] = []
    for tool in tools {
      switch tool {
      case .claude:
        let claudeAge = maxAge > 0 ? max(maxAge, 600) : 0
        reports.append((.claude, try ClaudeUsageCollector.report(maxAge: claudeAge)))
      case .agy: reports.append((.agy, try AgyUsageCollector.report(maxAge: maxAge)))
      case .codex: reports.append((.codex, try CodexUsageCollector.report(maxAge: maxAge)))
      }
    }
    return reports
  }

  public static func setProxy(_ url: String) throws {
    let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
    guard AccountConfig.isValidProxy(trimmed) else {
      throw AccountError("代理地址格式不对，应为 http://主机:端口 或 socks5://主机:端口")
    }
    var cfg = AccountConfig.load()
    cfg.proxy = trimmed
    try cfg.save()
  }

  public static func turnOffProxy() throws {
    var cfg = AccountConfig.load()
    cfg.proxy = ""
    try cfg.save()
  }

  public static func lmStudioConfig() -> LMStudioConfig {
    AccountConfig.load().lmStudio
  }

  @discardableResult
  public static func setLMStudio(
    enabled: Bool? = nil,
    baseURL: String? = nil,
    defaultModel: String? = nil,
    preferredContextLength: Int? = nil
  ) throws -> LMStudioConfig {
    var cfg = AccountConfig.load()
    if let baseURL {
      let normalized = LMStudioConfig.normalizedBaseURL(baseURL)
      guard LMStudioConfig.isValidLocalURL(normalized) else {
        throw AccountError("LM Studio 地址仅允许本机回环地址（如 http://127.0.0.1:1234）")
      }
      cfg.lmStudio.baseURL = normalized
    }
    if let enabled {
      cfg.lmStudio.enabled = enabled
    }
    if let defaultModel {
      cfg.lmStudio.defaultModel = defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let preferredContextLength {
      cfg.lmStudio.preferredContextLength = max(4096, preferredContextLength)
    }
    try cfg.save()
    return cfg.lmStudio
  }

  public static func customAPIProviders() -> [CustomAPIProvider] {
    let cfg = AccountConfig.load()
    if !cfg.customAPIProvidersInitialized && cfg.customAPIProviders.isEmpty {
      return CustomAPIProvider.defaultPresets
    }
    return cfg.customAPIProviders
  }

  private static func materializeCustomProviders(in cfg: inout AccountConfig) {
    if !cfg.customAPIProvidersInitialized && cfg.customAPIProviders.isEmpty {
      cfg.customAPIProviders = CustomAPIProvider.defaultPresets
    }
    cfg.customAPIProvidersInitialized = true
  }

  @discardableResult
  public static func saveCustomAPIProvider(
    id: String? = nil,
    name: String,
    baseURL: String,
    models: [String],
    apiKey: String? = nil,
    enabled: Bool = true
  ) throws -> CustomAPIProvider {
    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanName.isEmpty else { throw AccountError("请输入供应商名称") }
    let cleanURL = CustomAPIProvider.normalizedBaseURL(baseURL)
    guard CustomAPIProvider.isValidBaseURL(cleanURL) else {
      throw AccountError("请输入有效的 Base URL（以 http:// 或 https:// 开头）")
    }
    let cleanModels = CustomAPIProvider.normalizedModels(models)
    guard !cleanModels.isEmpty else {
      throw AccountError("请至少填写一个模型 ID")
    }

    var cfg = AccountConfig.load()
    materializeCustomProviders(in: &cfg)
    let resolvedID: String
    if let id, !id.isEmpty, cfg.customAPIProviders.contains(where: { $0.id == id }) {
      resolvedID = id
    } else {
      let existing = Set(cfg.customAPIProviders.map(\.id))
      resolvedID = CustomAPIProvider.makeID(from: cleanName, existing: existing)
    }

    if let rawKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKey.isEmpty {
      try APIKeyStore.saveKey(rawKey, for: resolvedID)
    }

    let provider = CustomAPIProvider(
      id: resolvedID,
      name: cleanName,
      baseURL: cleanURL,
      models: cleanModels,
      enabled: enabled
    )
    if let idx = cfg.customAPIProviders.firstIndex(where: { $0.id == resolvedID }) {
      cfg.customAPIProviders[idx] = provider
    } else {
      cfg.customAPIProviders.append(provider)
    }
    try cfg.save()
    return provider
  }

  public static func removeCustomAPIProvider(id: String) throws {
    var cfg = AccountConfig.load()
    materializeCustomProviders(in: &cfg)
    cfg.customAPIProviders.removeAll { $0.id == id }
    try cfg.save()
    APIKeyStore.removeKey(for: id)
  }

  /// 定位内置 `haiyin` 可执行文件路径（用于拼装启动命令）
  public static func haiyinCLIBinary() -> String? {
    let fm = FileManager.default
    let candidates = [
      AccountPaths.home.appendingPathComponent(".haiyin/bin/haiyin").path,
      Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/haiyin").path,
    ]
    return candidates.first { fm.isExecutableFile(atPath: $0) }
  }
}
