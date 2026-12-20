import Foundation

/// Claude Code 多账号隔离与启动（通过 CLAUDE_CONFIG_DIR + 共享符号链接）。
public enum ClaudeAccounts {
  public static let defaultProfile = "default"
  public static let reservedNames: Set<String> = [
    "default", "mcp", "config", "doctor", "update", "upgrade", "install", "auth", "login", "logout",
    "plugin", "plugins", "agents", "setup-token", "migrate-installer", "help", "version",
  ]
  public static let perProfileEntries: Set<String> = [".claude.json", ".credentials.json", "backups"]

  static var env: [String: String] { ProcessInfo.processInfo.environment }

  public static var mainHome: URL {
    if let dir = env["HAIYIN_CLAUDE_HOME"] ?? env["CLIX_CLAUDE_HOME"], !dir.isEmpty {
      return URL(fileURLWithPath: dir)
    }
    return AccountPaths.home.appendingPathComponent(".claude")
  }

  public static var mainConfigFile: URL {
    if let file = env["HAIYIN_CLAUDE_JSON"] ?? env["CLIX_CLAUDE_JSON"], !file.isEmpty {
      return URL(fileURLWithPath: file)
    }
    return AccountPaths.home.appendingPathComponent(".claude.json")
  }

  public static func profileDir(_ name: String) -> URL {
    AccountPaths.claudeDir.appendingPathComponent(name)
  }

  public static func binary() throws -> String {
    try AccountBinary.require("claude", override: "HAIYIN_CLAUDE", fallbackOverride: "CLIX_CLAUDE")
  }

  public static func profileNames() -> [String] {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(atPath: AccountPaths.claudeDir.path) else { return [] }
    return items.filter { name in
      var isDir: ObjCBool = false
      return AccountProfileName.isValid(name)
        && fm.fileExists(atPath: profileDir(name).path, isDirectory: &isDir)
        && isDir.boolValue
    }.sorted()
  }

  public static func exists(_ name: String) -> Bool {
    profileNames().contains(name)
  }

  public static func keychainService(configDir: String?) -> String {
    guard let configDir else { return "Claude Code-credentials" }
    return "Claude Code-credentials-" + accountSha256Hex(configDir).prefix(8)
  }

  public static func keychainService(profile: String) -> String {
    profile == defaultProfile
      ? keychainService(configDir: nil)
      : keychainService(configDir: profileDir(profile).path)
  }

  public static func configFile(profile: String) -> URL {
    profile == defaultProfile
      ? mainConfigFile
      : profileDir(profile).appendingPathComponent(".claude.json")
  }

  public static func email(profile: String) -> String? {
    guard let data = try? Data(contentsOf: configFile(profile: profile)),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let account = root["oauthAccount"] as? [String: Any] else { return nil }
    return (account["emailAddress"] as? String)?.lowercased()
  }

  public static func listProfiles() -> [AccountProfileInfo] {
    let names = [defaultProfile] + profileNames()
    return names.map { name in
      let dir = name == defaultProfile ? "~/.claude" : profileDir(name).path.replacingOccurrences(of: AccountPaths.home.path, with: "~")
      var profile = AccountProfileInfo(
        tool: .claude,
        name: name,
        email: email(profile: name),
        isDefault: name == defaultProfile,
        isCurrent: name == defaultProfile,
        directory: dir
      )
      profile.plan = ClaudeCredentials.loadFile(profile: name)?.subscriptionType
      return profile
    }
  }

  public static func launch(_ args: [String]) throws -> Never {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    let claude = try binary()
    var env = ProcessInfo.processInfo.environment
    let match = try AccountManager.launchProfile(
      args.first, tool: .claude,
      profiles: AccountManager.withCachedIdentity(listProfiles(), usage: AccountUsageCache.load(.claude))
    )
    let profileName: String?
    let forwardArgs: [String]
    if let match {
      env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
      if !match.isDefault {
        try prepare(match.name)
        env["CLAUDE_CONFIG_DIR"] = profileDir(match.name).path
        profileName = match.name
      } else {
        profileName = nil
      }
      forwardArgs = Array(args.dropFirst())
    } else {
      env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
      profileName = nil
      forwardArgs = args
    }
    if WorkspaceTrust.isClaudeInteractive(forwardArgs) {
      do {
        try WorkspaceTrust.ensureClaudeWorkspaceTrust(
          directory: FileManager.default.currentDirectoryPath,
          profile: profileName,
          env: env
        )
      } catch {
        accountPrintErr("haiyin: 跳过自动信任当前目录：\(error.localizedDescription)")
      }
    }
    accountExecProgram(claude, name: "claude", forwardArgs, env: env)
  }

