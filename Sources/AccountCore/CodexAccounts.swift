import Darwin
import Foundation

/// OpenAI Codex CLI 多账号隔离、daemon 代理检查与启动（通过 CODEX_HOME）。
public enum CodexAccounts {
  public static let defaultProfile = "default"
  public static let keychainService = "Codex Auth"
  public static let reservedNames: Set<String> = [
    "default", "agents", "exec", "e", "review", "login", "logout", "mcp", "plugin",
    "app-server", "remote-control", "app", "completion", "update", "doctor", "sandbox",
    "debug", "apply", "a", "resume", "queue", "archive", "delete", "migrate-rollouts",
    "migrate-nfs-db", "unarchive", "fork", "cloud", "exec-server", "features", "help", "version",
  ]
  public static let perProfileEntries: Set<String> = [
    "auth.json", "auth.json.lock", "auth.lock", "login.lock",
    ".credentials.json", "gateway_oauth.json", "gateway_oauth.lock",
    "secrets", "file-store.lock", "secrets-store.lock",
    "app-server-control", "app-server-daemon", "ipc",
    "models_cache.json", "cache", "tmp", ".tmp", "installation_id",
    "backups",
  ]

  static var env: [String: String] { ProcessInfo.processInfo.environment }

  public static var mainHome: URL {
    if let dir = env["HAIYIN_CODEX_HOME"] ?? env["CLIX_CODEX_HOME"], !dir.isEmpty {
      return URL(fileURLWithPath: dir)
    }
    return AccountPaths.home.appendingPathComponent(".codex")
  }

  public static func profileDir(_ name: String) -> URL {
    AccountPaths.codexDir.appendingPathComponent(name)
  }

  public static func homeDir(profile: String) -> URL {
    profile == defaultProfile ? mainHome : profileDir(profile)
  }

  public static func binary() throws -> String {
    try AccountBinary.require("codex", override: "HAIYIN_CODEX", fallbackOverride: "CLIX_CODEX")
  }

