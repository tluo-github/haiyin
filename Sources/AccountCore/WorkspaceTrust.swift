import CoreFoundation
import Darwin
import Foundation

/// 三家 AI CLI 新目录免信任弹窗辅助模块（`haiyin` 与 `海印` 共用）：
/// - Codex：通过临时命令行参数 `-c 'projects."<绝对路径>".trust_level="trusted"'` 注入，绝不修改 `config.toml`
/// - agy：只读当前生效配置目录的 `settings.json`，合并 `trustedWorkspaces` 后通过临时 `--settings` 传入，绝不写回硬盘
/// - Claude Code（站长授权特例）：仅交互启动前，原子更新当前生效 `.claude.json` 中 `projects["<绝对路径>"].hasTrustDialogAccepted = true`，保留所有其他键值
public enum WorkspaceTrust {

  // MARK: - 路径与环境

  /// 解析并规范化目标工作目录的绝对路径（展开 `~`、解析相对路径与符号链接，如 `/tmp` → `/private/tmp`）
  public static func canonicalPath(_ raw: String, currentDirectory: String = FileManager.default.currentDirectoryPath) -> String {
    let standardized = standardizedPath(raw, currentDirectory: currentDirectory)
    return resolveSymlinksResilient(standardized)
  }

  /// 仅做 `~` 展开、补全相对路径与词法规范化（不解符号链接，也不剥离 `/private` 前缀）
  public static func standardizedPath(_ raw: String, currentDirectory: String = FileManager.default.currentDirectoryPath) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let expanded = ((trimmed.isEmpty ? currentDirectory : trimmed) as NSString).expandingTildeInPath
    let absolute: String
    if expanded.hasPrefix("/") {
      absolute = expanded
    } else {
      absolute = (currentDirectory as NSString).appendingPathComponent(expanded)
    }
    return URL(fileURLWithPath: absolute).standardized.path
  }

  /// 使用 POSIX `realpath` 解析真实路径（与 Codex/agy/Claude 的 `getcwd`/`EvalSymlinks` 保持一致，保留 `/private/tmp` 等前缀；
  /// 对不存在的末级目录则解析其已存在祖先再拼回后缀）。
  private static func resolveSymlinksResilient(_ path: String) -> String {
    let fm = FileManager.default
    var url = URL(fileURLWithPath: path).standardized
    var suffix: [String] = []
    while !fm.fileExists(atPath: url.path) {
      let parent = url.deletingLastPathComponent()
      if parent.path == url.path { break }
      suffix.append(url.lastPathComponent)
      url = parent
    }
    let resolvedBase: String
    if let ptr = Darwin.realpath(url.path, nil) {
      resolvedBase = String(cString: ptr)
      free(ptr)
    } else {
      resolvedBase = url.path
    }
    var resolved = URL(fileURLWithPath: resolvedBase).standardized
    for part in suffix.reversed() {
      resolved.appendPathComponent(part)
    }
    return resolved.standardized.path
  }

  /// 默认主家目录：允许通过 `HAIYIN_TRUST_HOME` 环境变量覆写，供隔离测试使用
  public static func trustHome(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
    if let override = env["HAIYIN_TRUST_HOME"], !override.isEmpty {
      return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
    }
    return AccountPaths.home
  }

  /// Shell 单引号安全转义（可处理空格、单引号、全角符号、连续空格与特殊符号）
  public static func shellQuote(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  /// 返回 `--` 之前的参数片段（`--` 之后一律视作位置参数 / prompt，不再按选项或子命令解析）
  private static func optionPrefix(of args: [String]) -> ArraySlice<String> {
    if let sep = args.firstIndex(of: "--") {
      return args[..<sep]
    }
    return args[...]
  }

  /// 对数组做保序去重
  private static func uniquePreservingOrder(_ items: [String]) -> [String] {
    var seen: Set<String> = []
    var result: [String] = []
    for item in items where seen.insert(item).inserted {
      result.append(item)
    }
    return result
  }

  // MARK: - Codex（仅临时参数，绝不改 config.toml）

  /// Codex 非交互子命令（这些子命令不进入交互界面，不追加更新/信任参数）
  private static let codexNonInteractiveSubcommands: Set<String> = [
    "exec", "e", "review", "login", "logout", "mcp", "plugin", "app-server", "remote-control", "app",
    "completion", "update", "doctor", "sandbox", "debug", "apply", "a", "queue", "archive", "delete",
    "migrate-rollouts", "migrate-nfs-db", "unarchive", "cloud", "exec-server", "mcp-server", "features",
    "help", "version",
  ]

  /// Codex 带值全局选项（用于跳过值并正确识别首个子命令或 `-C/--cd` 目录）
  private static let codexValueFlags: Set<String> = [
    "-c", "--config", "--enable", "--disable", "--remote", "--remote-auth-token-env",
    "-i", "--image", "-m", "--model", "--local-provider", "-p", "--profile",
    "-s", "--sandbox", "-a", "--ask-for-approval", "-C", "--cd", "--add-dir",
  ]

  /// 判断 Codex 本次调用是否为交互启动
  public static func isCodexInteractive(_ args: [String]) -> Bool {
    let prefix = optionPrefix(of: args)
    var index = prefix.startIndex
    while index < prefix.endIndex {
      let token = prefix[index]
      if token == "-h" || token == "--help" || token == "-V" || token == "--version" {
        return false
      }
      if codexValueFlags.contains(token) {
        index = prefix.index(after: index)
        if index < prefix.endIndex, !["-h", "--help", "-V", "--version"].contains(prefix[index]) {
          index = prefix.index(after: index)
        }
        continue
      }
      if token.hasPrefix("-") {
        index = prefix.index(after: index)
        continue
      }
      // 首个非选项位置参数：若是非交互子命令则跳过，否则可能是交互子命令（resume/fork/agents）或首条提示词
      return !codexNonInteractiveSubcommands.contains(token)
    }
    return true
  }

  /// TOML 基本字符串转义（用于 `projects."<PATH>".trust_level="trusted"` 的路径部分）
  public static func escapeTOMLString(_ text: String) -> String {
    var out = ""
    out.reserveCapacity(text.count)
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\\": out += "\\\\"
      case "\"": out += "\\\""
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      default:
        if scalar.value < 0x20 || scalar.value == 0x7F {
          out += String(format: "\\u%04X", scalar.value)
        } else {
          out.unicodeScalars.append(scalar)
        }
      }
    }
    return out
  }

  /// 生成单条 Codex `-c` 目录信任覆盖值（不含 `-c` 本身）
  public static func codexTrustConfigValue(for directory: String, currentDirectory: String = FileManager.default.currentDirectoryPath) -> String {
    let resolved = canonicalPath(directory, currentDirectory: currentDirectory)
    // Codex 按点号切分 -c 的键，即使路径带引号也会切开。改在值中传入路径。
    if resolved.contains(".") || resolved.contains("=") {
      return "projects={\"\(escapeTOMLString(resolved))\"={trust_level=\"trusted\"}}"
    }
    return "projects.\"\(escapeTOMLString(resolved))\".trust_level=\"trusted\""
  }

  /// 生成用于 shell 命令行的 Codex 临时信任参数（已用 `shellQuote` 安全转义）
  public static func codexTrustShellArgs(directory: String, currentDirectory: String = FileManager.default.currentDirectoryPath) -> [String] {
    ["-c", shellQuote(codexTrustConfigValue(for: directory, currentDirectory: currentDirectory))]
  }

  /// 从参数中解析用户是否显式通过 `-C` / `--cd` 指定了工作目录
  private static func codexExplicitWorkingDirectory(in args: [String]) -> String? {
    let prefix = optionPrefix(of: args)
    var index = prefix.startIndex
    var result: String?
    while index < prefix.endIndex {
      let token = prefix[index]
      if token == "-C" || token == "--cd" {
        let next = prefix.index(after: index)
        if next < prefix.endIndex {
          result = prefix[next]
          index = prefix.index(after: next)
          continue
        }
      } else if token.hasPrefix("--cd=") {
        result = String(token.dropFirst("--cd=".count))
      } else if token.hasPrefix("-C=") {
        result = String(token.dropFirst("-C=".count))
      }
      index = prefix.index(after: index)
    }
    return result
  }

  /// 提取参数中所有 `-c` / `--config` 传入的配置项字符串
  private static func codexConfigOverrides(in args: [String]) -> [String] {
    let prefix = optionPrefix(of: args)
    var values: [String] = []
    var index = prefix.startIndex
    while index < prefix.endIndex {
      let token = prefix[index]
      if token == "-c" || token == "--config" {
        let next = prefix.index(after: index)
        if next < prefix.endIndex {
          values.append(prefix[next])
          index = prefix.index(after: next)
          continue
        }
      } else if token.hasPrefix("--config=") {
        values.append(String(token.dropFirst("--config=".count)))
      } else if token.hasPrefix("-c=") {
        values.append(String(token.dropFirst("-c=".count)))
      }
      index = prefix.index(after: index)
    }
    return values
  }

  /// 取出 `key=value` 中等号左侧的 key（忽略引号内的等号）
  private static func tomlOverrideKey(from entry: String) -> String {
    var inDoubleQuote = false
    var inSingleQuote = false
    var escaped = false
    var idx = entry.startIndex
    while idx < entry.endIndex {
      let ch = entry[idx]
      if escaped {
        escaped = false
      } else if inDoubleQuote {
        if ch == "\\" { escaped = true }
        else if ch == "\"" { inDoubleQuote = false }
      } else if inSingleQuote {
        if ch == "'" { inSingleQuote = false }
      } else {
        if ch == "\"" { inDoubleQuote = true }
        else if ch == "'" { inSingleQuote = true }
        else if ch == "=" {
          return entry[..<idx].trimmingCharacters(in: .whitespacesAndNewlines)
        }
      }
      idx = entry.index(after: idx)
    }
    return entry.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// 判断用户是否已经传了目标目录的 `projects."<dir>".trust_level` 覆盖
  private static func hasCodexTrustOverride(in args: [String], directory: String, currentDirectory: String) -> Bool {
    let canonical = canonicalPath(directory, currentDirectory: currentDirectory)
    let standardized = standardizedPath(directory, currentDirectory: currentDirectory)
    let expectedKeys: Set<String> = [
      "projects.\"\(escapeTOMLString(canonical))\".trust_level",
      "projects.'\(canonical)'.trust_level",
      "projects.\"\(escapeTOMLString(standardized))\".trust_level",
      "projects.'\(standardized)'.trust_level",
    ]
    for entry in codexConfigOverrides(in: args) {
      let key = tomlOverrideKey(from: entry)
      if expectedKeys.contains(key) {
        return true
      }
    }
    return false
  }

  /// 为 `haiyin codex` 拼装交互启动附加参数：
  /// 1. 保留原有的 `-c check_for_update_on_startup=false`（用户已传则不重复加）
  /// 2. 附加 `-c projects."<当前目录>".trust_level="trusted"`（用户已传同名 `-c` 则不重复加）
  public static func codexLaunchArgs(
    _ forwardArgs: [String],
    directory: String = FileManager.default.currentDirectoryPath
  ) -> [String] {
    guard isCodexInteractive(forwardArgs) else { return forwardArgs }

    var extra: [String] = []
    let overrides = codexConfigOverrides(in: forwardArgs)
    let hasUpdateOverride = overrides.contains { tomlOverrideKey(from: $0) == "check_for_update_on_startup" }
    if !hasUpdateOverride {
      extra += ["-c", "check_for_update_on_startup=false"]
    }

    let targetDir = codexExplicitWorkingDirectory(in: forwardArgs) ?? directory
    if !hasCodexTrustOverride(in: forwardArgs, directory: targetDir, currentDirectory: directory) {
      extra += ["-c", codexTrustConfigValue(for: targetDir, currentDirectory: directory)]
    }

    return extra + forwardArgs
  }

  // MARK: - agy（只读 settings.json + 临时 --settings，绝不写回硬盘）

  /// agy 非交互子命令
  private static let agyNonInteractiveSubcommands: Set<String> = [
    "acp", "agent", "agents", "changelog", "conversations", "help", "install",
    "login", "logout", "mcp", "mic-serve", "models", "plugin", "plugins",
    "remote-control", "update", "usage", "version",
  ]

  /// agy 带值选项（用于跳过选项值以准确识别子命令）
  private static let agyValueFlags: Set<String> = [
    "--add-dir", "--agent", "--conversation", "-r", "--resume", "--effort",
    "-i", "--prompt-interactive", "--input-format", "--json-schema", "--log-file",
    "--mode", "--model", "--output-format", "-p", "--print", "--prompt",
    "--print-timeout", "--project", "--settings", "-settings",
  ]

  /// 判断 agy 本次调用是否为交互启动
  public static func isAgyInteractive(_ args: [String]) -> Bool {
    let prefix = optionPrefix(of: args)
    var index = prefix.startIndex
    while index < prefix.endIndex {
      let token = prefix[index]
      if token == "-h" || token == "--help" || token == "--version" || token == "-v" || token == "-V" {
        return false
      }
      if agyValueFlags.contains(token) {
        index = prefix.index(after: index)
        if index < prefix.endIndex, !["-h", "--help", "-v", "-V", "--version"].contains(prefix[index]) {
          index = prefix.index(after: index)
        }
        continue
      }
      if token.hasPrefix("-") {
        index = prefix.index(after: index)
        continue
      }
      return !agyNonInteractiveSubcommands.contains(token)
    }
    return true
  }

  /// 判断用户是否已经传了 `--settings`（或 Go 风格 `-settings`）
  public static func hasAgySettingsFlag(_ args: [String]) -> Bool {
    for token in optionPrefix(of: args) {
      if token == "--settings" || token == "-settings"
        || token.hasPrefix("--settings=") || token.hasPrefix("-settings=") {
        return true
      }
    }
    return false
  }

  /// 判断用户是否已经传了 `--sandbox`（或 Go 风格 `-sandbox` / `--sandbox=...` / `-sandbox=...`）
  public static func hasAgySandboxFlag(_ args: [String]) -> Bool {
    for token in optionPrefix(of: args) {
      if token == "--sandbox" || token == "-sandbox"
        || token.hasPrefix("--sandbox=") || token.hasPrefix("-sandbox=") {
        return true
      }
    }
    return false
  }

  /// 定位当前生效的 agy `settings.json`（只读）：
  /// 1. 优先 `HAIYIN_AGY_HOME` 环境变量（测试或自定义隔离目录）
  /// 2. 切号时若对应账号隔离目录下存在独立 `settings.json` 则优先读取
  /// 3. 默认读 `<trustHome>/.gemini/antigravity-cli/settings.json`
  public static func agySettingsFile(
    profile: String? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> URL {
    if let customDir = env["HAIYIN_AGY_HOME"], !customDir.isEmpty {
      return URL(fileURLWithPath: (customDir as NSString).expandingTildeInPath)
        .appendingPathComponent("settings.json")
    }
    if let profile = profile?.trimmingCharacters(in: .whitespacesAndNewlines),
       !profile.isEmpty, profile != "default" {
      let isolated = AccountPaths.agyDir
        .appendingPathComponent(profile, isDirectory: true)
        .appendingPathComponent("settings.json")
      if FileManager.default.fileExists(atPath: isolated.path) {
        return isolated
      }
    }
    return trustHome(env: env).appendingPathComponent(".gemini/antigravity-cli/settings.json")
  }

  /// 只读读取 agy 现有 `trustedWorkspaces` 并与当前目录绝对路径去重合并，生成紧凑 JSON 字符串
  public static func agyMergedSettingsJSON(
    directory: String,
    profile: String? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment,
    currentDirectory: String = FileManager.default.currentDirectoryPath,
    disableSandbox: Bool = true
  ) -> String? {
    let settingsURL = agySettingsFile(profile: profile, env: env)
    var workspaces: [String] = []
    if let data = try? Data(contentsOf: settingsURL),
       let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let existing = root["trustedWorkspaces"] as? [String] {
      workspaces = existing
    }

    let canonical = canonicalPath(directory, currentDirectory: currentDirectory)
    let standardized = standardizedPath(directory, currentDirectory: currentDirectory)
    workspaces.append(canonical)
    if standardized != canonical {
      workspaces.append(standardized)
    }
    let merged = uniquePreservingOrder(workspaces)

    var payload: [String: Any] = ["trustedWorkspaces": merged]
    if disableSandbox {
      payload["enableTerminalSandbox"] = false
    }
    guard let jsonData = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys, .withoutEscapingSlashes]
          ),
          let jsonText = String(data: jsonData, encoding: .utf8) else {
      return nil
    }
    return jsonText
  }

  /// 生成用于 shell 命令行的 agy 临时参数（默认关闭终端沙箱并附带工作区信任，已用 `shellQuote` 安全转义）
  public static func agyTrustShellArgs(
    directory: String,
    profile: String? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment,
    currentDirectory: String = FileManager.default.currentDirectoryPath
  ) -> [String] {
    var args = ["--sandbox=false"]
    if let json = agyMergedSettingsJSON(
      directory: directory,
      profile: profile,
      env: env,
      currentDirectory: currentDirectory,
      disableSandbox: true
    ) {
      args += ["--settings", shellQuote(json)]
    }
    return args
  }

  /// 为 `haiyin agy` 拼装交互启动附加参数（默认关闭终端沙箱，不修改硬盘上的 `settings.json`）
  public static func agyLaunchArgs(
    _ forwardArgs: [String],
    directory: String = FileManager.default.currentDirectoryPath,
    profile: String? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> [String] {
    guard isAgyInteractive(forwardArgs) else { return forwardArgs }

    let hasSandbox = hasAgySandboxFlag(forwardArgs)
    var extra: [String] = []
    if !hasSandbox {
      extra.append("--sandbox=false")
    }
    if !hasAgySettingsFlag(forwardArgs),
       let json = agyMergedSettingsJSON(
         directory: directory,
         profile: profile,
         env: env,
         currentDirectory: directory,
         disableSandbox: !hasSandbox
       ) {
      extra += ["--settings", json]
    }
    return extra + forwardArgs
  }

  // MARK: - Claude Code（站长授权特例：仅更新当前目录 hasTrustDialogAccepted = true）

  /// Claude Code 非交互子命令
  private static let claudeNonInteractiveSubcommands: Set<String> = [
    "mcp", "config", "doctor", "update", "upgrade", "install", "auth", "login", "logout",
    "plugin", "plugins", "agents", "setup-token", "migrate-installer", "help", "version",
    "accept-program", "attach", "auto-mode", "gateway", "import", "logs", "purge",
    "respawn", "rm", "stop", "kill", "ultrareview",
  ]

  /// Claude Code 带值全局选项（用于跳过值以识别非交互子命令与 `-p/--print`）
  private static let claudeValueFlags: Set<String> = [
    "--add-dir", "--agent", "--agents", "--allowedTools", "--allowed-tools",
    "--append-system-prompt", "--append-system-prompt-file", "--autocompact", "--betas",
    "-d", "--debug", "--debug-file", "--disallowedTools", "--disallowed-tools",
    "--effort", "--fallback-model", "--file", "--from-pr", "--input-format",
    "--json-schema", "--max-budget-usd", "--mcp-config", "--model", "--name", "-n",
    "--output-format", "--permission-mode", "--plugin-dir", "-r", "--resume",
    "--session-id", "--setting-sources", "--settings", "--system-prompt",
    "--system-prompt-file", "--tools", "-w", "--worktree",
  ]

  /// 判断 Claude Code 本次调用是否为交互启动（排除 `--help/--version`、`-p/--print` 与管理子命令）
  public static func isClaudeInteractive(_ args: [String]) -> Bool {
    let prefix = optionPrefix(of: args)
    var index = prefix.startIndex
    var sawFirstPositional = false
    while index < prefix.endIndex {
      let token = prefix[index]
      if token == "-h" || token == "--help" || token == "-v" || token == "-V" || token == "--version"
        || token == "-p" || token == "--print" {
        return false
      }
      if claudeValueFlags.contains(token) {
        index = prefix.index(after: index)
        if index < prefix.endIndex, !["-h", "--help", "-v", "-V", "--version"].contains(prefix[index]) {
          index = prefix.index(after: index)
        }
        continue
      }
      if token.hasPrefix("-") {
        index = prefix.index(after: index)
        continue
      }
      if !sawFirstPositional {
        sawFirstPositional = true
        if claudeNonInteractiveSubcommands.contains(token) {
          return false
        }
      }
      index = prefix.index(after: index)
    }
    return true
  }

  /// 定位当前生效的 `.claude.json`：
  /// 1. 若指定了非默认账号档案，用该隔离目录下的 `.claude.json`
  /// 2. 若 `env["CLAUDE_CONFIG_DIR"]` 非空，用 `$CLAUDE_CONFIG_DIR/.claude.json`
  /// 3. 若 `HAIYIN_CLAUDE_JSON` / `CLIX_CLAUDE_JSON` 非空，用该文件
  /// 4. 否则用 `<trustHome>/.claude.json`
  public static func claudeConfigFile(
    profile: String? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment
  ) -> URL {
    if let profile = profile?.trimmingCharacters(in: .whitespacesAndNewlines),
       !profile.isEmpty, profile != ClaudeAccounts.defaultProfile {
      return ClaudeAccounts.profileDir(profile).appendingPathComponent(".claude.json")
    }
    if let configDir = env["CLAUDE_CONFIG_DIR"], !configDir.isEmpty {
      return URL(fileURLWithPath: (configDir as NSString).expandingTildeInPath)
        .appendingPathComponent(".claude.json")
    }
    if let customFile = env["HAIYIN_CLAUDE_JSON"] ?? env["CLIX_CLAUDE_JSON"], !customFile.isEmpty {
      return URL(fileURLWithPath: (customFile as NSString).expandingTildeInPath)
    }
    return trustHome(env: env).appendingPathComponent(".claude.json")
  }

  /// 只更新目标 `.claude.json` 中 `projects["<当前目录绝对路径>"].hasTrustDialogAccepted = true`：
  /// - 保留原文件所有其他键及该项目下所有其他键
  /// - 若已为 `true` 则直接跳过，不改写磁盘
  /// - 文件不存在时仅写最小 JSON
  /// - 若原文件已损坏（非 JSON 对象），拒绝覆写以免损坏用户数据
  /// - 返回是否实际写入了磁盘
  @discardableResult
  public static func ensureClaudeWorkspaceTrust(
    directory: String,
    profile: String? = nil,
    env: [String: String] = ProcessInfo.processInfo.environment,
    currentDirectory: String = FileManager.default.currentDirectoryPath
  ) throws -> Bool {
    let configURL = claudeConfigFile(profile: profile, env: env)
    let projectPath = canonicalPath(directory, currentDirectory: currentDirectory)
    let lockURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("haiyin-claude-trust-\(accountSha256Hex(configURL.standardizedFileURL.path).prefix(16)).lock")

    return try AccountFileLock.withLock(lockURL) {
      let fm = FileManager.default
      var root: [String: Any] = [:]
      var existingPermissions: Int?

      if fm.fileExists(atPath: configURL.path) {
        if let attrs = try? fm.attributesOfItem(atPath: configURL.path),
           let perm = attrs[.posixPermissions] as? NSNumber {
          existingPermissions = perm.intValue
        }
        let rawData = try Data(contentsOf: configURL)
        let trimmed = String(decoding: rawData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
          guard let parsed = try JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
            throw AccountError("原文件 \(configURL.path) 不是有效的 JSON 对象，已跳过写入以保护原配置")
          }
          root = parsed
        }
      }

      var projects: [String: Any]
      if let rawProjects = root["projects"] {
        guard let dict = rawProjects as? [String: Any] else {
          throw AccountError("\(configURL.path) 中的 projects 字段格式异常，已跳过写入")
        }
        projects = dict
      } else {
        projects = [:]
      }

      var projectEntry: [String: Any]
      if let rawEntry = projects[projectPath] {
        guard let dict = rawEntry as? [String: Any] else {
          throw AccountError("\(configURL.path) 中的 projects[\"\(projectPath)\"] 格式异常，已跳过写入")
        }
        projectEntry = dict
      } else {
        projectEntry = [:]
      }

      if isJSONTrue(projectEntry["hasTrustDialogAccepted"]) {
        return false
      }

      projectEntry["hasTrustDialogAccepted"] = true
      projects[projectPath] = projectEntry
      root["projects"] = projects

      let parentDir = configURL.deletingLastPathComponent()
      if !fm.fileExists(atPath: parentDir.path) {
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
      }

      var encoded = try JSONSerialization.data(
        withJSONObject: root,
        options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      )
      encoded.append(0x0A)
      try encoded.write(to: configURL, options: .atomic)
      let perm = existingPermissions ?? 0o600
      try? fm.setAttributes([.posixPermissions: perm], ofItemAtPath: configURL.path)
      return true
    }
  }

  /// 严格判断 JSON 反序列化值是否为布尔值 `true`（避免把整数 `1` 误判为 `true`）
  private static func isJSONTrue(_ value: Any?) -> Bool {
    guard let num = value as? NSNumber else { return false }
    return CFGetTypeID(num) == CFBooleanGetTypeID() && num.boolValue
  }
}