  public static func add(_ requested: String?, rest: [String]) throws -> Never {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    let claude = try binary()
    let name = try AccountProfileName.createDirectory(in: AccountPaths.claudeDir, tool: .claude, requested: requested, reserved: reservedNames)
    try writeInitialConfig(main: mainConfigFile, to: configFile(profile: name))
    try prepare(name)
    accountPrintErr("haiyin: 已创建 Claude 账号档案。正在启动登录流程，请在浏览器中完成授权。")
    var env = AccountConfig.environment(proxy: AccountConfig.effectiveProxy())
    env["CLAUDE_CONFIG_DIR"] = profileDir(name).path
    accountExecProgram(claude, name: "claude", ["auth", "login"] + rest, env: env)
  }

  /// 登录主账号（profileName 为 nil 或 default）或重登已有副账号（自动带当前代理）
  public static func login(_ profileName: String?, rest: [String]) throws -> Never {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    let claude = try binary()
    var env = AccountConfig.environment(proxy: AccountConfig.effectiveProxy())
    let trimmed = profileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if trimmed.isEmpty || trimmed == defaultProfile {
      env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
      accountPrintErr("haiyin: 正在登录 Claude 主账号，请在浏览器中完成授权。")
      accountExecProgram(claude, name: "claude", ["auth", "login"] + rest, env: env)
    }
    guard exists(trimmed) else {
      throw AccountError("没有名为 \(trimmed) 的 claude 档案")
    }
    try prepare(trimmed)
    env["CLAUDE_CONFIG_DIR"] = profileDir(trimmed).path
    accountPrintErr("haiyin: 正在重新登录 Claude 账号档案（\(trimmed)），请在浏览器中完成授权。")
    accountExecProgram(claude, name: "claude", ["auth", "login"] + rest, env: env)
  }

  public static func prepare(_ name: String) throws {
    let result = try AccountProfileLinks.sync(main: mainHome, profile: profileDir(name), skip: perProfileEntries)
    if !result.backedUp.isEmpty {
      accountPrintErr("haiyin: \(name) 里有和主账号冲突的内容，已备份到 backups/：\(result.backedUp.joined(separator: "、"))")
    }
  }

  /// 主账号是否已登录：`~/.claude.json` 里有 oauthAccount，或有凭据文件；都没有时再看钥匙串
  public static func isMainLoggedIn(allowKeychain: Bool = true) -> Bool {
    if email(profile: defaultProfile) != nil || ClaudeCredentials.loadFile(profile: defaultProfile) != nil { return true }
    return allowKeychain && AccountKeychain.read(service: keychainService(configDir: nil), account: nil) != nil
  }

  /// 退出主账号：先跑官方 `claude auth logout`，再兜底清凭据（钥匙串、`.credentials.json`、`.claude.json` 的 oauthAccount）。
  /// 会话记录、设置、附加账号一律不动。
  public static func logoutMain() throws {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    if let claude = try? binary() {
      var env = AccountConfig.environment(proxy: AccountConfig.effectiveProxy())
      env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
      let r = accountRunProcess(claude, ["auth", "logout"], env: env, timeout: 30)
      if r.status != 0, !r.stderrText.isEmpty {
        accountPrintErr("haiyin: claude auth logout 未成功（\(r.stderrText.trimmingCharacters(in: .whitespacesAndNewlines))），改为直接清凭据")
      }
    }
    try clearCredentials(home: mainHome, configFile: mainConfigFile, keychainService: keychainService(configDir: nil))
    AccountUsageCache.removeAccount(defaultProfile, tool: .claude)
  }

  /// 只清登录凭据：钥匙串条目、`<home>/.credentials.json`、配置文件里的 `oauthAccount`（其余字段原样保留）。
  /// 官方 logout 已清干净时这里什么也不改。单测用临时目录与假服务名。
  static func clearCredentials(home: URL, configFile: URL, keychainService service: String) throws {
    AccountKeychain.delete(service: service, account: nil)
    let fm = FileManager.default
    let cred = home.appendingPathComponent(".credentials.json")
    if fm.fileExists(atPath: cred.path) { try fm.removeItem(at: cred) }
    guard let data = try? Data(contentsOf: configFile),
          var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          root["oauthAccount"] != nil else { return }
    root.removeValue(forKey: "oauthAccount")
    let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    try out.write(to: configFile, options: .atomic)
    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configFile.path)
  }

  public static func remove(_ name: String) throws {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    guard name != defaultProfile else { throw AccountError("主账号（~/.claude）不能删除") }
    guard exists(name) else { throw AccountError("没有名为 \(name) 的 claude 档案") }
    let dir = profileDir(name)
    try AccountProfileLinks.removeProfileDir(dir)
    AccountKeychain.delete(service: keychainService(configDir: dir.path), account: nil)
  }

  private static func writeInitialConfig(main: URL, to file: URL) throws {
    guard !FileManager.default.fileExists(atPath: file.path) else { return }
    let mainObj = (try? Data(contentsOf: main)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    var out: [String: Any] = [:]
    if let servers = mainObj?["mcpServers"] as? [String: Any], !servers.isEmpty {
      out["mcpServers"] = servers
    }
    let data = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: file, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
  }
}