  public static func profileNames() -> [String] {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(atPath: AccountPaths.codexDir.path) else { return [] }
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

  public static func keychainAccount(codexHome: URL) -> String {
    let canonical = codexHome.resolvingSymlinksInPath().standardizedFileURL.path
    return "cli|" + accountSha256Hex(canonical).prefix(16)
  }

  public static func launchEnvironment(
    profile: String?,
    base: [String: String] = ProcessInfo.processInfo.environment,
    proxy: String = AccountConfig.effectiveProxy()
  ) -> [String: String] {
    var env = AccountConfig.environment(base: base, proxy: proxy)
    if let profile {
      env["CODEX_HOME"] = profileDir(profile).path
    } else {
      env.removeValue(forKey: "CODEX_HOME")
    }
    return env
  }

  public static func listProfiles(checkKeychain: Bool = false) -> [AccountProfileInfo] {
    let names = [defaultProfile] + profileNames()
    return names.map { name in
      let dir = name == defaultProfile ? "~/.codex" : profileDir(name).path.replacingOccurrences(of: AccountPaths.home.path, with: "~")
      let cred = CodexCredentials.load(profile: name, allowKeychain: checkKeychain)
      let label: String? = cred?.email ?? (cred?.apiKey != nil ? "（API Key）" : (cred?.accessToken != nil ? "（ChatGPT）" : nil))
      var profile = AccountProfileInfo(
        tool: .codex,
        name: name,
        email: label,
        isDefault: name == defaultProfile,
        isCurrent: name == defaultProfile,
        directory: dir
      )
      profile.plan = cred?.plan
      return profile
    }
  }

  public static func launch(_ args: [String]) throws -> Never {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    let codex = try binary()
    let proxy = AccountConfig.effectiveProxy()
    let profile: String?
    let forwardArgs: [String]
    if let match = try AccountManager.launchProfile(args.first, tool: .codex, profiles: selectionProfiles(args.first)) {
      profile = match.isDefault ? nil : match.name
      if let profile { try prepare(profile) }
      forwardArgs = Array(args.dropFirst())
    } else {
      profile = nil
      forwardArgs = args
    }
    let env = launchEnvironment(profile: profile, proxy: proxy)
    let skipDaemonCheck = forwardArgs.first == "app-server"
      || forwardArgs.first == "help"
      || forwardArgs.contains("--no-daemon")
      || forwardArgs.contains("--help") || forwardArgs.contains("-h")
      || forwardArgs.contains("--version") || forwardArgs.contains("-V")
    if !proxy.isEmpty, !skipDaemonCheck {
      let home = homeDir(profile: profile ?? defaultProfile)
      CodexDaemon.ensureProxy(codexHome: home, codex: codex, env: env, proxy: proxy)
    }
    let launchArgs = WorkspaceTrust.codexLaunchArgs(forwardArgs)
    accountExecProgram(codex, name: "codex", launchArgs, env: env)
  }

  static func selectionProfiles(_ selector: String?) -> [AccountProfileInfo] {
    let checkKeychain = selector?.contains("@") == true
    return AccountManager.withCachedIdentity(
      listProfiles(checkKeychain: checkKeychain), usage: AccountUsageCache.load(.codex)
    )
  }

  public static func add(_ requested: String?, rest: [String]) throws -> Never {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    let codex = try binary()
    let name = try AccountProfileName.createDirectory(in: AccountPaths.codexDir, tool: .codex, requested: requested, reserved: reservedNames)
    try prepare(name)
    accountPrintErr("haiyin: 已创建 Codex 账号档案。正在启动 codex login，请登录要添加的账号。")
    let env = launchEnvironment(profile: name)
    accountExecProgram(codex, name: "codex", ["login"] + rest, env: env)
  }

  /// 登录主账号（profileName 为 nil 或 default）或重登已有副账号（自动带当前代理）
  public static func login(_ profileName: String?, rest: [String]) throws -> Never {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    let codex = try binary()
    let trimmed = profileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if trimmed.isEmpty || trimmed == defaultProfile {
      accountPrintErr("haiyin: 正在登录 Codex 主账号（~/.codex），请在浏览器中完成授权。")
      let env = launchEnvironment(profile: nil)
      accountExecProgram(codex, name: "codex", ["login"] + rest, env: env)
    }
    guard exists(trimmed) else {
      throw AccountError("没有名为 \(trimmed) 的 codex 档案")
    }
    try prepare(trimmed)
    accountPrintErr("haiyin: 正在重新登录 Codex 账号档案（\(trimmed)），请在浏览器中完成授权。")
    let env = launchEnvironment(profile: trimmed)
    accountExecProgram(codex, name: "codex", ["login"] + rest, env: env)
  }

  public static func prepare(_ name: String) throws {
    let result = try AccountProfileLinks.sync(main: mainHome, profile: profileDir(name), skip: perProfileEntries)
    if !result.backedUp.isEmpty {
      accountPrintErr("haiyin: \(name) 里有和主账号冲突的内容，已备份到 backups/：\(result.backedUp.joined(separator: "、"))")
    }
  }

  /// 主账号是否已登录：`auth.json` 能解析，或钥匙串里有本目录的条目（keyring 存法）
  public static func isMainLoggedIn(allowKeychain: Bool = true) -> Bool {
    CodexCredentials.load(profile: defaultProfile, allowKeychain: allowKeychain) != nil
  }

  /// 退出主账号（~/.codex）：先跑官方 `codex logout`，再兜底删 `auth.json` 和本目录的钥匙串条目。
  /// 会话记录、config.toml、附加账号一律不动。
  public static func logoutMain() throws {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    let home = mainHome
    if let codex = try? binary() {
      var env = launchEnvironment(profile: nil)
      if env["HAIYIN_CODEX_HOME"] != nil || env["CLIX_CODEX_HOME"] != nil { env["CODEX_HOME"] = home.path }
      let r = accountRunProcess(codex, ["logout"], env: env, timeout: 30)
      if r.status != 0, !r.stderrText.isEmpty {
        accountPrintErr("haiyin: codex logout 未成功（\(r.stderrText.trimmingCharacters(in: .whitespacesAndNewlines))），改为直接清凭据")
      }
    }
    clearCredentials(codexHome: home)
    AccountUsageCache.removeAccount(defaultProfile, tool: .codex)
    if isMainLoggedIn(allowKeychain: false) {
      throw AccountError("Codex 主账号的登录凭据没能清掉（\(home.appendingPathComponent("auth.json").path)）")
    }
  }

  /// 只删登录凭据：`auth.json` + 钥匙串 `Codex Auth / cli|<目录哈希>`。纯本地操作，单测用临时目录与假服务名。
  static func clearCredentials(codexHome: URL, keychainService service: String = keychainService) {
    let auth = codexHome.appendingPathComponent("auth.json")
    if FileManager.default.fileExists(atPath: auth.path) { try? FileManager.default.removeItem(at: auth) }
    AccountKeychain.delete(service: service, account: keychainAccount(codexHome: codexHome))
  }

  public static func remove(_ name: String) throws {
    AccountMigration.migrateFromLegacyClixIfNeeded()
    guard name != defaultProfile else { throw AccountError("主账号（~/.codex）不能删除") }
    guard exists(name) else { throw AccountError("没有名为 \(name) 的 codex 档案") }
    let dir = profileDir(name)
    let account = keychainAccount(codexHome: dir)
    if CodexDaemon.pid(in: dir) != nil, let codex = try? binary() {
      CodexDaemon.stop(codexHome: dir, codex: codex, env: launchEnvironment(profile: name, proxy: ""))
    }
    try AccountProfileLinks.removeProfileDir(dir)
    AccountKeychain.delete(service: keychainService, account: account)
  }
}

// MARK: - Codex 后台守护进程代理检查

enum CodexDaemon {
  static func pid(in codexHome: URL) -> pid_t? {
    let dir = codexHome.appendingPathComponent("app-server-daemon")
    for filename in ["daemon.pid", "app-server.pid"] {
      let file = dir.appendingPathComponent(filename)
      guard let data = try? Data(contentsOf: file),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let num = obj["pid"] as? NSNumber else { continue }
      if num.int32Value > 0 { return num.int32Value }
    }
    return nil
  }

  static func processCommandAndEnv(pid: pid_t) -> String? {
    let r = accountRunProcess("/bin/ps", ["eww", "-o", "command=", "-p", String(pid)], timeout: 5)
    guard r.status == 0 else { return nil }
    let text = r.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
  }

  static func isManagedDaemon(_ psLine: String) -> Bool {
    psLine.contains("--managed-daemon") || (psLine.contains("codex") && psLine.contains("app-server"))
  }

  static func hasProxy(_ psLine: String, expected proxy: String) -> Bool {
    guard !proxy.isEmpty else { return true }
    let tokens = psLine.split(whereSeparator: \.isWhitespace).map(String.init)
    for key in ["https_proxy=", "HTTPS_PROXY=", "all_proxy=", "ALL_PROXY="] {
      if tokens.contains(key + proxy) { return true }
    }
    return false
  }

  static func ensureProxy(codexHome: URL, codex: String, env: [String: String], proxy: String) {
    guard !proxy.isEmpty,
          let pid = pid(in: codexHome),
          let psLine = processCommandAndEnv(pid: pid),
          isManagedDaemon(psLine),
          !hasProxy(psLine, expected: proxy) else { return }
    accountPrintErr("haiyin: 检测到 codex 后台进程（pid \(pid)）未带当前代理，先停掉它再启动…")
    stop(codexHome: codexHome, codex: codex, env: env, fallbackPID: pid)
  }

  static func stop(codexHome: URL, codex: String, env: [String: String], fallbackPID: pid_t? = nil) {
    let targetPID = fallbackPID ?? pid(in: codexHome)
    let r = accountRunProcess(codex, ["app-server", "daemon", "stop"], env: env, timeout: 10)
    if r.status == 0 {
      if let targetPID { waitUntilExited(pid: targetPID, timeout: 2) }
      return
    }
    guard let targetPID,
          let psLine = processCommandAndEnv(pid: targetPID),
          isManagedDaemon(psLine) else { return }
    kill(targetPID, SIGTERM)
    waitUntilExited(pid: targetPID, timeout: 2)
  }

  private static func waitUntilExited(pid: pid_t, timeout: TimeInterval) {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if kill(pid, 0) != 0 && errno == ESRCH { return }
      usleep(50_000)
    }
  }
}
